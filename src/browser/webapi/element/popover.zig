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

// We don't have a layout/rendering engine, so this only models the DOM state:
// a popover is "showing" iff it's a member of its document's `_open_popovers` list.
// That is always the popover's own document, never the caller's: a parent
// script can show a popover inside an iframe.

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");

const Node = @import("../Node.zig");
const Element = @import("../Element.zig");
const Document = @import("../Document.zig");
const ToggleEvent = @import("../event/ToggleEvent.zig");

const HtmlElement = @import("Html.zig");

const log = lp.log;
const String = lp.String;

pub fn getState(el: *Element) ?State {
    return State.parse(el.getAttributeSafe(comptime .wrap("popover")));
}
pub fn getInvokerAction(el: *Element) Action {
    return Action.parse(el.getAttributeSafe(.wrap("popovertargetaction")));
}

fn docOf(el: *Element, frame: *Frame) *Document {
    return el.asNode().getDocument(frame);
}

pub fn isOpen(el: *Element, frame: *Frame) bool {
    for (docOf(el, frame)._open_popovers.items) |p| {
        if (p == el) {
            return true;
        }
    }
    return false;
}

pub fn show(el: *Element, frame: *Frame) !void {
    const original = getState(el) orelse return error.NotSupported;

    if (el.asNode().isConnected() == false) {
        return error.InvalidStateError;
    }

    if (isOpen(el, frame)) {
        // already showing: no-op (must not throw)
        return;
    }

    if (try fireToggle(el, comptime .wrap("beforetoggle"), "closed", "open", true, frame)) {
        // was canceled
        return;
    }

    if (hasChanged(el, frame, original)) {
        return error.InvalidStateError;
    }

    if (original != .manual) {
        // showing an auto/hint popover dismisses other auto/hint popovers
        try hideUnrelatedAutos(el, frame);
        if (hasChanged(el, frame, original)) {
            return error.InvalidStateError;
        }
    }

    try docOf(el, frame)._open_popovers.append(frame.page_arena, el);
    if (original != .manual) {
        // Auto and hint popovers answer close requests. Manual ones do not.
        try watchClose(el, frame);
    }
    Frame.change.stateChanged(el, .popover_open, frame);
    _ = try fireToggle(el, comptime .wrap("toggle"), "closed", "open", false, frame);
}

pub fn hide(el: *Element, frame: *Frame) !void {
    if (getState(el) == null) {
        return error.NotSupported;
    }
    if (isOpen(el, frame) == false) {
        // already hidden
        return;
    }
    try hideThroughStack(el, frame);
}

pub fn toggle(el: *Element, force: ?bool, frame: *Frame) !bool {
    if (getState(el) == null) {
        return error.NotSupported;
    }

    const open = isOpen(el, frame);
    if (force) |f| {
        if (f and !open) try show(el, frame);
        if (!f and open) try hide(el, frame);
    } else if (open) {
        try hide(el, frame);
    } else {
        try show(el, frame);
    }
    return isOpen(el, frame);
}

// Hide every popover shown above `el` in the stack, then `el` itself, firing
// events top-down so nested popovers close before their ancestors.
fn hideThroughStack(el: *Element, frame: *Frame) !void {
    const open = &docOf(el, frame)._open_popovers;
    while (isOpen(el, frame)) {
        const top = open.items[open.items.len - 1];
        try hideOne(top, frame);

        if (top == el) {
            break;
        }
    }
}

fn hideUnrelatedAutos(el: *Element, frame: *Frame) !void {
    // This is a rescan on each round because the event we fire can result in the
    // list being mutated
    const node = el.asNode();
    const doc = docOf(el, frame);
    while (true) {
        const items = doc._open_popovers.items;
        var target: ?*Element = null;
        var i: usize = items.len;
        while (i > 0) {
            i -= 1;
            const p = items[i];
            if (p == el) {
                continue;
            }
            const ps = getState(p) orelse continue;
            if (ps == .manual) {
                continue;
            }
            if (p.asNode().contains(node)) {
                continue; // ancestor: keep open
            }
            target = p;
            break;
        }
        // nothing left to dismiss
        const t = target orelse break;
        try hideOne(t, frame);
    }
}

