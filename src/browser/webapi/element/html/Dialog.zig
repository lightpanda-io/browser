// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../../../js/js.zig");
const Frame = @import("../../../Frame.zig");
const Factory = @import("../../../Factory.zig");

const Event = @import("../../Event.zig");
const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");
const TreeWalker = @import("../../TreeWalker.zig");
const popover = @import("../popover.zig");
const ToggleTask = @import("../toggle_task.zig").ToggleTask;

const HtmlElement = @import("../Html.zig");

const String = lp.String;
const Dialog = @This();

pub const Proto = HtmlElement;

// internal state, not reflected to an attribute
_return_value: []const u8 = "",
_previously_focused: ?*Element = null,
_toggle: ToggleTask = .{},
_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,

pub fn asHtml(self: *Dialog) *HtmlElement {
    return Factory.protoOf(self);
}
pub fn asElement(self: *Dialog) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asConstElement(self: *const Dialog) *const Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Dialog) *Node {
    return self.asElement().asNode();
}

/// https://html.spec.whatwg.org/multipage/interactive-elements.html#dom-dialog-show
pub fn show(self: *Dialog, frame: *Frame) !void {
    if (self.getOpen()) return;
    if (!try self.beforeOpen(frame)) return;
    try self.asElement().setAttributeSafe(comptime .wrap("open"), .wrap(""), frame);
    try self.focusOnOpen(frame);
}

/// https://html.spec.whatwg.org/multipage/interactive-elements.html#dom-dialog-showmodal
fn showModal(self: *Dialog, frame: *Frame) !void {
    const node = self.asNode();
    // The dialog's own document, which isn't the caller's for a cross-frame call.
    const modal_dialogs = &node.getDocument(frame)._modal_dialogs;
    if (self.getOpen()) {
        if (std.mem.findScalar(*Dialog, modal_dialogs.items, self) != null) {
            // no-op if already opend
            return;
        }
        // error if opened non-modally
        return error.InvalidStateError;
    }
    if (node.isConnected() == false or popover.isOpen(self.asElement(), frame)) {
        // invalid if disconnected or showing a popover
        return error.InvalidStateError;
    }
    if (!try self.beforeOpen(frame)) return;
    // Its beforetoggle listeners may have moved it. Like Chrome, it then
    // stays closed without an error.
    if (node.isConnected() == false or popover.isOpen(self.asElement(), frame)) {
        return;
    }
    try self.asElement().setAttributeSafe(comptime .wrap("open"), .wrap(""), frame);
    try modal_dialogs.append(frame.page_arena, self);
    // Same close-watcher stack as an auto popover, so whichever was shown
    // last answers Escape.
    try popover.watchClose(self.asElement(), frame);
    try self.focusOnOpen(frame);
}

/// Fires a cancelable beforetoggle and, when it isn't canceled and its
/// listeners didn't open the dialog, queues the toggle event. False when
/// the dialog is not to open.
fn beforeOpen(self: *Dialog, frame: *Frame) !bool {
    const el = self.asElement();
    // true when a listener canceled it
    if (try popover.fireToggle(el, comptime .wrap("beforetoggle"), "closed", "open", true, frame)) return false;
    if (self.getOpen()) return false;
    try self._toggle.queue(el, false, true, frame);
    return true;
}

/// https://html.spec.whatwg.org/multipage/interactive-elements.html#dialog-focusing-steps
fn focusOnOpen(self: *Dialog, frame: *Frame) !void {
    const owner = self.asElement().ownerFrame(frame) orelse return;
    if (!self.asNode().isConnected()) return;
    self._previously_focused = owner.document._active_element;

    var target = self.asElement();
    var descendants = TreeWalker.FullExcludeSelf.Elements.init(self.asNode(), .{});
    while (descendants.next()) |candidate| {
        if (candidate.is(Dialog) != null or candidate.hasAttributeInterned("popover")) {
            descendants.tw.skipChildren();
            continue;
        }
        if (candidate.hasAttributeInterned("autofocus") and candidate.isFocusable(owner)) {
            target = candidate;
            break;
        }
    }
    // Autofocus is scoped to the dialog. Ordinary fallback also considers
    // visible elements in nested dialog and popover scopes.
    if (target == self.asElement()) {
        var fallback = TreeWalker.FullExcludeSelf.Elements.init(self.asNode(), .{});
        while (fallback.next()) |candidate| {
            if (candidate.isFocusable(owner)) {
                target = candidate;
                break;
            }
        }
    }
    try target.focus(owner);
}

/// https://html.spec.whatwg.org/multipage/interactive-elements.html#close-requests
/// A modal dialog's answer to Escape's close request (see popover.requestClose,
/// which picks the topmost close watcher): fire `cancel` and, unless a listener
/// cancels it, close without changing returnValue. Chrome makes `cancel`
/// cancelable only with history-action user activation; that isn't tracked,
/// so it always is.
pub fn requestClose(self: *Dialog, frame: *Frame) !void {
    const event = try Event.init("cancel", .{ .bubbles = false, .cancelable = true }, frame.page);
    if (try frame._event_manager.dispatchCancelable(self.asElement().asEventTarget(), event)) {
        return;
    }
    // A cancel listener may already have closed it; close() is then a no-op.
    try self.close(null, frame);
}

/// Whether the dialog is in its document's modal stack, i.e. matches `:modal`.
pub fn isModal(self: *Dialog, frame: *Frame) bool {
    const list = self.asNode().getDocument(frame)._modal_dialogs.items;
    return std.mem.findScalar(*Dialog, list, self) != null;
}

fn removeModal(element: *Element, frame: *Frame) void {
    const dialog = element.is(Dialog) orelse return;
    const list = &element.asNode().getDocument(frame)._modal_dialogs;
    for (list.items, 0..) |item, i| {
        if (item == dialog) {
            _ = list.orderedRemove(i);
            break;
        }
    }
    popover.unwatchClose(frame, element);
}

/// https://html.spec.whatwg.org/multipage/interactive-elements.html#dom-dialog-close
/// If [open] is unset, return. Otherwise remove [open], optionally update
/// returnValue, and queue a `close` event (non-bubbling, non-cancelable).
pub fn close(self: *Dialog, return_value: ?[]const u8, frame: *Frame) !void {
    if (!self.getOpen()) return;
    _ = try popover.fireToggle(self.asElement(), comptime .wrap("beforetoggle"), "open", "closed", false, frame);
    if (!self.getOpen()) return;
    try self._toggle.queue(self.asElement(), true, false, frame);
    const previous = self._previously_focused;
    self._previously_focused = null;
    const was_modal = self.isModal(frame);
    try self.asElement().removeAttribute(comptime .wrap("open"), frame);
    if (return_value) |v| {
        try self.setReturnValue(v, frame);
    }
    if (self.asElement().ownerFrame(frame)) |owner| {
        const active = owner.document._active_element;
        const focus_inside = active != null and self.asNode().isHostIncludingInclusiveAncestorOf(active.?.asNode());
        if (was_modal or focus_inside) {
            if (previous) |target| {
                if (target.ownerFrame(owner) == owner) try target.focus(owner);
            }
            // The opener may have been removed or disabled while the dialog
            // was open. The now-hidden control keeps focus until the next
            // rendering update.
            if (focus_inside and owner.document._active_element == active) try owner.scheduleFocusFixup();
        }
    }
    try frame.queueElementEvent(self.asHtml(), .close);
}

pub fn getReturnValue(self: *const Dialog) []const u8 {
    return self._return_value;
}

pub fn setReturnValue(self: *Dialog, value: []const u8, frame: *Frame) !void {
    if (std.mem.eql(u8, self._return_value, value)) {
        return;
    }
    self._return_value = try frame.page_arena.dupe(u8, value);
}

pub fn getOpen(self: *const Dialog) bool {
    return self.asConstElement().getAttributeSafe(comptime .wrap("open")) != null;
}

// The dialog cleanup steps: a dialog that loses [open] (close() included) or
// leaves the document stops being modal.
pub const Build = struct {
    pub fn attributeRemove(element: *Element, name: String, frame: *Frame) !void {
        if (name.eql(comptime .wrap("open"))) {
            removeModal(element, frame);
        }
    }

    pub fn disconnected(element: *Element, frame: *Frame) !void {
        removeModal(element, frame);
    }
};