fn hideOne(el: *Element, frame: *Frame) !void {
    removeFromOpen(el, frame);
    Frame.change.stateChanged(el, .popover_open, frame);
    _ = try fireToggle(el, comptime .wrap("beforetoggle"), "open", "closed", false, frame);
    _ = try fireToggle(el, comptime .wrap("toggle"), "open", "closed", false, frame);
}

// https://html.spec.whatwg.org/multipage/popover.html#popover-light-dismiss
// A trusted pointerdown remembers the popover under the cursor. The pointerup
// closes auto and hint popovers above that popover when it lands on the same
// one, which includes a press and release outside all of them.
pub fn lightDismiss(node: *Node, pointer_down: bool, frame: *Frame) !void {
    const owner = node.ownerFrame(frame) orelse return;
    if (topDismissable(owner) == null) return;

    const clicked = topmostClicked(node, owner);
    const doc = owner.document;
    if (pointer_down) {
        doc._popover_pointerdown_target = clicked;
        return;
    }
    const same = clicked == doc._popover_pointerdown_target;
    doc._popover_pointerdown_target = null;
    if (!same) return;
    try hideUntil(owner, clicked);
}

/// https://html.spec.whatwg.org/multipage/interaction.html#close-requests
/// Escape's close request, answered by the topmost close watcher of the
/// frame's document: an auto or hint popover, or a dialog its closedby lets
/// close, whichever was shown last. A popover hides; a dialog fires `cancel`
/// and may stay open. Manual popovers have no close watcher. Entries that are
/// no longer open are dropped on the way.
pub fn requestClose(frame: *Frame) !void {
    const list = &frame.document._close_watchers;
    var i = list.items.len;
    while (i > 0) {
        i -= 1;
        const top = list.items[i];
        if (top.is(HtmlElement.Dialog)) |dialog| {
            if (dialog.getOpen()) {
                // One whose closedby doesn't allow it passes the request on
                if (try dialog.closeRequested(false, frame)) return;
                continue;
            }
        } else if (isDismissable(top) and isOpen(top, frame)) {
            // hideOne also takes it off the close-watcher stack.
            return hideOne(top, frame);
        }
        _ = list.orderedRemove(i);
    }
}

pub fn watchClose(el: *Element, frame: *Frame) !void {
    // The element's own document, not the caller's: a parent script can open
    // a dialog in an iframe, and Escape in that iframe is what closes it.
    const doc = el.asNode().getDocument(frame);
    try doc._close_watchers.append(frame.page_arena, el);
}

pub fn unwatchClose(frame: *Frame, el: *Element) void {
    const list = &el.asNode().getDocument(frame)._close_watchers;
    var i: usize = 0;
    while (i < list.items.len) {
        if (list.items[i] == el) {
            _ = list.orderedRemove(i);
            return;
        }
        i += 1;
    }
}

// Hide open auto and hint popovers above `endpoint`, leaving `endpoint` and
// everything under it. A null endpoint hides every one of them. Manual
// popovers stay up.
//
// Simplification: the spec's "hide popovers until" keeps separate auto and
// hint stacks (clicking a hint closes autos only down to its hint stack
// parent, clicking an auto closes every hint). Like the rest of this file, we
// keep one ordered list and treat hint popovers as auto ones.
fn hideUntil(frame: *Frame, endpoint: ?*Element) !void {
    const doc = frame.document;
    while (true) {
        const items = doc._open_popovers.items;
        var victim: ?*Element = null;
        var i = items.len;
        while (i > 0) {
            i -= 1;
            const candidate = items[i];
            if (endpoint != null and candidate == endpoint.?) break;
            if (!isDismissable(candidate) or !isOpen(candidate, frame)) continue;
            victim = candidate;
            break;
        }
        const el = victim orelse return;
        try hideOne(el, frame);
    }
}

fn topDismissable(frame: *Frame) ?*Element {
    const items = frame.document._open_popovers.items;
    var i = items.len;
    while (i > 0) {
        i -= 1;
        const candidate = items[i];
        if (isDismissable(candidate) and isOpen(candidate, frame)) return candidate;
    }
    return null;
}