pub const JsApi = struct {
    pub const bridge = js.Bridge(Dialog);

    pub const Meta = struct {
        pub const name = "HTMLDialogElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    const reflect = Element.Reflect(Dialog);

    pub const open = reflect.boolean("open");
    pub const returnValue = bridge.accessor(Dialog.getReturnValue, Dialog.setReturnValue, .{});

    pub const show = bridge.function(Dialog.show, .{});
    pub const showModal = bridge.function(Dialog.showModal, .{});
    pub const close = bridge.function(Dialog.close, .{});
};

const testing = @import("../../../../testing.zig");
test "WebApi: HTML.Dialog" {
    try testing.htmlRunner("element/html/dialog.html", .{});
}

test "WebApi: HTML.Dialog toggle events" {
    try testing.htmlRunner("element/html/dialog_toggle.html", .{});
}

test "WebApi: HTML.Dialog close request" {
    const page = try testing.pageTest("element/html/dialog_close_request.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    // Each step runs its script, presses a trusted Escape when `press` is set,
    // runs the queued events, then compares the page's state() summary.
    const steps = [_]struct { []const u8, bool, []const u8 }{
        // The modal dialog closes; returnValue is left unchanged.
        .{ "reset(); A.returnValue = 'keep'; A.showModal()", true, "a:false b:false rv:keep| log:cancel@a,close@a!" },
        // Only the topmost modal closes, then the one below it.
        .{ "reset(); A.showModal(); B.showModal()", true, "a:true b:false rv:| log:cancel@b,close@b!" },
        .{ "", true, "a:false b:false rv:| log:cancel@b,close@b!,cancel@a,close@a!" },
        // Cancelling `cancel` keeps the dialog open.
        .{ "reset(); A.showModal(); preventCancel = true", true, "a:true b:false rv:| log:cancel@a" },
        // Cancelling the keydown stops the close request entirely.
        .{ "reset(); A.showModal(); preventKeydown = true", true, "a:true b:false rv:| log:" },
        // A dialog opened with show() has no close watcher.
        .{ "reset(); A.show()", true, "a:true b:false rv:| log:" },
        // An untrusted keydown has no default action.
        .{ "reset(); A.showModal(); document.body.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }))", false, "a:true b:false rv:| log:" },
        // Removing [open] or the dialog itself takes it out of the stack.
        .{ "reset(); A.showModal(); B.showModal(); B.removeAttribute('open')", true, "a:false b:false rv:| log:cancel@a,close@a!" },
        .{ "reset(); A.showModal(); B.showModal(); B.remove()", true, "a:false b:true rv:| log:cancel@a,close@a!" },
        // With no modal dialog, Escape does nothing.
        .{ "reset()", true, "a:false b:false rv:| log:" },
    };
    for (steps) |step| {
        const script, const press, const expected = step;
        _ = try ls.local.compileAndRun(script, null);
        if (press) {
            try pressEscape(frame);
        }
        // close is a queued event
        try frame.js.scheduler.run();
        const actual = try (try ls.local.compileAndRun("state()", null)).toStringSliceWithAlloc(testing.arena_allocator);
        try testing.expectString(expected, actual);
    }

    // A dialog shown from another frame is modal in its own document, so only
    // an Escape pressed in that document closes it.
    const child = frame.child_frames.items[0];
    _ = try ls.local.compileAndRun("C().showModal()", null);
    try pressEscape(frame);
    try testing.expectEqual(true, (try ls.local.compileAndRun("C().open", null)).toBool());
    try pressEscape(child);
    try testing.expectEqual(false, (try ls.local.compileAndRun("C().open", null)).toBool());
}

fn pressEscape(frame: *Frame) !void {
    const keyboard = @import("../../../frame/keyboard.zig");
    const escape = keyboard.named("Escape");
    try keyboard.dispatch(frame, null, .down, &escape, &.{});
    try keyboard.dispatch(frame, null, .up, &escape, &.{});
}

test "WebApi: HTML.Dialog focus routes the next key" {
    const keyboard = @import("../../../frame/keyboard.zig");
    const arrow = keyboard.named("ArrowRight");
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "reentrant()", "y" },
        .{ "closeLower()", "y" },
        .{ "reattach()", "opener" },
        .{ "nestedFallback()", "inner" },
    };
    for (cases) |case| {
        const page = try testing.pageTest("element/html/dialog_focus_routing.html", .{});
        defer page.close();
        const frame = page.frame().?;
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        _ = try ls.local.compileAndRun("byId('opener').focus()", null);
        _ = try ls.local.compileAndRun(case[0], null);
        const active = try ls.local.compileAndRun("document.activeElement.id", null);
        try testing.expectString(case[1], try active.toStringSliceWithAlloc(testing.arena_allocator));
        try keyboard.dispatch(frame, null, .down, &arrow, &.{});
        try keyboard.dispatch(frame, null, .up, &arrow, &.{});
        const recipient = try ls.local.compileAndRun("recipient", null);
        try testing.expectString(case[1], try recipient.toStringSliceWithAlloc(testing.arena_allocator));
    }
}