// The popover a pointer event counts as clicking: the open auto/hint popover
// the node is inside, or the one a button invoker points at, whichever is
// higher in the stack. Null when the press is outside both.
fn topmostClicked(node: *Node, frame: *Frame) ?*Element {
    const clicked = nearestOpen(node, frame);
    const target = nearestTarget(node, frame);
    if (stackPos(clicked, frame) > stackPos(target, frame)) return clicked;
    return target;
}

fn nearestOpen(node: *Node, frame: *Frame) ?*Element {
    var current: ?*Node = node;
    while (current) |n| : (current = n.flatTreeParent(frame)) {
        const el = n.is(Element) orelse continue;
        if (isDismissable(el) and isOpen(el, frame)) return el;
    }
    return null;
}

fn nearestTarget(node: *Node, frame: *Frame) ?*Element {
    var current: ?*Node = node;
    while (current) |n| : (current = n.flatTreeParent(frame)) {
        const target = targetPopover(n, frame) orelse continue;
        return target;
    }
    return null;
}

fn targetPopover(node: *Node, frame: *Frame) ?*Element {
    const el = node.is(Element) orelse return null;
    const html = el.is(HtmlElement) orelse return null;
    switch (html._type) {
        .button => {},
        .input => switch (html.subtype(HtmlElement.Input)._input_type) {
            .button, .submit, .reset, .image => {},
            else => return null,
        },
        else => return null,
    }
    if (el.isDisabled()) return null;
    const target = invokerTarget(node, null) orelse return null;
    if (!isDismissable(target) or !isOpen(target, frame)) return null;
    return target;
}

fn stackPos(el: ?*Element, frame: *Frame) usize {
    const target = el orelse return 0;
    const items = frame.document._open_popovers.items;
    for (items, 0..) |candidate, i| {
        if (candidate == target) return i + 1;
    }
    return 0;
}

fn isDismissable(el: *Element) bool {
    const state = getState(el) orelse return false;
    return state != .manual;
}

// Called when an element's `popover` content attribute is set, changed, or
// removed. A showing popover must be hidden if its type changes.
pub fn attributeChanged(el: *Element, old_value: ?[]const u8, new_value: ?[]const u8, frame: *Frame) void {
    if (isOpen(el, frame) == false) {
        return;
    }

    if (State.parse(old_value) == State.parse(new_value)) {
        return;
    }

    hideThroughStack(el, frame) catch |err| {
        log.err(.bug, "popover.forceClose", .{ .err = err });
    };
}

// Also called for every element leaving the document, so a popover removed
// while open stops answering close requests too.
pub fn removeFromOpen(el: *Element, frame: *Frame) void {
    const list = &docOf(el, frame)._open_popovers;
    var i: usize = 0;
    while (i < list.items.len) : (i += 1) {
        if (list.items[i] == el) {
            _ = list.orderedRemove(i);
            unwatchClose(frame, el);
            return;
        }
    }
}

// The popover targeted by an invoker (a <button>, or input button), resolving
// the explicitly IDL-set element or the `popovertarget` IDREF content attribute.
pub fn invokerTarget(invoker: *Node, explicit: ?*Element) ?*Element {
    return associatedElement(invoker, explicit, "popovertarget");
}

// An element reflected by an IDREF attribute (popovertarget, commandfor): the
// explicitly IDL-set one when it's in the invoker's tree or one around it,
// else the element with the attribute's id.
pub fn associatedElement(invoker: *Node, explicit: ?*Element, comptime attribute: []const u8) ?*Element {
    if (explicit) |target| {
        // The target must be in the invoker's tree or one around it: a
        // button in a shadow tree can point out of it, not into another
        if (target.asNode().getRootNode(.{}).isHostIncludingInclusiveAncestorOf(invoker)) {
            return target;
        }
        return null;
    }
    const el = invoker.is(Element) orelse return null;
    const id = el.getAttributeSafe(.wrap(attribute)) orelse return null;
    return Frame.getElementByIdFromNode(el.asNode(), id);
}

pub fn runInvokerActivation(invoker: *HtmlElement, explicit: ?*Element, frame: *Frame) !void {
    switch (invoker._type) {
        .button => {},
        .input => switch (invoker.subtype(HtmlElement.Input)._input_type) {
            .button, .submit, .reset, .image => {},
            else => return, // not an invoker
        },
        else => return, // not an invoker
    }
    const invoker_elem = invoker.asElement();
    const invoker_node = invoker_elem.asNode();

    const target = invokerTarget(invoker_node, explicit) orelse return;

    if (getState(target) == null) {
        return;
    }

    const open = isOpen(target, frame);
    const result: anyerror!void = switch (getInvokerAction(invoker_elem)) {
        .toggle => if (open) hide(target, frame) else show(target, frame),
        .show => if (open) {} else show(target, frame),
        .hide => if (open) hide(target, frame) else {},
    };

    // swallow activation errors, they don't propagate
    result catch |err| switch (err) {
        error.InvalidStateError, error.NotSupported => {},
        else => return err,
    };
}

pub fn fireToggle(
    el: *Element,
    typ: String,
    old_state: []const u8,
    new_state: []const u8,
    cancelable: bool,
    frame: *Frame,
) !bool {
    const event = (try ToggleEvent.initTrusted(typ, .{
        .cancelable = cancelable,
        .oldState = old_state,
        .newState = new_state,
    }, frame)).asEvent();

    return frame._event_manager.dispatchCancelable(el.asEventTarget(), event);
}

fn hasChanged(el: *Element, frame: *Frame, original: State) bool {
    const now = getState(el) orelse return true;
    if (now != original) {
        return true;
    }
    if (el.asNode().isConnected() == false) {
        return true;
    }
    if (isOpen(el, frame)) {
        return true;
    }
    return false;
}

const State = enum {
    auto,
    hint,
    manual,

    fn parse(value_: ?[]const u8) ?State {
        const value = value_ orelse return null;
        if (value.len == 0) {
            return .auto;
        }

        if (std.ascii.eqlIgnoreCase(value, "auto")) {
            return .auto;
        }
        if (std.ascii.eqlIgnoreCase(value, "manual")) {
            return .manual;
        }
        if (std.ascii.eqlIgnoreCase(value, "hint")) {
            return .hint;
        }

        // default for an invalid value
        return .manual;
    }
};

const Action = enum {
    toggle,
    show,
    hide,

    fn parse(value_: ?[]const u8) Action {
        const value = value_ orelse return .toggle;

        if (std.ascii.eqlIgnoreCase(value, "show")) {
            return .show;
        }

        if (std.ascii.eqlIgnoreCase(value, "hide")) {
            return .hide;
        }

        // missing/invalid value default
        return .toggle;
    }
};

const testing = @import("../../../testing.zig");
test "WebApi: popover light dismiss" {
    const keyboard = @import("../../frame/keyboard.zig");
    const page = try testing.pageTest("element/html/popover_light_dismiss.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const escape = keyboard.named("Escape");
    const pressEscape = struct {
        fn run(f: *Frame, key: keyboard.KeyInfo) !void {
            try keyboard.dispatch(f, null, .down, &key, &.{});
            try keyboard.dispatch(f, null, .up, &key, &.{});
        }
    }.run;

    // Trusted Escape closes an auto popover and leaves a manual one up.
    try jsEval(&ls, "reset(); panel.showPopover(); manual.showPopover(); outside.focus()");
    try testing.expectEqual(true, try jsBool(&ls, "panel.matches(':popover-open')"));
    try pressEscape(frame, escape);
    try testing.expectEqual(false, try jsBool(&ls, "panel.matches(':popover-open')"));
    try testing.expectEqual(true, try jsBool(&ls, "manual.matches(':popover-open')"));
    try testing.expectEqual(true, try jsBool(&ls, "lastTrusted"));

    // A hint popover answers the same close request.
    try jsEval(&ls, "reset(); hint.showPopover(); outside.focus()");
    try pressEscape(frame, escape);
    try testing.expectEqual(false, try jsBool(&ls, "hint.matches(':popover-open')"));

    // One Escape closes only the top of a nested pair.
    try jsEval(&ls, "reset(); outer.showPopover(); inner.showPopover()");
    try pressEscape(frame, escape);
    try testing.expectEqual(false, try jsBool(&ls, "inner.matches(':popover-open')"));
    try testing.expectEqual(true, try jsBool(&ls, "outer.matches(':popover-open')"));
    try pressEscape(frame, escape);
    try testing.expectEqual(false, try jsBool(&ls, "outer.matches(':popover-open')"));

    // An untrusted keydown, or a cancelled one, does not close it.
    try jsEval(&ls, "reset(); panel.showPopover(); document.body.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }))");
    try testing.expectEqual(true, try jsBool(&ls, "panel.matches(':popover-open')"));
    try jsEval(&ls, "preventKeydown = true; outside.focus()");
    try pressEscape(frame, escape);
    try testing.expectEqual(true, try jsBool(&ls, "panel.matches(':popover-open')"));

    // A trusted press and release outside closes auto popovers. Manual stays.
    // A press inside does not, including on the popover's own invoker before
    // its click toggles it.
    try jsEval(&ls, "reset(); panel.showPopover(); manual.showPopover()");
    try click(frame, "outside");
    try testing.expectEqual(false, try jsBool(&ls, "panel.matches(':popover-open')"));
    try testing.expectEqual(true, try jsBool(&ls, "manual.matches(':popover-open')"));

    try jsEval(&ls, "reset(); panel.showPopover()");
    try click(frame, "inside");
    try testing.expectEqual(true, try jsBool(&ls, "panel.matches(':popover-open')"));

    try jsEval(&ls, "reset(); outer.showPopover(); inner.showPopover()");
    try click(frame, "outerText");
    try testing.expectEqual(false, try jsBool(&ls, "inner.matches(':popover-open')"));
    try testing.expectEqual(true, try jsBool(&ls, "outer.matches(':popover-open')"));

    try jsEval(&ls, "reset(); panel.showPopover()");
    try click(frame, "invoker");
    try testing.expectEqual(false, try jsBool(&ls, "panel.matches(':popover-open')"));
    try click(frame, "invoker");
    try testing.expectEqual(true, try jsBool(&ls, "panel.matches(':popover-open')"));

    // A script's click() is not a trusted pointer gesture.
    try jsEval(&ls, "reset(); panel.showPopover(); outside.click()");
    try testing.expectEqual(true, try jsBool(&ls, "panel.matches(':popover-open')"));

    // Whichever of a modal dialog and an auto popover was shown last answers
    // Escape. The other stays up.
    try jsEval(&ls, "reset(); panel.showPopover(); dialog.showModal()");
    try pressEscape(frame, escape);
    try testing.expectEqual(false, try jsBool(&ls, "dialog.open"));
    try testing.expectEqual(true, try jsBool(&ls, "panel.matches(':popover-open')"));
    try pressEscape(frame, escape);
    try testing.expectEqual(false, try jsBool(&ls, "panel.matches(':popover-open')"));

    try jsEval(&ls, "reset(); dialog.showModal(); panel.showPopover()");
    try pressEscape(frame, escape);
    try testing.expectEqual(false, try jsBool(&ls, "panel.matches(':popover-open')"));
    try testing.expectEqual(true, try jsBool(&ls, "dialog.open"));

    // A popover removed while open leaves no close watcher behind.
    try jsEval(&ls, "reset(); panel.showPopover(); panel.remove(); document.body.append(panel)");
    try testing.expectEqual(false, try jsBool(&ls, "panel.matches(':popover-open')"));
    try testing.expectEqual(@as(usize, 0), frame.document._close_watchers.items.len);

    // A popover shown by the parent's script is open in the iframe's document,
    // so only an Escape pressed in the iframe closes it.
    const child = frame.child_frames.items[0];
    try jsEval(&ls, "reset(); C().showPopover()");
    try testing.expectEqual(true, try jsBool(&ls, "C().matches(':popover-open')"));
    try pressEscape(frame, escape);
    try testing.expectEqual(true, try jsBool(&ls, "C().matches(':popover-open')"));
    try pressEscape(child, escape);
    try testing.expectEqual(false, try jsBool(&ls, "C().matches(':popover-open')"));
}

fn jsEval(ls: *js.Local.Scope, source: []const u8) !void {
    _ = try ls.local.compileAndRun(source, null);
}

fn jsBool(ls: *js.Local.Scope, source: []const u8) !bool {
    return (try ls.local.compileAndRun(source, null)).toBool();
}

fn click(frame: *Frame, id: []const u8) !void {
    const element = frame.document.getElementById(id) orelse return error.NotFound;
    try Frame.user_input.triggerClick(frame, element, .{});
}
