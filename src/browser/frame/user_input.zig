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

// Synthetic user input driving the DOM: mouse, wheel, keyboard, focus
// navigation and text insertion. These are mostly fed by CDP's Input domain
// (src/server/cdp/domains/input.zig) and by EventManager's default activation
// behavior. Form submission itself lives on the Frame (it's a navigation
// concern); the activation paths here call into it.

const std = @import("std");
const builtin = @import("builtin");
const lp = @import("lightpanda");

const URL = @import("../URL.zig");
const Frame = @import("../Frame.zig");
const js = @import("../js/js.zig");
const dump = @import("../dump.zig");
const StyleManager = @import("../StyleManager.zig");
const EventManager = @import("../EventManager.zig");

const Node = @import("../webapi/Node.zig");
const Event = @import("../webapi/Event.zig");
const Range = @import("../webapi/Range.zig");
const StaticRange = @import("../webapi/StaticRange.zig");
const Element = @import("../webapi/Element.zig");
const EventTarget = @import("../webapi/EventTarget.zig");
const Document = @import("../webapi/Document.zig");
const TreeWalker = @import("../webapi/TreeWalker.zig");
const TextEvent = @import("../webapi/event/TextEvent.zig");
const InputEvent = @import("../webapi/event/InputEvent.zig");
const MouseEvent = @import("../webapi/event/MouseEvent.zig");
const Touch = @import("../webapi/event/Touch.zig");
const TouchEvent = @import("../webapi/event/TouchEvent.zig");
const WheelEvent = @import("../webapi/event/WheelEvent.zig");
const PointerEvent = @import("../webapi/event/PointerEvent.zig");
const KeyboardEvent = @import("../webapi/event/KeyboardEvent.zig");
const DragEvent = @import("../webapi/event/DragEvent.zig");
const DataTransfer = @import("../webapi/DataTransfer.zig");

const popover = @import("../webapi/element/popover.zig");
const inline_format = @import("inline_format.zig");

const log = lp.log;

// DOM MouseEvent.button values.
// https://developer.mozilla.org/en-US/docs/Web/API/MouseEvent/button
pub const mouse_button = struct {
    pub const main: i32 = 0; // left
    pub const auxiliary: i32 = 1; // middle
    pub const secondary: i32 = 2; // right
    pub const fourth: i32 = 3; // back
    pub const fifth: i32 = 4; // forward
};

// pointerId 1 is the mouse; touch contacts count up from 2.
const mouse_pointer_id: i32 = 1;
const first_touch_pointer_id: i32 = 2;

const HoverContext = struct {
    x: f64 = 0,
    y: f64 = 0,
    buttons: u16 = 0,
    modifiers: Modifiers = .{},

    fn offset(self: HoverContext, dx: f64, dy: f64) HoverContext {
        var ctx = self;
        ctx.x += dx;
        ctx.y += dy;
        return ctx;
    }

    fn emit(ctx: HoverContext, frame: *Frame, target: *Element, comptime suffix: []const u8, related: ?*Element, bubbling: bool) void {
        dispatchPointerBoundary(frame, target, "pointer" ++ suffix, related, bubbling, ctx);
        dispatchMouseBoundary(frame, target, "mouse" ++ suffix, related, bubbling, ctx);
    }
};

/// A touch's compatibility hover: the pointer half already fired with the
/// touch, so only the mouse half is left.
const CompatHover = struct {
    ctx: HoverContext,

    fn offset(self: CompatHover, dx: f64, dy: f64) CompatHover {
        return .{ .ctx = self.ctx.offset(dx, dy) };
    }

    fn emit(self: CompatHover, frame: *Frame, target: *Element, comptime suffix: []const u8, related: ?*Element, bubbling: bool) void {
        dispatchMouseBoundary(frame, target, "mouse" ++ suffix, related, bubbling, self.ctx);
    }
};

// Update the element being hovered. The page always tracks the currently
// hovered item so that trasitions can fire the correct events. e.g. mouseout
// bubbles up normally, but mouseleave will only fire on parents where the new
// target isn't part of.
fn updateHoverTarget(frame: *Frame, to: ?*Element, emitter: anytype) void {
    const page = frame.page;
    const from = page.input_hover_target;
    if (from == to) {
        return;
    }
    page.input_hover_target = to;
    @import("change.zig").hoverChanged(from, to, frame);
    const from_owner = if (from) |el| el.ownerFrame(frame) else null;
    const to_owner = if (to) |el| el.ownerFrame(frame) else null;
    if (from_owner == to_owner) {
        dispatchBoundaryEvents(frame, from, to, emitterIn(emitter, frame, to_owner));
        return;
    }

    // Each document has its own hover path. In an ancestor document, a
    // descendant's target is represented by the iframe containing it.
    var common = from_owner;
    while (common) |candidate| : (common = candidate.parent) {
        var current = to_owner;
        while (current) |owner| : (current = owner.parent) {
            if (owner == candidate) break;
        }
        if (current != null) break;
    }

    var old = from;
    var current = from_owner;
    while (current != common) {
        const owner = current orelse break;
        dispatchBoundaryEvents(frame, old, null, emitterIn(emitter, frame, owner));
        old = if (owner.iframe) |iframe| iframe.asElement() else null;
        current = owner.parent;
    }

    var new = to;
    current = to_owner;
    var depth: usize = 0;
    while (current != common) {
        const owner = current orelse break;
        new = if (owner.iframe) |iframe| iframe.asElement() else null;
        current = owner.parent;
        depth += 1;
    }
    if (common != null) dispatchBoundaryEvents(frame, old, new, emitterIn(emitter, frame, common));

    // Enter the new browsing contexts outermost first. A context crossed in
    // either direction has no relatedTarget from the other document.
    while (depth > 0) : (depth -= 1) {
        new = to;
        current = to_owner;
        var remaining = depth - 1;
        while (remaining > 0) : (remaining -= 1) {
            const owner = current orelse break;
            new = if (owner.iframe) |iframe| iframe.asElement() else null;
            current = owner.parent;
        }
        dispatchBoundaryEvents(frame, null, new, emitterIn(emitter, frame, current));
    }
}

/// `emitter`'s point is in `frame`'s viewport; boundary events in `owner`'s
/// document carry it in that document's viewport.
fn emitterIn(emitter: anytype, frame: *Frame, owner: ?*Frame) @TypeOf(emitter) {
    const doc_frame = owner orelse return emitter;
    if (doc_frame == frame) {
        return emitter;
    }
    const point = pointInFrame(frame, doc_frame, 0, 0);
    return emitter.offset(point.x, point.y);
}

/// `emitter.emit` fires one boundary event, named by its suffix ("out",
/// "leave", "over", "enter").
fn dispatchBoundaryEvents(frame: *Frame, from: ?*Element, to: ?*Element, emitter: anytype) void {
    if (from == to) return;
    const pivot: ?*Node = blk: {
        const a = from orelse break :blk null;
        const b = to orelse break :blk null;
        break :blk commonAncestor(a.asNode(), b.asNode(), frame);
    };

    if (from) |old| {
        emitter.emit(frame, old, "out", to, true);
        var current: ?*Node = old.asNode();
        while (current) |node| : (current = node.flatTreeParent(frame)) {
            if (node == pivot) {
                break;
            }
            if (node.is(Element)) |element| {
                emitter.emit(frame, element, "leave", to, false);
            }
        }
    }

    if (to) |new| {
        emitter.emit(frame, new, "over", from, true);

        // Enter fires outermost-first. The chain is walked without allocating:
        // count the elements between the target and the pivot, then re-walk to
        // reach each one from the deepest ancestor down.
        var count: usize = 0;
        var current: ?*Node = new.asNode();
        while (current) |node| : (current = node.flatTreeParent(frame)) {
            if (node == pivot) {
                break;
            }
            if (node.is(Element) != null) {
                count += 1;
            }
        }
        while (count > 0) : (count -= 1) {
            var remaining = count;
            current = new.asNode();
            while (current) |node| : (current = node.flatTreeParent(frame)) {
                const element = node.is(Element) orelse continue;
                remaining -= 1;
                if (remaining == 0) {
                    emitter.emit(frame, element, "enter", from, false);
                    break;
                }
            }
        }
    }
}

fn dispatchPointerBoundary(frame: *Frame, target: *Element, comptime pointer_typ: []const u8, related: ?*Element, bubbling: bool, ctx: HoverContext) void {
    const owner = target.ownerFrame(frame) orelse return;
    if (owner.window._closed) return;
    const modifiers = ctx.modifiers;
    // Hover transitions never pair elements from different documents.
    const related_target = if (related) |r| r.asEventTarget() else null;
    const pointer_event = PointerEvent.initTrusted(pointer_typ, .{
        .bubbles = bubbling,
        .cancelable = bubbling,
        .composed = bubbling,
        .clientX = ctx.x,
        .clientY = ctx.y,
        // No button changed state: https://www.w3.org/TR/pointerevents3/#the-button-property
        .button = -1,
        .buttons = ctx.buttons,
        .pointerId = mouse_pointer_id,
        .pointerType = "mouse",
        .isPrimary = true,
        .relatedTarget = related_target,
        .ctrlKey = modifiers.ctrl,
        .shiftKey = modifiers.shift,
        .altKey = modifiers.alt,
        .metaKey = modifiers.meta,
    }, owner) catch |err| {
        log.debug(.frame, "boundary pointer event", .{ .err = err, .type = pointer_typ });
        return;
    };
    owner._event_manager.dispatch(target.asEventTarget(), pointer_event.asEvent()) catch |err| {
        log.debug(.frame, "boundary pointer dispatch", .{ .err = err, .type = pointer_typ });
    };
}

fn dispatchMouseBoundary(frame: *Frame, target: *Element, comptime mouse_typ: []const u8, related: ?*Element, bubbling: bool, ctx: HoverContext) void {
    const owner = target.ownerFrame(frame) orelse return;
    if (owner.window._closed) return;
    const modifiers = ctx.modifiers;
    // Hover transitions never pair elements from different documents.
    const related_target = if (related) |r| r.asEventTarget() else null;
    const mouse_event = MouseEvent.initTrusted(comptime .wrap(mouse_typ), .{
        .bubbles = bubbling,
        .cancelable = bubbling,
        .composed = bubbling,
        .clientX = ctx.x,
        .clientY = ctx.y,
        .buttons = ctx.buttons,
        .relatedTarget = related_target,
        .ctrlKey = modifiers.ctrl,
        .shiftKey = modifiers.shift,
        .altKey = modifiers.alt,
        .metaKey = modifiers.meta,
    }, owner) catch |err| {
        log.debug(.frame, "boundary mouse event", .{ .err = err, .type = mouse_typ });
        return;
    };
    owner._event_manager.dispatch(target.asEventTarget(), mouse_event.asEvent()) catch |err| {
        log.debug(.frame, "boundary mouse dispatch", .{ .err = err, .type = mouse_typ });
    };
}

const Gesture = struct {
    button: i32 = mouse_button.main,
    buttons_down: u16 = 0,
    click_count: u32 = 0,
    x: f64 = 0,
    y: f64 = 0,
    modifiers: Modifiers = .{},
    pointer_type: []const u8 = "mouse",
    pointer_id: i32 = mouse_pointer_id,
    width: f64 = 1,
    height: f64 = 1,
    pressure: f64 = 0.5,
    // A coordinate-based touch stays in its start viewport even when a
    // different document captures its pointer.
    translate_for_capture: bool = false,

    fn inFrame(self: Gesture, from: *Frame, to: *Frame) Gesture {
        const point = pointInFrame(from, to, self.x, self.y);
        var result = self;
        result.x = point.x;
        result.y = point.y;
        return result;
    }
};

/// Dispatch a trusted pointer event; returns whether its default action is off:
/// preventDefault() cancelled it, or its frame is gone (a listener can remove
/// the iframe).
fn emitPointer(
    frame: *Frame,
    target: *Element,
    comptime typ: []const u8,
    g: Gesture,
    detail: u32,
) !bool {
    const owner = target.ownerFrame(frame) orelse frame;
    const local = if (g.translate_for_capture and owner != frame) g.inFrame(frame, owner) else g;
    return dispatchPointer(owner, target.asEventTarget(), typ, local, detail);
}

fn dispatchPointer(
    owner: *Frame,
    target: *EventTarget,
    comptime typ: []const u8,
    g: Gesture,
    detail: u32,
) !bool {
    if (owner.window._closed) return true;
    const boundary = comptime std.mem.eql(u8, typ, "pointerenter") or std.mem.eql(u8, typ, "pointerleave");
    const uncancelable = comptime std.mem.eql(u8, typ, "pointercancel") or
        std.mem.eql(u8, typ, "gotpointercapture") or
        std.mem.eql(u8, typ, "lostpointercapture");
    const event: *PointerEvent = try .initTrusted(typ, .{
        .bubbles = !boundary,
        .cancelable = !boundary and !uncancelable,
        .composed = !boundary,
        .clientX = g.x,
        .clientY = g.y,
        .button = g.button,
        .buttons = g.buttons_down,
        .detail = detail,
        .pointerId = g.pointer_id,
        .pointerType = g.pointer_type,
        .isPrimary = true,
        .width = g.width,
        .height = g.height,
        .pressure = if (g.buttons_down != 0) g.pressure else 0.0,
        .ctrlKey = g.modifiers.ctrl,
        .shiftKey = g.modifiers.shift,
        .altKey = g.modifiers.alt,
        .metaKey = g.modifiers.meta,
    }, owner);
    const cancelled = try owner._event_manager.dispatchCancelable(target, event.asEvent());
    // Popover light dismiss runs after dispatch and is not a cancelable default
    // action: preventDefault() does not stop it, and listeners on this event
    // still see the popover open.
    if (comptime std.mem.eql(u8, typ, "pointerdown") or std.mem.eql(u8, typ, "pointerup")) {
        if (!owner.window._closed) {
            if (target.is(Node)) |node| {
                popover.lightDismiss(node, std.mem.eql(u8, typ, "pointerdown"), owner) catch |err| {
                    log.debug(.frame, "popover light dismiss", .{ .err = err, .type = typ });
                };
                Element.Html.Dialog.lightDismiss(node, std.mem.eql(u8, typ, "pointerdown"), owner) catch |err| {
                    log.debug(.frame, "dialog light dismiss", .{ .err = err, .type = typ });
                };
            }
        }
    }
    return cancelled or owner.window._closed;
}

/// Dispatch a trusted mouse event; returns whether its default action is off,
/// as for `emitPointer`.
fn emitMouse(
    frame: *Frame,
    target: *Element,
    comptime typ: []const u8,
    g: Gesture,
    detail: u32,
) !bool {
    const owner = target.ownerFrame(frame) orelse frame;
    if (owner.window._closed) return true;
    const event: *MouseEvent = try .initTrusted(comptime .wrap(typ), .{
        .bubbles = true,
        .cancelable = true,
        .composed = true,
        .clientX = g.x,
        .clientY = g.y,
        .button = g.button,
        .buttons = g.buttons_down,
        .detail = detail,
        .ctrlKey = g.modifiers.ctrl,
        .shiftKey = g.modifiers.shift,
        .altKey = g.modifiers.alt,
        .metaKey = g.modifiers.meta,
    }, owner);
    const cancelled = try owner._event_manager.dispatchCancelable(target.asEventTarget(), event.asEvent());
    return cancelled or owner.window._closed;
}

/// MouseEvent/PointerEvent.buttons bitmask for a MouseEvent.button value.
/// https://developer.mozilla.org/en-US/docs/Web/API/MouseEvent/buttons
fn buttonsBitmask(button: i32) u16 {
    return switch (button) {
        mouse_button.main => 1,
        mouse_button.secondary => 2,
        mouse_button.auxiliary => 4,
        mouse_button.fourth => 8,
        mouse_button.fifth => 16,
        else => 0,
    };
}

/// Held-button mask and suppression flag for the single synthetic mouse
/// pointer, tracked across the split press/release messages of one gesture so
/// a chord is told apart from a new gesture.
pub const PointerButtons = struct {
    /// Mask of buttons currently held.
    held: u16 = 0,
    /// Whether the gesture's opening pointerdown suppressed the compat mouse
    /// events; held for the whole gesture so each split message reads it here.
    mousedown_suppressed: bool = false,
    /// Where the latest press landed, until the release that follows it fires
    /// its click. A release with no press behind it has no target, and
    /// reports a click count of 0.
    down_target: ?*Element = null,
    capture: Capture = .{},

    /// `g.buttons_down` is ignored: the held mask supplies it.
    pub fn press(self: *PointerButtons, frame: *Frame, target: *Element, g: Gesture) !void {
        const bit = buttonsBitmask(g.button);
        const starts_gesture = self.held & ~bit == 0;
        self.down_target = target;
        self.held |= bit;

        var pg = g;
        pg.buttons_down = self.held;
        const suppressed = try pressSequence(frame, target, pg, self.mousedown_suppressed);
        // A listener may have discarded the target's frame and reset us.
        if (starts_gesture and self.down_target == target) {
            self.mousedown_suppressed = suppressed;
        }
    }

    /// Returns the element the click fired at, if any. `g.buttons_down` is
    /// ignored: the held mask supplies it. A captured release clicks the
    /// capture target, as Chrome does. Like Chrome, there's no click once the
    /// press's element has left the document.
    pub fn release(self: *PointerButtons, frame: *Frame, target: *Element, g: Gesture) !?*Element {
        const click_target = blk: {
            const down = self.down_target orelse break :blk null;
            if (!down.asNode().isConnected()) break :blk null;
            break :blk if (self.capture.target == target) target else commonClickTarget(frame, down, target);
        };
        const was_suppressed = self.mousedown_suppressed;
        const was_pressed = self.down_target != null;
        self.releaseButton(g.button);

        var rg = g;
        rg.buttons_down = self.held;
        // Chrome reports a release with no press since the previous one (the
        // later releases of a chord, or a lone release) with a click count of
        // 0, whatever the client sent.
        if (!was_pressed) rg.click_count = 0;
        try releaseSequence(frame, target, rg, was_suppressed, click_target, &self.capture);
        return click_target;
    }

    /// Every release consumes the latest press, even if it hit no element.
    /// The last held button releasing also clears the gesture's suppression.
    fn releaseButton(self: *PointerButtons, button: i32) void {
        self.down_target = null;
        self.held &= ~buttonsBitmask(button);
        if (self.held == 0) {
            self.mousedown_suppressed = false;
        }
    }

    /// Discards an in-progress gesture (a press that hit no element).
    pub fn reset(self: *PointerButtons) void {
        self.* = .{};
    }
};

/// One pointer's capture. setPointerCapture and releasePointerCapture change
/// `pending`; the pointer's next event moves it to `target`, firing
/// lostpointercapture and gotpointercapture.
/// https://w3c.github.io/pointerevents/#process-pending-pointer-capture
const Capture = struct {
    pending: ?*Element = null,
    target: ?*Element = null,

    /// A removed element stops being the pending capture target, so the
    /// pointer's next event fires lostpointercapture at its document.
    fn detached(self: *Capture, child: *Node) void {
        const pending = self.pending orelse return;
        if (child.isHostIncludingInclusiveAncestorOf(pending.asNode())) {
            self.pending = null;
        }
    }

    fn forgetFrame(self: *Capture, frame: *Frame) void {
        if (self.pending) |el| if (el.ownerFrame(frame) == frame) {
            self.pending = null;
        };
        if (self.target) |el| if (el.ownerFrame(frame) == frame) {
            self.target = null;
        };
    }
};

/// The mouse is always active; a touch contact's pointer from its pointerdown
/// to its pointerup or pointercancel.
fn activeCapture(frame: *Frame, pointer_id: i32) ?*Capture {
    const page = frame.page;
    if (pointer_id == mouse_pointer_id) return &page.input_pointer.capture;
    if (page.input_touch.pointer) |*pointer| if (pointer.id == pointer_id) return &pointer.capture;
    return null;
}

pub fn setPointerCapture(element: *Element, pointer_id: i32, frame: *Frame) !void {
    const capture = activeCapture(frame, pointer_id) orelse return error.NotFound;
    if (!element.asNode().isConnected()) return error.InvalidStateError;
    // A pointer with no button down can't be captured; a touch contact always
    // has one.
    if (pointer_id == mouse_pointer_id and frame.page.input_pointer.held == 0) return;
    capture.pending = element;
}

pub fn releasePointerCapture(element: *Element, pointer_id: i32, frame: *Frame) !void {
    const capture = activeCapture(frame, pointer_id) orelse return error.NotFound;
    if (capture.pending == element) {
        capture.pending = null;
    }
}

pub fn hasPointerCapture(element: *Element, pointer_id: i32, frame: *Frame) bool {
    const capture = activeCapture(frame, pointer_id) orelse return false;
    return capture.pending == element;
}

pub fn captureDetached(child: *Node, frame: *Frame) void {
    const page = frame.page;
    page.input_pointer.capture.detached(child);
    if (page.input_touch.pointer) |*pointer| pointer.capture.detached(child);
}

/// Moves a pointer over `to` for its boundary events: the mouse's hover, or
/// the touch pointer's `over`.
const MoveOver = fn (frame: *Frame, to: ?*Element, g: Gesture) void;

fn hoverOver(frame: *Frame, to: ?*Element, g: Gesture) void {
    updateHoverTarget(frame, to, HoverContext{ .x = g.x, .y = g.y, .buttons = g.buttons_down, .modifiers = g.modifiers });
}

/// Fires lostpointercapture at the old target and gotpointercapture at the new
/// one, if `pending` changed. Before gotpointercapture the pointer moves over
/// the new target, as in Chrome. `g` is the event being processed, in
/// `frame`'s viewport; both events copy it.
fn processPendingCapture(frame: *Frame, capture: *Capture, g: Gesture, comptime moveOver: MoveOver) !void {
    const pending = capture.pending;
    if (pending == capture.target) return;
    if (capture.target) |old| {
        capture.target = null;
        try emitCapture(frame, old, "lostpointercapture", g);
    }
    const new = pending orelse return;
    if (!new.asNode().isConnected()) return;
    moveOver(frame, new, g);
    try emitCapture(frame, new, "gotpointercapture", g);
    if (new.asNode().isConnected()) {
        capture.target = new;
    } else {
        // A gotpointercapture listener removed it.
        try emitCapture(frame, new, "lostpointercapture", g);
    }
}

/// pointerup and pointercancel release the capture.
fn releaseCapture(frame: *Frame, capture: *Capture, g: Gesture, comptime moveOver: MoveOver) !void {
    capture.pending = null;
    try processPendingCapture(frame, capture, g, moveOver);
}

/// A target that left the document gets its lostpointercapture at the
/// document.
fn emitCapture(frame: *Frame, target: *Element, comptime typ: []const u8, g: Gesture) !void {
    const owner = target.ownerFrame(frame) orelse return;
    const event_target = if (target.asNode().isConnected())
        target.asEventTarget()
    else
        (target.asNode().ownerDocument(owner) orelse return).asEventTarget();
    _ = try dispatchPointer(owner, event_target, typ, g.inFrame(frame, owner), 0);
}

/// Processes the mouse's pending capture, then sends a mouse event at (`x`,
/// `y`) in `frame`'s viewport to the capture target, or else to the hit-test
/// target. `g` is the event about to fire, without its point.
fn routeMouse(frame: *Frame, x: f64, y: f64, g: Gesture) !MouseHit {
    const capture = &frame.page.input_pointer.capture;
    var pg = g;
    pg.x = x;
    pg.y = y;
    try processPendingCapture(frame, capture, pg, hoverOver);
    const target = capture.target orelse return mouseHitTest(frame, x, y);
    const owner = target.ownerFrame(frame) orelse return mouseHitTest(frame, x, y);
    const point = pointInFrame(frame, owner, x, y);
    return .{ .frame = owner, .target = target, .x = point.x, .y = point.y };
}

/// The nearest common inclusive ancestor in the flat tree, where a shadow
/// tree sits inside its host, as hit-testing sees it.
fn commonAncestor(a: *Node, b: *Node, frame: *const Frame) ?*Node {
    var current: ?*Node = a;
    while (current) |node| : (current = node.flatTreeParent(frame)) {
        var other: ?*Node = b;
        while (other) |candidate| : (other = candidate.flatTreeParent(frame)) {
            if (node == candidate) {
                return node;
            }
        }
    }
    return null;
}

/// A click whose mousedown and mouseup landed on different elements fires at
/// their nearest common inclusive ancestor element. Two nodes of one shadow
/// tree meet at its shadow root, which isn't an element: the host is.
fn commonClickTarget(frame: *Frame, down: *Element, up: *Element) ?*Element {
    const owner = down.ownerFrame(frame) orelse return null;
    if (up.ownerFrame(frame) != owner) return null;
    if (down == up) {
        return up;
    }
    var current = commonAncestor(down.asNode(), up.asNode(), frame);
    while (current) |ancestor| : (current = ancestor.flatTreeParent(frame)) {
        if (ancestor.is(Element)) |element| {
            return element;
        }
    }
    return up;
}

pub fn moveSequence(frame: *Frame, target: *Element, g: Gesture) !void {
    updateHoverTarget(frame, target, HoverContext{ .x = g.x, .y = g.y, .buttons = g.buttons_down, .modifiers = g.modifiers });
    // A move changes no button: https://www.w3.org/TR/pointerevents3/#the-button-property
    var pg = g;
    pg.button = -1;
    _ = try emitPointer(frame, target, "pointermove", pg, 0);
    _ = try emitMouse(frame, target, "mousemove", g, 0);
}

/// Returns whether the gesture's compat mouse events are suppressed: by the
/// opening pointerdown, or for a chorded press, `chord_suppressed` carried over.
fn pressSequence(frame: *Frame, target: *Element, g: Gesture, chord_suppressed: bool) !bool {
    const starts_gesture = (g.buttons_down & ~buttonsBitmask(g.button)) == 0;
    // A chorded press is a buttons-mask change (pointermove), not a second
    // pointerdown: https://www.w3.org/TR/pointerevents3/#chorded-button-interactions
    const suppressed = if (starts_gesture)
        try emitPointer(frame, target, "pointerdown", g, 0)
    else blk: {
        _ = try emitPointer(frame, target, "pointermove", g, 0);
        break :blk chord_suppressed;
    };
    if (!suppressed) {
        try mouseDown(frame, target, g);
    }
    // Chrome on Linux and macOS fires contextmenu on press, even when the
    // pointerdown was cancelled.
    if (g.button == mouse_button.secondary) {
        _ = try emitPointer(frame, target, "contextmenu", g, 0);
    }
    return suppressed;
}

/// A disabled control gets the pointer events, contextmenu and auxclick, but
/// no mouse events, click or focus, as in Chrome.
fn mouseDown(frame: *Frame, target: *Element, g: Gesture) !void {
    if (!target.isDisabledFormControl() and !try emitMouse(frame, target, "mousedown", g, g.click_count)) {
        focusForMouseDown(frame, target, g) catch |err| log.debug(.app, "mousedown focus", .{ .err = err });
    }
}

/// A null `click_target` releases without a click, as for a later release in
/// a chord.
fn releaseSequence(frame: *Frame, up_target: *Element, g: Gesture, suppressed: bool, click_target: ?*Element, capture: *Capture) !void {
    const released = g.buttons_down == 0;
    if (released) {
        _ = try emitPointer(frame, up_target, "pointerup", g, 0);
    } else {
        _ = try emitPointer(frame, up_target, "pointermove", g, 0);
    }
    try mouseUp(frame, up_target, g, suppressed);
    if (released) {
        // lostpointercapture comes before the click, as in Chrome.
        try releaseCapture(frame, capture, g, hoverOver);
    }
    try click(frame, g, click_target);
}

fn mouseUpAndClick(frame: *Frame, up_target: *Element, g: Gesture, suppressed: bool, click_target: ?*Element) !void {
    try mouseUp(frame, up_target, g, suppressed);
    try click(frame, g, click_target);
}

/// `suppressed` drops the mouseup but keeps the click, as a cancelled
/// pointerdown does.
fn mouseUp(frame: *Frame, up_target: *Element, g: Gesture, suppressed: bool) !void {
    if (!suppressed and !up_target.isDisabledFormControl()) {
        _ = try emitMouse(frame, up_target, "mouseup", g, g.click_count);
    }
}

fn click(frame: *Frame, g: Gesture, click_target: ?*Element) !void {
    // clickCount 0 releases without a click, as in Chrome.
    const click_el = click_target orelse return;
    if (g.click_count == 0) {
        return;
    }

    if (g.button == mouse_button.main) {
        if (click_el.isDisabledFormControl()) {
            return;
        }
        _ = try emitPointer(frame, click_el, "click", g, g.click_count);
        if (g.click_count % 2 == 0) {
            _ = try emitMouse(frame, click_el, "dblclick", g, g.click_count);
        }
    } else {
        _ = try emitPointer(frame, click_el, "auxclick", g, g.click_count);
    }
}

/// The point a real gesture on `target` reports: the centre of its bounding
/// rect in the target document's viewport, where a user's pointer would sit.
/// An element with no box (display:none, detached) stays at (0, 0).
pub fn gesturePoint(frame: *Frame, target: *Element) Point {
    const owner = target.ownerFrame(frame) orelse frame;
    const rect = target.boundingClientRectValues(owner);
    return .{ .x = rect.x + rect.width / 2, .y = rect.y + rect.height / 2 };
}

/// The trusted primary-button gesture a real user click produces; widgets key
/// off pointerdown/mousedown, not click alone. A focus failure is logged, not
/// returned.
pub fn triggerClick(frame: *Frame, target: *Element, modifiers: Modifiers) !void {
    const point = gesturePoint(frame, target);
    // The point is in the owner frame's viewport, as updateHoverTarget expects.
    try moveSequence(target.ownerFrame(frame) orelse frame, target, .{ .modifiers = modifiers, .x = point.x, .y = point.y });

    const g: Gesture = .{ .click_count = 1, .modifiers = modifiers, .x = point.x, .y = point.y };
    var pointer: PointerButtons = .{};
    try pointer.press(frame, target, g);
    _ = try pointer.release(frame, target, g);
}

pub const MouseHit = struct {
    /// The innermost frame the point reached, and the point in its viewport.
    frame: *Frame,
    /// Null when nothing in `frame`'s document takes the point.
    target: ?*Element,
    x: f64,
    y: f64,
};

/// Input coordinates start in the caller's viewport. Unlike the DOM API,
/// native hit testing descends into the hit iframe's document.
pub fn mouseHitTest(frame: *Frame, x: f64, y: f64) !MouseHit {
    var hit: MouseHit = .{ .frame = frame, .target = null, .x = x, .y = y };
    if (frame.window._closed) {
        return hit;
    }
    const viewport = frame.page.getViewport();
    hit.target = try documentHit(frame, x, y, @floatFromInt(viewport.width), @floatFromInt(viewport.height));
    while (hit.target) |target| {
        const iframe = target.is(Element.Html.IFrame) orelse break;
        const window = iframe._window orelse break;
        if (window._closed) break;
        const child = window._frame.get() orelse break;
        const rect = target.boundingClientRectValues(hit.frame);
        const child_x = hit.x - rect.x - target.getClientLeft(hit.frame);
        const child_y = hit.y - rect.y - target.getClientTop(hit.frame);
        const width = target.getClientWidth(hit.frame);
        const height = target.getClientHeight(hit.frame);
        // The iframe's client box is the child viewport. A point in its border
        // stays on the iframe in the parent document.
        if (!inBox(child_x, child_y, width, height)) break;
        hit = .{
            .frame = child,
            .target = try documentHit(child, child_x, child_y, width, height),
            .x = child_x,
            .y = child_y,
        };
    }
    return hit;
}

/// Like Chrome, a point inside the viewport that no element box covers lands
/// on the root element, unless the root itself can't be hit.
fn documentHit(frame: *Frame, x: f64, y: f64, width: f64, height: f64) !?*Element {
    if (try frame.document.hitTest(x, y, frame)) |target| {
        return target;
    }
    if (!inBox(x, y, width, height)) {
        return null;
    }
    const root = frame.document.getDocumentElement() orelse return null;
    const style_manager = &frame._style_manager;
    if (root.asNode().isInert(frame) or style_manager.hasDisplayNone(root) or !style_manager.isHitTestable(root)) {
        return null;
    }
    return root;
}

fn inBox(x: f64, y: f64, width: f64, height: f64) bool {
    return x >= 0 and y >= 0 and x < width and y < height;
}

const Point = struct { x: f64, y: f64 };

/// Where `frame`'s viewport sits in the top-level viewport. The faux layout
/// has no transform scaling; this uses the same
/// rects as hit testing, including each parent's scroll.
fn viewportOrigin(frame: *Frame) Point {
    var point: Point = .{ .x = 0, .y = 0 };
    var current = frame;
    while (current.parent) |parent| {
        const element = (current.iframe orelse break).asElement();
        const rect = element.boundingClientRectValues(parent);
        point.x += rect.x + element.getClientLeft(parent);
        point.y += rect.y + element.getClientTop(parent);
        current = parent;
    }
    return point;
}

/// Converts a point in `from`'s viewport to `to`'s viewport.
pub fn pointInFrame(from: *Frame, to: *Frame, x: f64, y: f64) Point {
    if (from == to) return .{ .x = x, .y = y };
    const from_origin = viewportOrigin(from);
    const to_origin = viewportOrigin(to);
    return .{ .x = x + from_origin.x - to_origin.x, .y = y + from_origin.y - to_origin.y };
}

pub fn triggerMousePress(frame: *Frame, x: f64, y: f64, button: i32, click_count: i32, modifiers: Modifiers) !void {
    const hit = try routeMouse(frame, x, y, .{
        .button = button,
        .buttons_down = frame.page.input_pointer.held | buttonsBitmask(button),
        .modifiers = modifiers,
    });
    const target = hit.target orelse {
        // Don't leave a prior gesture's state for the next message to misread.
        frame.page.input_pointer.reset();
        return;
    };
    if (comptime lp.IS_DEBUG) {
        log.debug(.frame, "frame mouse press", .{
            .url = frame.url,
            .node = target,
            .x = hit.x,
            .y = hit.y,
            .button = button,
            .type = frame._type,
        });
    }

    try frame.page.input_pointer.press(hit.frame, target, .{
        .button = button,
        // clickCount 0 (omitted) stays 0, not forced to 1: Chrome and Firefox
        // both fire mousedown with detail 0 in that case.
        .click_count = if (click_count > 0) @intCast(click_count) else 0,
        .modifiers = modifiers,
        .x = hit.x,
        .y = hit.y,
    });
}

pub fn triggerMouseMove(frame: *Frame, x: f64, y: f64, modifiers: Modifiers) !void {
    const hit = try routeMouse(frame, x, y, .{
        .button = -1,
        .buttons_down = frame.page.input_pointer.held,
        .modifiers = modifiers,
    });
    const target = hit.target orelse {
        // A miss ends hover without releasing a held button.
        updateHoverTarget(frame, null, HoverContext{ .x = x, .y = y, .buttons = frame.page.input_pointer.held, .modifiers = modifiers });
        return;
    };
    if (comptime lp.IS_DEBUG) {
        log.debug(.frame, "frame mouse move", .{
            .url = frame.url,
            .node = target,
            .x = hit.x,
            .y = hit.y,
            .type = frame._type,
        });
    }

    try moveSequence(hit.frame, target, .{ .buttons_down = frame.page.input_pointer.held, .modifiers = modifiers, .x = hit.x, .y = hit.y });
}

pub fn triggerMouseRelease(frame: *Frame, x: f64, y: f64, button: i32, click_count: i32, modifiers: Modifiers) !void {
    const pointer = &frame.page.input_pointer;
    // A release that misses every element still lets go of the button, so
    // the next message doesn't read it as held.
    const hit = routeMouse(frame, x, y, .{
        .button = button,
        .buttons_down = pointer.held & ~buttonsBitmask(button),
        .modifiers = modifiers,
    }) catch |err| {
        pointer.releaseButton(button);
        return err;
    };
    const target = hit.target orelse {
        pointer.releaseButton(button);
        return;
    };
    const captured = pointer.capture.target != null;
    if (comptime lp.IS_DEBUG) {
        log.debug(.frame, "frame mouse release", .{
            .url = frame.url,
            .node = target,
            .x = hit.x,
            .y = hit.y,
            .button = button,
            .type = frame._type,
        });
    }

    _ = try pointer.release(hit.frame, target, .{
        .button = button,
        .click_count = if (click_count > 0) @intCast(click_count) else 0,
        .modifiers = modifiers,
        .x = hit.x,
        .y = hit.y,
    });
    if (captured and pointer.capture.target == null) {
        // Back from the capture target to what's under the pointer.
        const under = try mouseHitTest(frame, x, y);
        updateHoverTarget(under.frame, under.target, HoverContext{ .x = under.x, .y = under.y, .buttons = pointer.held, .modifiers = modifiers });
    }
}

pub fn triggerMouseWheel(frame: *Frame, x: f64, y: f64, delta_x: f64, delta_y: f64, modifiers: Modifiers) !void {
    const hit = try mouseHitTest(frame, x, y);
    const target = hit.target orelse blk: {
        // Over an iframe whose document takes nothing, the wheel goes nowhere.
        // A top-level miss still scrolls the root.
        if (hit.frame != frame) return;
        break :blk frame.document.getDocumentElement() orelse return;
    };
    if (comptime lp.IS_DEBUG) {
        log.debug(.frame, "frame mouse wheel", .{
            .url = frame.url,
            .node = target,
            .x = hit.x,
            .y = hit.y,
            .delta_x = delta_x,
            .delta_y = delta_y,
            .type = frame._type,
        });
    }

    try wheel(hit.frame, target, hit.x, hit.y, delta_x, delta_y, modifiers);
}

/// A wheel over `target`: a trusted `wheel`, then the scroll unless it was
/// canceled. The event manager retypes it as Blink's legacy `mousewheel` for
/// targets listening only to that, and makes it cancelable only while a
/// listener on its dispatch path is non-passive.
pub fn wheel(frame: *Frame, target: *Element, x: f64, y: f64, delta_x: f64, delta_y: f64, modifiers: Modifiers) !void {
    // Listeners live in the event manager of the element's own frame, which
    // is not the caller's when the element belongs to an iframe's document.
    const owner = target.ownerFrame(frame) orelse return;
    if (owner.window._closed) return;

    const event: *WheelEvent = try .initTrusted("wheel", .{
        .bubbles = true,
        .composed = true,
        .clientX = x,
        .clientY = y,
        .altKey = modifiers.alt,
        .ctrlKey = modifiers.ctrl,
        .metaKey = modifiers.meta,
        .shiftKey = modifiers.shift,
        .deltaX = delta_x,
        .deltaY = delta_y,
    }, owner);
    event.asEvent()._cancelable_unless_passive = true;
    const cancelled = try owner._event_manager.dispatchCancelable(target.asEventTarget(), event.asEvent());
    // A wheel listener may remove the iframe before the default action.
    if (cancelled or owner.window._closed) {
        return;
    }

    // Deltas come from the wire, so guard NaN and saturate the addition.
    try scrollAxis(target, .width, deltaToScroll(delta_x), owner);
    try scrollAxis(target, .height, deltaToScroll(delta_y), owner);
}

/// A wheel latches to a single scroller and a delta is never split across two,
/// as in Chrome's FindNodeToLatch (cc/input/input_handler.cc): the whole delta
/// goes to the nearest ancestor-or-self container that can still move along
/// this axis. One whose overscroll-behavior doesn't propagate takes the latch
/// even when it can't move, which ends the walk.
fn scrollAxis(target: *Element, comptime axis: Element.Axis, delta: i32, frame: *Frame) !void {
    if (delta == 0) {
        return;
    }
    const axes: Element.ScrollAxes = switch (axis) {
        .width => .{ .x = true },
        .height => .{ .y = true },
    };

    var current: ?*Element = target;
    while (current) |el| {
        const container = switch (el.scrollContainer(axes, frame)) {
            .container => |c| c,
            .viewport => break,
        };
        if (try container.scrollByAxis(axis, delta, frame)) {
            return;
        }
        if (container.containsOverscroll(axes, frame)) {
            return;
        }
        current = container.asNode().flatTreeParentElement(frame);
    }

    const opts: Element.ScrollToOpts = switch (axis) {
        .width => .{ .opts = .{ .left = delta } },
        .height => .{ .opts = .{ .top = delta } },
    };
    return frame.window.scrollBy(opts, null);
}

fn deltaToScroll(d: f64) i32 {
    if (std.math.isNan(d)) return 0;
    return @trunc(std.math.clamp(d, std.math.minInt(i32), std.math.maxInt(i32)));
}

/// One string of a drag's data, for one MIME type (CDP Input.DragDataItem).
const DragItem = struct {
    mimeType: []const u8,
    data: []const u8,
};

/// What a drag from outside the page carries: its items, and the operations
/// its source allows, as Chrome's mask (copy 1, link 2, move 16).
pub const DragData = struct {
    items: []const DragItem,
    dragOperationsMask: u32,
};

pub const DragType = enum { enter, over, drop, cancel };

/// A drag from outside the page, driven message by message (CDP
/// Input.dispatchDragEvent). Mouse input never starts a drag, so there is no
/// source element and no dragstart, drag or dragend.
pub const DragInput = struct {
    /// Set by dragEnter. A drop or dragCancel ends the drag, and dragOver and
    /// drop do nothing until the next dragEnter.
    active: bool = false,
    /// The element the drag is over (the spec's current target element).
    target: ?*Element = null,
};

const drag_copy: u32 = 1;
const drag_link: u32 = 2;
const drag_move: u32 = 16;
const drag_every = drag_copy | drag_link | drag_move;

fn dragEffectAllowed(mask: u32) []const u8 {
    return switch (mask & drag_every) {
        0 => "none",
        drag_copy => "copy",
        drag_link => "link",
        drag_move => "move",
        drag_copy | drag_link => "copyLink",
        drag_copy | drag_move => "copyMove",
        drag_link | drag_move => "linkMove",
        else => "all",
    };
}

/// The dropEffect a dragenter or dragover starts with, picked as Blink does.
fn dragDefaultDropEffect(mask: u32) []const u8 {
    const ops = mask & drag_every;
    if (ops == drag_every) return "copy";
    if (ops & drag_move != 0) return "move";
    if (ops & drag_copy != 0) return "copy";
    if (ops & drag_link != 0) return "link";
    return "none";
}

fn dragAllows(mask: u32, effect: []const u8) bool {
    const bit: u32 = if (std.mem.eql(u8, effect, "copy"))
        drag_copy
    else if (std.mem.eql(u8, effect, "link"))
        drag_link
    else if (std.mem.eql(u8, effect, "move"))
        drag_move
    else
        0;
    return mask & bit != 0;
}

/// Moves, drops or cancels a drag from outside the page, as Chrome does for
/// Input.dispatchDragEvent. dragEnter, dragOver and drop each run one step: a
/// new target gets dragenter, then the old one dragleave; the same target gets
/// dragover. A drop then goes to the target if that step accepted the drag
/// with an operation the source allows. If not, the target gets dragleave only
/// when a listener called preventDefault(). dragCancel fires nothing.
pub fn triggerDrag(frame: *Frame, typ: DragType, x: f64, y: f64, data: DragData, modifiers: Modifiers) !void {
    const drag = &frame.page.input_drag;
    switch (typ) {
        .cancel => {
            drag.* = .{};
            return;
        },
        .enter => drag.active = true,
        .over, .drop => if (!drag.active) return,
    }

    const d: DragDispatch = .{ .x = x, .y = y, .data = data, .modifiers = modifiers };
    const drop_effect = dragDefaultDropEffect(data.dragOperationsMask);
    const hit = try mouseHitTest(frame, x, y);
    var result: DragResult = .{ .cancelled = false, .drop_effect = "none" };
    if (hit.target != drag.target) {
        const old = drag.target;
        drag.target = hit.target;
        if (hit.target) |target| {
            result = try emitDrag(frame, target, "dragenter", old, d, .protected, drop_effect);
        }
        if (old) |target| {
            _ = try emitDrag(frame, target, "dragleave", hit.target, d, .protected, "none");
        }
    } else if (drag.target) |target| {
        result = try emitDrag(frame, target, "dragover", null, d, .protected, drop_effect);
    }
    // A listener may have discarded the target's frame and reset us.
    if (drag.target != hit.target) return;
    if (typ != .drop) return;

    drag.* = .{};
    const target = hit.target orelse return;
    if (result.cancelled and dragAllows(data.dragOperationsMask, result.drop_effect)) {
        _ = try emitDrag(frame, target, "drop", null, d, .read_only, result.drop_effect);
    } else if (result.cancelled) {
        _ = try emitDrag(frame, target, "dragleave", null, d, .protected, "none");
    }
}

const DragDispatch = struct {
    x: f64,
    y: f64,
    data: DragData,
    modifiers: Modifiers,
};

const DragResult = struct {
    cancelled: bool,
    /// dataTransfer.dropEffect once the listeners ran.
    drop_effect: []const u8,
};

/// Dispatches a trusted DragEvent whose dataTransfer holds the drag's items.
/// Each event gets its own DataTransfer, as in Blink.
fn emitDrag(
    frame: *Frame,
    target: *Element,
    comptime typ: []const u8,
    related: ?*Element,
    d: DragDispatch,
    mode: DataTransfer.Mode,
    drop_effect: []const u8,
) !DragResult {
    const owner = target.ownerFrame(frame) orelse frame;
    if (owner.window._closed) return .{ .cancelled = true, .drop_effect = "none" };

    const data_transfer = try DataTransfer.init(owner);
    data_transfer.acquireRef();
    defer data_transfer.releaseRef(owner.page.group);
    for (d.data.items) |item| {
        try data_transfer.setData(item.mimeType, item.data);
    }
    data_transfer._mode = mode;
    data_transfer._drop_effect = drop_effect;
    data_transfer._effect_allowed = dragEffectAllowed(d.data.dragOperationsMask);

    // No relatedTarget from another document.
    const same_document = if (related) |el| el.ownerFrame(frame) == owner else false;
    const related_target = if (same_document) related.?.asEventTarget() else null;
    const point = pointInFrame(frame, owner, d.x, d.y);
    const event: *DragEvent = try .initTrusted(typ, .{
        .bubbles = true,
        .cancelable = comptime !std.mem.eql(u8, typ, "dragleave"),
        .composed = true,
        .clientX = point.x,
        .clientY = point.y,
        .relatedTarget = related_target,
        .ctrlKey = d.modifiers.ctrl,
        .shiftKey = d.modifiers.shift,
        .altKey = d.modifiers.alt,
        .metaKey = d.modifiers.meta,
        .dataTransfer = data_transfer,
    }, owner);
    const cancelled = try owner._event_manager.dispatchCancelable(target.asEventTarget(), event.asEvent());
    return .{ .cancelled = cancelled, .drop_effect = data_transfer._drop_effect };
}

// Chrome's touch slop, also the tap slop: inside it touchmove is suppressed.
const tap_slop_px = 15;
// Chrome's multi-tap window: the next tap must start within this time of the
// last release and within this distance of the last tap's start.
const multi_tap_ms = 400;
const multi_tap_slop_px = 20;

const TouchContact = struct {
    target: *Element,
    // Events use the target viewport. Slop and tap counts compare input coordinates.
    point: Touch.Point,
    start: Touch.Point,
    pointer_id: i32,
    tap_count: u32 = 1,
    // WebDriver chose the target, which then stands in for every hit-test.
    pinned: bool = false,
    suppress_mouse: bool = false,
    start_prevented: bool = false,
    phase: Phase = .slop,

    const Phase = enum {
        // Still a tap: only the pointer moves.
        slop,
        // Moved past the slop, so touchmove fires and nothing activates.
        drag,
        // The page didn't cancel the drag: the touch events left aren't
        // cancelable.
        scroll,
        // A scroll the touch-action allows: the pointer was cancelled.
        pan,
    };

    fn localPoint(self: TouchContact, frame: *Frame, owner: *Frame, input: Touch.Point) Touch.Point {
        if (self.pinned) return input;
        const local = pointInFrame(frame, owner, input.x, input.y);
        var point = input;
        point.x = local.x;
        point.y = local.y;
        return point;
    }

    fn dispatch(self: TouchContact, modifiers: Modifiers) TouchDispatch {
        return .{ .modifiers = modifiers, .scrolling = self.phase == .scroll or self.phase == .pan };
    }

    /// A released contact reports a 1x1 point; a cancelled one keeps its
    /// geometry.
    fn gesture(self: TouchContact, point: Touch.Point, phase: enum { down, move, up, cancel }, modifiers: Modifiers) Gesture {
        const released = phase == .up;
        return .{
            .button = switch (phase) {
                .down, .up => mouse_button.main,
                .move, .cancel => -1,
            },
            .buttons_down = if (phase == .down or phase == .move) 1 else 0,
            .click_count = self.tap_count,
            .x = point.x,
            .y = point.y,
            .modifiers = modifiers,
            .pointer_type = "touch",
            .pointer_id = self.pointer_id,
            .width = if (released) 1 else point.radiusX * 2,
            .height = if (released) 1 else point.radiusY * 2,
            .pressure = point.force,
            .translate_for_capture = !self.pinned,
        };
    }
};

/// Fires only the pointer half of each boundary event: touch has no hover, so
/// the mouse half comes later, with the tap's compatibility events.
const TouchBoundary = struct {
    g: Gesture,

    fn emit(self: TouchBoundary, frame: *Frame, target: *Element, comptime suffix: []const u8, _: ?*Element, _: bool) void {
        _ = emitPointer(frame, target, "pointer" ++ suffix, self.g, 0) catch |err| {
            log.debug(.frame, "touch boundary event", .{ .err = err, .type = suffix });
        };
    }
};

const TouchType = enum {
    touchstart,
    touchmove,
    touchend,
    touchcancel,
};

const LastTap = struct {
    count: u32,
    x: f64,
    y: f64,
    released_ms: u64,
    // WebDriver's pinned target, standing in for the point it doesn't have.
    pinned: ?*Element,
};

/// A contact's pointer, from its pointerdown to its pointerup or
/// pointercancel, which can come before the contact ends.
const TouchPointer = struct {
    id: i32,
    capture: Capture = .{},
    /// Where its events last went: touch has no hover, but its pointer
    /// boundary events follow its target.
    over: ?*Element = null,
};

pub const TouchInput = struct {
    // Single-touch, so at most one.
    contact: ?TouchContact = null,
    pointer: ?TouchPointer = null,
    next_pointer_id: i32 = first_touch_pointer_id,
    // The last tap that activated, for counting the next one.
    last_tap: ?LastTap = null,
};

const TouchDispatch = struct {
    modifiers: Modifiers = .{},
    // A scrolling contact's touch events aren't cancelable.
    scrolling: bool = false,
};

/// Fires the touch event on `target` (no hit-test); returns whether
/// preventDefault() cancelled it.
fn dispatchTouchEvent(frame: *Frame, target: *Element, typ: TouchType, point: Touch.Point, opts: TouchDispatch) !bool {
    const owner = target.ownerFrame(frame) orelse frame;
    if (owner.window._closed) return true;
    const event: *TouchEvent = try .initTrustedWithTouch(@tagName(typ), .{
        .bubbles = true,
        .composed = true,
        .altKey = opts.modifiers.alt,
        .ctrlKey = opts.modifiers.ctrl,
        .metaKey = opts.modifiers.meta,
        .shiftKey = opts.modifiers.shift,
    }, target, point, owner);

    // touchcancel is never cancelable per spec; the others follow the same
    // passive-listener-dependent rule as wheel (see EventManager).
    if (typ != .touchcancel and !opts.scrolling) {
        event.asEvent()._cancelable_unless_passive = true;
    }

    return owner._event_manager.dispatchCancelable(target.asEventTarget(), event.asEvent());
}

/// A point that misses every element falls back to the document element, as
/// WebDriver's pointerMove does, rather than dropping the contact. `target`
/// replaces the hit-test for WebDriver, whose actions have no viewport point.
pub fn touchStart(frame: *Frame, target: ?*Element, input: Touch.Point, modifiers: Modifiers) !void {
    const touch = &frame.page.input_touch;
    if (touch.contact != null) {
        return;
    }
    const hit: MouseHit = if (target) |el|
        .{ .frame = el.ownerFrame(frame) orelse frame, .target = el, .x = input.x, .y = input.y }
    else
        try mouseHitTest(frame, input.x, input.y);
    const owner = hit.frame;
    const resolved = hit.target orelse owner.document.getDocumentElement() orelse return;
    var point = input;
    point.x = hit.x;
    point.y = hit.y;
    if (comptime lp.IS_DEBUG) {
        log.debug(.frame, "frame touch", .{
            .url = owner.url,
            .node = resolved,
            .x = point.x,
            .y = point.y,
            .type = owner._type,
        });
    }
    var contact: TouchContact = .{
        .target = resolved,
        .point = point,
        .start = input,
        .pointer_id = touch.next_pointer_id,
        .tap_count = nextTapCount(touch.last_tap, input, target),
        .pinned = target != null,
    };
    touch.last_tap = null;
    touch.next_pointer_id = if (contact.pointer_id == std.math.maxInt(i32)) first_touch_pointer_id else contact.pointer_id + 1;
    const g = contact.gesture(point, .down, modifiers);
    // A listener can detach the iframe before forgetFrame can see this contact.
    defer if (owner.window._closed) {
        touch.pointer = null;
    };

    // A direct manipulation pointer is captured to its pointerdown target, as
    // if setPointerCapture were called before pointerdown fires.
    touch.pointer = .{ .id = contact.pointer_id };
    touchOver(owner, resolved, g);
    touch.pointer.?.capture.pending = resolved;
    contact.suppress_mouse = try emitPointer(owner, resolved, "pointerdown", g, 0);
    contact.start_prevented = try dispatchTouchEvent(owner, resolved, .touchstart, point, .{ .modifiers = modifiers });
    if (!owner.window._closed) touch.contact = contact;
}

/// Taps count 1, 2, 3, then start over, as in Chrome.
fn nextTapCount(last_tap: ?LastTap, start: Touch.Point, pinned: ?*Element) u32 {
    const last = last_tap orelse return 1;
    if (lp.datetime.milliTimestamp(.boot) -| last.released_ms > multi_tap_ms) return 1;
    if (last.pinned != pinned) return 1;
    const dx = start.x - last.x;
    const dy = start.y - last.y;
    if (dx * dx + dy * dy > multi_tap_slop_px * multi_tap_slop_px) return 1;
    return last.count % 3 + 1;
}

/// Stays on the touchstart element. Inside the slop only the pointer moves, as
/// in Chrome. Leaving it is a drag, which never activates: past the slop, or
/// for WebDriver, which has no viewport distance, onto another element `over`.
/// A drag the page doesn't cancel scrolls: its touch events stop being
/// cancelable, and where touch-action allows the pan the pointer is cancelled.
pub fn touchMove(frame: *Frame, over: ?*Element, input: Touch.Point, modifiers: Modifiers) !void {
    const touch = &frame.page.input_touch;
    var contact = touch.contact orelse return;
    const owner = contact.target.ownerFrame(frame) orelse frame;
    const point = contact.localPoint(frame, owner, input);
    contact.point = point;
    const dx = input.x - contact.start.x;
    const dy = input.y - contact.start.y;
    const moved_off = if (over) |el| el != contact.target else false;
    const leaves_slop = contact.phase == .slop and (moved_off or dx * dx + dy * dy > tap_slop_px * tap_slop_px);
    if (leaves_slop) {
        contact.phase = .drag;
    }
    if (contact.phase != .pan) {
        const g = contact.gesture(point, .move, modifiers);
        _ = try emitPointer(owner, try routeTouch(owner, contact, over, point, g), "pointermove", g, 0);
    }
    if (owner.window._closed) return;
    if (contact.phase == .slop) {
        touch.contact = contact;
        return;
    }
    const prevented = try dispatchTouchEvent(owner, contact.target, .touchmove, point, contact.dispatch(modifiers));
    if (owner.window._closed) return;
    if (leaves_slop and !prevented and !contact.start_prevented) {
        contact.phase = .scroll;
        if (allowsPan(owner, contact.target, dx, dy)) {
            contact.phase = .pan;
            try cancelTouchPointer(owner, contact, contact.gesture(point, .cancel, modifiers));
        }
    }
    if (!owner.window._closed) touch.contact = contact;
}

/// Whether `target`'s effective touch-action allows a pan in the drag's
/// dominant direction. A drag with no dominant direction, as WebDriver's,
/// needs either axis.
fn allowsPan(frame: *Frame, target: *Element, dx: f64, dy: f64) bool {
    const owner = target.ownerFrame(frame) orelse frame;
    const blocked = owner._style_manager.touchPanBlockedAxes(target);
    if (@abs(dx) > @abs(dy)) return !blocked.x;
    if (@abs(dy) > @abs(dx)) return !blocked.y;
    return !blocked.x or !blocked.y;
}

/// A touch pointer moving with no contact down, which only WebDriver expresses.
pub fn touchHover(frame: *Frame, target: *Element, modifiers: Modifiers) !void {
    _ = try emitPointer(frame, target, "pointermove", .{
        .button = -1,
        .modifiers = modifiers,
        .pointer_type = "touch",
        .pointer_id = frame.page.input_touch.next_pointer_id,
    }, 0);
}

/// Puppeteer sends the released point and Chrome dispatches there; Playwright
/// sends none, so the stored contact is used. The compatibility mouse events
/// hit-test the release point, unless WebDriver pinned the target.
pub fn touchEnd(frame: *Frame, point: ?Touch.Point, modifiers: Modifiers) !void {
    const touch = &frame.page.input_touch;
    const contact = touch.contact orelse return;
    const owner = contact.target.ownerFrame(frame) orelse frame;
    // Cleared before dispatch so a throwing listener can't leave a stale
    // contact blocking every later touchStart.
    touch.contact = null;
    const pinned: ?*Element = if (contact.pinned) contact.target else null;
    const lift = if (point) |p| contact.localPoint(frame, owner, p) else contact.point;

    const g = contact.gesture(lift, .up, modifiers);
    if (contact.phase != .pan) {
        _ = try emitPointer(owner, try routeTouch(owner, contact, null, lift, g), "pointerup", g, 0);
        try endTouchPointer(owner, g);
    }
    const prevented = try dispatchTouchEvent(owner, contact.target, .touchend, lift, contact.dispatch(modifiers));
    if (contact.start_prevented or contact.phase != .slop or prevented) return;
    touch.last_tap = .{
        .count = contact.tap_count,
        .x = contact.start.x,
        .y = contact.start.y,
        .released_ms = lp.datetime.milliTimestamp(.boot),
        .pinned = pinned,
    };

    var target = try touchCompatTarget(owner, lift, pinned) orelse return;
    updateHoverTarget(owner, target, CompatHover{ .ctx = .{ .x = lift.x, .y = lift.y, .modifiers = modifiers } });
    if (contact.suppress_mouse) {
        return mouseUpAndClick(owner, target, g, true, target);
    }

    // Each listener can replace the element under the finger, so every
    // compatibility event hit-tests again, as Chrome does.
    target = try touchCompatTarget(owner, lift, pinned) orelse return;
    _ = try emitMouse(owner, target, "mousemove", g, 0);
    const down_target = try touchCompatTarget(owner, lift, pinned) orelse return;
    var dg = g;
    dg.buttons_down = 1;
    try mouseDown(owner, down_target, dg);
    const up_target = try touchCompatTarget(owner, lift, pinned) orelse return;
    // Chrome drops the click when mousedown's target is removed before the
    // release.
    const click_target = if (down_target.asNode().isConnected()) commonClickTarget(owner, down_target, up_target) else null;
    try mouseUpAndClick(owner, up_target, g, false, click_target);
}

pub fn touchCancel(frame: *Frame, modifiers: Modifiers) !void {
    const touch = &frame.page.input_touch;
    const contact = touch.contact orelse return;
    const owner = contact.target.ownerFrame(frame) orelse frame;
    touch.contact = null;
    if (contact.phase != .pan) {
        try cancelTouchPointer(owner, contact, contact.gesture(contact.point, .cancel, modifiers));
    }
    _ = try dispatchTouchEvent(owner, contact.target, .touchcancel, contact.point, .{ .modifiers = modifiers });
}

/// Processes the touch pointer's pending capture, then returns where its next
/// event goes: the capture target, or else the element under the contact.
/// Touch events stay on the touchstart element either way.
fn routeTouch(frame: *Frame, contact: TouchContact, over: ?*Element, point: Touch.Point, g: Gesture) !*Element {
    const pointer = if (frame.page.input_touch.pointer) |*p| p else return contact.target;
    try processPendingCapture(frame, &pointer.capture, g, touchOver);
    const target = pointer.capture.target orelse if (contact.pinned)
        over orelse pointer.over orelse contact.target
    else
        try touchHit(frame, point) orelse contact.target;
    touchOver(frame, target, g);
    return target;
}

/// A point that misses every element falls back to the document element, as
/// WebDriver's pointerMove does.
fn touchHit(frame: *Frame, point: Touch.Point) !?*Element {
    const document = frame.window._document;
    return try document.hitTest(point.x, point.y, frame) orelse document.getDocumentElement();
}

fn touchOver(frame: *Frame, to: ?*Element, g: Gesture) void {
    const pointer = if (frame.page.input_touch.pointer) |*p| p else return;
    const from = pointer.over;
    pointer.over = to;
    dispatchBoundaryEvents(frame, from, to, TouchBoundary{ .g = g });
}

/// The touch pointer's pointerup or pointercancel ends it: its capture is
/// released, then it leaves the element it was over.
fn endTouchPointer(frame: *Frame, g: Gesture) !void {
    const touch = &frame.page.input_touch;
    if (touch.pointer) |*pointer| {
        try releaseCapture(frame, &pointer.capture, g, touchOver);
    }
    touchOver(frame, null, g);
    touch.pointer = null;
}

/// pointercancel is a pointer event too: the pending capture is processed
/// first, so it goes to the element just captured.
fn cancelTouchPointer(frame: *Frame, contact: TouchContact, g: Gesture) !void {
    if (frame.page.input_touch.pointer) |*pointer| {
        try processPendingCapture(frame, &pointer.capture, g, touchOver);
    }
    const pointer = frame.page.input_touch.pointer;
    const target = if (pointer) |p| p.capture.target orelse p.over orelse contact.target else contact.target;
    _ = try emitPointer(frame, target, "pointercancel", g, 0);
    try endTouchPointer(frame, g);
}

fn touchCompatTarget(frame: *Frame, point: Touch.Point, pinned: ?*Element) !?*Element {
    if (frame.window._closed) return null;
    if (pinned) |el| return el;
    return frame.window._document.hitTest(point.x, point.y, frame);
}

/// Drops the page's input state on `frame`'s elements, which are going away.
pub fn forgetFrame(frame: *Frame) void {
    const page = frame.page;
    if (page.input_hover_target) |el| {
        if (el.ownerFrame(frame) == frame) {
            page.input_hover_target = null;
            @import("change.zig").hoverChanged(el, null, frame);
        }
    }
    if (page.input_pointer.down_target) |el| {
        if (el.ownerFrame(frame) == frame) {
            page.input_pointer.reset();
        }
    }
    page.input_pointer.capture.forgetFrame(frame);
    if (page.input_drag.target) |el| {
        if (el.ownerFrame(frame) == frame) {
            page.input_drag = .{};
        }
    }
    const touch = &page.input_touch;
    if (touch.contact) |contact| {
        if (contact.target.ownerFrame(frame) == frame) {
            touch.contact = null;
            touch.pointer = null;
        }
    }
    if (touch.pointer) |*pointer| pointer.capture.forgetFrame(frame);
    if (touch.last_tap) |tap| {
        if (tap.pinned) |el| if (el.ownerFrame(frame) == frame) {
            touch.last_tap = null;
        };
    }
}

/// Whether the element has a click activation behavior that handleClick
/// implements.
fn hasClickActivationBehavior(node: *Node) bool {
    const element = node.is(Element) orelse return false;

    const html_element = element.is(Element.Html) orelse return element.isSvgLink();

    return switch (html_element._type) {
        .anchor => element.getAttributeInterned("href") != null,
        .input, .button, .select, .textarea, .label => true,
        .generic => html_element.subtype(Element.Html.Generic)._tag == .summary,
        else => false,
    };
}

pub fn outermostEditingHost(target: *Element) ?*Element {
    var host: ?*Element = null;
    var current: ?*Element = target;
    while (current) |el| : (current = el.parentElement()) {
        if (el.contentEditableState()) |editable| {
            if (editable == false) {
                break;
            }
            host = el;
        } else if (el.isEditingHost()) {
            // the body of a designMode document
            host = el;
        }
    }
    return host;
}

/// Focuses `el` for a mouse press or click. Only a press that moves focus
/// changes how :focus-visible matches, as in Chrome.
fn focusFromMouse(frame: *Frame, el: *Element, caret: Element.FocusCaret) !void {
    const owner = el.ownerFrame(frame) orelse return;
    const doc = owner.document;
    if (doc._active_element != el and el.isFocusable(owner)) {
        doc._mouse_focus = true;
    }
    return el.focusWith(caret, frame);
}

/// Mousedown default action. A mousedown outside any focusable element moves
/// focus to the body.
fn focusForMouseDown(frame: *Frame, target: *Element, g: Gesture) !void {
    if (outermostEditingHost(target)) |host| {
        try focusFromMouse(frame, host, .none);
        try caretForMouseDown(frame, host, target, g.modifiers.shift);
        return;
    }

    var node: ?*Node = target.asNode();
    while (node) |n| : (node = n._parent) {
        const el = n.is(Element) orelse continue;
        // Unlike sequential focus navigation, a negative tabindex is still
        // mouse-focusable, so any focusable area qualifies.
        if (el.focusTabIndex() != null) {
            try focusFromMouse(frame, el, .restore);
            if (g.click_count == 3 and g.button == mouse_button.main and g.pointer_id == mouse_pointer_id) {
                if (el.is(Element.Html.Input)) |input| {
                    // Focus listeners can move focus or detach the input.
                    const owner = el.ownerFrame(frame) orelse return;
                    if (owner.document._active_element == el and el.asNode().isConnected() and !el.isDisabledFormControl()) {
                        try input.select(owner);
                    }
                }
            }
            return;
        }
    }

    const owner = target.ownerFrame(frame) orelse return;
    try Element.focusFrameAncestors(owner);
    if (owner.window._closed) return;
    if (owner.document._active_element) |active| {
        try active.blur(owner);
    }
}

/// Mousedown in editable content, after focus. The caret goes where the press was.
/// IF shift is pressed, the selection is extended to that point. We don't have
/// proper layout, so we can't tell the exact position, so we put it at the end
/// of the pressed element.
fn caretForMouseDown(frame: *Frame, host: *Element, target: *Element, shift: bool) !void {
    const owner = target.ownerFrame(frame) orelse return;
    const event = try Event.initTrusted(comptime .wrap("selectstart"), .{ .bubbles = true, .cancelable = true }, owner.page);
    const canceled = try owner._event_manager.dispatchCancelable(target.asEventTarget(), event);

    // a focus or selectstart listener can move or remove either
    if (!host.asNode().isConnected() or !host.asNode().contains(target.asNode())) {
        return;
    }
    if (canceled) {
        return caretOnFocus(host, owner);
    }
    const doc = owner.document;
    const container, const offset = lastCaretPosition(target.asNode());
    if (shift and selectionEditableIn(host, doc)) {
        return doc._selection.extend(container, offset, owner);
    }
    try doc._selection.collapse(container, offset, owner);
}

/// Focusing an editing host the way focus() and Tab do. Put the caret at its
/// first position, unless the selection is already in its editable content.
pub fn caretOnFocus(el: *Element, frame: *Frame) !void {
    if (outermostEditingHost(el) != el or selectionEditableIn(el, frame.document)) {
        return;
    }
    const container, const offset = firstCaretPosition(el.asNode());
    try frame.document._selection.collapse(container, offset, frame);
}

// The end of `root`'s content: after its last text, before a trailing <br>
// (a line's placeholder or end), after a void or non-editable element.
fn lastCaretPosition(root: *Node) struct { *Node, u32 } {
    var container = root;
    descend: while (true) {
        var child = container.lastChild();
        while (child) |c| : (child = c.previousSibling()) {
            if (c.is(Node.CData.Text)) |t| {
                if (isBlank(t.asCData().getData().str())) {
                    continue;
                }
                return .{ c, @intCast(t.asCData().getLength()) };
            }
            const el = c.is(Element) orelse continue;
            const index = container.getChildIndex(c).?;
            if (el.getTag() == .br) {
                if (c.previousSibling()) |prev| {
                    if (prev.is(Node.CData.Text)) |t| {
                        return .{ prev, @intCast(t.asCData().getLength()) };
                    }
                }
                return .{ container, index };
            }
            if (el.isEditable() == false or dump.isVoidElement(el)) {
                return .{ container, index + 1 };
            }
            container = c;
            continue :descend;
        }
        return .{ container, 0 };
    }
}

// Per the DOM dispatch algorithm, a click's activation target is the event
// target itself when it has activation behavior, otherwise — for bubbling
// events only — the nearest ancestor that has one. It never lies past where
// the event path stops at a disabled form control.
pub fn findClickActivationTarget(target: *Node, event: *Event) ?*Node {
    if (!event._type_string.eql(comptime .wrap("click")) or event.is(MouseEvent) == null) return null;

    const stop_at_disabled = EventManager.stopsAtDisabledFormControl(event);
    var node: ?*Node = target;
    while (node) |n| : (node = n._parent) {
        if (stop_at_disabled and EventManager.isDisabledFormControl(n)) return null;
        if (n.is(Element)) |element| {
            // An editable button still activates. Other editing hosts stop
            // the search so editing inside a link doesn't follow the link.
            if (element.isEditingHost() and element.is(Element.Html.Button) == null) return null;
        }
        if (hasClickActivationBehavior(n)) return n;
        if (!event._bubbles) break;
    }
    return null;
}

// Runs a javascript: URL's script, `source` being the URL without its scheme.
// It is percent-decoded first, as the "evaluate a javascript: URL" steps do.
// The task checks the origins: `frame` can get another document before it runs.
pub fn runJavascriptUrl(initiator: *const Frame, frame: *Frame, source: []const u8) !void {
    const arena = try frame.getArena("javascript-url");
    errdefer arena.release();

    const task = try arena.create(JavascriptUrlTask);
    task.* = .{
        .frame = frame,
        .arena = arena,
        .source = std.Uri.percentDecodeInPlace(try arena.dupe(u8, source)),
        .initiator_origin = try arena.dupe(u8, initiator.js.origin.key),
    };
    try frame.js.scheduler.add(task, JavascriptUrlTask.run, 0, .{
        .name = "javascript-url",
        .finalizer = JavascriptUrlTask.finalize,
    });
}

const JavascriptUrlTask = struct {
    frame: *Frame,
    arena: *lp.Arena,
    source: []const u8,
    // The key of the initiator's js.Origin when it navigated. An opaque origin
    // has a unique one.
    initiator_origin: []const u8,

    fn run(ptr: *anyopaque) !?u32 {
        const self: *JavascriptUrlTask = @ptrCast(@alignCast(ptr));
        const frame = self.frame;
        defer self.deinit();

        // https://html.spec.whatwg.org/multipage/browsing-the-web.html#navigate-to-a-javascript:-url
        if (std.mem.eql(u8, self.initiator_origin, frame.js.origin.key) == false) {
            return null;
        }

        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        const result = ls.local.compile(self.source, "javascript:", .{}) catch |err| {
            log.debug(.browser, "javascript-url compile", .{ .err = err, .type = frame._type, .url = frame.url });
            return null;
        };
        _ = result.script.run() catch |err| {
            log.debug(.browser, "javascript-url run", .{ .err = err, .type = frame._type, .url = frame.url });
        };
        return null;
    }

    fn finalize(ptr: *anyopaque) void {
        const self: *JavascriptUrlTask = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    fn deinit(self: *JavascriptUrlTask) void {
        self.arena.release();
    }
};

// event_target is the element that was actually clicked
// target is the element that's being activated. Imagine a span inside an anchor
// the span is clicked (event_target), but it's the anchor that we're activating
// (target).
// user_initiated: a trusted click, for the navigate event it can start and
// the :focus-visible state of a label's control.
pub fn handleClick(frame: *Frame, target: *Node, event_target: *Node, user_initiated: bool) !void {
    // TODO: Also support <area> elements when implement
    const element = target.is(Element) orelse return;

    if (element.is(Element.Svg.Graphics.A) != null) {
        const href = element.svgAnchorHref() orelse return;
        // Like Chrome, <base target> isn't for SVG links.
        const target_name = element.getAttributeInterned("target") orelse "";
        return followLink(frame, target, element, href, target_name, user_initiated);
    }

    const html_element = element.is(Element.Html) orelse return;

    switch (html_element._type) {
        .anchor => {
            const href = element.getAttributeInterned("href") orelse return;
            const owner = target.ownerFrame(frame) orelse return;
            return followLink(frame, target, element, href, owner.elementTarget(element) orelse "", user_initiated);
        },
        .input => {
            const input = html_element.subtype(Element.Html.Input);
            switch (input._input_type) {
                .submit, .image, .reset, .button => {},
                .file => {
                    if (element.isDisabled()) return;
                    // As in Chrome, only the user opens a file chooser.
                    if (user_initiated or frame._event_manager.activation_depth > 0) {
                        frame._session.notification.dispatch(.file_chooser_opening, &.{
                            .frame_id = frame._frame_id,
                            .input = target,
                            .multiple = element.hasAttributeInterned("multiple"),
                        });
                    }
                    return;
                },
                else => return,
            }
            if (element.isDisabled()) return;
            if (input._input_type != .button) {
                if (input.getForm()) |form| {
                    if (input._input_type == .reset) return form.reset(frame);
                    return frame.submitForm(element, form, .{ .user_initiated = user_initiated });
                }
            }
            return popover.runInvokerActivation(html_element, input._popover_target, frame);
        },
        .button => {
            if (element.isDisabled()) return;
            return html_element.subtype(Element.Html.Button).activate(user_initiated, frame);
        },
        .label => {
            const label = html_element.subtype(Element.Html.Label);
            // Per HTML §4.10.4 "The label element", a label's activation
            // behavior is to run the synthetic click activation steps on the
            // labeled control. Mirrors Chrome's HTMLLabelElement::DefaultEventHandler.
            const control = label.getControl() orelse return;
            if (control.asNode().contains(event_target)) {
                // label is the only control that synthesizes another click, so
                // we need to guard against that activation re-triggering the
                // label (into an infinite loop)
                return;
            }
            if (control.isDisabled()) return;
            if (user_initiated) {
                try focusFromMouse(frame, control, .restore);
            } else {
                try control.focus(frame);
            }
            const control_html = control.is(Element.Html) orelse return;
            try control_html.clickWithTrusted(frame, user_initiated);
        },
        .generic => {
            switch (html_element.subtype(Element.Html.Generic)._tag) {
                .summary => {
                    const parent_el = target.parentElement() orelse return;
                    const details = parent_el.is(Element.Html.Details) orelse return;
                    if (details.summary() != element) return;
                    try details.setOpen(!details.getOpen(), frame);
                },
                else => {},
            }
        },
        else => {},
    }
}

// Follow a link on activation. Shared by HTML <a> and SVG <a>.
// An empty href resolves to the document's URL without its fragment and reloads
// the page.
fn followLink(frame: *Frame, target: *Node, element: *Element, href: []const u8, target_name: []const u8, user_initiated: bool) !void {
    // The link's document initiates the navigation, which isn't `frame` when
    // a script clicks a link in another frame.
    const owner = target.ownerFrame(frame) orelse return;

    // <a href="/images/panda.png" download>
    const maybe_download = try element.getAttribute(comptime .wrap("download"), frame);
    if (URL.isJavascriptUrl(href) == false and maybe_download != null) {
        const download = maybe_download orelse unreachable;
        return @import("../Download.zig").fromHref(owner, href, download.str());
    }

    const target_frame = blk: {
        if (target_name.len == 0) {
            break :blk owner;
        }
        break :blk switch (owner.resolveTargetFrame(target_name)) {
            .frame => |f| f,
            .blank => {
                _ = try owner.openBlankTarget(element, href);
                return;
            },
        };
    };

    try owner.scheduleNavigation(href, .{
        .reason = .script,
        .kind = .{ .push = null },
        .source_element = element,
        .user_initiated = user_initiated,
    }, .{ .anchor = target_frame });
}

pub fn triggerKeyDown(frame: *Frame, keydown: *KeyboardEvent, text: ?[]const u8) !bool {
    const element = focusedElement(frame) orelse {
        keydown.asEvent().deinit(frame.page_group);
        return false;
    };
    return pressKey(frame, element, keydown, text);
}

pub fn triggerKeyUp(frame: *Frame, keyup: *KeyboardEvent) !void {
    const element = focusedElement(frame) orelse {
        keyup.asEvent().deinit(frame.page_group);
        return;
    };
    try frame._event_manager.dispatch(element.asEventTarget(), keyup.asEvent());
}

/// Where a key event goes: the focused element, inside a shadow tree too
/// (`document.activeElement` would give its host). With nothing focused it
/// falls back to `activeElement`, so a key still fires on <body> and Tab's
/// focus navigation can run.
pub fn focusedElement(frame: *Frame) ?*Element {
    const document = frame.window._document;
    return document.getFocusedElement() orelse document.getActiveElement();
}

/// The frame keyboard input goes to. Starting from `frame`, descend while the
/// focused element is an <iframe> with a loaded document: that iframe holds
/// the focus chain, so its document's focused element is where keys land.
pub fn focusedFrame(frame: *Frame) *Frame {
    var current = frame;
    while (current.document._active_element) |active| {
        const iframe = active.is(Element.Html.IFrame) orelse break;
        const window = iframe._window orelse break;
        current = window._frame.get() orelse break;
    }
    return current;
}

/// Dispatches a trusted keydown on `target` then, unless cancelled, types
/// `text` (Chrome's WebKeyboardEvent.text; null when the client sends the
/// char as its own event, as chromedp does). Returns whether the keydown was
/// cancelled.
pub fn pressKey(frame: *Frame, target: *Element, keydown: *KeyboardEvent, text: ?[]const u8) !bool {
    if (comptime lp.IS_DEBUG) {
        log.debug(.frame, "frame keydown", .{
            .url = frame.url,
            .node = target,
            .key = keydown._key,
            .type = frame._type,
        });
    }
    keyboardModality(frame, keydown);
    const event = keydown.asEvent();
    const t = text orelse return frame._event_manager.dispatchCancelable(target.asEventTarget(), event);

    // dispatch drops the event; keypressFor still needs it.
    event.acquireRef();
    defer event.releaseRef(frame.page_group);
    if (try frame._event_manager.dispatchCancelable(target.asEventTarget(), event)) {
        return true;
    }
    // logged like a default action's failure, not the key event's
    typeChar(frame, target, try keypressFor(frame, keydown), t) catch |err| {
        log.debug(.frame, "frame.keypress", .{ .err = err });
    };
    return false;
}

/// A key after a mouse press shows the focus ring again (:focus-visible), as
/// in Chrome: not a shortcut with Ctrl, Alt or Meta.
fn keyboardModality(frame: *Frame, keydown: *const KeyboardEvent) void {
    const doc = frame.document;
    if (doc._mouse_focus == false or keydown._ctrl_key or keydown._alt_key or keydown._meta_key) return;
    doc._mouse_focus = false;
    if (doc._active_element) |active| Frame.change.focusChanged(active, active, frame);
}

/// The text a key press produces, following Chrome's WebKeyboardEvent.text: the
/// key itself when printable, "\r" for Enter, nothing when ctrl/meta turn the
/// press into a shortcut.
pub fn textForKey(keyboard_event: *const KeyboardEvent) ?[]const u8 {
    if (keyboard_event.getCtrlKey() or keyboard_event.getMetaKey()) {
        return null;
    }
    const key = keyboard_event.getKey();
    if (key == .Enter) {
        return "\r";
    }
    return if (key.isPrintable()) key.asString() else null;
}

/// The char half of a key press (Chrome's WebInputEvent::kChar): fires
/// `keypress` on `target` and, unless a listener cancels it, performs the
/// text edit it stands for.
pub fn typeChar(frame: *Frame, target: *Element, keypress: *KeyboardEvent, text: []const u8) !void {
    // read before dispatch, which can free the event
    const shift = keypress.getShiftKey();
    const user_initiated = keypress.asEvent()._is_trusted;

    if (try frame._event_manager.dispatchCancelable(target.asEventTarget(), keypress.asEvent())) {
        return;
    }
    const is_enter = text.len == 1 and (text[0] == '\r' or text[0] == '\n');
    if (is_enter and clicksLikeButton(target)) {
        return dispatchKeyboardClick(frame, target);
    }

    if (target.is(Element.Html.Input)) |input| {
        if (is_enter) {
            try input.dispatchChangeIfEdited(frame);
            return implicitFormSubmission(frame, input, user_initiated);
        }
        _ = try applyEdit(frame, input, .{ .insert = text });
    } else if (target.is(Element.Html.TextArea)) |textarea| {
        _ = try applyEdit(frame, textarea, if (is_enter) .line_break else .{ .insert = text });
    } else if (target.isEditable()) {
        if (is_enter) {
            try breakInEditingHost(frame, target, shift);
        } else {
            _ = try insertIntoEditingHost(frame, target, text);
        }
    }
}

/// Enter in a form field. The default button, when there is one, is clicked and
/// its activation submits the form with it as the submitter; otherwise the
/// form submits itself (SubmitEvent.submitter is null).
/// https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#implicit-submission
fn implicitFormSubmission(frame: *Frame, input: *Element.Html.Input, user_initiated: bool) !void {
    const form = input.getForm() orelse return;
    if (form.getDefaultButton(frame)) |button| {
        if (button.isDisabled()) {
            return;
        }
        return dispatchKeyboardClick(frame, button);
    }
    if (!form.canSubmitImplicitly(input, frame)) {
        return;
    }
    return frame.submitForm(form.asElement(), form, .{ .user_initiated = user_initiated });
}

fn keypressFor(frame: *Frame, keydown: *const KeyboardEvent) !*KeyboardEvent {
    return KeyboardEvent.initTrusted(comptime .wrap("keypress"), .{
        .key = keydown.getKey().asString(),
        .code = keydown._code,
        .location = keydown._location,
        .repeat = keydown._repeat,
        .ctrlKey = keydown.getCtrlKey(),
        .shiftKey = keydown.getShiftKey(),
        .altKey = keydown.getAltKey(),
        .metaKey = keydown.getMetaKey(),
    }, frame);
}

pub fn handleKeydown(frame: *Frame, target: *Node, event: *Event) !void {
    if (event.getIsTrusted() == false) {
        return;
    }
    const keyboard_event = event.is(KeyboardEvent) orelse return;
    const key = keyboard_event.getKey();

    if (key == .Dead) {
        return;
    }

    if (key == .Tab) {
        // tab -> forward, shift+tab -> backwards
        return moveFocus(frame, keyboard_event.getShiftKey() == false);
    }

    if (key == .Escape) {
        return popover.requestClose(frame);
    }

    if (key == .Enter) {
        if (target.is(Element)) |element| {
            if (enterFollowsLink(element)) {
                return dispatchKeyboardClick(frame, element);
            }
        }
    }

    if (isSelectAll(keyboard_event, key)) {
        return selectAll(frame);
    }

    if (target.is(Element.Html.Input)) |input| {
        if (!input.acceptsTextEntry()) {
            return;
        }
        return editKey(frame, keyboard_event, input, key);
    }

    if (target.is(Element.Html.TextArea)) |textarea| {
        return editKey(frame, keyboard_event, textarea, key);
    }

    if (key == .Home or key == .End) {
        const element = target.is(Element) orelse return;
        const host = outermostEditingHost(element) orelse return;
        return moveToEditingBoundary(frame, host, keyboard_event, key == .End);
    }

    if (key == .Backspace or key == .Delete) {
        if (keyboard_event.getCtrlKey() or keyboard_event.getAltKey() or keyboard_event.getMetaKey()) {
            // TODO: delete word/line with the right modifier
            return;
        }
        const element = target.is(Element) orelse return;
        if (element.isEditable()) {
            return deleteInEditingHost(frame, element, key == .Delete);
        }
    }
}

fn moveToEditingBoundary(frame: *Frame, host: *Element, event: *KeyboardEvent, end: bool) !void {
    if (event.getAltKey() or event.getMetaKey() or !selectionEditableIn(host, frame.document)) {
        return;
    }
    const selection = &frame.document._selection;
    const sm = &frame._style_manager;
    const focus = selection.getFocusNode() orelse return;
    const focus_offset = selection.getFocusOffset();
    const range = selection._range.?.asAbstractRange();
    // macOS uses the first selected line for Home and the last for End,
    // even when that puts the boundary on the anchor's line.
    const from_anchor = builtin.os.tag == .macos and !range.getCollapsed() and
        (if (end) selection._direction == .backward else selection._direction == .forward);
    const node, const offset = if (event.getCtrlKey()) blk: {
        if (builtin.os.tag == .macos) return;
        break :blk editingHostEdge(sm, host.asNode(), end);
    } else if (from_anchor)
        editingLineEdge(sm, host.asNode(), selection.getAnchorNode().?, if (end) range.getEndOffset() else range.getStartOffset(), end)
    else
        editingLineEdge(sm, host.asNode(), focus, focus_offset, end);
    if (event.getShiftKey()) {
        if (from_anchor) return selection.setBaseAndExtent(node, offset, focus, focus_offset, frame);
        // Extend from the same visible caret as an unmodified Home or End.
        // Leaving the anchor outside the block would also select its wrapper.
        if (range.getCollapsed()) {
            if (blockBoundaryCaret(sm, focus, focus_offset)) |anchor| {
                return selection.setBaseAndExtent(anchor[0], anchor[1], node, offset, frame);
            }
        }
        return selection.extend(node, offset, frame);
    }
    try selection.collapse(node, offset, frame);
}

const CaretPoint = struct { *Node, u32 };

fn hasCaretText(sm: *StyleManager, node: *Node, data: []const u8) bool {
    if (!isBlank(data)) return true;
    if (data.len == 0) return false;
    const ws = sm.whiteSpace(node.parentElement().?);
    return !ws.collapse or (ws.newlines and std.mem.findScalar(u8, data, '\n') != null);
}

// Search inward from the host edge, skipping invisible subtrees. An empty
// block still has a caret of its own. Empty inline wrappers do not.
fn editingHostEdge(sm: *StyleManager, host: *Node, end: bool) CaretPoint {
    var parent = host;
    var child = if (end) parent.lastChild() else parent.firstChild();
    while (true) {
        if (child) |node| {
            child = if (end) node.previousSibling() else node.nextSibling();
            if (node.is(Node.CData.Text)) |text| {
                if (hasCaretText(sm, node, text.asCData().getData().str())) return .{ node, if (end) node.getLength() else 0 };
                continue;
            }
            const el = node.is(Element) orelse continue;
            if (sm.hasDisplayNone(el)) continue;
            if (isBr(node)) return inlineCaret(sm, host, parent, parent.getChildIndex(node).?, false);
            if (!el.isEditable() or dump.isVoidElement(el)) return .{ parent, parent.getChildIndex(node).? + @intFromBool(end) };
            parent = node;
            child = if (end) node.lastChild() else node.firstChild();
        } else {
            if (parent == host or sm.isBlockLevel(parent.is(Element).?)) return .{ parent, 0 };
            child = if (end) parent.previousSibling() else parent.nextSibling();
            parent = parent.parentNode().?;
        }
    }
}

// Prefer the adjoining text run for typing at an equivalent child boundary.
fn inlineCaret(sm: *StyleManager, host: *Node, node: *Node, offset: u32, forward: bool) CaretPoint {
    switch (caretNeighbor(sm, host, node, offset, forward, .preserve_whitespace)) {
        .node => |n| if (!n.crossed and n.node.is(Node.CData.Text) != null)
            return .{ n.node, if (forward) 0 else n.node.getLength() },
        .none => {},
    }
    return .{ node, offset };
}

// A boundary immediately before a read-only island has upstream affinity.
// Resolve it before asking which hard line contains the caret.
fn beforeReadOnly(sm: *StyleManager, host: *Node, node: *Node, offset: u32) ?CaretPoint {
    if (node.is(Element) == null or offset == 0) return null;
    const child = node.getChildAt(offset) orelse return null;
    const el = child.is(Element) orelse return null;
    if (el.isEditable() or sm.hasDisplayNone(el)) return null;
    const previous = child.previousSibling() orelse return null;
    if (isBr(previous)) return inlineCaret(sm, host, node, offset - 1, false);
    return null;
}

// At an element child index, the DOM point can lie between paragraphs
// without being a typing position in either of them.
fn adjacentCaretChild(sm: *StyleManager, parent: *Node, offset: u32, forward: bool) ?*Node {
    var child = if (forward) parent.getChildAt(offset) else if (offset > 0) parent.getChildAt(offset - 1) else null;
    while (child) |node| : (child = if (forward) node.nextSibling() else node.previousSibling()) {
        if (node.is(Element)) |el| {
            if (!sm.hasDisplayNone(el)) return node;
        } else if (node.is(Node.CData.Text)) |text| {
            if (hasCaretText(sm, node, text.asCData().getData().str())) return node;
        }
    }
    return null;
}

fn blockBoundaryCaret(sm: *StyleManager, start: *Node, offset: u32) ?CaretPoint {
    const parent = start.is(Element) orelse return null;
    if (!sm.isBlockLevel(parent)) return null;
    const before = adjacentCaretChild(sm, start, offset, false);
    const after = adjacentCaretChild(sm, start, offset, true);
    if (after) |next| {
        const block = next.is(Element) orelse return null;
        if (!sm.isBlockLevel(block) or !block.isEditable()) return null;
        if (before) |prev| {
            const el = prev.is(Element) orelse return null;
            if (el.isEditable() and !sm.isBlockLevel(el) and !isBr(prev)) return null;
        }
        return editingHostEdge(sm, next, false);
    }
    const prev = before orelse return null;
    if (isBr(prev)) return .{ start, start.getChildIndex(prev).? };
    const block = prev.is(Element) orelse return null;
    return if (sm.isBlockLevel(block) and block.isEditable()) editingHostEdge(sm, prev, true) else null;
}

// Walk editable inline content until a block or forced break. Soft wrapping
// needs the layout engine to expose a line's DOM boundary positions.
fn editingLineEdge(sm: *StyleManager, host: *Node, start: *Node, start_offset: u32, end: bool) CaretPoint {
    var node, var offset = blockBoundaryCaret(sm, start, start_offset) orelse beforeReadOnly(sm, host, start, start_offset) orelse CaretPoint{ start, start_offset };
    // Only the starting caret's ancestors can be left without having been
    // visited on entry. Check those as we reach them, stopping at a block.
    var unchecked_parent = if (node.is(Node.CData) != null) node.parentNode() else @as(?*Node, node);
    while (true) {
        if (node.is(Node.CData.Text)) |text| {
            const cdata = text.asCData();
            const data = cdata.getData().str();
            if (std.mem.findScalar(u8, data, '\n') != null and sm.whiteSpace(node.parentElement().?).newlines) {
                const byte = Node.CData.utf16OffsetToUtf8Floor(data, offset);
                const split = if (end) std.mem.findScalarPos(u8, data, byte, '\n') else std.mem.findScalarLast(u8, data[0..byte], '\n');
                if (split) |i| {
                    const edge: u32 = @intCast(Node.CData.utf16Len(data[0 .. i + @intFromBool(!end)]));
                    if (edge == (if (end) @as(u32, 0) else node.getLength())) return inlineCaret(sm, host, node, edge, !end);
                    return .{ node, edge };
                }
            }
            offset = if (end) node.getLength() else 0;
        }
        const next = switch (caretNeighbor(sm, host, node, offset, end, .{ .within_line = &unchecked_parent })) {
            .none => break,
            .node => |n| n,
        };
        if (next.crossed or isBr(next.node)) break;
        if (next.node.is(Element)) |element| {
            if (sm.isBlockLevel(element)) break;
        }
        if (next.node.is(Node.CData.Text) != null) {
            node = next.node;
            offset = if (end) 0 else node.getLength();
        } else {
            // An atomic inline (e.g. an image) occupies one child position.
            node = next.node.parentNode().?;
            offset = node.getChildIndex(next.node).? + @intFromBool(end);
        }
    }
    if (node.is(Element) != null) return beforeReadOnly(sm, host, node, offset) orelse inlineCaret(sm, host, node, offset, !end);
    return .{ node, offset };
}

// edit keys other than text insertion (typeChar's) are handled by Input and
// TextArea the same
fn editKey(frame: *Frame, keyboard_event: *KeyboardEvent, ctl: anytype, key: KeyboardEvent.Key) !void {
    if (caretMove(key, ctl)) |move| {
        // Word/paragraph motions (ctrl/alt/meta variants) aren't modeled.
        if (keyboard_event.getCtrlKey() or keyboard_event.getAltKey() or keyboard_event.getMetaKey()) {
            return;
        }
        return ctl.moveCaret(move, keyboard_event.getShiftKey(), frame);
    }

    if (key == .Backspace or key == .Delete) {
        const edit: Edit = .{ .delete = if (key == .Delete) .forward else .backward };
        _ = try applyEdit(frame, ctl, edit);
    }
}

pub const Edit = union(enum) {
    insert: []const u8,
    line_break,
    delete: enum { backward, forward },
};

/// A text edit as the user makes it: cancellable through beforeinput, and
/// refused on a readonly or disabled control. Returns whether it happened.
pub fn applyEdit(frame: *Frame, ctl: anytype, edit: Edit) !bool {
    const el = ctl.asElement();
    if (!ctl.acceptsTextEntry() or el.isDisabled()) {
        return false;
    }
    const editable = acceptsEdit(el);
    // Chrome fires beforeinput and textInput for text typed into a readonly
    // control and only then refuses it; its editing commands fire nothing.
    if (!editable and edit != .insert) {
        return false;
    }

    const data: ?[]const u8, const text: ?[]const u8, const input_type: []const u8 = switch (edit) {
        .insert => |t| .{ t, t, "insertText" },
        .line_break => .{ null, "\n", "insertLineBreak" },
        .delete => |dir| .{ null, null, if (dir == .forward) "deleteContentForward" else "deleteContentBackward" },
    };
    // Like Chrome, a text control's beforeinput has no target range.
    if (!try allowEdit(frame, el, data, text, input_type, null)) {
        return false;
    }
    if (!editable) {
        return false;
    }

    try ctl.rememberValueBeforeEdit(frame);
    if (text) |t| {
        try ctl.innerInsert(t, data, input_type, frame);
    } else {
        try ctl.innerDelete(edit.delete == .forward, input_type, frame);
    }
    return true;
}

/// Plain text typed into editable content (contenteditable): cancellable
/// through beforeinput like a control's edit, then replaces the selection and
/// leaves the caret after the text. The events target the editing host of
/// `target`, as in Chrome. A selection outside the editable content of the
/// host puts the text at the host's first editable position, where Chrome
/// places the caret when the host is focused. Only text insertion is supported: line breaks,
/// deletion and formatting need an editing pipeline. Returns whether the edit
/// happened.
fn insertIntoEditingHost(frame: *Frame, target: *Element, text: []const u8) !bool {
    const host_el = outermostEditingHost(target) orelse return false;
    if (!try allowEdit(frame, host_el, text, text, "insertText", insertTarget(host_el, frame.document))) {
        return false;
    }
    // a beforeinput or textInput listener can make it non-editable or remove it
    if (!host_el.isEditable() or !host_el.asNode().isConnected()) {
        return false;
    }
    try insertAtSelection(frame, host_el, text);
    return true;
}

/// Backspace (or Delete when `forward`) in editable content:
fn deleteInEditingHost(frame: *Frame, target: *Element, forward: bool) !void {
    const host_el = outermostEditingHost(target) orelse return;
    const input_type = if (forward) "deleteContentForward" else "deleteContentBackward";
    if (!try allowEdit(frame, host_el, null, null, input_type, deleteTarget(frame, host_el, forward))) {
        return;
    }

    // a beforeinput listener can make it non-editable or remove it
    if (!host_el.isEditable() or !host_el.asNode().isConnected()) {
        return;
    }

    if (!try deleteAtSelection(frame, host_el, forward, input_type)) {
        // Chrome merges blocks, deletes a <br>, an image, ...
        log.info(.not_implemented, "contenteditable delete", .{ .forward = forward });
    }
}

/// Enter (insertParagraph) or Shift+Enter (insertLineBreak) in editable
/// content. Cancellable through beforeinput.
fn breakInEditingHost(frame: *Frame, target: *Element, line_break: bool) !void {
    const host_el = outermostEditingHost(target) orelse return;
    if (!selectionEditableIn(host_el, frame.document)) {
        return;
    }
    const input_type = if (line_break) "insertLineBreak" else "insertParagraph";
    if (!try allowEdit(frame, host_el, null, "\n", input_type, insertTarget(host_el, frame.document))) {
        return;
    }
    // a beforeinput or textInput listener can make it non-editable or remove it
    if (!host_el.isEditable() or !host_el.asNode().isConnected()) {
        return;
    }

    const done = if (line_break)
        try insertLineBreakAtSelection(frame, host_el, input_type)
    else
        try insertParagraphAtSelection(frame, host_el);
    if (!done) {
        // Chrome merges blocks across a selection, outdents nested list items
        log.info(.not_implemented, "contenteditable enter", .{ .input_type = input_type });
    }
}

/// Ctrl+A and execCommand("selectAll"). The focused text control selects its
/// value; otherwise the selection spans the editing host holding it (with no
/// selection, the focused one), or the body. A canceled selectstart leaves the selection alone.
pub fn selectAll(frame: *Frame) !void {
    const doc = frame.document;
    const target: union(enum) {
        root: *Element,
        input: *Element.Html.Input,
        textarea: *Element.Html.TextArea,
    } = blk: {
        if (doc._active_element) |el| {
            if (el.is(Element.Html.Input)) |input| {
                if (input.tracksSelection()) {
                    break :blk .{ .input = input };
                }
            }
            if (el.is(Element.Html.TextArea)) |textarea| {
                break :blk .{ .textarea = textarea };
            }
        }

        if (doc._selection._range) |range| {
            const anchor = doc._selection.getAnchorNode() orelse range.asAbstractRange().getStartContainer();
            const host = editingHostOf(anchor) orelse editingHostOf(range.asAbstractRange().getStartContainer());
            if (host) |h| {
                break :blk .{ .root = h };
            }
        } else if (doc._active_element) |el| {
            // Chrome 159 (SelectAllInFocusedEditingHost): with no selection,
            // the focused editing host is selected rather than the body.
            if (editingHostOf(el.asNode())) |h| {
                break :blk .{ .root = h };
            }
        }
        if (doc.getBody()) |body| {
            break :blk .{ .root = body.asElement() };
        }
        break :blk .{ .root = doc.getDocumentElement() orelse return };
    };

    const event_target = switch (target) {
        inline .input, .textarea => |ctl| ctl.asElement().asEventTarget(),
        .root => |el| el.asEventTarget(),
    };
    const event = try Event.initTrusted(comptime .wrap("selectstart"), .{ .bubbles = true, .cancelable = true }, frame.page);
    if (try frame._event_manager.dispatchCancelable(event_target, event)) {
        return;
    }

    switch (target) {
        inline .input, .textarea => |ctl| try ctl.select(frame),
        .root => |el| try doc._selection.selectAllChildren(el.asNode(), frame),
    }
}

fn editingHostOf(node: *Node) ?*Element {
    const el = node.is(Element) orelse node.parentElement() orelse return null;
    if (el.isEditable() == false) {
        return null;
    }
    return outermostEditingHost(el);
}

/// The edit part of insertIntoEditingHost, without the events that can cancel
/// it: replaces the selection in `host_el` with `text`, leaves the caret after
/// it and fires input.
pub fn insertAtSelection(frame: *Frame, host_el: *Element, text: []const u8) !void {
    const host = host_el.asNode();
    const selection = &frame.document._selection;
    // formatting chosen at a collapsed caret (execCommand('bold'))
    const typing_style = inline_format.takeTypingStyle(frame.document);
    var container: *Node, var offset: u32 = firstCaretPosition(host);
    if (selection._range) |range| {
        const abstract = range.asAbstractRange();
        if (isEditableIn(host, abstract.getStartContainer()) and isEditableIn(host, abstract.getEndContainer())) {
            if (!abstract.getCollapsed()) {
                try rewriteSpacesAround(frame, host, range, .pin);
                try range.deleteContents(frame);
            }
            container = abstract.getStartContainer();
            offset = abstract.getStartOffset();
        }
    }

    // Join the text node at the caret, as Chrome does, rather than adding a
    // sibling next to it.
    var text_node: ?*Node.CData.Text = container.is(Node.CData.Text);
    if (text_node) |t| {
        // a caret inside a surrogate pair: before the pair
        const data = t.asCData().getData().str();
        offset = @intCast(Node.CData.utf16Len(data[0..Node.CData.utf16OffsetToUtf8Floor(data, offset)]));
    } else {
        if (container.is(Node.CData) != null) {
            // a caret in a comment or processing instruction: after it
            offset = @intCast(container.parentNode().?.getChildIndex(container).? + 1);
            container = container.parentNode().?;
        }
        if (offset > 0) {
            if (container.getChildAt(offset - 1)) |before| {
                if (before.is(Node.CData.Text)) |t| {
                    text_node = t;
                    offset = @intCast(t.asCData().getLength());
                }
            }
        }
    }
    if (text_node == null) {
        if (container.getChildAt(offset)) |after| {
            if (after.is(Node.CData.Text)) |t| {
                text_node = t;
                offset = 0;
            }
        }
    }

    const style_manager = &frame._style_manager;
    const root = lineRoot(style_manager, host, container);
    // like Chrome, typing on an empty line drops the <br> holding it open,
    // before the text goes in
    const placeholder = if (text_node) |t|
        placeholderAt(style_manager, root, t.asCData().asNode(), offset)
    else
        placeholderAt(style_manager, root, container, offset);
    if (placeholder) |br| {
        _ = try br.parentNode().?.removeChild(br, frame);
    }

    const caret: u32 = if (text_node) |t| blk: {
        // spaces that don't show are removed
        offset = try rewriteSpaces(frame, root, t.asCData().asNode(), offset, .drop);
        try t.asCData().insertData(offset, text, frame);
        break :blk offset + @as(u32, @intCast(Node.CData.utf16Len(text)));
    } else blk: {
        const new_node = try frame.document.createTextNode(text);
        _ = try container.insertBefore(new_node, container.getChildAt(offset), frame);
        text_node = new_node.is(Node.CData.Text).?;
        offset = 0;
        break :blk @intCast(Node.CData.utf16Len(text));
    };
    var node = text_node.?.asCData().asNode();
    _ = try rebalanceSpaces(frame, node, caret);
    if (std.mem.indexOfNone(u8, text, " ") != null) {
        _ = try rebalanceSpaces(frame, node, offset);
    }
    var caret_offset = caret;
    if (typing_style) |values| {
        node, caret_offset = try inline_format.applyTypingStyle(frame, host_el, node.is(Node.CData.Text).?, offset, caret, values);
    }
    try selection.collapse(node, caret_offset, frame);

    const event = try InputEvent.initTrusted(comptime .wrap("input"), .{
        .bubbles = true,
        .composed = true,
        .data = text,
        .inputType = "insertText",
    }, frame);
    try frame._event_manager.dispatch(host_el.asEventTarget(), event.asEvent());
}

/// Deletes the selection in `host_el`, or the character before (or after,
/// when `forward`) a collapsed one, and fires input. Inline elements left
/// empty go, and a block left empty gets a <br> placeholder, as in Chrome. A
/// <br>, an image or a non-editable inline goes whole. At the edge of a block
/// its line joins the one next to it. A noop at the edge of the host. Returns
/// false, with no edit, for things we don't currently handle, e.g. tables.
pub fn deleteAtSelection(frame: *Frame, host_el: *Element, forward: bool, input_type: []const u8) !bool {
    const host = host_el.asNode();
    const selection = &frame.document._selection;
    const usable = if (selection._range) |range| blk: {
        const abstract = range.asAbstractRange();
        break :blk isEditableIn(host, abstract.getStartContainer()) and isEditableIn(host, abstract.getEndContainer());
    } else false;
    if (!usable) {
        const container, const offset = firstCaretPosition(host);
        try selection.collapse(container, offset, frame);
    }
    // Live, so it follows the edits below. A collapse replaces it, and a
    // selectionchange listener can do anything, so there's one collapse,
    // after the edit.
    const live = selection._range orelse return false;
    const range = live.asAbstractRange();
    if (!isEditableIn(host, range.getStartContainer()) or !isEditableIn(host, range.getEndContainer())) {
        return false;
    }
    const style_manager = &frame._style_manager;

    var caret: ?struct { *Node, u32 } = null;
    if (range.getCollapsed()) {
        const container = range.getStartContainer();
        const offset = range.getStartOffset();
        const root = lineRoot(style_manager, host, container);
        const found = if (forward)
            charAfter(style_manager, root, container, offset)
        else
            charBefore(style_manager, root, container, offset);
        switch (found) {
            .char => |found_char| {
                var char = found_char;
                const cdata = char.text.asCData();
                const data = cdata.getData().str();
                if (spaceAt(data, Node.CData.utf16OffsetToUtf8Floor(data, char.offset)) == null) {
                    // the spaces on either side meet: drop those that don't
                    // show. After the char first: that can't move it.
                    const node = cdata.asNode();
                    _ = try rewriteSpacesBeside(frame, host, node, char.offset + char.len, true, .drop);
                    char.offset = try rewriteSpacesBeside(frame, host, node, char.offset, false, .drop);
                }
                try cdata.replaceData(char.offset, char.len, "", frame);
                if (cdata.getLength() == 0) {
                    try removeEmpty(frame, root, cdata.asNode());
                } else if (!forward or range.getStartContainer() != container or range.getStartOffset() != offset) {
                    // a forward delete leaves the caret be, unless dropping
                    // spaces moved it
                    caret = .{ cdata.asNode(), char.offset };
                }
            },
            .edge, .unsupported => switch (try deleteBeyondText(frame, host, container, offset, forward)) {
                .unsupported => return false,
                .nothing => return true,
                .removed => {
                    // Chrome leaves the caret upstream: in the text before
                    const c = range.getStartContainer();
                    const o = range.getStartOffset();
                    caret = if (c.is(Node.CData.Text) != null and o == 0)
                        canonicalCaret(style_manager, c.parentNode().?, c.parentNode().?.getChildIndex(c).?)
                    else
                        canonicalCaret(style_manager, c, o);
                },
                .merged => |c| caret = c,
            },
        }
    } else if (!try deleteInlineSelection(frame, host, live)) {
        if (!try deleteAcrossBlocks(frame, host, live)) {
            return false;
        }
        caret = .{ range.getStartContainer(), range.getStartOffset() };
    }

    if (caret == null) {
        // Like Chrome, a caret right after a text node goes into it.
        const container = range.getStartContainer();
        const offset = range.getStartOffset();
        if (container.is(Node.CData) == null and offset > 0) {
            if (container.getChildAt(offset - 1)) |before| {
                if (before.is(Node.CData.Text)) |t| {
                    caret = .{ before, @intCast(t.asCData().getLength()) };
                }
            }
        }
    }
    // Like Chrome, the spaces where the edit was get rewritten. That can move
    // the live range.
    const at = caret orelse .{ range.getStartContainer(), range.getStartOffset() };
    if (try rebalanceSpacesAfterDelete(frame, host, at[0], at[1])) {
        caret = at;
    }
    if (caret) |c| {
        try selection.collapse(c[0], c[1], frame);
    }

    const event = try InputEvent.initTrusted(comptime .wrap("input"), .{
        .bubbles = true,
        .composed = true,
        .data = null,
        .inputType = input_type,
    }, frame);
    try frame._event_manager.dispatch(host_el.asEventTarget(), event.asEvent());
    return true;
}

/// Replaces the selection in `host_el` with a line break and fires input
/// (`input_type` is insertParagraph when insertParagraph falls back to this).
pub fn insertLineBreakAtSelection(frame: *Frame, host_el: *Element, input_type: []const u8) !bool {
    const host = host_el.asNode();
    const selection = &frame.document._selection;
    // Live, so it follows the edits below.
    const live = selection._range orelse return false;
    const range = live.asAbstractRange();
    if (!isEditableIn(host, range.getStartContainer()) or !isEditableIn(host, range.getEndContainer())) {
        return false;
    }
    const typing_style = inline_format.pendingTypingStyle(frame.document);
    const style_manager = &frame._style_manager;

    if (!range.getCollapsed() and !try deleteInlineSelection(frame, host, live)) {
        return false;
    }

    // A space after the caret that shows would start the new line, where it
    // collapses: like Chrome, it becomes a no-break one. Hidden ones stay so.
    var keep_space = false;
    {
        const container = range.getStartContainer();
        const offset = range.getStartOffset();
        const root = lineRoot(style_manager, host, container);
        switch (charAfter(style_manager, root, container, offset)) {
            .char => |c| {
                const node = c.text.asCData().asNode();
                const data = c.text.asCData().getData().str();
                if (data[Node.CData.utf16OffsetToUtf8Floor(data, c.offset)] == ' ' and !hidesSpaceAt(style_manager, root, container, offset)) {
                    // the run starts at the caret: it doesn't move
                    _ = try rewriteSpaces(frame, root, node, c.offset, .drop);
                    keep_space = true;
                }
            },
            .edge, .unsupported => {},
        }
    }

    // Where the break goes, as a child index: a text node is split.
    var parent: *Node = range.getStartContainer();
    var index: u32 = range.getStartOffset();
    if (parent.is(Node.CData)) |cdata| {
        const node = parent;
        parent = node.parentNode() orelse return false;
        index = parent.getChildIndex(node).?;
        if (node.is(Node.CData.Text)) |t| {
            const offset = range.getStartOffset();
            if (offset >= cdata.getLength()) {
                index += 1;
            } else if (offset > 0) {
                _ = try t.splitText(offset, frame);
                index += 1;
            }
        } else {
            // a comment or processing instruction: after it
            index += 1;
        }
    }

    const use_br = blk: {
        const el = parent.is(Element) orelse break :blk true;
        var current: ?*Element = el;
        while (current) |e| : (current = e.asNode().parentElement()) {
            if (e.is(Element.Html.Pre) != null) {
                break :blk true;
            }
        }
        break :blk !style_manager.whiteSpace(el).newlines;
    };

    const root = lineRoot(style_manager, host, parent);
    const paragraph_end = atParagraphEnd(style_manager, root, parent, index);

    const doc = frame.document;
    const line_break = if (use_br) (try doc.createElement("br", null, frame)).asNode() else try doc.createTextNode("\n");
    _ = try parent.insertBefore(line_break, parent.getChildAt(index), frame);

    var styled_break = line_break;
    var caret: struct { *Node, u32 } = if (paragraph_end) blk: {
        // At the end, the second break holds the new line open for typing.
        styled_break = if (use_br) (try doc.createElement("br", null, frame)).asNode() else try doc.createTextNode("\n");
        _ = try parent.insertBefore(styled_break, line_break.nextSibling(), frame);
        break :blk .{ parent, index + 1 };
    } else blk: {
        const container, const offset = caretAfter(style_manager, root, parent, index + 1);
        if (keep_space and container.is(Node.CData.Text) != null) {
            _ = try rebalanceSpaces(frame, container, offset);
        }
        break :blk .{ container, offset };
    };
    if (typing_style) |values| {
        try inline_format.formatTypedNode(frame, host_el, styled_break, values);
        caret = if (paragraph_end) inline_format.boundaryBefore(styled_break) else inline_format.boundaryAfter(styled_break);
    }
    try selection.collapse(caret[0], caret[1], frame);
    if (typing_style) |values| {
        // the new line starts with it
        inline_format.setTypingStyle(frame.document, values);
    }

    const event = try InputEvent.initTrusted(comptime .wrap("input"), .{
        .bubbles = true,
        .composed = true,
        .data = null,
        .inputType = input_type,
    }, frame);
    try frame._event_manager.dispatch(host_el.asEventTarget(), event.asEvent());
    return true;
}

// Deletes a selection whose ends are on the same line. Drops what it leaves empty
// Returns false, without editing, for wgeb crossing a block boundary.
fn deleteInlineSelection(frame: *Frame, host: *Node, live: *Range) !bool {
    const range = live.asAbstractRange();
    const style_manager = &frame._style_manager;
    const common = range.getCommonAncestorContainer();
    const start = range.getStartContainer();
    const end = range.getEndContainer();
    if (!onlyInlinesBetween(style_manager, common, start) or !onlyInlinesBetween(style_manager, common, end)) {
        return false;
    }
    const root = blockRoot(style_manager, host, common);
    try rewriteSpacesAround(frame, host, live, .drop);
    try live.deleteContents(frame);
    for ([_]*Node{ end, start }) |node| {
        const cdata = node.is(Node.CData.Text) orelse continue;
        if (cdata.asCData().getLength() == 0 and root.contains(node) and node != root) {
            try removeEmpty(frame, root, node);
        }
    }
    return true;
}

// Deletes a selection running from one block into the next, then merges the
// two, as Chrome does before splitting them again: the end block's remains
// join the start block. Only for an end block that follows the start block as
// its sibling or child (text right in the host). Returns false, without
// editing, for anything else.
fn deleteAndMergeBlocks(frame: *Frame, host: *Node, live: *Range) !bool {
    const range = live.asAbstractRange();
    const style_manager = &frame._style_manager;
    const start = range.getStartContainer();
    const end = range.getEndContainer();
    const start_block = blockRoot(style_manager, host, start);
    const end_block = blockRoot(style_manager, host, end);
    if (start_block == end_block or end_block == host) {
        return false;
    }
    if (!onlyInlinesBetween(style_manager, start_block, start) or !onlyInlinesBetween(style_manager, end_block, end)) {
        return false;
    }
    const end_parent = end_block.parentNode() orelse return false;
    const nested = end_parent == start_block;
    if (!nested and end_parent != start_block.parentNode()) {
        return false;
    }

    // deleteContents leaves the range after the start block; the caret
    // belongs at the join
    const start_offset = range.getStartOffset();
    try live.deleteContents(frame);
    var child = end_block.firstChild();
    while (child) |c| {
        child = c.nextSibling();
        if (nested) {
            _ = try start_block.insertBefore(c, end_block, frame);
        } else {
            _ = try start_block.appendChild(c, frame);
        }
    }
    _ = try end_parent.removeChild(end_block, frame);
    try live.setStart(start, start_offset);
    live.collapse(true);

    for ([_]*Node{ end, start }) |node| {
        const cdata = node.is(Node.CData.Text) orelse continue;
        if (cdata.asCData().getLength() == 0 and start_block.contains(node) and node != start_block) {
            try removeEmpty(frame, start_block, node);
        }
    }
    return true;
}

const BeyondText = union(enum) {
    unsupported,
    // no edit
    nothing,
    // something went; the selection followed
    removed,
    // two lines joined, the caret at the join
    merged: struct { *Node, u32 },
};

// Delete with no text left before (or after) the caret on its line.
fn deleteBeyondText(frame: *Frame, host: *Node, container: *Node, offset: u32, forward: bool) !BeyondText {
    const style_manager = &frame._style_manager;
    var found = switch (neighbor(style_manager, host, container, offset, forward)) {
        .none => return .nothing,
        .node => |n| n,
    };

    // a <br> ending its block makes no line of its own: past it is the next
    // block, and the <br> goes with the merge
    var placeholder: ?*Node = null;
    if (forward and !found.crossed and isBr(found.node)) {
        const br = found.node;
        const parent = br.parentNode().?;
        switch (neighbor(style_manager, host, parent, parent.getChildIndex(br).? + 1, true)) {
            .none => return .nothing,
            .node => |after| if (after.crossed) {
                placeholder = br;
                found = after;
            },
        }
    }

    const node = found.node;
    const parent = node.parentNode().?;
    if (node.is(Element)) |el| {
        if (isTablePart(el)) {
            return .unsupported;
        }
        if (style_manager.isBlockLevel(el)) {
            if (!el.isEditable()) {
                return .nothing;
            }
            if (el.getTag() != .hr) {
                return .unsupported;
            }
            _ = try parent.removeChild(node, frame);
            return .removed;
        }
        if (!found.crossed) {
            // on the caret's line: a <br>, an image, a non-editable inline
            try removeEmpty(frame, lineRoot(style_manager, host, parent), node);
            return .removed;
        }
    } else if (!found.crossed) {
        return .unsupported;
    }

    // the later line joins the end of the earlier one
    const dest_block, const dest_index, const src_block, const src_index = if (forward) blk: {
        const dest_block, const dest_index = if (placeholder) |br| inner: {
            const block = lineRoot(style_manager, host, br.parentNode().?);
            break :inner .{ block, childIndexAt(block, br, 0, br.parentNode() != block) };
        } else inner: {
            const block = lineRoot(style_manager, host, container);
            break :inner .{ block, childIndexAt(block, container, offset, true) };
        };
        const src_block = lineRoot(style_manager, host, parent);
        break :blk .{ dest_block, dest_index, src_block, childIndexAt(src_block, node, 0, false) };
    } else blk: {
        const dest_block = lineRoot(style_manager, host, parent);
        if (isBr(node)) {
            placeholder = node;
        }
        const dest_index = childIndexAt(dest_block, node, 0, placeholder == null or parent != dest_block);
        const src_block = lineRoot(style_manager, host, container);
        break :blk .{ dest_block, dest_index, src_block, childIndexAt(src_block, container, offset, false) };
    };
    const lists = listsToJoin(host, dest_block, src_block);
    const join_lists = lists != null and touching(style_manager, lists.?[0], lists.?[1]);
    if (!join_lists and !canMergeLines(style_manager, host, dest_block, src_block, src_index)) {
        return .unsupported;
    }
    if (placeholder) |br| {
        _ = try br.parentNode().?.removeChild(br, frame);
    }
    if (join_lists) {
        try joinLists(frame, lists.?[0], lists.?[1]);
        return .{ .merged = canonicalCaret(style_manager, dest_block, dest_index) };
    }
    return .{ .merged = try mergeLines(frame, host, dest_block, dest_index, src_block, src_index) };
}

// The lists of `dest_block` and `src_block` when Chrome joins them rather than
// their lines: items of two lists of the same type, side by side.
fn listsToJoin(host: *Node, dest_block: *Node, src_block: *Node) ?[2]*Node {
    const first = (itemOf(host, dest_block) orelse return null).parentNode().?;
    const second = (itemOf(host, src_block) orelse return null).parentNode().?;
    if (first == second or first == host or first.parentNode() != second.parentNode()) {
        return null;
    }
    const tag = first.is(Element).?.getTag();
    if ((tag != .ul and tag != .ol) or second.is(Element).?.getTag() != tag) {
        return null;
    }
    return .{ first, second };
}

// Whether nothing shows between `first` and its later sibling `second`.
fn touching(style_manager: *StyleManager, first: *Node, second: *Node) bool {
    var node = first.nextSibling();
    while (node) |n| : (node = n.nextSibling()) {
        if (n == second) {
            return true;
        }
        if (n.is(Element)) |el| {
            if (!style_manager.hasDisplayNone(el) and (dump.isVoidElement(el) or visibleAfter(style_manager, n, n, 0) != null)) {
                return false;
            }
        } else if (n.is(Node.CData.Text)) |t| {
            if (!isBlank(t.asCData().getData().str())) {
                return false;
            }
        }
    }
    return false;
}

// Like Chrome, the items of `first` go to the start of `second`, which stays,
// attributes and all. What's between them goes.
fn joinLists(frame: *Frame, first: *Node, second: *Node) !void {
    const parent = second.parentNode().?;
    while (first.nextSibling()) |n| {
        if (n == second) {
            break;
        }
        _ = try parent.removeChild(n, frame);
    }
    const ref = second.firstChild();
    while (first.firstChild()) |c| {
        _ = try second.insertBefore(c, ref, frame);
    }
    _ = try parent.removeChild(first, frame);
}

// Deletes a selection running from one block into another, then joins the
// first line left in the end block to the start block.
// Returns false, without editing, for what mergeLines doesn't handle.
fn deleteAcrossBlocks(frame: *Frame, host: *Node, live: *Range) !bool {
    const range = live.asAbstractRange();
    const style_manager = &frame._style_manager;
    const start = range.getStartContainer();
    const end = range.getEndContainer();
    const start_block = lineRoot(style_manager, host, start);
    const end_block = lineRoot(style_manager, host, end);
    if (!onlyInlinesBetween(style_manager, start_block, start) or !onlyInlinesBetween(style_manager, end_block, end)) {
        return false;
    }
    // what's between the two lists goes with the selection
    const lists = listsToJoin(host, start_block, end_block);
    if (lists == null and !canMergeLines(style_manager, host, start_block, end_block, childIndexAt(end_block, end, range.getEndOffset(), false))) {
        return false;
    }
    // the spaces showing at either end survive the merge
    try rewriteSpacesAround(frame, host, live, .pin);
    const start_offset = range.getStartOffset();

    // the child of the end block where the line left in it starts
    const end_child = hostChildAt(end_block, end, range.getEndOffset());

    try live.deleteContents(frame);
    // deleteContents leaves the range after the start block
    try live.setStart(start, start_offset);
    live.collapse(true);
    const src_index = if (end_child) |c| end_block.getChildIndex(c).? else childCount(end_block);
    for ([_]*Node{ end, start }) |node| {
        const cdata = node.is(Node.CData.Text) orelse continue;
        if (cdata.asCData().getLength() == 0 and node.isConnected()) {
            try removeEmptyInlines(frame, lineRoot(style_manager, host, node), node);
        }
    }
    if (lists) |l| {
        // each item keeps its line. Moving the items resets the range.
        const caret = canonicalCaret(style_manager, range.getStartContainer(), range.getStartOffset());
        try joinLists(frame, l[0], l[1]);
        try live.setStart(caret[0], caret[1]);
        live.collapse(true);
        return true;
    }
    // the range followed the removals
    const dest_index = childIndexAt(start_block, range.getStartContainer(), range.getStartOffset(), true);
    const caret = try mergeLines(frame, host, start_block, dest_index, end_block, src_index);
    try live.setStart(caret[0], caret[1]);
    live.collapse(true);
    return true;
}

// Whether mergeLines can move the line of `src_block` starting at child
// `src_index` into `dest_block`. Not for table cells, <title>/<style>/<script>,
// or a line holding more than one line.
fn canMergeLines(style_manager: *StyleManager, host: *Node, dest_block: *Node, src_block: *Node, src_index: u32) bool {
    for ([_]*Node{ dest_block, src_block }) |block| {
        const el = block.is(Element) orelse return false;
        switch (el.getTag()) {
            .td, .th, .caption => return false,
            else => {},
        }
        // text-only elements, shown: their text isn't lines to join
        var current: ?*Node = block;
        while (current) |n| : (current = n.parentNode()) {
            switch ((n.is(Element) orelse break).getTag()) {
                .title, .style, .script => return false,
                else => {},
            }
            if (n == host) {
                break;
            }
        }
    }
    return lineEnd(style_manager, src_block, src_index) != null;
}

// The list item `block` is or is in.
fn itemOf(host: *Node, block: *Node) ?*Node {
    if (block == host) {
        return null;
    }
    if (block.is(Element).?.getTag() == .li) {
        return block;
    }
    return listItemOf(host, block);
}

// Moves the line of `src_block` starting at child `src_index` (up to a <br>,
// which goes, or a block) to child `dest_index` of `dest_block`, the end of
// its last line. A `dest_block` left empty becomesa <br>.
fn mergeLines(frame: *Frame, host: *Node, dest_block: *Node, dest_index: u32, src_block: *Node, src_index: u32) !struct { *Node, u32 } {
    const style_manager = &frame._style_manager;
    const terminator = src_block.getChildAt(lineEnd(style_manager, src_block, src_index).?);

    // Like Blink (RemoveRedundantBlocks), moving a whole paragraph unwraps
    // each <div> around it with no attributes that is the only child of its
    // parent, up to the host.
    var redundant: std.ArrayList(*Node) = .empty;
    if (terminator == null or !isBr(terminator.?)) {
        var current = src_block;
        while (current != host) {
            const parent = current.parentNode().?;
            if (current.is(Element.Html.Div)) |div| {
                if (!div.asElement().hasAttributes() and parent.firstChild() == parent.lastChild()) {
                    try redundant.append(frame.call_arena, current);
                }
            }
            current = parent;
        }
    }

    var first = src_block.getChildAt(src_index);
    while (first) |f| : (first = f.nextSibling()) {
        if (f == terminator) {
            break;
        }
        const cdata = f.is(Node.CData) orelse break;
        if (f.is(Node.CData.Text) != null and !isBlank(cdata.getData().str())) {
            break;
        }
    }

    {
        // whitespace, empty or hidden blocks
        const between = try Range.init(frame);
        between.asAbstractRange().acquireRef();
        defer between.asAbstractRange().releaseRef(frame.page_group);
        try between.setStart(dest_block, dest_index);
        if (first) |f| {
            try between.setEnd(src_block, src_block.getChildIndex(f).?);
        } else {
            try between.setEnd(src_block, childCount(src_block));
        }
        try between.deleteContents(frame);
    }

    if (visibleBefore(style_manager, dest_block, dest_block, dest_index)) |before| {
        try trimCollapsible(frame, style_manager, before, true);
    }
    if (first != terminator) {
        const f = first.?;
        if (visibleAfter(style_manager, src_block, src_block, src_block.getChildIndex(f).?)) |after| {
            try trimCollapsible(frame, style_manager, after, false);
        }
    }

    const ref = dest_block.getChildAt(dest_index);
    var moved: ?*Node = null;
    var next = first;
    while (next) |child| {
        if (child == terminator) {
            break;
        }
        next = child.nextSibling();
        // Chrome drops a plain <span>
        const plain_span = if (child.is(Element)) |el| el.getTag() == .span and !el.hasAttributes() else false;
        if (plain_span) {
            while (child.firstChild()) |c| {
                _ = try dest_block.insertBefore(c, ref, frame);
                if (moved == null) {
                    moved = c;
                }
            }
            _ = try src_block.removeChild(child, frame);
        } else {
            _ = try dest_block.insertBefore(child, ref, frame);
            if (moved == null) {
                moved = child;
            }
        }
    }
    if (terminator) |t| {
        if (isBr(t)) {
            _ = try src_block.removeChild(t, frame);
        }
    }

    // nothing before the join changed
    var join = if (moved) |m| dest_block.getChildIndex(m).? else dest_index;

    var gone = src_block;
    var gap: ?struct { *Node, u32 } = null;
    while (gone != host and !gone.contains(dest_block) and visibleAfter(style_manager, gone, gone, 0) == null) {
        const parent = gone.parentNode() orelse break;
        gap = .{ parent, parent.getChildIndex(gone).? };
        _ = try parent.removeChild(gone, frame);
        gone = parent;
    }
    if (gap) |g| {
        // what followed the removed block would join the merged line: Chrome
        // keeps it on its own line
        const root = lineRoot(style_manager, host, g[0]);
        if (inlineContent(style_manager, visibleBefore(style_manager, root, g[0], g[1])) and
            inlineContent(style_manager, visibleAfter(style_manager, root, g[0], g[1])))
        {
            const br = try frame.document.createElement("br", null, frame);
            _ = try g[0].insertBefore(br.asNode(), g[0].getChildAt(g[1]), frame);
        }
    }

    if (visibleAfter(style_manager, dest_block, dest_block, 0) == null) {
        if (dest_block.is(Element)) |el| {
            if (style_manager.isBlockLevel(el)) {
                const br = try frame.document.createElement("br", null, frame);
                _ = try dest_block.appendChild(br.asNode(), frame);
                join = dest_block.getChildIndex(br.asNode()).?;
            }
        }
    }

    // like Chrome, text on both sides of the join becomes one text node
    var caret: struct { *Node, u32 } = blk: {
        if (moved) |m| {
            const prev = m.previousSibling();
            if (m.is(Node.CData.Text) != null and prev != null and prev.?.is(Node.CData.Text) != null) {
                const cdata = prev.?.is(Node.CData).?;
                const offset = cdata.getLength();
                try cdata.insertData(offset, m.is(Node.CData).?.getData().str(), frame);
                _ = try dest_block.removeChild(m, frame);
                break :blk .{ prev.?, @as(u32, @intCast(offset)) };
            }
        }
        break :blk canonicalCaret(style_manager, dest_block, join);
    };

    for (redundant.items) |div| {
        if (!host.contains(div)) {
            // emptied, gone already
            continue;
        }
        const parent = div.parentNode().?;
        const index = parent.getChildIndex(div).?;
        if (caret[0] == div) {
            caret = .{ parent, index + caret[1] };
        }
        while (div.firstChild()) |c| {
            _ = try parent.insertBefore(c, div, frame);
        }
        _ = try parent.removeChild(div, frame);
    }
    return caret;
}

// Whether `node`, from visibleBefore/visibleAfter, is content on a line: not
// nothing, not a block.
fn inlineContent(style_manager: *StyleManager, node: ?*Node) bool {
    const n = node orelse return false;
    const el = n.is(Element) orelse return true;
    return !style_manager.isBlockLevel(el);
}

// The index of the child of `block` that ends the line starting at child
// `index`: a <br> or a block, else the child count. Null when the line can't
// move as whole children.
fn lineEnd(style_manager: *StyleManager, block: *Node, index: u32) ?u32 {
    var i = index;
    var child = block.getChildAt(index);
    while (child) |c| : ({
        child = c.nextSibling();
        i += 1;
    }) {
        if (c.is(Element)) |el| {
            if (el.getTag() == .br or style_manager.isBlockLevel(el)) {
                return i;
            }
        }
        var node: ?*Node = c;
        while (node) |n| {
            if (n.is(Element)) |el| {
                if (n != c and (el.getTag() == .br or style_manager.isBlockLevel(el))) {
                    return null;
                }
            } else if (n.is(Node.CData.Text)) |t| {
                const parent = n.parentElement() orelse return null;
                if (std.mem.indexOfScalar(u8, t.asCData().getData().str(), '\n') != null and style_manager.whiteSpace(parent).newlines) {
                    return null;
                }
            }
            node = nextInSubtree(n, c);
        }
    }
    return i;
}

// The node after `node` in tree order, without leaving `root`.
fn nextInSubtree(node: *Node, root: *Node) ?*Node {
    if (node.firstChild()) |child| {
        return child;
    }
    var current = node;
    while (current != root) : (current = current.parentNode().?) {
        if (current.nextSibling()) |next| {
            return next;
        }
    }
    return null;
}

// Drops the collapsible whitespace at the end (or start) of a text `node`:
// in the middle of the joined line it would show.
fn trimCollapsible(frame: *Frame, style_manager: *StyleManager, node: *Node, comptime at_end: bool) !void {
    const text = node.is(Node.CData.Text) orelse return;
    const parent = node.parentElement() orelse return;
    if (!style_manager.whiteSpace(parent).collapse) {
        return;
    }
    const cdata = text.asCData();
    const data = cdata.getData().str();
    const ws = " \t\n\r\x0c";
    // ASCII whitespace: as many UTF-16 units as bytes
    if (at_end) {
        const count: u32 = @intCast(data.len - std.mem.trimEnd(u8, data, ws).len);
        if (count > 0) {
            try cdata.replaceData(cdata.getLength() - count, count, "", frame);
        }
    } else {
        const count: u32 = @intCast(data.len - std.mem.trimStart(u8, data, ws).len);
        if (count > 0) {
            try cdata.replaceData(0, count, "", frame);
        }
    }
}

const SpaceRun = struct {
    // byte offsets in the text
    start: usize,
    end: usize,
};

// The run of spaces around byte `at` of `data`, empty when there's none.
fn spaceRun(data: []const u8, at: usize) SpaceRun {
    var run: SpaceRun = .{ .start = at, .end = at };
    while (spaceBefore(data, run.start)) |len| {
        run.start -= len;
    }
    while (spaceAt(data, run.end)) |len| {
        run.end += len;
    }
    return run;
}

// The byte length of the space starting at byte `i`, if there's one.
fn spaceAt(data: []const u8, i: usize) ?usize {
    if (i >= data.len) {
        return null;
    }
    return switch (data[i]) {
        ' ' => 1,
        0xc2 => if (i + 1 < data.len and data[i + 1] == 0xa0) 2 else null,
        else => null,
    };
}

// The byte length of the space ending at byte `i`, if there's one.
fn spaceBefore(data: []const u8, i: usize) ?usize {
    if (i == 0) {
        return null;
    }
    return switch (data[i - 1]) {
        ' ' => 1,
        0xa0 => if (i >= 2 and data[i - 2] == 0xc2) 2 else null,
        else => null,
    };
}

fn spacesCollapse(style_manager: *StyleManager, node: *Node) bool {
    const parent = node.parentElement() orelse return false;
    return style_manager.whiteSpace(parent).collapse;
}

// Chrome's spaces for a run of `count`: no-break and plain spaces taking
// turns, starting with a no-break one, so none collapses. A lone space between
// text stays plain. At either edge of its text node (`at_start`, `at_end`) a
// space is a no-break one, as what's next to it could swallow it.
fn chromeSpaces(allocator: std.mem.Allocator, count: usize, at_start: bool, at_end: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var prev_nbsp = false;
    for (0..count) |i| {
        const nbsp = if (i == 0 and at_start)
            true
        else if (i + 1 == count)
            at_end or (i > 0 and !prev_nbsp)
        else
            !prev_nbsp;
        try out.appendSlice(allocator, if (nbsp) "\u{a0}" else " ");
        prev_nbsp = nbsp;
    }
    return out.items;
}

// Rewrites the run of spaces around UTF-16 `offset` of text `node` as
// chromeSpaces. The run keeps its length, so offsets in the text hold, but a
// live range inside it moves to its start: callers collapse the selection
// after. Returns whether anything changed.
fn rebalanceSpaces(frame: *Frame, node: *Node, offset: u32) !bool {
    if (!spacesCollapse(&frame._style_manager, node)) {
        return false;
    }
    const cdata = node.is(Node.CData).?;
    const data = cdata.getData().str();
    const run = spaceRun(data, Node.CData.utf16OffsetToUtf8Floor(data, offset));
    var count: usize = 0;
    var i = run.start;
    while (i < run.end) : (i += spaceAt(data, i).?) {
        count += 1;
    }
    if (count == 0) {
        return false;
    }
    const spaces = try chromeSpaces(frame.call_arena, count, run.start == 0, run.end == data.len);
    if (std.mem.eql(u8, spaces, data[run.start..run.end])) {
        return false;
    }
    try cdata.replaceData(Node.CData.utf16Len(data[0..run.start]), count, spaces, frame);
    return true;
}

// rebalanceSpaces after a delete, where Chrome does it: at the caret, unless
// it ends its text and more text follows on the line, then there. The text
// before is left be.
fn rebalanceSpacesAfterDelete(frame: *Frame, host: *Node, container: *Node, offset: u32) !bool {
    if (container.is(Node.CData.Text)) |t| {
        if (offset < t.asCData().getLength()) {
            return rebalanceSpaces(frame, container, offset);
        }
    }
    const style_manager = &frame._style_manager;
    switch (charAfter(style_manager, lineRoot(style_manager, host, container), container, offset)) {
        .char => |c| return rebalanceSpaces(frame, c.text.asCData().asNode(), c.offset),
        .edge, .unsupported => {},
    }
    if (container.is(Node.CData.Text) != null) {
        return rebalanceSpaces(frame, container, offset);
    }
    if (offset > 0) {
        if (container.getChildAt(offset - 1)) |before| {
            if (before.is(Node.CData.Text)) |t| {
                return rebalanceSpaces(frame, before, @intCast(t.asCData().getLength()));
            }
        }
    }
    return false;
}

const HiddenSpaces = enum {
    // drop the spaces that don't show
    drop,
    // drop them, and make the rest no-break spaces so they keep showing
    // whatever the edit puts next to them
    pin,
};

// Rewrites the run of spaces around UTF-16 `offset` of text `node` in `root`
// (its line's root), with the collapsible spaces that don't show dropped:
// one after another, one at the start of a line or after a collapsible space
// in the text before, one ending a line. Returns `offset`, moved to follow.
fn rewriteSpaces(frame: *Frame, root: *Node, node: *Node, offset: u32, mode: HiddenSpaces) !u32 {
    const style_manager = &frame._style_manager;
    if (!spacesCollapse(style_manager, node)) {
        return offset;
    }
    const cdata = node.is(Node.CData).?;
    const data = cdata.getData().str();
    const at = Node.CData.utf16OffsetToUtf8Floor(data, offset);
    const run = spaceRun(data, at);
    if (run.start == run.end) {
        return offset;
    }

    var kept: std.ArrayList(u8) = .empty;
    var kept_at: ?usize = null;
    var count: usize = 0;
    var collapses = run.start == 0 and hidesSpaceAt(style_manager, root, node, 0);
    var i = run.start;
    while (i < run.end) {
        if (i == at) {
            kept_at = kept.items.len;
        }
        const len = spaceAt(data, i).?;
        if (len == 2) {
            try kept.appendSlice(frame.call_arena, "\u{a0}");
            collapses = false;
        } else if (!collapses) {
            try kept.appendSlice(frame.call_arena, if (mode == .pin) "\u{a0}" else " ");
            collapses = true;
        }
        i += len;
        count += 1;
    }
    // collapses is set when the run ends with a kept collapsible space
    if (collapses and kept.items.len > 0 and run.end == data.len and hidesTrailingSpace(style_manager, root, node)) {
        kept.items.len -= if (mode == .pin) 2 else 1;
    }
    const new_at = @min(kept_at orelse kept.items.len, kept.items.len);

    const start: u32 = @intCast(Node.CData.utf16Len(data[0..run.start]));
    if (!std.mem.eql(u8, kept.items, data[run.start..run.end])) {
        try cdata.replaceData(start, count, kept.items, frame);
    }
    return start + @as(u32, @intCast(Node.CData.utf16Len(kept.items[0..new_at])));
}

// Whether a collapsible space at (container, offset) collapses: at the start
// of its line in `root`, or after a collapsible space.
fn hidesSpaceAt(style_manager: *StyleManager, root: *Node, container: *Node, offset: u32) bool {
    switch (charBefore(style_manager, root, container, offset)) {
        .char => |c| {
            const data = c.text.asCData().getData().str();
            return switch (data[Node.CData.utf16OffsetToUtf8Floor(data, c.offset)]) {
                ' ', '\t', '\n' => true,
                else => false,
            };
        },
        .edge => return true,
        .unsupported => {
            const before = visibleBefore(style_manager, root, container, offset) orelse return true;
            const el = before.is(Element) orelse return false;
            return isBr(before) or style_manager.isBlockLevel(el);
        },
    }
}

// Whether a collapsible space ending text `node` doesn't show: nothing
// follows it on its line in `root`.
fn hidesTrailingSpace(style_manager: *StyleManager, root: *Node, node: *Node) bool {
    const parent = node.parentNode() orelse return true;
    const after = visibleAfter(style_manager, root, parent, parent.getChildIndex(node).? + 1) orelse return true;
    const el = after.is(Element) orelse return false;
    return isBr(after) or style_manager.isBlockLevel(el);
}

// Before a delete from or to (container, offset) (`after`: the text after the
// boundary stays): rewriteSpaces on the side that stays, in the boundary's
// text or the text next to it on the line. Returns `offset`, moved to follow.
fn rewriteSpacesBeside(frame: *Frame, host: *Node, container: *Node, offset: u32, comptime after: bool, mode: HiddenSpaces) !u32 {
    const style_manager = &frame._style_manager;
    const root = lineRoot(style_manager, host, container);
    if (container.is(Node.CData.Text)) |t| {
        const inside = if (after) offset < t.asCData().getLength() else offset > 0;
        if (inside) {
            return rewriteSpaces(frame, root, container, offset, mode);
        }
    }
    const found = if (after) charAfter(style_manager, root, container, offset) else charBefore(style_manager, root, container, offset);
    switch (found) {
        .char => |c| _ = try rewriteSpaces(frame, root, c.text.asCData().asNode(), if (after) c.offset else c.offset + c.len, mode),
        .edge, .unsupported => {},
    }
    return offset;
}

// rewriteSpacesBeside both ends of the selection `live`, which is then put
// back around what it held.
fn rewriteSpacesAround(frame: *Frame, host: *Node, live: *Range, mode: HiddenSpaces) !void {
    const range = live.asAbstractRange();
    const start = range.getStartContainer();
    const start_offset = range.getStartOffset();
    const end = range.getEndContainer();
    var end_offset = try rewriteSpacesBeside(frame, host, end, range.getEndOffset(), true, mode);
    const len_before = if (start.is(Node.CData)) |c| c.getLength() else 0;
    const new_start_offset = try rewriteSpacesBeside(frame, host, start, start_offset, false, mode);
    if (start == end) {
        if (start.is(Node.CData)) |c| {
            // the spaces before the selection changed length
            end_offset = @intCast(@as(i64, end_offset) + @as(i64, @intCast(c.getLength())) - @as(i64, @intCast(len_before)));
        }
    }
    try live.setStart(start, new_start_offset);
    try live.setEnd(end, end_offset);
}

// The <br> keeping an empty line open, when (container, offset) is on one.
fn placeholderAt(style_manager: *StyleManager, root: *Node, container: *Node, offset: u32) ?*Node {
    if (visibleBefore(style_manager, root, container, offset)) |before| {
        const el = before.is(Element) orelse return null;
        if (!isBr(before) and !style_manager.isBlockLevel(el)) {
            return null;
        }
    }
    const br = visibleAfter(style_manager, root, container, offset) orelse return null;
    if (!isBr(br)) {
        return null;
    }
    const parent = br.parentNode().?;
    if (!atParagraphEnd(style_manager, root, parent, parent.getChildIndex(br).? + 1)) {
        return null;
    }
    return br;
}

// The child of `block` holding a position, as an index: its offset when the
// position is right in `block`, else the index of the child it's in, plus one
// when `after`.
fn childIndexAt(block: *Node, container: *Node, offset: u32, after: bool) u32 {
    if (container == block) {
        return offset;
    }
    const child = hostChildAt(block, container, offset).?;
    return block.getChildIndex(child).? + @intFromBool(after);
}

const Neighbor = union(enum) {
    // the edge of the host or of a table cell
    none,
    // non-blank text or an element a caret can't go in; `crossed` when a
    // block boundary lies between it and the caret
    node: struct { node: *Node, crossed: bool },
};

// The nearest thing before (or after, when `forward`) a caret with no text
// next to it on its line, looking through inlines and into and out of blocks.
fn neighbor(style_manager: *StyleManager, host: *Node, container: *Node, offset: u32, forward: bool) Neighbor {
    return caretNeighbor(style_manager, host, container, offset, forward, .skip_blank);
}

const NeighborMode = union(enum) { skip_blank, preserve_whitespace, within_line: *?*Node };

fn caretNeighbor(style_manager: *StyleManager, host: *Node, container: *Node, offset: u32, forward: bool, mode: NeighborMode) Neighbor {
    var parent = container;
    var next: ?*Node = null;
    if (container.is(Node.CData) != null) {
        parent = container.parentNode() orelse return .none;
        next = if (forward) container.nextSibling() else container.previousSibling();
    } else if (forward) {
        next = container.getChildAt(offset);
    } else if (offset > 0) {
        next = container.getChildAt(offset - 1);
    }

    var crossed = false;
    while (true) {
        const node = next orelse {
            if (parent == host) {
                return .none;
            }
            const el = parent.is(Element) orelse return .none;
            switch (el.getTag()) {
                .td, .th, .caption => return .none,
                else => {},
            }
            if (mode == .within_line) {
                if (parent == mode.within_line.*) {
                    if (!isTextInline(style_manager, el)) return .none;
                    mode.within_line.* = parent.parentNode();
                }
            } else if (!isTextInline(style_manager, el)) {
                crossed = true;
            }
            next = if (forward) parent.nextSibling() else parent.previousSibling();
            parent = parent.parentNode() orelse return .none;
            continue;
        };
        const sibling = if (forward) node.nextSibling() else node.previousSibling();
        if (node.is(Node.CData)) |cdata| {
            if (node.is(Node.CData.Text) != null and (if (mode != .skip_blank) hasCaretText(style_manager, node, cdata.getData().str()) else !isBlank(cdata.getData().str()))) {
                return .{ .node = .{ .node = node, .crossed = crossed } };
            }
            next = sibling;
            continue;
        }
        const el = node.is(Element) orelse return .{ .node = .{ .node = node, .crossed = crossed } };
        if (style_manager.hasDisplayNone(el)) {
            next = sibling;
            continue;
        }
        if (!el.isEditable() or dump.isVoidElement(el) or isTablePart(el)) {
            return .{ .node = .{ .node = node, .crossed = crossed } };
        }
        if (!isTextInline(style_manager, el)) {
            if (!style_manager.isBlockLevel(el)) {
                // an inline-block
                return .{ .node = .{ .node = node, .crossed = crossed } };
            }
            if (mode == .within_line) return .none;
            crossed = true;
        }
        parent = node;
        next = if (forward) node.firstChild() else node.lastChild();
    }
}

fn isTablePart(el: *Element) bool {
    return switch (el.getTag()) {
        .table, .thead, .tbody, .tfoot, .tr, .td, .th, .caption, .colgroup, .col => true,
        else => false,
    };
}

fn isBr(node: *Node) bool {
    const el = node.is(Element) orelse return false;
    return el.getTag() == .br;
}

/// Splits the paragraph at the selection, as Enter does, and fires input.
/// The block holding the caret is cloned, along with the inline elements
/// around the caret; a heading split at its end continues with the
/// defaultParagraphSeparator element instead, and so does text right in the
/// host. An empty list item leaves its list. In a <pre>, a table cell or an
/// inline host it's a line break. Returns false, without editing, for what
/// needs an editing pipeline.
pub fn insertParagraphAtSelection(frame: *Frame, host_el: *Element) !bool {
    const host = host_el.asNode();
    const selection = &frame.document._selection;
    // Live, so it follows the deletion below.
    const live = selection._range orelse return false;
    const range = live.asAbstractRange();
    if (!isEditableIn(host, range.getStartContainer()) or !isEditableIn(host, range.getEndContainer())) {
        return false;
    }
    const typing_style = inline_format.pendingTypingStyle(frame.document);
    const style_manager = &frame._style_manager;

    // text-only elements: nothing to split into
    var current: ?*Node = range.getStartContainer();
    while (current) |n| : (current = n.parentNode()) {
        const el = n.is(Element) orelse continue;
        switch (el.getTag()) {
            .title, .style, .script => return false,
            else => {},
        }
        if (n == host) {
            break;
        }
    }
    if (breaksLine(style_manager, host, range.getStartContainer())) {
        return insertLineBreakAtSelection(frame, host_el, "insertParagraph");
    }
    if (!range.getCollapsed()) {
        if (!try deleteInlineSelection(frame, host, live) and !try deleteAndMergeBlocks(frame, host, live)) {
            return false;
        }
    }

    const container, const offset = canonicalCaret(style_manager, range.getStartContainer(), range.getStartOffset());
    if (breaksLine(style_manager, host, container)) {
        return insertLineBreakAtSelection(frame, host_el, "insertParagraph");
    }
    const block = blockRoot(style_manager, host, container);

    const caret: struct { *Node, u32 } = blk: {
        const block_el = block.is(Element) orelse return false;
        if (!block_el.isEditable()) {
            return false;
        }
        // a block in a list item makes a new item
        const item = if (block_el.getTag() == .li) block else listItemOf(host, block);
        if (item) |li| {
            if (isEmptyItem(li)) {
                break :blk try leaveList(frame, style_manager, host, li) orelse return false;
            }
        }
        const wrap = if (item != null and item != block) item else null;

        if (block == host and visibleAfter(style_manager, host, host, 0) == null) {
            // Chrome puts the first line in a block too
            const first = try newBlock(frame, host, host, false);
            _ = try first.appendChild((try frame.document.createElement("br", null, frame)).asNode(), frame);
            _ = try host.appendChild(first, frame);
            const second = try newBlock(frame, host, host, false);
            _ = try second.appendChild((try frame.document.createElement("br", null, frame)).asNode(), frame);
            _ = try host.appendChild(second, frame);
            break :blk .{ second, 0 };
        }

        if (atBlockEnd(style_manager, block, container, offset)) {
            // an empty line after the block, the caret on it
            const new_block = try newBlock(frame, host, block, true);
            const inner = try fillEmptyLine(frame, style_manager, new_block, block, container);
            try placeAfter(frame, host, block, wrap, new_block);
            break :blk .{ inner, 0 };
        }

        if (atBlockStart(style_manager, host, block, container, offset)) {
            // an empty line before the block, the caret where it was
            var new_block = try newBlock(frame, host, block, false);
            _ = try fillEmptyLine(frame, style_manager, new_block, block, container);
            if (wrap) |w| {
                const new_item = try w.cloneNode(false, frame);
                _ = try new_item.appendChild(new_block, frame);
                new_block = new_item;
            }
            const ref = if (wrap) |w| w else if (block == host) hostChildAt(host, container, offset) else block;
            const parent = if (ref) |r| r.parentNode().? else host;
            _ = try parent.insertBefore(new_block, ref, frame);
            break :blk .{ container, if (container == parent) offset + 1 else offset };
        }

        const right = try splitBlock(frame, style_manager, host, block, wrap, container, offset);
        break :blk firstCaretPosition(right);
    };
    try selection.collapse(caret[0], caret[1], frame);
    if (typing_style) |values| {
        // the new line starts with it
        inline_format.setTypingStyle(frame.document, values);
    }

    const event = try InputEvent.initTrusted(comptime .wrap("input"), .{
        .bubbles = true,
        .composed = true,
        .data = null,
        .inputType = "insertParagraph",
    }, frame);
    try frame._event_manager.dispatch(host_el.asEventTarget(), event.asEvent());
    return true;
}

// Whether Chrome puts a line break at `node` rather than split its block: in
// a <pre>, a table cell or an inline host.
fn breaksLine(style_manager: *StyleManager, host: *Node, node: *Node) bool {
    const block = lineRoot(style_manager, host, node);
    const el = block.is(Element) orelse return true;
    return switch (el.getTag()) {
        .pre, .td, .th, .caption => true,
        else => block == host and !style_manager.isBlockLevel(el),
    };
}

// blockRoot, stopping at a table cell. The style manager has no table
// layout: cells and rows look like plain inlines to it, so blockRoot can be
// a whole table.
fn lineRoot(style_manager: *StyleManager, host: *Node, node: *Node) *Node {
    const block = blockRoot(style_manager, host, node);
    var current: ?*Node = node;
    while (current) |n| : (current = n.parentNode()) {
        if (n == block) {
            break;
        }
        const el = n.is(Element) orelse continue;
        switch (el.getTag()) {
            .td, .th, .caption => return n,
            else => {},
        }
    }
    return block;
}

// Puts `new_block` after `block`: at the end of the host for text right in
// it, in a new list item after `wrap` for a block in a list item.
fn placeAfter(frame: *Frame, host: *Node, block: *Node, wrap: ?*Node, new_block: *Node) !void {
    if (wrap) |w| {
        const new_item = try w.cloneNode(false, frame);
        _ = try new_item.appendChild(new_block, frame);
        _ = try w.parentNode().?.insertBefore(new_item, w.nextSibling(), frame);
    } else if (block == host) {
        _ = try host.appendChild(new_block, frame);
    } else {
        _ = try block.parentNode().?.insertBefore(new_block, block.nextSibling(), frame);
    }
}

// The list item holding `block` in `host`, at any depth.
fn listItemOf(host: *Node, block: *Node) ?*Node {
    var current = block.parentNode();
    while (current) |n| : (current = n.parentNode()) {
        if (n == host) {
            return null;
        }
        const el = n.is(Element) orelse return null;
        if (el.getTag() == .li) {
            return n;
        }
    }
    return null;
}

// The block for a new line next to `block`: a shallow clone of it, or the
// defaultParagraphSeparator element for text right in the host and after a
// heading.
fn newBlock(frame: *Frame, host: *Node, block: *Node, at_end: bool) !*Node {
    const use_separator = block == host or (at_end and switch (block.is(Element).?.getTag()) {
        .h1, .h2, .h3, .h4, .h5, .h6 => true,
        else => false,
    });
    if (!use_separator) {
        return block.cloneNode(false, frame);
    }
    const tag = @tagName(frame.document._exec_command_settings.paragraph_separator);
    return (try frame.document.createElement(tag, null, frame)).asNode();
}

// Fills `new_block` with a <br> inside clones of the inline elements holding
// `container` in `block`, so typing on the new line keeps their formatting.
// Returns where the caret goes: the innermost clone, or `new_block`.
fn fillEmptyLine(frame: *Frame, style_manager: *StyleManager, new_block: *Node, block: *Node, container: *Node) !*Node {
    var built = (try frame.document.createElement("br", null, frame)).asNode();
    var innermost = new_block;
    var current: ?*Node = if (container.is(Element) != null) container else container.parentNode();
    while (current) |n| : (current = n.parentNode()) {
        if (n == block) {
            break;
        }
        const el = n.is(Element) orelse break;
        if (!isTextInline(style_manager, el)) {
            break;
        }
        const clone = try n.cloneNode(false, frame);
        _ = try clone.appendChild(built, frame);
        if (innermost == new_block) {
            innermost = clone;
        }
        built = clone;
    }
    _ = try new_block.appendChild(built, frame);
    return innermost;
}

// Moves what follows the caret in `block` to a new block right after it,
// splitting the inline elements the caret is in. Returns the new block.
fn splitBlock(frame: *Frame, style_manager: *StyleManager, host: *Node, block: *Node, wrap: ?*Node, container: *Node, offset: u32) !*Node {
    // the split point as a child index, a text node split in two
    var parent = container;
    var index = offset;
    if (container.is(Node.CData)) |cdata| {
        parent = container.parentNode().?;
        index = parent.getChildIndex(container).?;
        if (container.is(Node.CData.Text)) |t| {
            if (offset >= cdata.getLength()) {
                index += 1;
            } else if (offset > 0) {
                _ = try t.splitText(offset, frame);
                index += 1;
            }
        } else {
            index += 1;
        }
    }

    // each inline element up to the block goes in two, the halves left empty
    // dropped
    while (parent != block) {
        const clone = try parent.cloneNode(false, frame);
        try moveChildrenFrom(frame, parent, index, clone);
        const grand = parent.parentNode().?;
        _ = try grand.insertBefore(clone, parent.nextSibling(), frame);
        index = grand.getChildIndex(parent).? + 1;
        if (clone.firstChild() == null) {
            _ = try grand.removeChild(clone, frame);
        }
        if (parent.firstChild() == null) {
            _ = try grand.removeChild(parent, frame);
            index -= 1;
        }
        parent = grand;
    }

    const right = try newBlock(frame, host, block, false);
    try moveChildrenFrom(frame, block, index, right);

    // Each half keeps its line: a space at the split would collapse away, a
    // <br> ending the first half holds no line of its own, and a half with
    // no line (empty or opening with a block) gets a <br>. The first half
    // is done before the second goes in, which in the host is after it.
    try keepEdgeSpace(frame, style_manager, block, true);
    if (edgeLeaf(style_manager, block, true)) |last| {
        if (last.is(Element)) |el| {
            if (el.getTag() == .br) {
                const br = (try frame.document.createElement("br", null, frame)).asNode();
                _ = try last.parentNode().?.insertBefore(br, last.nextSibling(), frame);
            }
        }
    }
    if (visibleAfter(style_manager, block, block, 0) == null) {
        _ = try block.appendChild((try frame.document.createElement("br", null, frame)).asNode(), frame);
    }

    try placeAfter(frame, host, block, wrap, right);
    try keepEdgeSpace(frame, style_manager, right, false);
    const first = visibleAfter(style_manager, right, right, 0);
    const opens_with_block = if (first) |f| blk: {
        const el = f.is(Element) orelse break :blk false;
        break :blk style_manager.isBlockLevel(el);
    } else true;
    if (opens_with_block) {
        const br = (try frame.document.createElement("br", null, frame)).asNode();
        _ = try right.insertBefore(br, right.firstChild(), frame);
    }
    return right;
}

fn moveChildrenFrom(frame: *Frame, from: *Node, index: u32, to: *Node) !void {
    var child = from.getChildAt(index);
    while (child) |c| {
        child = c.nextSibling();
        _ = try to.appendChild(c, frame);
    }
}

// A collapsible space at the start (or end, when `last`) of `block` becomes a
// no-break space, as Chrome does, so the line keeps it.
fn keepEdgeSpace(frame: *Frame, style_manager: *StyleManager, block: *Node, comptime last: bool) !void {
    const leaf = edgeLeaf(style_manager, block, last) orelse return;
    const cdata = leaf.is(Node.CData) orelse return;
    const data = cdata.getData().str();
    const parent_el = leaf.parentElement() orelse return;
    if (!style_manager.whiteSpace(parent_el).collapse) {
        return;
    }
    if (last and data[data.len - 1] == ' ') {
        try cdata.replaceData(cdata.getLength() - 1, 1, "\u{a0}", frame);
    } else if (!last and data[0] == ' ') {
        try cdata.replaceData(0, 1, "\u{a0}", frame);
    }
}

// The first (or last, when `last`) non-empty text node or element a caret
// can't pass through in `root`, looking through plain inlines.
fn edgeLeaf(style_manager: *StyleManager, root: *Node, comptime last: bool) ?*Node {
    var node = if (last) root.lastChild() else root.firstChild();
    while (node) |n| {
        const sibling = if (last) n.previousSibling() else n.nextSibling();
        if (n.is(Node.CData)) |cdata| {
            if (n.is(Node.CData.Text) != null and cdata.getLength() > 0) {
                return n;
            }
            node = sibling;
            continue;
        }
        const el = n.is(Element) orelse return n;
        if (!isTextInline(style_manager, el)) {
            return n;
        }
        node = (if (last) n.lastChild() else n.firstChild()) orelse sibling;
    }
    return null;
}

// Enter in an empty list item, as Blink's BreakOutOfEmptyListItem: the item
// becomes an empty line out of its list, the list split around it. In a list
// nested at the end of an outer item it's an item of the outer list (an
// outdent), else a defaultParagraphSeparator block. Returns the caret, or null
// for a list Enter can't leave.
fn leaveList(frame: *Frame, style_manager: *StyleManager, host: *Node, item: *Node) !?struct { *Node, u32 } {
    const list = item.parentNode() orelse return null;
    if (!isList(list)) {
        return null;
    }
    if (list == host or !host.contains(list)) {
        return null;
    }
    const outer = list.parentNode() orelse return null;

    var as_item = isList(outer);
    if (outer.is(Element)) |el| {
        if (el.getTag() == .li and outer != host and visibleAfter(style_manager, outer, outer, outer.getChildIndex(list).? + 1) == null) {
            // the nested list moves out of the outer item, into the outer list
            const before = try outer.cloneNode(false, frame);
            while (outer.firstChild()) |c| {
                if (c == list) {
                    break;
                }
                _ = try before.appendChild(c, frame);
            }
            const outer_list = outer.parentNode().?;
            _ = try outer_list.insertBefore(before, outer, frame);
            while (outer.firstChild()) |c| {
                _ = try outer_list.insertBefore(c, outer, frame);
            }
            _ = try outer_list.removeChild(outer, frame);
            as_item = true;
        }
    }
    const line = if (as_item)
        (try frame.document.createElement("li", null, frame)).asNode()
    else
        try newBlock(frame, host, host, false);

    const item_el = item.is(Element).?;
    const prev = item_el.previousElementSibling();
    const next = item_el.nextElementSibling();
    const parent = list.parentNode().?;
    if (next != null) {
        if (prev) |p| {
            const tag = p.getTag();
            if (tag == .li or tag == .dt or tag == .dd or tag == .ul or tag == .ol) {
                // the items before stay in a list of their own
                const before = try list.cloneNode(false, frame);
                while (list.firstChild()) |c| {
                    if (c == item) {
                        break;
                    }
                    _ = try before.appendChild(c, frame);
                }
                _ = try parent.insertBefore(before, list, frame);
            }
        }
        _ = try parent.insertBefore(line, list, frame);
        _ = try list.removeChild(item, frame);
    } else {
        _ = try parent.insertBefore(line, list.nextSibling(), frame);
        if (prev != null) {
            _ = try list.removeChild(item, frame);
        } else {
            _ = try parent.removeChild(list, frame);
        }
    }
    _ = try line.appendChild((try frame.document.createElement("br", null, frame)).asNode(), frame);
    return .{ line, 0 };
}

fn isList(node: *Node) bool {
    const el = node.is(Element) orelse return false;
    return el.getTag() == .ul or el.getTag() == .ol;
}

// Whether nothing on the line follows the caret in `block`, a trailing <br>
// aside: it only holds the line open.
fn atBlockEnd(style_manager: *StyleManager, block: *Node, container: *Node, offset: u32) bool {
    const after = visibleAfter(style_manager, block, container, offset) orelse return true;
    const el = after.is(Element) orelse return false;
    if (el.getTag() != .br) {
        return false;
    }
    const parent = after.parentNode().?;
    return visibleAfter(style_manager, block, parent, parent.getChildIndex(after).? + 1) == null;
}

// Whether nothing precedes the caret in `block`. In the host, a line right
// after a block starts too.
fn atBlockStart(style_manager: *StyleManager, host: *Node, block: *Node, container: *Node, offset: u32) bool {
    const before = visibleBefore(style_manager, block, container, offset) orelse return true;
    if (block != host) {
        return false;
    }
    const el = before.is(Element) orelse return false;
    return style_manager.isBlockLevel(el);
}

// A list item with nothing in it but maybe a <br>, at any depth.
fn isEmptyItem(item: *Node) bool {
    var breaks: u32 = 0;
    var node = item.firstChild();
    while (node) |n| {
        if (n.is(Node.CData)) |cdata| {
            if (n.is(Node.CData.Text) != null and !isBlank(cdata.getData().str())) {
                return false;
            }
        } else if (n.is(Element)) |el| {
            if (el.getTag() == .br) {
                breaks += 1;
                if (breaks > 1) {
                    return false;
                }
            } else if (dump.isVoidElement(el)) {
                return false;
            } else if (n.firstChild()) |child| {
                node = child;
                continue;
            }
        }
        // next in tree order, without leaving the item
        var current = n;
        node = while (current != item) : (current = current.parentNode().?) {
            if (current.nextSibling()) |next| {
                break next;
            }
        } else null;
    }
    return true;
}

// The child of `host` holding the caret, null when it's at the end.
fn hostChildAt(host: *Node, container: *Node, offset: u32) ?*Node {
    if (container == host) {
        return host.getChildAt(offset);
    }
    var node = container;
    while (node.parentNode()) |parent| : (node = parent) {
        if (parent == host) {
            return node;
        }
    }
    return null;
}

// Where Chrome puts a caret that sits between nodes rather than in text: at
// the end of the text or inline element before it, else at the start of
// what follows, else at the end of the block before it.
pub fn canonicalCaret(style_manager: *StyleManager, start: *Node, start_offset: u32) struct { *Node, u32 } {
    var container = start;
    var offset = start_offset;
    if (container.is(Node.CData) != null) {
        if (container.is(Node.CData.Text) != null) {
            return .{ container, offset };
        }
        // a comment or processing instruction: after it
        const parent = container.parentNode() orelse return .{ container, offset };
        offset = parent.getChildIndex(container).? + 1;
        container = parent;
    } else if (container.is(Element)) |el| {
        if (dump.isVoidElement(el)) {
            // in a <br>, an <img>: before it
            const parent = container.parentNode() orelse return .{ container, offset };
            offset = parent.getChildIndex(container).?;
            container = parent;
        }
    }
    while (true) {
        const prev = skipIgnorable(if (offset > 0) container.getChildAt(offset - 1) else null, true);
        if (prev) |p| {
            if (p.is(Node.CData.Text)) |t| {
                return .{ p, @intCast(t.asCData().getLength()) };
            }
            if (p.is(Element)) |el| {
                if (isTextInline(style_manager, el)) {
                    container = p;
                    offset = childCount(p);
                    continue;
                }
            }
        }
        if (skipIgnorable(container.getChildAt(offset), false)) |n| {
            if (n.is(Node.CData.Text) != null) {
                return .{ n, 0 };
            }
            const el = n.is(Element) orelse return .{ container, offset };
            if (!enterable(style_manager, el)) {
                return .{ container, offset };
            }
            container = n;
            offset = 0;
            continue;
        }
        const p = prev orelse return .{ container, offset };
        const el = p.is(Element) orelse return .{ container, offset };
        if (!enterable(style_manager, el)) {
            return .{ container, offset };
        }
        container = p;
        offset = childCount(p);
    }
}

// Skips comments, processing instructions and whitespace-only text, going
// back (or forward).
fn skipIgnorable(start: ?*Node, comptime backward: bool) ?*Node {
    var node = start;
    while (node) |n| : (node = if (backward) n.previousSibling() else n.nextSibling()) {
        const cdata = n.is(Node.CData) orelse return n;
        if (n.is(Node.CData.Text) != null and !isBlank(cdata.getData().str())) {
            return n;
        }
    }
    return null;
}

// An element a caret can go in.
fn enterable(style_manager: *StyleManager, el: *Element) bool {
    return el.isEditable() and !dump.isVoidElement(el) and !style_manager.hasDisplayNone(el);
}

fn childCount(node: *Node) u32 {
    const last = node.lastChild() orelse return 0;
    return node.getChildIndex(last).? + 1;
}

fn isBlank(data: []const u8) bool {
    return std.mem.trim(u8, data, " \t\n\r\x0c").len == 0;
}

// The first thing after the caret in `root` that takes room on the line:
// text that isn't just whitespace, or an element a caret can't pass through
// (a <br>, an image, a block). Null when there's none.
fn visibleAfter(style_manager: *StyleManager, root: *Node, container: *Node, offset: u32) ?*Node {
    var parent = container;
    var next: ?*Node = null;
    if (container.is(Node.CData)) |cdata| {
        if (container.is(Node.CData.Text) != null) {
            const data = cdata.getData().str();
            if (!isBlank(data[Node.CData.utf16OffsetToUtf8Floor(data, offset)..])) {
                return container;
            }
        }
        parent = container.parentNode() orelse return null;
        next = container.nextSibling();
    } else {
        next = container.getChildAt(offset);
    }

    while (true) {
        const node = next orelse {
            if (parent == root) {
                return null;
            }
            next = parent.nextSibling();
            parent = parent.parentNode() orelse return null;
            continue;
        };
        if (node.is(Node.CData)) |cdata| {
            if (node.is(Node.CData.Text) != null and !isBlank(cdata.getData().str())) {
                return node;
            }
            next = node.nextSibling();
            continue;
        }
        const el = node.is(Element) orelse return node;
        if (!isTextInline(style_manager, el)) {
            return node;
        }
        parent = node;
        next = node.firstChild();
    }
}

// visibleAfter, looking back.
fn visibleBefore(style_manager: *StyleManager, root: *Node, container: *Node, offset: u32) ?*Node {
    var parent = container;
    var prev: ?*Node = null;
    if (container.is(Node.CData)) |cdata| {
        if (container.is(Node.CData.Text) != null) {
            const data = cdata.getData().str();
            if (!isBlank(data[0..Node.CData.utf16OffsetToUtf8Floor(data, offset)])) {
                return container;
            }
        }
        parent = container.parentNode() orelse return null;
        prev = container.previousSibling();
    } else if (offset > 0) {
        prev = container.getChildAt(offset - 1);
    }

    while (true) {
        const node = prev orelse {
            if (parent == root) {
                return null;
            }
            prev = parent.previousSibling();
            parent = parent.parentNode() orelse return null;
            continue;
        };
        if (node.is(Node.CData)) |cdata| {
            if (node.is(Node.CData.Text) != null and !isBlank(cdata.getData().str())) {
                return node;
            }
            prev = node.previousSibling();
            continue;
        }
        const el = node.is(Element) orelse return node;
        if (!isTextInline(style_manager, el)) {
            return node;
        }
        parent = node;
        prev = node.lastChild();
    }
}

// Whether nothing follows child `index` of `parent` on its line in `root`:
// no text, no <br>, no image or other inline content before a block or the
// end of `root`.
fn atParagraphEnd(style_manager: *StyleManager, root: *Node, start: *Node, index: u32) bool {
    var parent = start;
    var next = start.getChildAt(index);
    while (true) {
        const node = next orelse {
            if (parent == root) {
                return true;
            }
            next = parent.nextSibling();
            parent = parent.parentNode() orelse return true;
            continue;
        };
        if (node.is(Node.CData)) |cdata| {
            if (node.is(Node.CData.Text) != null and std.mem.trim(u8, cdata.getData().str(), " \t\n\r\x0c").len > 0) {
                return false;
            }
            // comments, whitespace that collapses away
            next = node.nextSibling();
            continue;
        }
        const el = node.is(Element) orelse return false;
        if (isTextInline(style_manager, el)) {
            parent = node;
            next = node.firstChild();
            continue;
        }
        return style_manager.isBlockLevel(el);
    }
}

// Where Chrome leaves the caret after an inserted break: at the start of the
// text that follows on the line, else right after the break.
fn caretAfter(style_manager: *StyleManager, root: *Node, start: *Node, index: u32) struct { *Node, u32 } {
    var parent = start;
    var next = start.getChildAt(index);
    while (true) {
        const node = next orelse {
            if (parent == root) {
                return .{ start, index };
            }
            next = parent.nextSibling();
            parent = parent.parentNode() orelse return .{ start, index };
            continue;
        };
        if (node.is(Node.CData.Text)) |t| {
            if (t.asCData().getLength() > 0) {
                return .{ node, 0 };
            }
            next = node.nextSibling();
            continue;
        }
        const el = node.is(Element) orelse return .{ start, index };
        if (!isTextInline(style_manager, el)) {
            return .{ start, index };
        }
        parent = node;
        next = node.firstChild();
    }
}

// The innermost box holding `node` that text can't run out of: its nearest
// ancestor that isn't a plain inline, or the host.
fn blockRoot(style_manager: *StyleManager, host: *Node, node: *Node) *Node {
    var current: *Node = if (node.is(Element) != null) node else node.parentNode() orelse return host;
    while (current != host) {
        const el = current.is(Element) orelse return host;
        if (!isTextInline(style_manager, el)) {
            return current;
        }
        current = current.parentNode() orelse return host;
    }
    return host;
}

// An element a caret moves through as if it weren't there: editable, shown,
// plain inline, not void (<br>, <img>).
fn isTextInline(style_manager: *StyleManager, el: *Element) bool {
    return el.isEditable() and !dump.isVoidElement(el) and !style_manager.hasDisplayNone(el) and style_manager.isPlainInline(el);
}

fn onlyInlinesBetween(style_manager: *StyleManager, ancestor: *Node, node: *Node) bool {
    var current: ?*Node = node;
    while (current) |n| : (current = n.parentNode()) {
        if (n == ancestor) {
            return true;
        }
        const el = n.is(Element) orelse continue;
        if (!isTextInline(style_manager, el)) {
            return false;
        }
    }
    return false;
}

const CharToDelete = union(enum) {
    // a code point in `text`, as a UTF-16 offset and length
    char: struct { text: *Node.CData.Text, offset: u32, len: u32 },
    // nothing to delete before (or after) the caret in `root`
    edge,
    // a <br>, an image, a block, ...
    unsupported,
};

fn charBefore(style_manager: *StyleManager, root: *Node, container: *Node, offset: u32) CharToDelete {
    var parent = container;
    var prev: ?*Node = null;
    if (container.is(Node.CData)) |cdata| {
        if (container.is(Node.CData.Text)) |t| {
            if (offset > 0) {
                return lastCodePoint(t, cdata.getData().str(), offset);
            }
        }
        parent = container.parentNode() orelse return .unsupported;
        prev = container.previousSibling();
    } else if (offset > 0) {
        prev = container.getChildAt(offset - 1);
    }

    while (true) {
        const node = prev orelse {
            if (parent == root) {
                return .edge;
            }
            prev = parent.previousSibling();
            parent = parent.parentNode() orelse return .unsupported;
            continue;
        };
        if (node.is(Node.CData)) |cdata| {
            if (node.is(Node.CData.Text)) |t| {
                const len = cdata.getLength();
                if (len > 0) {
                    return lastCodePoint(t, cdata.getData().str(), @intCast(len));
                }
            }
            // empty text, comments
            prev = node.previousSibling();
            continue;
        }
        const el = node.is(Element) orelse return .unsupported;
        if (!isTextInline(style_manager, el)) {
            return .unsupported;
        }
        parent = node;
        prev = node.lastChild();
    }
}

fn charAfter(style_manager: *StyleManager, root: *Node, container: *Node, offset: u32) CharToDelete {
    var parent = container;
    var next: ?*Node = null;
    if (container.is(Node.CData)) |cdata| {
        if (container.is(Node.CData.Text)) |t| {
            if (offset < cdata.getLength()) {
                return firstCodePoint(t, cdata.getData().str(), offset);
            }
        }
        parent = container.parentNode() orelse return .unsupported;
        next = container.nextSibling();
    } else {
        next = container.getChildAt(offset);
    }

    while (true) {
        const node = next orelse {
            if (parent == root) {
                return .edge;
            }
            next = parent.nextSibling();
            parent = parent.parentNode() orelse return .unsupported;
            continue;
        };
        if (node.is(Node.CData)) |cdata| {
            if (node.is(Node.CData.Text)) |t| {
                if (cdata.getLength() > 0) {
                    return firstCodePoint(t, cdata.getData().str(), 0);
                }
            }
            next = node.nextSibling();
            continue;
        }
        const el = node.is(Element) orelse return .unsupported;
        if (!isTextInline(style_manager, el)) {
            return .unsupported;
        }
        parent = node;
        next = node.firstChild();
    }
}

// The code point ending at UTF-16 offset `end` (> 0). A whole code point,
// not a grapheme, like Backspace in a text control.
fn lastCodePoint(text: *Node.CData.Text, data: []const u8, end: u32) CharToDelete {
    var byte = Node.CData.utf16OffsetToUtf8Floor(data, end);
    if (Node.CData.utf16Len(data[0..byte]) < end) {
        // inside a surrogate pair: the whole pair
        byte = @min(byte + (std.unicode.utf8ByteSequenceLength(data[byte]) catch 1), data.len);
    }
    var start = byte - 1;
    while (start > 0 and (data[start] & 0xC0) == 0x80) {
        start -= 1;
    }
    const len: u32 = @intCast(Node.CData.utf16Len(data[start..byte]));
    const offset: u32 = @intCast(Node.CData.utf16Len(data[0..start]));
    return .{ .char = .{ .text = text, .offset = offset, .len = len } };
}

// The code point starting at UTF-16 offset `start`.
fn firstCodePoint(text: *Node.CData.Text, data: []const u8, start: u32) CharToDelete {
    const byte = Node.CData.utf16OffsetToUtf8Floor(data, start);
    const seq = std.unicode.utf8ByteSequenceLength(data[byte]) catch 1;
    const end = @min(byte + seq, data.len);
    const len: u32 = @intCast(Node.CData.utf16Len(data[byte..end]));
    const offset: u32 = @intCast(Node.CData.utf16Len(data[0..byte]));
    return .{ .char = .{ .text = text, .offset = offset, .len = len } };
}

// Removes `node` (an emptied text node, a <br>, an image) along with the
// inline elements it leaves empty. A block (or block host) left with nothing
// gets a <br>, so it keeps a line to put the caret on.
fn removeEmpty(frame: *Frame, root: *Node, node: *Node) !void {
    try removeEmptyInlines(frame, root, node);
    if (root.firstChild() != null) {
        return;
    }
    const root_el = root.is(Element) orelse return;
    if (!frame._style_manager.isBlockLevel(root_el)) {
        return;
    }
    // a caret in what was removed is now at (root, 0), and stays there
    const br = try frame.document.createElement("br", null, frame);
    _ = try root.appendChild(br.asNode(), frame);
}

// removeEmpty, with no <br> for an emptied block.
fn removeEmptyInlines(frame: *Frame, root: *Node, node: *Node) !void {
    var gone = node;
    while (gone.parentNode()) |parent| {
        if (parent == root or gone.previousSibling() != null or gone.nextSibling() != null) {
            break;
        }
        gone = parent;
    }
    const parent = gone.parentNode() orelse return;
    _ = try parent.removeChild(gone, frame);
}

// Where Chrome puts the caret when an editing host is focused: its first
// editable position, so inside a leading <p> rather than before it. Skips
// comments and whitespace-only text, and stops at a void or non-editable
// element.
fn firstCaretPosition(host: *Node) struct { *Node, u32 } {
    var container = host;
    descend: while (true) {
        var index: u32 = 0;
        var child = container.firstChild();
        while (child) |c| : ({
            child = c.nextSibling();
            index += 1;
        }) {
            if (c.is(Node.CData.Text)) |t| {
                if (std.mem.trim(u8, t.asCData().getData().str(), " \t\n\r\x0c").len == 0) {
                    continue;
                }
                return .{ c, 0 };
            }
            const el = c.is(Element) orelse continue;
            if (el.isEditable() == false or dump.isVoidElement(el)) {
                return .{ container, index };
            }
            container = c;
            continue :descend;
        }
        return .{ container, 0 };
    }
}

/// Whether the selection is in editable content of `host`, which line and
/// paragraph breaks need: unlike typed text, they don't fall back to the
/// host's first position.
pub fn selectionEditableIn(host_el: *Element, doc: *Document) bool {
    const range = doc._selection._range orelse return false;
    const abstract = range.asAbstractRange();
    const host = host_el.asNode();
    return isEditableIn(host, abstract.getStartContainer()) and isEditableIn(host, abstract.getEndContainer());
}

// Whether `node` is inside `host` and editable: the nearest contenteditable
// attribute of its element (or of its parent, for a text node) allows editing.
fn isEditableIn(host: *Node, node: *Node) bool {
    if (!host.contains(node)) {
        return false;
    }
    const element = node.is(Element) orelse node.parentElement() orelse return false;
    return element.isEditable();
}

pub fn acceptsEdit(el: *Element) bool {
    if (el.isDisabled()) {
        return false;
    }
    if (el.is(Element.Html.Input)) |input| {
        if (!input.readonlyApplies()) {
            return true;
        }
    }
    return !el.hasAttributeInterned("readonly");
}

// Caret movement a key's default action performs on `ctl`, if any. On a
// single-line <input> ArrowUp/ArrowDown go to the ends of the value, as in
// Chrome; on a <textarea> they would need line geometry, so they do nothing.
fn caretMove(key: KeyboardEvent.Key, ctl: anytype) ?@TypeOf(ctl.*).CaretMove {
    return switch (key) {
        .ArrowLeft => .backward,
        .ArrowRight => .forward,
        .Home => .line_start,
        .End => .line_end,
        .ArrowUp => if (@TypeOf(ctl) == *Element.Html.Input) .line_start else null,
        .ArrowDown => if (@TypeOf(ctl) == *Element.Html.Input) .line_end else null,
        else => null,
    };
}

// Ctrl+A
fn isSelectAll(keyboard_event: *KeyboardEvent, key: KeyboardEvent.Key) bool {
    if (!keyboard_event.getCtrlKey() or keyboard_event.getAltKey() or keyboard_event.getMetaKey() or keyboard_event.getShiftKey()) {
        return false;
    }
    return switch (key) {
        .standard => |s| return s.len == 1 and (s[0] == 'a' or s[0] == 'A'),
        else => false,
    };
}

const TargetRange = struct {
    start: *Node,
    start_offset: u32,
    end: *Node,
    end_offset: u32,

    fn caret(node: *Node, offset: u32) TargetRange {
        return .{ .start = node, .start_offset = offset, .end = node, .end_offset = offset };
    }

    fn around(node: *Node) TargetRange {
        const parent = node.parentNode().?;
        const index = parent.getChildIndex(node).?;
        return .{ .start = parent, .start_offset = index, .end = parent, .end_offset = index + 1 };
    }
};

// What text or a break typed into `host_el` replaces: the selection, or the
// host's first position, where insertAtSelection falls back to.
fn insertTarget(host_el: *Element, doc: *Document) TargetRange {
    if (selectionEditableIn(host_el, doc)) {
        const range = doc._selection._range.?.asAbstractRange();
        return .{
            .start = range.getStartContainer(),
            .start_offset = range.getStartOffset(),
            .end = range.getEndContainer(),
            .end_offset = range.getEndOffset(),
        };
    }
    const container, const offset = firstCaretPosition(host_el.asNode());
    return .caret(container, offset);
}

// What a delete in `host_el` removes, as Chrome reports it before the edit:
// the selection, the character, the <br> or image, or, when two lines join,
// from the end of the earlier one to the start of the later block. Nothing to
// delete gives the caret. Follows deleteAtSelection and deleteBeyondText
// without editing.
fn deleteTarget(frame: *Frame, host_el: *Element, forward: bool) TargetRange {
    const target = insertTarget(host_el, frame.document);
    if (target.start != target.end or target.start_offset != target.end_offset) {
        return target;
    }
    const host = host_el.asNode();
    const style_manager = &frame._style_manager;
    const container = target.start;
    const offset = target.start_offset;
    const root = lineRoot(style_manager, host, container);
    const found = if (forward)
        charAfter(style_manager, root, container, offset)
    else
        charBefore(style_manager, root, container, offset);
    switch (found) {
        .char => |c| {
            const text = c.text.asCData().asNode();
            return .{ .start = text, .start_offset = c.offset, .end = text, .end_offset = c.offset + c.len };
        },
        .edge, .unsupported => {},
    }

    const next = switch (neighbor(style_manager, host, container, offset, forward)) {
        .none => return target,
        .node => |n| n,
    };
    const node = next.node;
    if (node.is(Element)) |el| {
        if (style_manager.isBlockLevel(el)) {
            return if (el.getTag() == .hr) .around(node) else target;
        }
    }
    if (!next.crossed) {
        // a <br>, an image, a non-editable inline on the caret's line
        return .around(node);
    }
    if (forward) {
        const block = lineRoot(style_manager, host, node.parentNode().?);
        return .{ .start = container, .start_offset = offset, .end = block, .end_offset = 0 };
    }
    const block = lineRoot(style_manager, host, container);
    const start: TargetRange = if (node.is(Node.CData.Text)) |t|
        .caret(node, @intCast(t.asCData().getLength()))
    else
        .caret(node.parentNode().?, node.parentNode().?.getChildIndex(node).? + 1);
    return .{ .start = start.start, .start_offset = start.start_offset, .end = block, .end_offset = 0 };
}

// pre-edit events for a trusted key's default action, can cancel the edit
// (i.e. by returning false). `target_range` is what the edit replaces, for
// beforeinput's getTargetRanges().
fn allowEdit(frame: *Frame, target: *Element, before_data: ?[]const u8, text_data: ?[]const u8, input_type: []const u8, target_range: ?TargetRange) !bool {
    {
        var ranges: [1]*StaticRange = undefined;
        var target_ranges: []const *StaticRange = &.{};
        if (target_range) |r| {
            ranges[0] = try StaticRange.create(r.start, r.start_offset, r.end, r.end_offset, frame);
            target_ranges = &ranges;
        }
        const before = (try InputEvent.initTrusted(comptime .wrap("beforeinput"), .{
            .bubbles = true,
            .cancelable = true,
            .composed = true,
            .data = before_data,
            .inputType = input_type,
            .targetRanges = target_ranges,
        }, frame)).asEvent();
        if (try frame._event_manager.dispatchCancelable(target.asEventTarget(), before)) {
            return false;
        }
    }

    {
        const data = text_data orelse return true;
        const text_event = (try TextEvent.initTrusted("textInput", .{
            .bubbles = true,
            .cancelable = true,
            .view = frame.window,
            .data = data,
        }, frame)).asEvent();
        return !try frame._event_manager.dispatchCancelable(target.asEventTarget(), text_event);
    }
}

pub fn handleKeyup(frame: *Frame, target: *Node, event: *Event) !void {
    if (event.getIsTrusted() == false) {
        return;
    }
    const keyboard_event = event.is(KeyboardEvent) orelse return;
    const key = keyboard_event.getKey();

    if (key.isPrintable() == false or std.mem.eql(u8, key.asString(), " ") == false) {
        return;
    }
    const element = target.is(Element) orelse return;
    if (spaceActivates(element)) {
        // on keyup, for a trusted event and on specific element types, space
        // triggers a click-like event
        return dispatchKeyboardClick(frame, element);
    }
}

// keydown+enter or keyup+space trigger this syntthetic pointer event (under
// specific conditions, see handleKeydown and handleKeyup).
fn dispatchKeyboardClick(frame: *Frame, element: *Element) !void {
    const event = try PointerEvent.initTrusted("click", .{
        .bubbles = true,
        .cancelable = true,
        .composed = true,
        .pointerId = -1,
    }, frame);
    try frame._event_manager.dispatch(element.asEventTarget(), event.asEvent());
}

// Which elements act on which key, and at which step: a link follows Enter on
// the keydown, a button or a details' summary clicks on Enter's keypress
// (typeChar) and on Space's keyup, as do checkboxes and radios for Space.
fn enterFollowsLink(element: *Element) bool {
    const html_element = element.is(Element.Html) orelse return false;
    return html_element._type == .anchor and element.getAttributeInterned("href") != null;
}

fn clicksLikeButton(element: *Element) bool {
    const html_element = element.is(Element.Html) orelse return false;
    if (html_element._type == .button) {
        return true;
    }
    if (element.is(Element.Html.Input)) |input| {
        return switch (input._input_type) {
            .button, .submit, .reset, .image => true,
            else => false,
        };
    }
    return element.isMainSummary();
}

fn spaceActivates(element: *Element) bool {
    if (clicksLikeButton(element)) {
        return true;
    }
    const input = element.is(Element.Html.Input) orelse return false;
    return input._input_type == .checkbox or input._input_type == .radio;
}

// Sequential focus navigation: move `document.activeElement` to the next (Tab)
// or previous (Shift+Tab) focusable element, firing the usual blur/focus events
// via `Element.focus`. The order is fully determined by tabindex + document
// position, so no layout is needed:
//   1. elements with a positive tabindex, in ascending tabindex order;
//   2. then elements with tabindex 0 (or a natively-focusable default), in
//      document order.
// Ties within a group break on document order, and Tab wraps around at the ends.
// A focused element with a negative tabindex isn't a sequential stop; search
// from its position in document order instead of ranking its tabindex.
// https://html.spec.whatwg.org/multipage/interaction.html#sequential-focus-navigation
fn moveFocus(frame: *Frame, forward: bool) !void {
    const document = frame.document;
    const current = document._active_element;

    const raw_tab_index: i32 = blk: {
        const cur = current orelse break :blk 0;
        if (cur.focusTabIndex()) |tab_index| break :blk tab_index;
        const current_html = cur.is(Element.Html) orelse break :blk 0;
        break :blk current_html.getTabIndex();
    };
    const dom_order = raw_tab_index < 0;
    const current_tab_index = if (dom_order) 0 else raw_tab_index;

    // Single document-order pass tracking two candidates:
    //   edge   — the global first (forward) / last (backward) focusable element,
    //            used to wrap around when `current` is at an end, or as the
    //            landing spot when nothing is focused yet.
    //   chosen — the closest focusable element strictly past `current` in the
    //            travel direction.
    var edge: ?*Element = null;
    var edge_tab_index: i32 = 0;

    var chosen: ?*Element = null;
    var chosen_tab_index: i32 = 0;

    var tw = TreeWalker.Full.Elements.init(document.asNode(), .{});
    while (tw.next()) |candidate| {
        const candidate_tab_index = candidate.focusTabIndex() orelse continue;
        if (candidate_tab_index < 0) {
            continue;
        }

        const better_edge = edge == null or focusOrderBefore(candidate, candidate_tab_index, edge.?, edge_tab_index) == forward;

        // Equal ordering indices select document order, while keeping the
        // actual tabindex for the sequential wraparound edge above.
        const order_tab_index = if (dom_order) 0 else candidate_tab_index;

        const better_chosen = blk: {
            const cur = current orelse break :blk false;
            if (candidate == cur) {
                break :blk false;
            }
            const past = if (forward) focusOrderBefore(cur, current_tab_index, candidate, order_tab_index) else focusOrderBefore(candidate, order_tab_index, cur, current_tab_index);
            if (!past) {
                break :blk false;
            }
            break :blk chosen == null or focusOrderBefore(candidate, order_tab_index, chosen.?, chosen_tab_index) == forward;
        };

        if (!better_edge and !better_chosen) {
            continue;
        }

        if (!candidate.isFocusable(frame)) {
            continue;
        }

        if (better_edge) {
            edge = candidate;
            edge_tab_index = candidate_tab_index;
        }
        if (better_chosen) {
            chosen = candidate;
            chosen_tab_index = order_tab_index;
        }
    }

    const next = chosen orelse edge orelse return;
    try next.focus(frame);
}

// Orders two focusable elements by sequential focus navigation order: positive
// tabindex first (ascending), then tabindex 0, ties broken by document order.
fn focusOrderBefore(a: *Element, a_tab_index: i32, b: *Element, b_tab_index: i32) bool {
    if (a_tab_index == b_tab_index) {
        // Equal tabindex → document order: `a` precedes `b` when `b` follows `a`.
        const FOLLOWING: u16 = 0x04;
        return (a.asNode().compareDocumentPosition(b.asNode()) & FOLLOWING) != 0;
    }

    const group_a: u8 = if (a_tab_index > 0) 0 else 1;
    const group_b: u8 = if (b_tab_index > 0) 0 else 1;
    if (group_a != group_b) {
        return group_a < group_b;
    }

    return a_tab_index < b_tab_index;
}

/// Text input without a key press (IME, paste): beforeinput but no keypress.
pub fn insertText(frame: *Frame, v: []const u8) !void {
    const html_element = frame.document._active_element orelse return;

    if (html_element.is(Element.Html.Input)) |input| {
        _ = try applyEdit(frame, input, .{ .insert = v });
    } else if (html_element.is(Element.Html.TextArea)) |textarea| {
        _ = try applyEdit(frame, textarea, .{ .insert = v });
    } else if (html_element.isEditable()) {
        _ = try insertIntoEditingHost(frame, html_element, v);
    }
}

pub const Modifiers = struct {
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    meta: bool = false,
};

const testing = @import("../../testing.zig");

test "user_input: touchcancel is never cancelable" {
    const page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    var tc: js.TryCatch = undefined;
    tc.init(&ls.local);
    defer tc.deinit();

    const value = try ls.local.compileAndRun(
        \\const t = document.getElementById('hoverTarget');
        \\t.addEventListener('touchcancel', e => {
        \\  e.preventDefault();
        \\  window.result = !e.cancelable && !e.defaultPrevented;
        \\}, {passive: false});
        \\t;
    , null);
    const target = try ls.local.jsValueToZig(*Element, value);
    try touchStart(frame, target, .{ .x = 10, .y = 20 }, .{});
    try touchCancel(frame, .{});
    try testing.expect((try ls.local.compileAndRun("window.result === true", null)).isTrue());
}

test "user_input: dispatchTouchEvent a passive-only touchstart listener is not cancelable" {
    const page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    var tc: js.TryCatch = undefined;
    tc.init(&ls.local);
    defer tc.deinit();

    const value = try ls.local.compileAndRun(
        \\const t = document.getElementById('hoverTarget');
        \\t.addEventListener('touchstart', e => { window.result = !e.cancelable; }, {passive: true});
        \\t;
    , null);
    const target = try ls.local.jsValueToZig(*Element, value);
    _ = try dispatchTouchEvent(frame, target, .touchstart, .{ .x = 10, .y = 20 }, .{});
    try testing.expect((try ls.local.compileAndRun("window.result === true", null)).isTrue());
}

test "user_input: Home and End move the selection in an editing host" {
    const page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    var tc: js.TryCatch = undefined;
    tc.init(&ls.local);
    defer tc.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.innerHTML = '<div id="editor" contenteditable><p>one</p><p>two<br>ab<b>cd</b></p><p>last</p></div>';
        \\const editor = document.querySelector('#editor'), text = editor.children[1].childNodes[2];
        \\editor.focus();
        \\const s = getSelection();
        \\function at(text, offset) { return s.focusNode.data === text && s.focusOffset === offset }
        \\s.collapse(text, 1);
    , null);
    try testEditingKey(frame, .{ .key = "End", .shiftKey = true });
    try testing.expect((try ls.local.compileAndRun("at('cd', 2) && s.anchorNode === text && s.anchorOffset === 1", null)).isTrue());

    try testEditingKey(frame, .{ .key = "Home" });
    try testing.expect((try ls.local.compileAndRun("at('ab', 0) && s.isCollapsed", null)).isTrue());

    try testEditingKey(frame, .{ .key = "End", .ctrlKey = true });
    const ctrl_moves = builtin.os.tag != .macos;
    try testing.expect((try ls.local.compileAndRun(if (ctrl_moves) "at('last', 4)" else "at('ab', 0)", null)).isTrue());

    try testEditingKey(frame, .{ .key = "Home", .ctrlKey = true, .shiftKey = true });
    const expected = if (ctrl_moves) "at('one', 0) && s.anchorNode.data === 'last' && s.anchorOffset === 4" else "at('ab', 0) && s.isCollapsed";
    try testing.expect((try ls.local.compileAndRun(expected, null)).isTrue());

    _ = try ls.local.compileAndRun("s.collapse(text, 1); editor.addEventListener('keydown', e => e.preventDefault(), { once: true })", null);
    try testEditingKey(frame, .{ .key = "End" });
    try testing.expect((try ls.local.compileAndRun("at('ab', 1)", null)).isTrue());

    _ = try ls.local.compileAndRun(
        \\editor.style.whiteSpace = 'pre';
        \\text.data = '😀\nab\ncd';
        \\s.collapse(text, 4);
    , null);
    try testEditingKey(frame, .{ .key = "End" });
    try testing.expect((try ls.local.compileAndRun("s.focusNode === text && s.focusOffset === 5", null)).isTrue());
}

test "user_input: Home and End choose the correct paragraph for an existing selection" {
    const page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.innerHTML = '<div contenteditable><p>abc</p><p>def</p></div>';
        \\const editor = document.body.firstChild, s = getSelection();
        \\const first = editor.firstChild.firstChild, last = editor.lastChild.firstChild;
        \\function at(node, offset) { return s.isCollapsed && s.focusNode === node && s.focusOffset === offset; }
        \\editor.focus();
        \\s.setBaseAndExtent(first, 1, last, 2);
    , null);
    const mac = builtin.os.tag == .macos;
    try testEditingKey(frame, .{ .key = "Home" });
    try testing.expect((try ls.local.compileAndRun(if (mac) "at(first, 0)" else "at(last, 0)", null)).isTrue());

    _ = try ls.local.compileAndRun("s.setBaseAndExtent(last, 1, first, 2)", null);
    try testEditingKey(frame, .{ .key = "End" });
    try testing.expect((try ls.local.compileAndRun(if (mac) "at(last, 3)" else "at(first, 3)", null)).isTrue());

    // Shift keeps the opposite endpoint fixed instead of collapsing the range.
    _ = try ls.local.compileAndRun("s.setBaseAndExtent(last, 1, first, 2)", null);
    try testEditingKey(frame, .{ .key = "End", .shiftKey = true });
    const endpoints = if (mac)
        "s.anchorNode === last && s.anchorOffset === 3 && s.focusNode === first && s.focusOffset === 2"
    else
        "s.anchorNode === last && s.anchorOffset === 1 && s.focusNode === first && s.focusOffset === 3";
    try testing.expect((try ls.local.compileAndRun(endpoints, null)).isTrue());

    // A child index between paragraphs represents the start of the next one.
    // Leaving the anchor on the host would select the paragraph wrapper too.
    _ = try ls.local.compileAndRun("s.collapse(editor, 1)", null);
    try testEditingKey(frame, .{ .key = "End", .shiftKey = true });
    try testing.expect((try ls.local.compileAndRun(
        \\s.anchorNode === last && s.anchorOffset === 0 && s.focusNode === last && s.focusOffset === 3
    , null)).isTrue());

    _ = try ls.local.compileAndRun("s.collapse(editor, 2)", null);
    try testEditingKey(frame, .{ .key = "Home" });
    try testing.expect((try ls.local.compileAndRun("at(last, 0)", null)).isTrue());
}

test "user_input: End stops before a hard break at an inline boundary" {
    const page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.innerHTML = '<div contenteditable style="white-space:pre"></div>';
        \\const e = document.body.firstChild, s = getSelection();
        \\function reset(html) { e.innerHTML = html; e.focus(); }
        \\function at(node, offset) { return s.isCollapsed && s.focusNode === node && s.focusOffset === offset; }
        \\reset('<b>ab</b>\n<i>cd</i>');
        \\s.collapse(e.firstChild.firstChild, 1);
    , null);
    try testEditingKey(frame, .{ .key = "End" });
    try testing.expect((try ls.local.compileAndRun("at(e.firstChild.firstChild, 2)", null)).isTrue());

    _ = try ls.local.compileAndRun("reset('<b>ab</b><i></i><br>cd'); s.collapse(e, 2)", null);
    try testEditingKey(frame, .{ .key = "End" });
    try testing.expect((try ls.local.compileAndRun("at(e.firstChild.firstChild, 2)", null)).isTrue());

    _ = try ls.local.compileAndRun("reset('<b>ab</b><br><span contenteditable=false>lock</span>cd'); s.collapse(e, 2)", null);
    try testEditingKey(frame, .{ .key = "End" });
    try testing.expect((try ls.local.compileAndRun("at(e.firstChild.firstChild, 2)", null)).isTrue());

    if (builtin.os.tag != .macos) {
        _ = try ls.local.compileAndRun("reset('<b>ab</b>  <i hidden>lock</i>'); s.collapse(e.firstChild.firstChild, 1)", null);
        try testEditingKey(frame, .{ .key = "End", .ctrlKey = true });
        try testing.expect((try ls.local.compileAndRun("at(e.childNodes[1], 2)", null)).isTrue());
    }
}

fn testEditingKey(frame: *Frame, opts: KeyboardEvent.Options) !void {
    const keydown = try KeyboardEvent.initTrusted(comptime .wrap("keydown"), opts, frame);
    _ = try triggerKeyDown(frame, keydown, null);
}

test "user_input: Shift+click in an editing host extends the selection" {
    const page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    var tc: js.TryCatch = undefined;
    tc.init(&ls.local);
    defer tc.deinit();

    const value = try ls.local.compileAndRun(
        \\document.body.insertAdjacentHTML('afterbegin', '<div id="host" contenteditable><p id="one">abc</p><p id="two">defgh</p></div>');
        \\document.getElementById('host').focus();
        \\getSelection().collapse(document.getElementById('one').firstChild, 1);
        \\document.getElementById('two');
    , null);
    const target = try ls.local.jsValueToZig(*Element, value);
    try triggerClick(frame, target, .{ .shift = true });
    try testing.expect((try ls.local.compileAndRun(
        \\const s = getSelection();
        \\s.anchorNode.data === 'abc' && s.anchorOffset === 1 && s.focusNode.data === 'defgh' && s.focusOffset === 5
    , null)).isTrue());
}

test "user_input: a mouse press focuses without :focus-visible, except a text field; a key brings it back" {
    const page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    var tc: js.TryCatch = undefined;
    tc.init(&ls.local);
    defer tc.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.insertAdjacentHTML('afterbegin', '<button id="fv-b">b</button><input id="fv-t"><input id="fv-c" type="checkbox">');
        \\var fvb = document.getElementById('fv-b'), fvt = document.getElementById('fv-t'), fvc = document.getElementById('fv-c');
    , null);
    const button = frame.document.getElementById("fv-b").?;
    const text = frame.document.getElementById("fv-t").?;
    try triggerClick(frame, button, .{});
    try testing.expect((try ls.local.compileAndRun("document.activeElement === fvb && fvb.matches(':focus') && !fvb.matches(':focus-visible')", null)).isTrue());
    // A script focus after a mouse press doesn't show it either
    try testing.expect((try ls.local.compileAndRun("fvc.focus(); fvc.matches(':focus') && !fvc.matches(':focus-visible')", null)).isTrue());
    try triggerClick(frame, text, .{});
    try testing.expect((try ls.local.compileAndRun("fvt.matches(':focus-visible')", null)).isTrue());
    try triggerClick(frame, button, .{});
    try testEditingKey(frame, .{ .key = "c", .ctrlKey = true });
    try testing.expect((try ls.local.compileAndRun("!fvb.matches(':focus-visible')", null)).isTrue());
    try testEditingKey(frame, .{ .key = "Shift", .shiftKey = true });
    try testing.expect((try ls.local.compileAndRun("fvb.matches(':focus-visible') && !fvt.matches(':focus-visible')", null)).isTrue());
}

test "user_input: a mouse press that doesn't move focus leaves :focus-visible alone" {
    const page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    var tc: js.TryCatch = undefined;
    tc.init(&ls.local);
    defer tc.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.insertAdjacentHTML('afterbegin', '<style>#fv-b:focus-visible { outline-offset: 7px }</style><button id="fv-b">b</button><div id="fv-e">e</div><label id="fv-l" for="fv-c">l</label><input id="fv-c" type="checkbox"><label id="fv-hl" for="fv-h">h</label><input id="fv-h" type="checkbox" style="display: none"><select id="fv-s"><option>1</select><input id="fv-d" type="date">');
        \\var fvb = document.getElementById('fv-b'), fvc = document.getElementById('fv-c'), fvs = document.getElementById('fv-s'), fvd = document.getElementById('fv-d');
        \\function ring() { return document.activeElement === fvb && fvb.matches(':focus-visible') && getComputedStyle(fvb).outlineOffset === '7px'; }
    , null);
    const doc = frame.document;

    // nothing takes focus: a later script focus still shows it
    try triggerClick(frame, doc.getElementById("fv-e").?, .{});
    try testing.expect((try ls.local.compileAndRun("fvb.focus(); ring()", null)).isTrue());

    // already focused: matches() and the computed style both keep it
    try triggerClick(frame, doc.getElementById("fv-b").?, .{});
    try testing.expect((try ls.local.compileAndRun("ring()", null)).isTrue());

    // a label whose control can't take focus
    try triggerClick(frame, doc.getElementById("fv-hl").?, .{});
    try testing.expect((try ls.local.compileAndRun("fvb.focus(); ring()", null)).isTrue());

    // a script's label.click() isn't a mouse press, a user's is
    try testing.expect((try ls.local.compileAndRun("document.getElementById('fv-l').click(); fvc.matches(':focus-visible')", null)).isTrue());
    try triggerClick(frame, doc.getElementById("fv-l").?, .{});
    try testing.expect((try ls.local.compileAndRun("fvc.matches(':focus') && !fvc.matches(':focus-visible')", null)).isTrue());

    try triggerClick(frame, doc.getElementById("fv-s").?, .{});
    try testing.expect((try ls.local.compileAndRun("fvs.matches(':focus-visible')", null)).isTrue());
    try triggerClick(frame, doc.getElementById("fv-d").?, .{});
    try testing.expect((try ls.local.compileAndRun("fvd.matches(':focus-visible')", null)).isTrue());
}

test "user_input: dispatchTouchEvent a non-passive listener makes touchstart cancelable" {
    const page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    var tc: js.TryCatch = undefined;
    tc.init(&ls.local);
    defer tc.deinit();

    const value = try ls.local.compileAndRun(
        \\const t = document.getElementById('hoverTarget');
        \\t.addEventListener('touchstart', e => { window.result = e.cancelable; });
        \\t;
    , null);
    const target = try ls.local.jsValueToZig(*Element, value);
    _ = try dispatchTouchEvent(frame, target, .touchstart, .{ .x = 10, .y = 20 }, .{});
    try testing.expect((try ls.local.compileAndRun("window.result === true", null)).isTrue());
}

test "user_input: dispatchTouchEvent a closed-shadow touch target retargets to the host" {
    const page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    var tc: js.TryCatch = undefined;
    tc.init(&ls.local);
    defer tc.deinit();

    const value = try ls.local.compileAndRun(
        \\const host = document.createElement('div');
        \\document.body.appendChild(host);
        \\const root = host.attachShadow({mode: 'closed'});
        \\const inner = document.createElement('button');
        \\root.appendChild(inner);
        \\host.addEventListener('touchstart', e => {
        \\  window.eventTargetOK = e.target === host;
        \\  window.touchTargetOK = e.touches[0].target === host;
        \\});
        \\inner;
    , null);
    const target = try ls.local.jsValueToZig(*Element, value);
    _ = try dispatchTouchEvent(frame, target, .touchstart, .{ .x = 10, .y = 20 }, .{});
    const result = try ls.local.compileAndRun("window.eventTargetOK === true && window.touchTargetOK === true", null);
    try testing.expect(result.isTrue());
}

test "user_input: mouse hit testing skips inert flat-tree subtrees" {
    for ([_][]const u8{
        \\behind.innerHTML = '<button inert>Inert</button>';
        \\const target = behind.firstChild, inert = target;
        ,
        \\behind.innerHTML = '<div inert><button style="pointer-events:auto">Inert</button></div>';
        \\const inert = behind.firstChild, target = inert.firstChild;
        ,
        \\behind.innerHTML = '<div inert></div>';
        \\const inert = behind.firstChild;
        \\const shadow = inert.attachShadow({mode:'closed'});
        \\shadow.innerHTML = '<button>Inert</button>';
        \\const target = shadow.firstChild;
        ,
        \\behind.innerHTML = '<div><button>Slotted</button></div>';
        \\const host = behind.firstChild, target = host.firstChild;
        \\host.style.pointerEvents = 'none';
        \\const shadow = host.attachShadow({mode:'open'});
        \\shadow.innerHTML = '<slot inert></slot>';
        \\const inert = shadow.firstChild;
        ,
    }) |setup| {
        const page = try testing.pageTest("mcp_actions.html", .{});
        defer page.close();
        const frame = page.frame().?;
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.compileAndRun(
            \\document.body.innerHTML = '<div id="behind" tabindex="0" style="width:400px;height:400px"></div>';
            \\const behind = document.getElementById('behind');
        , null);
        _ = try ls.local.compileAndRun(setup, null);
        const target = try ls.local.jsValueToZig(*Element, try ls.local.compileAndRun(
            \\target.style.cssText = 'width:80px;height:20px;pointer-events:auto';
            \\window.events = [];
            \\for (const type of ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click']) {
            \\  behind.addEventListener(type, e => events.push({type, target:e.composedPath()[0], trusted:e.isTrusted}));
            \\}
            \\window.inertEvents = 0;
            \\for (const type of ['pointerover', 'mouseover', 'pointermove', 'mousemove', 'pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click', 'focus']) {
            \\  target.addEventListener(type, () => inertEvents++);
            \\}
            \\target;
        , null));
        const behind = frame.document.getElementById("behind").?;
        const rect = target.boundingClientRectValues(frame);
        const x = rect.x + 1;
        const y = rect.y + 1;
        try testing.expect((try frame.document.hitTest(x, y, frame)) == behind);
        try testing.expect((try frame.document.hitTestVertical(y, frame)) == behind);
        try triggerMouseMove(frame, x, y, .{});
        try triggerMousePress(frame, x, y, mouse_button.main, 1, .{});
        try triggerMouseRelease(frame, x, y, mouse_button.main, 1, .{});
        try testing.expect((try ls.local.compileAndRun(
            \\inertEvents === 0 && document.activeElement === behind &&
            \\events.map(e => e.type).join(',') === 'pointerdown,mousedown,pointerup,mouseup,click' &&
            \\events.every(e => e.target === behind && e.trusted)
        , null)).isTrue());

        // Removing inert restores hit testing without changing layout.
        _ = try ls.local.compileAndRun("inert.inert = false; events.length = 0", null);
        try testing.expect((try mouseHitTest(frame, x, y)).target == target);
        try triggerMousePress(frame, x, y, mouse_button.main, 1, .{});
        try triggerMouseRelease(frame, x, y, mouse_button.main, 1, .{});
        try testing.expect((try ls.local.compileAndRun(
            \\events.map(e => e.type).join(',') === 'pointerdown,mousedown,pointerup,mouseup,click' &&
            \\events.every(e => e.trusted) && inertEvents > 0
        , null)).isTrue());
    }
}

test "user_input: inert roots are excluded from mouse fallback and iframe descent" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const main = page.frame().?;
    const child = main.child_frames.items[0];
    const iframe = child.iframe.?.asElement();
    const rect = iframe.boundingClientRectValues(main);
    const x = rect.x + 1;
    const y = rect.y + 1;

    // An inert iframe must not allow input into its document.
    try iframe.setAttributeSafe(comptime .wrap("inert"), .wrap(""), main);
    const excluded = try mouseHitTest(main, x, y);
    try testing.expect(excluded.frame == main);
    try testing.expect(excluded.target == main.document.getBody().?.asElement());
    try iframe.removeAttribute(comptime .wrap("inert"), main);

    // A non-inert iframe can contain an inert root. No root fallback may
    // resurrect it, including at blank points beyond the root's faux box.
    const root = child.document.getDocumentElement().?;
    try root.setAttributeSafe(comptime .wrap("inert"), .wrap(""), child);
    const hit = try mouseHitTest(main, x, y);
    try testing.expect(hit.frame == child);
    try testing.expect(hit.target == null);
    try testing.expect((try documentHit(child, 299, 299, 300, 300)) == null);
    try triggerMousePress(main, x, y, mouse_button.main, 1, .{});
    try testing.expect(main.page.input_pointer.down_target == null);
    try testing.expect(main.document._active_element == null);
    try testing.expect(child.document._active_element == null);

    try root.removeAttribute(comptime .wrap("inert"), child);
    try testing.expect((try mouseHitTest(main, x, y)).target != null);
    try testing.expect((try documentHit(child, 299, 299, 300, 300)) == root);
}

test "user_input: mouse hit testing descends nested iframe viewports" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const main = page.frame().?;
    const child = main.child_frames.items[0];
    const nested = child.child_frames.items[0];
    const target = nested.document.getElementById("inner").?;
    const rect = target.boundingClientRectValues(nested);
    const child_rect = child.iframe.?.asElement().boundingClientRectValues(main);
    const nested_rect = nested.iframe.?.asElement().boundingClientRectValues(child);
    const x = rect.x + nested_rect.x + child_rect.x + 1;
    const y = rect.y + nested_rect.y + child_rect.y + 1;

    // The DOM API intentionally returns the iframe in the calling document.
    try testing.expect((try main.document.hitTest(x, y, main)) == child.iframe.?.asElement());
    var ls: js.Local.Scope = undefined;
    nested.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\window.events = [];
        \\const target = document.getElementById('inner');
        \\for (const type of ['pointerover', 'mouseover', 'pointermove', 'mousemove', 'pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click']) {
        \\  target.addEventListener(type, e => events.push({type, x:e.clientX, y:e.clientY, trusted:e.isTrusted}));
        \\}
    , null);
    try triggerMouseMove(main, x, y, .{});
    try triggerMousePress(main, x, y, mouse_button.main, 1, .{});
    try triggerMouseRelease(main, x, y, mouse_button.main, 1, .{});
    try testing.expect(focusedFrame(main) == nested);
    try insertText(focusedFrame(main), "typed");
    try testing.expect((try ls.local.compileAndRun(
        \\target.value === 'typed' &&
        \\events.map(e => e.type).join(',') === 'pointerover,mouseover,pointermove,mousemove,pointerdown,mousedown,pointerup,mouseup,click' &&
        \\events.every(e => e.trusted && e.x === target.getBoundingClientRect().x + 1 && e.y === target.getBoundingClientRect().y + 1)
    , null)).isTrue());
}

test "user_input: an iframe's border is its own, and offsets what's inside" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const main = page.frame().?;
    const child = main.child_frames.items[0];
    const iframe = child.iframe.?.asElement();
    try iframe.setAttributeSafe(comptime .wrap("style"), .wrap("width: 300px; height: 300px; border: 6px solid"), main);
    const middle = child.document.getElementById("middle").?;
    const rect = iframe.boundingClientRectValues(main);
    const inner = middle.boundingClientRectValues(child);

    const on_border = try mouseHitTest(main, rect.x + 5, rect.y + 5);
    try testing.expect(on_border.frame == main);
    try testing.expect(on_border.target == iframe);

    const inside = try mouseHitTest(main, rect.x + 6 + inner.x + 1, rect.y + 6 + inner.y + 1);
    try testing.expect(inside.frame == child);
    try testing.expect(inside.target == middle);
    try testing.expectEqual(inner.x + 1, inside.x);
    try testing.expectEqual(inner.y + 1, inside.y);

    const point = pointInFrame(child, main, inner.x, inner.y);
    try testing.expectEqual(rect.x + 6 + inner.x, point.x);
    try testing.expectEqual(rect.y + 6 + inner.y, point.y);
}

test "user_input: mouse release in another document does not click" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const main = page.frame().?;
    const child = main.child_frames.items[0];
    const nested = child.child_frames.items[0];
    const inner = nested.document.getElementById("inner").?;
    const outer = main.document.getElementById("outer").?;
    const inner_rect = inner.boundingClientRectValues(nested);
    const child_rect = child.iframe.?.asElement().boundingClientRectValues(main);
    const nested_rect = nested.iframe.?.asElement().boundingClientRectValues(child);
    const outer_rect = outer.boundingClientRectValues(main);
    var ls: js.Local.Scope = undefined;
    main.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun("window.clicks = 0; document.addEventListener('click', () => clicks++);", null);
    try triggerMousePress(main, inner_rect.x + nested_rect.x + child_rect.x + 1, inner_rect.y + nested_rect.y + child_rect.y + 1, mouse_button.main, 1, .{});
    try testing.expect(main.page.input_pointer.down_target == inner);
    try triggerMouseRelease(main, outer_rect.x + 1, outer_rect.y + 1, mouse_button.main, 1, .{});
    try testing.expect((try ls.local.compileAndRun("clicks === 0", null)).isTrue());
    try testing.expectEqual(0, main.page.input_pointer.held);
    try testing.expect(main.page.input_pointer.down_target == null);
}

test "user_input: a blank viewport point hovers the root; only leaving the viewport leaves the document" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const main = page.frame().?;
    const outer = main.document.getElementById("outer").?;
    const rect = outer.boundingClientRectValues(main);
    const viewport = main.page.getViewport();
    const blank_y: f64 = @floatFromInt(viewport.height - 1);
    try testing.expect((try main.document.hitTest(1, blank_y, main)) == null);

    var ls: js.Local.Scope = undefined;
    main.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\window.events = [];
        \\for (const type of ['mouseover', 'mouseout', 'mouseleave', 'mousedown', 'click']) {
        \\  document.documentElement.addEventListener(type, e => events.push(`${type}:${e.target.tagName}`));
        \\}
    , null);
    try triggerMouseMove(main, rect.x + 1, rect.y + 1, .{});
    _ = try ls.local.compileAndRun("events = []", null);

    try triggerMouseMove(main, 1, blank_y, .{});
    try testing.expect(main.page.input_hover_target == main.document.getDocumentElement().?);
    try triggerMousePress(main, 1, blank_y, mouse_button.main, 1, .{});
    try triggerMouseRelease(main, 1, blank_y, mouse_button.main, 1, .{});
    try testing.expect((try ls.local.compileAndRun(
        \\events.join(',') === 'mouseout:INPUT,mouseover:HTML,mousedown:HTML,click:HTML'
    , null)).isTrue());

    _ = try ls.local.compileAndRun("events = []", null);
    try triggerMouseMove(main, 1, blank_y + 10, .{});
    try testing.expect(main.page.input_hover_target == null);
    try testing.expect((try ls.local.compileAndRun("events.join(',') === 'mouseout:HTML,mouseleave:HTML'", null)).isTrue());
}

test "user_input: removing hit iframe in pointerdown stops its mouse sequence" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const main = page.frame().?;
    const child = main.child_frames.items[0];
    const target = child.document.getElementById("middle").?;
    const rect = target.boundingClientRectValues(child);
    const iframe_rect = child.iframe.?.asElement().boundingClientRectValues(main);
    var ls: js.Local.Scope = undefined;
    main.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\window.events = [];
        \\const childInput = document.getElementById('child').contentDocument.getElementById('middle');
        \\childInput.addEventListener('pointerdown', e => { e.preventDefault(); events.push('pointerdown'); document.getElementById('child').remove(); });
        \\for (const type of ['mousedown', 'focus', 'mouseup', 'click']) childInput.addEventListener(type, () => events.push(type));
    , null);
    try testing.expect((try main.document.hitTest(rect.x + iframe_rect.x + 1, rect.y + iframe_rect.y + 1, main)) == child.iframe.?.asElement());
    try triggerMousePress(main, rect.x + iframe_rect.x + 1, rect.y + iframe_rect.y + 1, mouse_button.main, 1, .{});
    try testing.expect((try ls.local.compileAndRun("events.join(',') === 'pointerdown'", null)).isTrue());
    try testing.expect(child.window._closed);
    try testing.expect(main.page.input_pointer.down_target == null);
    try testing.expectEqual(0, main.page.input_pointer.held);
    try testing.expect(!main.page.input_pointer.mousedown_suppressed);
}

test "user_input: an excluded child document root is not a mouse target" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const main = page.frame().?;
    const child = main.child_frames.items[0];
    const iframe = child.iframe.?.asElement();
    const rect = iframe.boundingClientRectValues(main);
    const x = rect.x + 1;
    const y = rect.y + 1;

    const root = child.document.getDocumentElement().?;

    var main_ls: js.Local.Scope = undefined;
    main.js.localScope(&main_ls);
    defer main_ls.deinit();
    _ = try main_ls.local.compileAndRun(
        \\window.parentEvents = [];
        \\for (const type of ['pointermove', 'mousemove', 'pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click', 'wheel']) {
        \\  document.addEventListener(type, () => parentEvents.push(type), true);
        \\}
    , null);

    var child_ls: js.Local.Scope = undefined;
    child.js.localScope(&child_ls);
    defer child_ls.deinit();
    _ = try child_ls.local.compileAndRun(
        \\window.events = [];
        \\for (const type of ['pointerover', 'mouseover', 'pointermove', 'mousemove', 'pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click', 'wheel']) {
        \\  document.addEventListener(type, () => events.push(type), true);
        \\}
    , null);

    for ([_][]const u8{ "display: none", "pointer-events: none" }) |style| {
        try root.setStyle(style, child);
        try testing.expect((try main.document.hitTest(x, y, main)) == iframe);
        try testing.expect((try child.document.hitTest(1, 1, child)) == null);

        try triggerMouseMove(main, x, y, .{});
        try triggerMousePress(main, x, y, mouse_button.main, 1, .{});
        try triggerMouseRelease(main, x, y, mouse_button.main, 1, .{});
        try triggerMouseWheel(main, x, y, 0, 10, .{});
        try testing.expect((try child_ls.local.compileAndRun("events.length === 0", null)).isTrue());
        try testing.expect((try main_ls.local.compileAndRun("parentEvents.length === 0", null)).isTrue());
        try root.setStyle("", child);
    }
}

test "user_input: mouse hit testing still enters a blank child document" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const main = page.frame().?;
    const child = main.child_frames.items[0];
    const iframe = child.iframe.?;
    const rect = iframe.asElement().boundingClientRectValues(main);
    const x = rect.x + 1;
    const y = rect.y + 1;
    const edge_hit = try mouseHitTest(main, rect.x + iframe.asElement().getClientWidth(main), y);
    try testing.expect(edge_hit.frame == main);
    try testing.expect(edge_hit.target == iframe.asElement());

    var ls: js.Local.Scope = undefined;
    child.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun("document.documentElement.replaceChildren()", null);

    const hit = try mouseHitTest(main, x, y);
    try testing.expect((try main.document.hitTest(x, y, main)) == iframe.asElement());
    try testing.expect((try child.document.hitTest(1, 1, child)) == null);
    try testing.expect(hit.frame == child);
    try testing.expect(hit.target == child.document.getDocumentElement().?);

    _ = try ls.local.compileAndRun(
        \\window.events = [];
        \\for (const type of ['pointerover', 'mouseover', 'pointermove', 'mousemove', 'pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click']) {
        \\  document.addEventListener(type, e => events.push({type, target: e.target.tagName, x: e.clientX, y: e.clientY}), true);
        \\}
    , null);

    try triggerMouseMove(main, x, y, .{});
    try triggerMousePress(main, x, y, mouse_button.main, 1, .{});
    try triggerMouseRelease(main, x, y, mouse_button.main, 1, .{});
    try testing.expect((try ls.local.compileAndRun(
        \\events.map(e => e.type).join(',') === 'pointerover,mouseover,pointermove,mousemove,pointerdown,mousedown,pointerup,mouseup,click' &&
        \\events.every(e => e.target === 'HTML' && e.x === 1 && e.y === 1)
    , null)).isTrue());
}

test "user_input: excluded child roots clear hover without releasing held buttons" {
    for ([_][]const u8{ "display: none", "pointer-events: none" }) |style| {
        for ([_]bool{ false, true }) |from_child| {
            const page = try testing.pageTest("input_mouse_frames.html", .{});
            defer page.close();
            const main = page.frame().?;
            const child = main.child_frames.items[0];
            const owner = if (from_child) child else main;
            const target = owner.document.getElementById(if (from_child) "middle" else "outer").?;
            const rect = target.boundingClientRectValues(owner);
            const iframe_rect = child.iframe.?.asElement().boundingClientRectValues(main);
            const x = rect.x + (if (from_child) iframe_rect.x else @as(f64, 0)) + 1;
            const y = rect.y + (if (from_child) iframe_rect.y else @as(f64, 0)) + 1;
            var ls: js.Local.Scope = undefined;
            owner.js.localScope(&ls);
            defer ls.deinit();
            _ = try ls.local.compileAndRun(
                \\window.events = [];
                \\const target = document.getElementById(window.parent === window ? 'outer' : 'middle');
                \\for (const type of ['pointerover', 'mouseover', 'pointerenter', 'mouseenter', 'pointerout', 'mouseout', 'pointerleave', 'mouseleave']) {
                \\  target.addEventListener(type, e => events.push({type, buttons:e.buttons, related:e.relatedTarget, trusted:e.isTrusted}));
                \\}
            , null);
            try triggerMouseMove(main, x, y, .{});
            try triggerMousePress(main, x, y, mouse_button.main, 1, .{});
            try testing.expect(main.page.input_hover_target == target);
            const root = child.document.getDocumentElement().?;
            try root.setStyle(style, child);
            try testing.expect((try child.document.hitTest(1, 1, child)) == null);
            try triggerMouseMove(main, iframe_rect.x + 1, iframe_rect.y + 1, .{});
            try testing.expect(main.page.input_hover_target == null);
            try testing.expectEqual(1, main.page.input_pointer.held);
            try testing.expect(main.page.input_pointer.down_target == target);
            try root.setStyle("", child);
            try triggerMouseMove(main, x, y, .{});
            try testing.expect(main.page.input_hover_target == target);
            try testing.expect((try ls.local.compileAndRun(
                \\events.map(e => e.type).join(',') === 'pointerover,mouseover,pointerenter,mouseenter,pointerout,mouseout,pointerleave,mouseleave,pointerover,mouseover,pointerenter,mouseenter' &&
                \\events.every(e => e.related === null && e.trusted) &&
                \\events.slice(0,4).every(e => e.buttons === 0) && events.slice(4).every(e => e.buttons === 1)
            , null)).isTrue());
            try triggerMouseRelease(main, x, y, mouse_button.main, 1, .{});
            try testing.expectEqual(0, main.page.input_pointer.held);
            try testing.expect(main.page.input_pointer.down_target == null);
        }
    }
}

test "user_input: removing a pressed iframe between messages clears pointer state" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const main = page.frame().?;
    const child = main.child_frames.items[0];
    const target = child.document.getElementById("middle").?;
    const outer = main.document.getElementById("outer").?;
    const target_rect = target.boundingClientRectValues(child);
    const iframe_rect = child.iframe.?.asElement().boundingClientRectValues(main);
    const outer_rect = outer.boundingClientRectValues(main);

    var main_ls: js.Local.Scope = undefined;
    main.js.localScope(&main_ls);
    defer main_ls.deinit();
    _ = try main_ls.local.compileAndRun(
        \\window.events = [];
        \\const outer = document.getElementById('outer');
        \\for (const type of ['mousedown', 'mouseup', 'click']) {
        \\  outer.addEventListener(type, () => events.push(type));
        \\}
    , null);

    {
        var child_ls: js.Local.Scope = undefined;
        child.js.localScope(&child_ls);
        defer child_ls.deinit();
        _ = try child_ls.local.compileAndRun(
            \\document.getElementById('middle').addEventListener('pointerdown', e => e.preventDefault());
        , null);
    }

    try triggerMousePress(main, target_rect.x + iframe_rect.x + 1, target_rect.y + iframe_rect.y + 1, mouse_button.main, 1, .{});
    try testing.expect(main.page.input_pointer.down_target == target);
    try testing.expectEqual(@as(u16, 1), main.page.input_pointer.held);
    try testing.expect(main.page.input_pointer.mousedown_suppressed);

    // Detach only after press returns so the later release exercises stored state.
    _ = try main_ls.local.compileAndRun("document.getElementById('child').remove()", null);
    try testing.expect(child.window._closed);
    try testing.expect(main.page.input_pointer.down_target == null);
    try testing.expectEqual(@as(u16, 0), main.page.input_pointer.held);
    try testing.expect(!main.page.input_pointer.mousedown_suppressed);

    try triggerMouseRelease(main, outer_rect.x + 1, outer_rect.y + 1, mouse_button.main, 1, .{});
    try testing.expect((try main_ls.local.compileAndRun("events.join(',') === 'mouseup'", null)).isTrue());

    // A stale suppression flag would drop this new gesture's mousedown.
    try triggerMousePress(main, outer_rect.x + 1, outer_rect.y + 1, mouse_button.main, 1, .{});
    try triggerMouseRelease(main, outer_rect.x + 1, outer_rect.y + 1, mouse_button.main, 1, .{});
    try testing.expect((try main_ls.local.compileAndRun("events.join(',') === 'mouseup,mousedown,mouseup,click'", null)).isTrue());
    try testing.expect(main.page.input_pointer.down_target == null);
    try testing.expectEqual(@as(u16, 0), main.page.input_pointer.held);
    try testing.expect(!main.page.input_pointer.mousedown_suppressed);
}

test "user_input: wheel listener removing its iframe prevents the scroll default action" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const main = page.frame().?;
    const child = main.child_frames.items[0];

    var main_ls: js.Local.Scope = undefined;
    main.js.localScope(&main_ls);
    defer main_ls.deinit();
    _ = try main_ls.local.compileAndRun(
        \\window.parentWheels = 0;
        \\window.wheelEvents = 0;
        \\document.addEventListener('wheel', () => parentWheels++, true);
    , null);

    {
        var child_ls: js.Local.Scope = undefined;
        child.js.localScope(&child_ls);
        defer child_ls.deinit();
        _ = try child_ls.local.compileAndRun(
            \\const box = document.createElement('div');
            \\box.id = 'wheelBox';
            \\box.setAttribute('style', 'width:80px;height:10px;overflow:auto');
            \\const content = document.createElement('div');
            \\content.setAttribute('style', 'height:100px');
            \\box.appendChild(content);
            \\document.body.appendChild(box);
            \\box.addEventListener('wheel', () => {
            \\  parent.wheelEvents++;
            \\  parent.document.getElementById('child').remove();
            \\});
        , null);
    }

    const box = child.document.getElementById("wheelBox").?;
    const box_rect = box.boundingClientRectValues(child);
    const iframe_rect = child.iframe.?.asElement().boundingClientRectValues(main);
    const x = box_rect.x + iframe_rect.x + 1;
    const y = box_rect.y + iframe_rect.y + 1;
    try testing.expect(box.getScrollHeight(child) > box.getClientHeight(child));
    try testing.expectEqual(@as(u32, 0), box.getScrollTop(child));
    const child_hit = (try child.document.hitTest(box_rect.x + 1, box_rect.y + 1, child)).?;
    try testing.expect(box.asNode().contains(child_hit.asNode()));

    try triggerMouseWheel(main, x, y, 0, 20, .{});

    try testing.expect(child.window._closed);
    try testing.expect((try main_ls.local.compileAndRun("wheelEvents === 1 && parentWheels === 0 && window.scrollY === 0", null)).isTrue());
    const scroll: Element.ScrollPosition = main.page_group.element_scroll_positions.get(box) orelse .{};
    try testing.expectEqual(@as(u32, 0), scroll.y);
}

test "user_input: mouse hover transitions cross nested iframe documents" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const main = page.frame().?;
    const child = main.child_frames.items[0];
    const nested = child.child_frames.items[0];

    const outer = main.document.getElementById("outer").?;
    const child_iframe = child.iframe.?.asElement();
    const middle = child.document.getElementById("middle").?;
    const nested_iframe = nested.iframe.?.asElement();
    const inner = nested.document.getElementById("inner").?;
    const outer_rect = outer.boundingClientRectValues(main);
    const child_rect = child_iframe.boundingClientRectValues(main);
    const middle_rect = middle.boundingClientRectValues(child);
    const nested_rect = nested_iframe.boundingClientRectValues(child);
    const inner_rect = inner.boundingClientRectValues(nested);

    var main_ls: js.Local.Scope = undefined;
    main.js.localScope(&main_ls);
    defer main_ls.deinit();
    _ = try main_ls.local.compileAndRun(
        \\window.events = [];
        \\const watch = (where, el) => {
        \\  for (const type of ['pointerout', 'pointerleave', 'pointerover', 'pointerenter', 'mouseout', 'mouseleave', 'mouseover', 'mouseenter']) {
        \\    el.addEventListener(type, e => events.push({where, type, related: e.relatedTarget?.id || null, x: e.clientX, y: e.clientY}));
        \\  }
        \\};
        \\const child = document.getElementById('child');
        \\const middle = child.contentDocument.getElementById('middle');
        \\const nested = child.contentDocument.getElementById('nested');
        \\const inner = nested.contentDocument.getElementById('inner');
        \\watch('outer', document.getElementById('outer'));
        \\watch('child', child);
    , null);

    var child_ls: js.Local.Scope = undefined;
    child.js.localScope(&child_ls);
    defer child_ls.deinit();
    _ = try child_ls.local.compileAndRun(
        \\const watch = (where, el) => {
        \\  for (const type of ['pointerout', 'pointerleave', 'pointerover', 'pointerenter', 'mouseout', 'mouseleave', 'mouseover', 'mouseenter']) {
        \\    el.addEventListener(type, e => parent.events.push({where, type, related: e.relatedTarget?.id || null, x: e.clientX, y: e.clientY}));
        \\  }
        \\};
        \\watch('middle', document.getElementById('middle'));
        \\watch('nested', document.getElementById('nested'));
    , null);

    var nested_ls: js.Local.Scope = undefined;
    nested.js.localScope(&nested_ls);
    defer nested_ls.deinit();
    _ = try nested_ls.local.compileAndRun(
        \\const watch = (where, el) => {
        \\  for (const type of ['pointerout', 'pointerleave', 'pointerover', 'pointerenter', 'mouseout', 'mouseleave', 'mouseover', 'mouseenter']) {
        \\    el.addEventListener(type, e => parent.parent.events.push({where, type, related: e.relatedTarget?.id || null, x: e.clientX, y: e.clientY}));
        \\  }
        \\};
        \\watch('inner', document.getElementById('inner'));
    , null);

    // Start on the top-level input, then enter the child input.
    try triggerMouseMove(main, outer_rect.x + 1, outer_rect.y + 1, .{});
    _ = try main_ls.local.compileAndRun("events = []", null);
    try triggerMouseMove(main, child_rect.x + middle_rect.x + 1, child_rect.y + middle_rect.y + 1, .{});
    try testing.expect((try main_ls.local.compileAndRun(
        \\events.map(e => `${e.where}:${e.type}`).join(',') ===
        \\'outer:pointerout,outer:mouseout,outer:pointerleave,outer:mouseleave,' +
        \\'child:pointerover,child:mouseover,child:pointerenter,child:mouseenter,' +
        \\'middle:pointerover,middle:mouseover,middle:pointerenter,middle:mouseenter' &&
        \\events.find(e => e.where === 'outer' && e.type === 'pointerout').related === 'child' &&
        \\events.find(e => e.where === 'child' && e.type === 'pointerover').related === 'outer' &&
        \\events.find(e => e.where === 'middle' && e.type === 'pointerover').related === null &&
        \\events.find(e => e.where === 'outer' && e.type === 'pointerout').x === child.getBoundingClientRect().x + middle.getBoundingClientRect().x + 1 &&
        \\events.find(e => e.where === 'child' && e.type === 'pointerover').x === child.getBoundingClientRect().x + middle.getBoundingClientRect().x + 1 &&
        \\events.find(e => e.where === 'middle' && e.type === 'pointerover').x === middle.getBoundingClientRect().x + 1 &&
        \\events.find(e => e.where === 'middle' && e.type === 'pointerover').y === middle.getBoundingClientRect().y + 1
    , null)).isTrue());

    // Enter the nested frame from its parent document.
    _ = try main_ls.local.compileAndRun("events = []", null);
    const nested_x = child_rect.x + nested_rect.x + inner_rect.x + 1;
    const nested_y = child_rect.y + nested_rect.y + inner_rect.y + 1;
    try triggerMouseMove(main, nested_x, nested_y, .{});
    try testing.expect((try main_ls.local.compileAndRun(
        \\events.map(e => `${e.where}:${e.type}`).join(',') ===
        \\'middle:pointerout,middle:mouseout,middle:pointerleave,middle:mouseleave,' +
        \\'nested:pointerover,nested:mouseover,nested:pointerenter,nested:mouseenter,' +
        \\'inner:pointerover,inner:mouseover,inner:pointerenter,inner:mouseenter' &&
        \\events.find(e => e.where === 'middle' && e.type === 'pointerout').related === 'nested' &&
        \\events.find(e => e.where === 'nested' && e.type === 'pointerover').related === 'middle' &&
        \\events.find(e => e.where === 'inner' && e.type === 'pointerover').related === null &&
        \\events.find(e => e.where === 'middle' && e.type === 'pointerout').x === nested.getBoundingClientRect().x + inner.getBoundingClientRect().x + 1 &&
        \\events.find(e => e.where === 'nested' && e.type === 'pointerover').x === nested.getBoundingClientRect().x + inner.getBoundingClientRect().x + 1 &&
        \\events.find(e => e.where === 'inner' && e.type === 'pointerover').x === inner.getBoundingClientRect().x + 1 &&
        \\events.find(e => e.where === 'inner' && e.type === 'pointerover').y === inner.getBoundingClientRect().y + 1
    , null)).isTrue());

    // Leaving the nested frame keeps relatedTarget local to the child document.
    _ = try main_ls.local.compileAndRun("events = []", null);
    try triggerMouseMove(main, child_rect.x + middle_rect.x + 1, child_rect.y + middle_rect.y + 1, .{});
    try testing.expect((try main_ls.local.compileAndRun(
        \\events.map(e => `${e.where}:${e.type}`).join(',') ===
        \\'inner:pointerout,inner:mouseout,inner:pointerleave,inner:mouseleave,' +
        \\'nested:pointerout,nested:mouseout,nested:pointerleave,nested:mouseleave,' +
        \\'middle:pointerover,middle:mouseover,middle:pointerenter,middle:mouseenter' &&
        \\events.find(e => e.where === 'inner' && e.type === 'pointerout').related === null &&
        \\events.find(e => e.where === 'nested' && e.type === 'pointerout').related === 'middle' &&
        \\events.find(e => e.where === 'middle' && e.type === 'pointerover').related === 'nested' &&
        \\events.find(e => e.where === 'middle' && e.type === 'pointerover').x === middle.getBoundingClientRect().x + 1
    , null)).isTrue());

    // Leave the child frame for the top-level input.
    _ = try main_ls.local.compileAndRun("events = []", null);
    try triggerMouseMove(main, outer_rect.x + 1, outer_rect.y + 1, .{});
    try testing.expect((try main_ls.local.compileAndRun(
        \\events.map(e => `${e.where}:${e.type}`).join(',') ===
        \\'middle:pointerout,middle:mouseout,middle:pointerleave,middle:mouseleave,' +
        \\'child:pointerout,child:mouseout,child:pointerleave,child:mouseleave,' +
        \\'outer:pointerover,outer:mouseover,outer:pointerenter,outer:mouseenter' &&
        \\events.find(e => e.where === 'middle' && e.type === 'pointerout').related === null &&
        \\events.find(e => e.where === 'child' && e.type === 'pointerout').related === 'outer' &&
        \\events.find(e => e.where === 'outer' && e.type === 'pointerover').related === 'child' &&
        \\events.find(e => e.where === 'outer' && e.type === 'pointerover').x === document.getElementById('outer').getBoundingClientRect().x + 1 &&
        \\events.find(e => e.where === 'outer' && e.type === 'pointerover').y === document.getElementById('outer').getBoundingClientRect().y + 1
    , null)).isTrue());
}

test "user_input: mouse blank iframe takes document focus" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const main = page.frame().?;
    const child = main.child_frames.items[0];
    const outer = main.document.getElementById("outer").?;
    var ls: js.Local.Scope = undefined;
    child.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun("document.body.replaceChildren();", null);
    try outer.focus(main);
    const rect = child.iframe.?.asElement().boundingClientRectValues(main);
    try triggerMousePress(main, rect.x + 1, rect.y + 1, mouse_button.main, 1, .{});
    try triggerMouseRelease(main, rect.x + 1, rect.y + 1, mouse_button.main, 1, .{});
    try testing.expect(main.document._active_element == child.iframe.?.asElement());
    try testing.expect(focusedFrame(main) == child);
    try insertText(focusedFrame(main), "wrong-document");
    var outer_scope: js.Local.Scope = undefined;
    main.js.localScope(&outer_scope);
    defer outer_scope.deinit();
    try testing.expect((try outer_scope.local.compileAndRun("document.getElementById('outer').value === ''", null)).isTrue());
}

test "user_input: mouse static nested iframe takes document focus" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const main = page.frame().?;
    const child = main.child_frames.items[0];
    const nested = child.child_frames.items[0];
    var ls: js.Local.Scope = undefined;
    nested.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun("document.body.innerHTML = '<div style=width:150px;height:150px>static</div>';", null);
    try main.document.getElementById("outer").?.focus(main);
    const child_rect = child.iframe.?.asElement().boundingClientRectValues(main);
    const nested_rect = nested.iframe.?.asElement().boundingClientRectValues(child);
    const x = child_rect.x + nested_rect.x + 10;
    const y = child_rect.y + nested_rect.y + 10;
    try triggerMousePress(main, x, y, mouse_button.main, 1, .{});
    try triggerMouseRelease(main, x, y, mouse_button.main, 1, .{});
    try testing.expect(main.document._active_element == child.iframe.?.asElement());
    try testing.expect(child.document._active_element == nested.iframe.?.asElement());
    try testing.expect(focusedFrame(main) == nested);
}

test "user_input: mouse blank iframe cancelled press preserves focus" {
    for ([_][]const u8{ "pointerdown", "mousedown" }) |event| {
        const page = try testing.pageTest("input_mouse_frames.html", .{});
        defer page.close();
        const main = page.frame().?;
        const child = main.child_frames.items[0];
        const outer = main.document.getElementById("outer").?;
        var ls: js.Local.Scope = undefined;
        child.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.compileAndRun("document.body.replaceChildren();", null);
        const script = try std.fmt.allocPrint(testing.allocator, "document.addEventListener('{s}', e => e.preventDefault());", .{event});
        defer testing.allocator.free(script);
        _ = try ls.local.compileAndRun(script, null);
        try outer.focus(main);
        const rect = child.iframe.?.asElement().boundingClientRectValues(main);
        try triggerMousePress(main, rect.x + 1, rect.y + 1, mouse_button.main, 1, .{});
        try triggerMouseRelease(main, rect.x + 1, rect.y + 1, mouse_button.main, 1, .{});
        try testing.expect(main.document._active_element == outer);
        try testing.expect(focusedFrame(main) == main);
    }
}

test "user_input: mouse removed blank iframe does not take focus" {
    for ([_][]const u8{ "pointerdown", "mousedown" }) |event| {
        const page = try testing.pageTest("input_mouse_frames.html", .{});
        defer page.close();
        const main = page.frame().?;
        const child = main.child_frames.items[0];
        const outer = main.document.getElementById("outer").?;
        var ls: js.Local.Scope = undefined;
        main.js.localScope(&ls);
        defer ls.deinit();
        const script = try std.fmt.allocPrint(testing.allocator,
            \\const iframe = document.getElementById('child');
            \\iframe.contentDocument.body.replaceChildren();
            \\iframe.contentDocument.addEventListener('{s}', () => iframe.remove());
        , .{event});
        defer testing.allocator.free(script);
        _ = try ls.local.compileAndRun(script, null);
        try outer.focus(main);
        const rect = child.iframe.?.asElement().boundingClientRectValues(main);
        try triggerMousePress(main, rect.x + 1, rect.y + 1, mouse_button.main, 1, .{});
        try testing.expect(child.window._closed);
        try testing.expect(main.document._active_element == outer);
        try testing.expect(focusedFrame(main) == main);
        try testing.expect(main.page.input_pointer.down_target == null);
    }
}

test "user_input: mouse blank sibling iframe clears old focus chain" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const main = page.frame().?;
    const child = main.child_frames.items[0];
    const sibling = main.child_frames.items[1];
    const middle = child.document.getElementById("middle").?;
    var ls: js.Local.Scope = undefined;
    main.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\window.events = [];
        \\document.getElementById('child').contentDocument.getElementById('middle').addEventListener('blur', () => events.push('blur'));
        \\for (const iframe of document.querySelectorAll('iframe')) {
        \\  for (const type of ['focus', 'focusin', 'blur', 'focusout']) iframe.addEventListener(type, () => events.push('iframe-' + type));
        \\}
    , null);
    try middle.focus(child);
    const rect = sibling.iframe.?.asElement().boundingClientRectValues(main);
    try triggerMousePress(main, rect.x + 1, rect.y + 1, mouse_button.main, 1, .{});
    try triggerMouseRelease(main, rect.x + 1, rect.y + 1, mouse_button.main, 1, .{});
    try testing.expect(main.document._active_element == sibling.iframe.?.asElement());
    try testing.expect(child.document._active_element == null);
    try testing.expect(focusedFrame(main) == sibling);
    try insertText(focusedFrame(main), "wrong-document");
    try testing.expect((try ls.local.compileAndRun(
        \\events.join(',') === 'blur' && document.getElementById('child').contentDocument.getElementById('middle').value === ''
    , null)).isTrue());
}

test "user_input: synthetic blank iframe click preserves focus" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const main = page.frame().?;
    const outer = main.document.getElementById("outer").?;
    try outer.focus(main);
    var ls: js.Local.Scope = undefined;
    main.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun("document.getElementById('sibling').contentDocument.body.click();", null);
    try testing.expect(main.document._active_element == outer);
    try testing.expect(focusedFrame(main) == main);
}

test "user_input: shadow mouse rects are viewport relative and native clicks reach inner target" {
    const page = try testing.pageTest("input_mouse_shadow.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const host = frame.document.getElementById("host").?;
    const inner = try ls.local.jsValueToZig(*Element, try ls.local.compileAndRun("inner", null));
    const host_rect = host.boundingClientRectValues(frame);
    const rect = inner.boundingClientRectValues(frame);
    try testing.expectEqual(host_rect.x + 20, rect.x);
    try testing.expectEqual(host_rect.y, rect.y);
    const x = rect.x + 1;
    const y = rect.y + 1;
    try testing.expect((try mouseHitTest(frame, x, y)).target == inner);
    try triggerMouseMove(frame, x, y, .{});
    try triggerMousePress(frame, x, y, mouse_button.main, 1, .{});
    try triggerMouseRelease(frame, x, y, mouse_button.main, 1, .{});
    try testing.expect((try ls.local.compileAndRun(
        \\events.length === 2 && events[0].listener === 'inner' && events[0].target === 'inner' &&
        \\events[1].listener === 'host' && events[1].target === 'host' && events[1].inner && events.every(e => e.trusted)
    , null)).isTrue());
}

test "user_input: shadow mouse hit testing respects bounds and hidden descendants" {
    const page = try testing.pageTest("input_mouse_shadow.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const host = frame.document.getElementById("host").?;
    const inner = try ls.local.jsValueToZig(*Element, try ls.local.compileAndRun("inner", null));
    const rect = inner.boundingClientRectValues(frame);
    try testing.expect((try mouseHitTest(frame, rect.x, rect.y)).target == inner);
    try testing.expect((try mouseHitTest(frame, rect.x + rect.width + 1, rect.y + 1)).target == host);
    try testing.expect((try mouseHitTest(frame, rect.x + 1, rect.y + rect.height + 1)).target == host);
    try testing.expect((try mouseHitTest(frame, rect.x - 1, rect.y + 1)).target == host);
    for ([_][]const u8{ "pointer-events:none", "visibility:hidden", "display:none" }) |style| {
        try inner.setStyle(try std.fmt.allocPrint(frame.local_arena, "transform:translateX(20px);width:80px;height:60px;{s}", .{style}), frame);
        try testing.expect((try mouseHitTest(frame, rect.x + 1, rect.y + 1)).target == host);
    }
    _ = try ls.local.compileAndRun(
        \\root.innerHTML = '<div style="display:none"><button style="width:100px;height:100px">Hidden</button></div>';
    , null);
    try testing.expect((try mouseHitTest(frame, rect.x + 1, rect.y + 1)).target == host);
}

test "user_input: shadow mouse nested closed roots and window scroll share coordinates" {
    const page = try testing.pageTest("input_mouse_shadow.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const target = try ls.local.jsValueToZig(*Element, try ls.local.compileAndRun(
        \\root.innerHTML = '<div id="nested" style="transform:translateX(10px);width:150px;height:150px"></div>';
        \\const nested = root.getElementById('nested');
        \\const closedRoot = nested.attachShadow({mode:'closed'});
        \\closedRoot.innerHTML = '<button id="deep" style="transform:translateX(15px);width:60px;height:40px">Deep</button>';
        \\const deep = closedRoot.getElementById('deep');
        \\window.deepClicks = 0;
        \\deep.addEventListener('click', e => { if (e.isTrusted && e.target === deep) deepClicks++; });
        \\deep;
    , null));
    const host = frame.document.getElementById("host").?;
    const host_rect = host.boundingClientRectValues(frame);
    const before = target.boundingClientRectValues(frame);
    try testing.expectEqual(host_rect.x + 25, before.x);
    try testing.expectEqual(host_rect.y, before.y);
    _ = try ls.local.compileAndRun("document.body.style.width = '3000px'; document.body.style.height = '3000px'; window.scrollTo(30, 10)", null);
    const rect = target.boundingClientRectValues(frame);
    try testing.expectEqual(before.x - 30, rect.x);
    try testing.expectEqual(before.y - 10, rect.y);
    try testing.expect((try mouseHitTest(frame, rect.x + 1, rect.y + 1)).target == target);
    try triggerMousePress(frame, rect.x + 1, rect.y + 1, mouse_button.main, 1, .{});
    try triggerMouseRelease(frame, rect.x + 1, rect.y + 1, mouse_button.main, 1, .{});
    try testing.expect((try ls.local.compileAndRun("deepClicks === 1 && nested.shadowRoot === null", null)).isTrue());
    _ = try ls.local.compileAndRun("nested.style.display = 'none'", null);
    try testing.expect((try mouseHitTest(frame, rect.x + 1, rect.y + 1)).target == host);
}

test "user_input: shadow mouse descendants can override inherited hit exclusions" {
    const page = try testing.pageTest("input_mouse_shadow.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const target = try ls.local.jsValueToZig(*Element, try ls.local.compileAndRun(
        \\root.innerHTML = '<div style="pointer-events:none;visibility:hidden;width:150px;height:150px"><button id="enabled" style="pointer-events:auto;visibility:visible;width:60px;height:40px">Enabled</button></div>';
        \\root.getElementById('enabled');
    , null));
    const rect = target.boundingClientRectValues(frame);
    try testing.expect((try mouseHitTest(frame, rect.x + 1, rect.y + 1)).target == target);
}

test "user_input: shadow mouse keeps host boundary path and common click target" {
    for ([_][]const u8{ "open", "closed" }) |mode| {
        const page = try testing.pageTest("input_mouse_shadow.html", .{});
        defer page.close();
        const frame = page.frame().?;
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.compileAndRun(try std.fmt.allocPrint(frame.local_arena, "window.boundaryMode = '{s}'", .{mode}), null);
        const inner = try ls.local.jsValueToZig(*Element, try ls.local.compileAndRun(
            \\document.body.innerHTML = '<div id="boundaryHost" style="transform:translateX(80px);width:200px;height:200px"></div>';
            \\const boundaryHost = document.getElementById('boundaryHost');
            \\const boundaryRoot = boundaryHost.attachShadow({mode:boundaryMode});
            \\boundaryRoot.innerHTML = '<button id="boundaryInner" style="transform:translateX(20px);width:80px;height:60px">Inner</button>';
            \\const boundaryInner = boundaryRoot.getElementById('boundaryInner');
            \\window.enters = []; window.leaves = []; window.clicks = [];
            \\boundaryHost.addEventListener('mouseenter', () => enters.push('mouse'));
            \\boundaryHost.addEventListener('pointerenter', () => enters.push('pointer'));
            \\boundaryHost.addEventListener('mouseleave', () => leaves.push('mouse'));
            \\boundaryHost.addEventListener('pointerleave', () => leaves.push('pointer'));
            \\boundaryInner.addEventListener('click', e => clicks.push({where:'inner', target:e.target.id, trusted:e.isTrusted}));
            \\boundaryHost.addEventListener('click', e => clicks.push({where:'host', target:e.target.id, trusted:e.isTrusted, inner:e.composedPath().includes(boundaryInner)}));
            \\boundaryInner;
        , null));
        const host = frame.document.getElementById("boundaryHost").?;
        const rect = inner.boundingClientRectValues(frame);
        const host_rect = host.boundingClientRectValues(frame);
        try triggerMouseMove(frame, rect.x + 1, rect.y + 1, .{});
        try testing.expect((try ls.local.compileAndRun("enters.join(',') === 'pointer,mouse' && leaves.length === 0", null)).isTrue());
        // Moving within the host does not leave or re-enter it.
        try triggerMouseMove(frame, host_rect.x + 1, host_rect.y + 1, .{});
        try triggerMouseMove(frame, rect.x + 1, rect.y + 1, .{});
        try testing.expect((try ls.local.compileAndRun("enters.length === 2 && leaves.length === 0", null)).isTrue());
        try triggerMousePress(frame, rect.x + 1, rect.y + 1, mouse_button.main, 1, .{});
        try triggerMouseRelease(frame, rect.x + 1, rect.y + 1, mouse_button.main, 1, .{});
        try testing.expect((try ls.local.compileAndRun(
            \\clicks.length === 2 && clicks[0].where === 'inner' && clicks[0].target === 'boundaryInner' &&
            \\clicks[1].where === 'host' && clicks[1].target === 'boundaryHost' &&
            \\clicks[1].inner === (boundaryMode === 'open') && clicks.every(e => e.trusted)
        , null)).isTrue());
        _ = try ls.local.compileAndRun("clicks = []", null);
        try triggerMousePress(frame, host_rect.x + 1, host_rect.y + 1, mouse_button.main, 1, .{});
        try triggerMouseRelease(frame, rect.x + 1, rect.y + 1, mouse_button.main, 1, .{});
        try testing.expect((try ls.local.compileAndRun("clicks.length === 1 && clicks[0].where === 'host' && clicks[0].trusted", null)).isTrue());
        try triggerMouseMove(frame, -1, -1, .{});
        try testing.expect((try ls.local.compileAndRun("leaves.join(',') === 'pointer,mouse'", null)).isTrue());
    }
}

test "user_input: shadow mouse wheel preserves outer scroll container" {
    const page = try testing.pageTest("input_mouse_shadow.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const inner = try ls.local.jsValueToZig(*Element, try ls.local.compileAndRun(
        \\const scroller = document.createElement('div');
        \\scroller.id = 'scroller'; scroller.style = 'overflow:auto;width:400px;height:100px';
        \\host.before(scroller); scroller.appendChild(host);
        \\inner;
    , null));
    const rect = inner.boundingClientRectValues(frame);
    const scroller = frame.document.getElementById("scroller").?;
    try testing.expect(scroller.getScrollHeight(frame) > scroller.getClientHeight(frame));
    try triggerMouseWheel(frame, rect.x + 1, rect.y + 1, 0, 20, .{});
    try testing.expectEqual(@as(u32, 20), scroller.getScrollTop(frame));
    try testing.expectEqual(@as(u32, 0), frame.window.getScrollY());
}

test "user_input: shadow mouse press and release on shadow siblings clicks the host" {
    const page = try testing.pageTest("input_mouse_shadow.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const other = try ls.local.jsValueToZig(*Element, try ls.local.compileAndRun(
        \\const other = document.createElement('button');
        \\other.style = 'width:50px;height:60px'; other.textContent = 'Other'; root.appendChild(other);
        \\other.addEventListener('click', () => events.push({listener:'other'}));
        \\other;
    , null));
    const inner = try ls.local.jsValueToZig(*Element, try ls.local.compileAndRun("inner", null));
    const start = inner.boundingClientRectValues(frame);
    const end = other.boundingClientRectValues(frame);
    try testing.expect((try mouseHitTest(frame, start.x + 1, start.y + 1)).target == inner);
    try testing.expect((try mouseHitTest(frame, end.x + end.width - 1, end.y + 1)).target == other);
    try triggerMousePress(frame, start.x + 1, start.y + 1, mouse_button.main, 1, .{});
    try triggerMouseRelease(frame, end.x + end.width - 1, end.y + 1, mouse_button.main, 1, .{});
    try testing.expect((try ls.local.compileAndRun("events.length === 1 && events[0].listener === 'host' && events[0].trusted", null)).isTrue());
}

test "user_input: element clicks report the element's centre point" {
    const page = try testing.pageTest("input_click_coords.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const target = frame.document.getElementById("target").?;
    const rect = target.boundingClientRectValues(frame);
    try triggerClick(frame, target, .{});
    const chain = try std.fmt.allocPrint(frame.local_arena,
        \\events.filter(e => ['pointerdown','mousedown','pointerup','mouseup','click'].includes(e.type))
    , .{});
    try testing.expect((try ls.local.compileAndRun(try std.fmt.allocPrint(
        frame.local_arena,
        "{s}.length === 5 && {s}.every(e => e.trusted && e.x === {d} && e.y === {d})",
        .{ chain, chain, rect.x + rect.width / 2, rect.y + rect.height / 2 },
    ), null)).isTrue());
}

test "user_input: moving the pointer reveals and hides an ancestor's hover tooltip" {
    const page = try testing.pageTest("input_click_coords.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const actions = @import("../actions.zig");
    _ = try ls.local.compileAndRun(
        \\const style = document.createElement('style');
        \\style.textContent = '#tip {display:none} #hoverme:hover #tip {display:block}';
        \\document.head.append(style);
        \\const box = document.getElementById('hoverme');
        \\box.innerHTML = '<button id="chip">chip</button><span id="tip">Bob</span>';
        \\const chip = document.getElementById('chip'), tip = document.getElementById('tip');
        \\const visible = () => tip.checkVisibility();
        \\chip.dispatchEvent(new MouseEvent('mouseover', {bubbles:true}));
        \\let visibleOnEnter = false;
        \\chip.addEventListener('mouseenter', () => { visibleOnEnter = visible(); });
    , null);
    try testing.expect((try ls.local.compileAndRun("!visible()", null)).isTrue());
    try actions.hover(frame.document.getElementById("chip").?.asNode(), frame);
    try testing.expect((try ls.local.compileAndRun("visibleOnEnter && visible() && chip.matches(':hover') && box.matches(':hover')", null)).isTrue());
    try actions.hover(frame.document.getElementById("target").?.asNode(), frame);
    try testing.expect((try ls.local.compileAndRun("!visible() && !box.matches(':hover') && !chip.matches(':hover')", null)).isTrue());
}

test "user_input: moving between controls restyles a hover sibling and preserves unrelated cached styles" {
    const page = try testing.pageTest("input_click_coords.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const actions = @import("../actions.zig");
    _ = try ls.local.compileAndRun(
        \\const style = document.head.appendChild(document.createElement('style'));
        \\style.textContent = '#tip {display:none} #hoverme:hover + #tip {display:block}';
        \\const box = document.getElementById('hoverme');
        \\box.innerHTML = '<button id="child">child</button>';
        \\box.insertAdjacentHTML('afterend', '<span id="tip">tip</span><p id="other">other</p>');
        \\const visible = id => document.getElementById(id).checkVisibility();
    , null);
    const outside = frame.document.getElementById("target").?.asNode();
    const inside = frame.document.getElementById("child").?.asNode();
    try actions.hover(outside, frame);
    try testing.expect((try ls.local.compileAndRun("!visible('tip') && visible('other')", null)).isTrue());
    const version = frame.page_group.style_version;
    try actions.hover(inside, frame);
    try testing.expect((try ls.local.compileAndRun("visible('tip')", null)).isTrue());
    try testing.expectEqual(version, frame.page_group.style_version);
    const sm = &frame._style_manager;
    const cascades = sm.visibility.cascades;
    try testing.expect((try ls.local.compileAndRun("visible('other')", null)).isTrue());
    try testing.expectEqual(cascades, sm.visibility.cascades);
    try actions.hover(outside, frame);
    try testing.expect((try ls.local.compileAndRun("!visible('tip')", null)).isTrue());

    // A relational rule added after the initial style read reaches outside
    // either target's subtree and must invalidate the cached distant answer.
    _ = try ls.local.compileAndRun("style.sheet.insertRule('body:has(#hoverme:hover) #other {display:none}')", null);
    try testing.expect((try ls.local.compileAndRun("visible('other')", null)).isTrue());
    try actions.hover(inside, frame);
    try testing.expect((try ls.local.compileAndRun("!visible('other')", null)).isTrue());
}

test "user_input: hover in a selector-list argument preserves unrelated styles and updates adjacent controls" {
    const page = try testing.pageTest("input_click_coords.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const actions = @import("../actions.zig");
    _ = try ls.local.compileAndRun(
        \\const style = document.head.appendChild(document.createElement('style'));
        \\style.textContent = '#tip, #idle {display:none} :is(.chip:hover, .active) #tip {display:block} .chip:where(:not(:hover)) + #idle {display:block}';
        \\const box = document.getElementById('hoverme');
        \\box.className = 'chip';
        \\box.innerHTML = '<button id="child">child</button><span id="tip">tip</span>';
        \\box.insertAdjacentHTML('afterend', '<span id="idle">idle</span><p id="unrelated">other</p>');
        \\const visible = id => document.getElementById(id).checkVisibility();
    , null);
    const outside = frame.document.getElementById("target").?.asNode();
    const inside = frame.document.getElementById("child").?.asNode();
    try actions.hover(outside, frame);
    try testing.expect((try ls.local.compileAndRun("!visible('tip') && visible('idle') && visible('unrelated')", null)).isTrue());
    const version = frame.page_group.style_version;
    try actions.hover(inside, frame);
    try testing.expect((try ls.local.compileAndRun("visible('tip') && !visible('idle')", null)).isTrue());
    const sm = &frame._style_manager;
    const cascades = sm.visibility.cascades;
    try testing.expect((try ls.local.compileAndRun("visible('unrelated')", null)).isTrue());
    try testing.expectEqual(cascades, sm.visibility.cascades);
    try actions.hover(outside, frame);
    try testing.expect((try ls.local.compileAndRun("!visible('tip') && visible('idle')", null)).isTrue());
    try testing.expectEqual(version, frame.page_group.style_version);
}

test "user_input: opacity hover keeps container answers while a hover width change updates them" {
    const page = try testing.pageTest("input_click_coords.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const actions = @import("../actions.zig");
    _ = try ls.local.compileAndRun(
        \\const style = document.head.appendChild(document.createElement('style'));
        \\style.textContent = ':is(.group .large, .bigger):hover {min-width:500px} #paint:hover + #badge {opacity:0} #panel {container-type:inline-size;width:100px} :where(.other, #resize):hover + #panel {width:300px} #tip {display:none} @container (min-width:200px) {#tip {display:block}}';
        \\document.body.insertAdjacentHTML('beforeend', '<button id="paint">paint</button><span id="badge">badge</span><button id="resize">resize</button><div id="panel"><span id="tip">tip</span></div>');
        \\const tipVisible = () => document.getElementById('tip').checkVisibility();
        \\const badgeVisible = () => document.getElementById('badge').checkVisibility({opacityProperty:true});
    , null);
    const outside = frame.document.getElementById("target").?.asNode();
    const paint = frame.document.getElementById("paint").?.asNode();
    const resize = frame.document.getElementById("resize").?.asNode();
    try actions.hover(outside, frame);
    try testing.expect((try ls.local.compileAndRun("!tipVisible() && badgeVisible()", null)).isTrue());
    const sm = &frame._style_manager;
    try testing.expect(sm.query_results.count() > 0);
    try actions.hover(paint, frame);
    try testing.expect(!sm.queries_stale);
    try testing.expect((try ls.local.compileAndRun("!badgeVisible() && !tipVisible()", null)).isTrue());
    try actions.hover(resize, frame);
    try testing.expect((try ls.local.compileAndRun("badgeVisible() && tipVisible()", null)).isTrue());
    try actions.hover(outside, frame);
    try testing.expect((try ls.local.compileAndRun("!tipVisible()", null)).isTrue());
}

test "user_input: clicking between headings preserves box sizes until a focus rule resizes their container" {
    const page = try testing.pageTest("input_click_coords.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const actions = @import("../actions.zig");
    _ = try ls.local.compileAndRun(
        \\const style = document.head.appendChild(document.createElement('style'));
        \\style.textContent = 'h2:focus + span {opacity:0} #panel {container-type:inline-size;width:100px} .editor:focus-within + #panel {width:300px} #tip {display:none} @container (min-width:200px) {#tip {display:block}}';
        \\document.body.insertAdjacentHTML('beforeend', '<h2 tabindex="-1" id="one">One</h2><span id="badge">badge</span><h2 tabindex="-1" id="two">Two</h2><div class="editor"><button id="edit">Edit</button></div><div id="panel"><span id="tip">tip</span></div>');
        \\const badgeVisible = () => document.getElementById('badge').checkVisibility({opacityProperty:true});
        \\const tipVisible = () => document.getElementById('tip').checkVisibility();
    , null);
    const one = frame.document.getElementById("one").?.asNode();
    const two = frame.document.getElementById("two").?.asNode();
    const edit = frame.document.getElementById("edit").?.asNode();
    try actions.click(one, frame);
    try testing.expect((try ls.local.compileAndRun("!badgeVisible() && !tipVisible()", null)).isTrue());
    const sm = &frame._style_manager;
    try testing.expect(sm.query_results.count() > 0);
    try actions.click(two, frame);
    try testing.expect(!sm.queries_stale);
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'two' && badgeVisible()", null)).isTrue());
    try actions.click(edit, frame);
    try testing.expect((try ls.local.compileAndRun("tipVisible()", null)).isTrue());
    try actions.click(one, frame);
    try testing.expect((try ls.local.compileAndRun("!tipVisible() && !badgeVisible()", null)).isTrue());
}

test "user_input: removing or moving the hovered element keeps its ancestors hovered" {
    const page = try testing.pageTest("input_click_coords.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const actions = @import("../actions.zig");
    _ = try ls.local.compileAndRun(
        \\const style = document.head.appendChild(document.createElement('style'));
        \\style.textContent = '#tip {display:none} .menu:hover #tip {display:block}';
        \\const box = document.getElementById('hoverme');
        \\box.className = 'menu';
        \\const reset = () => box.innerHTML = '<div id="inner"><button id="btn">b</button></div><span id="tip">tip</span>';
        \\const state = () => [box.matches(':hover'), document.getElementById('tip').checkVisibility()].join();
    , null);
    const outside = frame.document.getElementById("target").?.asNode();
    // Chrome keeps .menu hovered: a React-style re-render, a move out, a removal
    for ([_][]const u8{
        "document.getElementById('btn').replaceWith(document.createElement('button'))",
        "document.body.append(document.getElementById('btn'))",
        "document.getElementById('btn').remove()",
    }) |op| {
        try actions.hover(outside, frame);
        _ = try ls.local.compileAndRun("reset()", null);
        try actions.hover(frame.document.getElementById("btn").?.asNode(), frame);
        // a warm memo, which must not survive as a stale answer
        try testing.expectEqual("true,true", try (try ls.local.compileAndRun("state()", null)).toStringSlice());
        _ = try ls.local.compileAndRun(op, null);
        try testing.expectEqual("true,true", try (try ls.local.compileAndRun("state()", null)).toStringSlice());
        try testing.expect((try ls.local.compileAndRun("document.getElementById('inner').matches(':hover')", null)).isTrue());
        try actions.hover(outside, frame);
        try testing.expectEqual("false,false", try (try ls.local.compileAndRun("state()", null)).toStringSlice());
    }
}

test "user_input: hover reports the element's centre point" {
    const page = try testing.pageTest("input_click_coords.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const actions = @import("../actions.zig");
    const target = frame.document.getElementById("hoverme").?;
    const rect = target.boundingClientRectValues(frame);
    const version = frame.page_group.style_version;
    try actions.hover(target.asNode(), frame);
    // Pointer events on a page without hover selectors preserve cached styles.
    try testing.expectEqual(version, frame.page_group.style_version);
    const hovered = try std.fmt.allocPrint(frame.local_arena,
        \\events.filter(e => ['pointerover','mouseover','pointerenter','mouseenter','pointermove','mousemove'].includes(e.type))
    , .{});
    // The hover boundary pairs and the move: 2 over + 2 enter + 2 move.
    try testing.expect((try ls.local.compileAndRun(try std.fmt.allocPrint(
        frame.local_arena,
        "{s}.length === 6 && {s}.every(e => e.trusted && e.x === {d} && e.y === {d})",
        .{ hovered, hovered, rect.x + rect.width / 2, rect.y + rect.height / 2 },
    ), null)).isTrue());
}

test "user_input: element click inside an iframe reports the point in each document's viewport" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const frame = page.frame().?;
    const child = frame.child_frames.items[0];
    const target = child.document.getElementById("middle").?;
    const rect = target.boundingClientRectValues(child);

    var main_ls: js.Local.Scope = undefined;
    frame.js.localScope(&main_ls);
    defer main_ls.deinit();
    _ = try main_ls.local.compileAndRun(
        \\window.events = [];
        \\for (const type of ['pointerover', 'mouseover']) {
        \\  document.addEventListener(type, e => events.push({tag: e.target.tagName, x: e.clientX, y: e.clientY, trusted: e.isTrusted}));
        \\}
    , null);
    var ls: js.Local.Scope = undefined;
    child.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\window.events = [];
        \\const target = document.getElementById('middle');
        \\for (const type of ['pointerover','mouseover','pointermove','mousemove','pointerdown','mousedown','pointerup','mouseup','click']) {
        \\  target.addEventListener(type, e => events.push({type, x:e.clientX, y:e.clientY, trusted:e.isTrusted}));
        \\}
    , null);

    // MCP/CDP click passes the main frame for a node inside an iframe: the
    // boundary events must still carry the point in each document's viewport.
    try triggerClick(frame, target, .{});

    const chain = try std.fmt.allocPrint(frame.local_arena,
        \\events.filter(e => ['pointerover','mouseover','pointermove','mousemove','pointerdown','mousedown','pointerup','mouseup','click'].includes(e.type))
    , .{});
    // The whole chain sits in the child viewport, at the target's rect centre.
    try testing.expect((try ls.local.compileAndRun(try std.fmt.allocPrint(
        frame.local_arena,
        "{s}.length === 9 && {s}.every(e => e.trusted && e.x === {d} && e.y === {d})",
        .{ chain, chain, rect.x + rect.width / 2, rect.y + rect.height / 2 },
    ), null)).isTrue());

    // The iframe the pointer entered reports the point in the main viewport.
    const iframe = child.iframe.?.asElement();
    const child_rect = iframe.boundingClientRectValues(frame);
    try testing.expect((try main_ls.local.compileAndRun(try std.fmt.allocPrint(
        frame.local_arena,
        "events.length === 2 && events.every(e => e.trusted && e.tag === 'IFRAME' && e.x === {d} && e.y === {d})",
        .{ child_rect.x + iframe.getClientLeft(frame) + rect.x + rect.width / 2, child_rect.y + iframe.getClientTop(frame) + rect.y + rect.height / 2 },
    ), null)).isTrue());
}

test "user_input: triple-click selects the whole input value" {
    const page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const target = frame.document.getElementById("fillPre").?;
    _ = try ls.local.compileAndRun("const input = document.getElementById('fillPre');", null);
    for ([_]struct { []const u8, Modifiers }{
        .{ "text", .{} },
        .{ "text", .{ .shift = true } },
        .{ "search", .{ .shift = true } },
    }) |case| {
        const input_type, const modifiers = case;
        _ = try ls.local.compileAndRun(try std.fmt.allocPrint(
            frame.local_arena,
            "input.type = '{s}'; input.value = 'old'; input.setSelectionRange(3, 3);",
            .{input_type},
        ), null);
        const point = gesturePoint(frame, target);
        try triggerMouseMove(frame, point.x, point.y, modifiers);
        for (1..4) |count| {
            try triggerMousePress(frame, point.x, point.y, mouse_button.main, @intCast(count), modifiers);
            try triggerMouseRelease(frame, point.x, point.y, mouse_button.main, @intCast(count), modifiers);
        }

        try testing.expect((try ls.local.compileAndRun(
            "input.selectionStart === 0 && input.selectionEnd === 3",
            null,
        )).isTrue());
        try insertText(frame, "panda");
        try testing.expectString("panda", target.is(Element.Html.Input).?.getValue());
    }
}

test "user_input: trusted mouse events stop at a disabled form control" {
    const page = try testing.pageTest("input_click_disabled_path.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    // Expected chains recorded in Chrome 157 with a real mouse.
    const pointer_bubbles = "pointerdown@inner pointerdown@btn pointerdown@document pointerdown@window mousedown@inner " ++
        "pointerup@inner pointerup@btn pointerup@document pointerup@window mouseup@inner click@inner";
    const full = "pointerdown@{0s} {1s}pointerdown@document pointerdown@window mousedown@{0s} {2s}mousedown@document mousedown@window " ++
        "pointerup@{0s} {3s}pointerup@document pointerup@window mouseup@{0s} {4s}mouseup@document mouseup@window " ++
        "click@{0s} {5s}click@document click@window";

    for ([_]struct { []const u8, []const u8 }{
        // Mouse events stop at the disabled button; pointer events don't.
        .{ "inner", pointer_bubbles },
        // A disabled fieldset is not a disabled control itself.
        .{ "fsInner", try std.fmt.allocPrint(testing.arena_allocator, full, .{ "fsInner", "pointerdown@fs ", "mousedown@fs ", "pointerup@fs ", "mouseup@fs ", "click@fs " }) },
        .{ "fs", try std.fmt.allocPrint(testing.arena_allocator, full, .{ "fs", "", "", "", "", "" }) },
    }) |case| {
        const id, const expected = case;
        try triggerClick(frame, frame.document.getElementById(id).?, .{});
        const actual = try (try ls.local.compileAndRun("take()", null)).toStringSliceWithAlloc(testing.arena_allocator);
        try testing.expectString(expected, actual);
    }

    const inner = frame.document.getElementById("inner").?;
    const point = gesturePoint(frame, inner);
    for (1..3) |count| {
        try triggerMousePress(frame, point.x, point.y, mouse_button.main, @intCast(count), .{});
        try triggerMouseRelease(frame, point.x, point.y, mouse_button.main, @intCast(count), .{});
    }
    const dbl = try (try ls.local.compileAndRun("take()", null)).toStringSliceWithAlloc(testing.arena_allocator);
    try testing.expectString(pointer_bubbles ++ " " ++ pointer_bubbles ++ " dblclick@inner", dbl);

    // composedPath() reports the cut path.
    const composed = try (try ls.local.compileAndRun("innerClickPath", null)).toStringSliceWithAlloc(testing.arena_allocator);
    try testing.expectString("inner", composed);

    // A disabled form-associated custom element has no activation behavior,
    // but the click still can't reach the label around it.
    try triggerClick(frame, frame.document.getElementById("faceInner").?, .{});
    try testing.expect(!(try ls.local.compileAndRun("take(); faceBox.checked", null)).toBool());

    // An untrusted click propagates as usual.
    const synthetic = try (try ls.local.compileAndRun("inner.click(); take()", null)).toStringSliceWithAlloc(testing.arena_allocator);
    try testing.expectString("click@inner click@btn click@document click@window", synthetic);
}

test "user_input: Enter and Space toggle a details from its focused summary" {
    const page = try testing.pageTest("element/html/summary_click.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\window.__clicks = [];
        \\document.addEventListener('click', (e) => window.__clicks.push(e.target.id + ' ' + e.isTrusted + ' ' + e.target.parentElement.open));
        \\document.getElementById('s_second').tabIndex = 0;
        \\document.getElementById('s_closed').parentElement.open = false;
    , null);

    for ([_][:0]const u8{ "s_closed", "s_second" }) |id| {
        try frame.document.getElementById(id).?.focus(frame);
        for ([_][2][]const u8{ .{ "Enter", "\r" }, .{ " ", " " } }) |press| {
            const opts: KeyboardEvent.Options = .{ .key = press[0], .bubbles = true, .cancelable = true };
            _ = try triggerKeyDown(frame, try KeyboardEvent.initTrusted(comptime .wrap("keydown"), opts, frame), press[1]);
            try triggerKeyUp(frame, try KeyboardEvent.initTrusted(comptime .wrap("keyup"), opts, frame));
        }
    }

    // only the first summary clicks; the listener sees the state before the toggle
    const clicks = try (try ls.local.compileAndRun("window.__clicks.join()", null)).toStringSliceWithAlloc(testing.arena_allocator);
    try testing.expectString("s_closed true false,s_closed true true", clicks);
    try testing.expect((try ls.local.compileAndRun("document.getElementById('s_closed').parentElement.open === false", null)).isTrue());
}

test "user_input: trusted label click forwards isTrusted and skips disabled control" {
    const page = try testing.pageTest("element/html/label_click.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\window.__trustedEvents = [];
        \\document.getElementById('cb_for').addEventListener('click', (e) => {
        \\  window.__trustedEvents.push(e.isTrusted);
        \\});
        \\window.__disabledFocused = false;
        \\document.getElementById('cb_disabled').addEventListener('focus', () => {
        \\  window.__disabledFocused = true;
        \\});
    , null);

    // User pointer click on label -> forwarded click on control is trusted.
    try triggerClick(frame, frame.document.getElementById("lab_for").?, .{});
    // Script .click() on label -> forwarded click on control stays untrusted.
    _ = try ls.local.compileAndRun("document.getElementById('lab_for').click();", null);
    // User pointer click on label of disabled control -> no focus, no toggle.
    try triggerClick(frame, frame.document.getElementById("lab_disabled").?, .{});

    const trusted_json = try (try ls.local.compileAndRun("JSON.stringify(window.__trustedEvents)", null)).toStringSliceWithAlloc(testing.arena_allocator);
    try testing.expectString("[true,false]", trusted_json);
    try testing.expect(!(try ls.local.compileAndRun("window.__disabledFocused || document.getElementById('cb_disabled').checked", null)).toBool());
}

const CaptureTest = struct {
    page: @import("../Session.zig").PageHandle,
    frame: *Frame,
    ls: js.Local.Scope,

    fn init(self: *CaptureTest, setup: []const u8) !void {
        self.page = try testing.pageTest("input_pointer_capture.html", .{});
        errdefer self.page.close();
        self.frame = self.page.frame().?;
        self.frame.js.localScope(&self.ls);
        errdefer self.ls.deinit();
        _ = try self.ls.local.compileAndRun(setup, null);
    }

    fn deinit(self: *CaptureTest) void {
        self.ls.deinit();
        self.page.close();
    }

    fn expectEvents(self: *CaptureTest, expected: []const u8) !void {
        try testing.expectEqual(expected, try (try self.ls.local.compileAndRun("events.join(' ')", null)).toStringSlice());
        _ = try self.ls.local.compileAndRun("events.length = 0", null);
    }
};

// The expected sequences are Chrome's.
test "user_input: a captured mouse drag stays on the capturing element" {
    var t: CaptureTest = undefined;
    try t.init(
        \\thumb.addEventListener('pointerdown', e => {
        \\  thumb.setPointerCapture(e.pointerId);
        \\  events.push('has=' + thumb.hasPointerCapture(e.pointerId));
        \\});
    );
    defer t.deinit();
    try triggerMouseMove(t.frame, 20, 20, .{});
    _ = try t.ls.local.compileAndRun("events.length = 0", null);

    try triggerMousePress(t.frame, 20, 20, mouse_button.main, 1, .{});
    try t.expectEvents("pointerdown@thumb#1 has=true mousedown@thumb");
    try triggerMouseMove(t.frame, 250, 20, .{});
    try t.expectEvents("gotpointercapture@thumb#1 pointermove@thumb#1 mousemove@thumb");
    try triggerMouseMove(t.frame, 50, 120, .{});
    try t.expectEvents("pointermove@thumb#1 mousemove@thumb");
    try triggerMouseRelease(t.frame, 50, 120, mouse_button.main, 1, .{});
    try t.expectEvents("pointerup@thumb#1 mouseup@thumb lostpointercapture@thumb#1 click@thumb pointerout@thumb#1 pointerover@third#1");
    try testing.expect(t.frame.page.input_hover_target == t.frame.document.getElementById("third").?);
}

test "user_input: capturing another element moves the pointer and the click to it" {
    var t: CaptureTest = undefined;
    try t.init("thumb.addEventListener('pointerdown', e => other.setPointerCapture(e.pointerId));");
    defer t.deinit();
    try triggerMouseMove(t.frame, 20, 20, .{});
    _ = try t.ls.local.compileAndRun("events.length = 0", null);

    try triggerMousePress(t.frame, 20, 20, mouse_button.main, 1, .{});
    try triggerMouseRelease(t.frame, 20, 20, mouse_button.main, 1, .{});
    try t.expectEvents("pointerdown@thumb#1 mousedown@thumb pointerout@thumb#1 pointerover@other#1 gotpointercapture@other#1 " ++
        "pointerup@other#1 mouseup@other lostpointercapture@other#1 click@other pointerout@other#1 pointerover@thumb#1");
}

test "user_input: releasePointerCapture takes effect at the next pointer event" {
    var t: CaptureTest = undefined;
    try t.init(
        \\thumb.addEventListener('pointerdown', e => thumb.setPointerCapture(e.pointerId));
        \\thumb.addEventListener('pointermove', e => {
        \\  thumb.releasePointerCapture(e.pointerId);
        \\  events.push('has=' + thumb.hasPointerCapture(e.pointerId));
        \\});
    );
    defer t.deinit();
    try triggerMouseMove(t.frame, 20, 20, .{});
    _ = try t.ls.local.compileAndRun("events.length = 0", null);

    try triggerMousePress(t.frame, 20, 20, mouse_button.main, 1, .{});
    try triggerMouseMove(t.frame, 250, 20, .{});
    try t.expectEvents("pointerdown@thumb#1 mousedown@thumb gotpointercapture@thumb#1 pointermove@thumb#1 has=false mousemove@thumb");
    try triggerMouseMove(t.frame, 260, 20, .{});
    try t.expectEvents("lostpointercapture@thumb#1 pointerout@thumb#1 pointerover@other#1 pointermove@other#1 mousemove@other");
}

test "user_input: removing the capturing element fires lostpointercapture at its document" {
    var t: CaptureTest = undefined;
    try t.init("thumb.addEventListener('pointerdown', e => thumb.setPointerCapture(e.pointerId));");
    defer t.deinit();
    try triggerMouseMove(t.frame, 20, 20, .{});
    _ = try t.ls.local.compileAndRun("events.length = 0", null);

    try triggerMousePress(t.frame, 20, 20, mouse_button.main, 1, .{});
    try triggerMouseMove(t.frame, 250, 20, .{});
    try t.expectEvents("pointerdown@thumb#1 mousedown@thumb gotpointercapture@thumb#1 pointermove@thumb#1 mousemove@thumb");
    _ = try t.ls.local.compileAndRun("thumb.remove()", null);
    try triggerMouseMove(t.frame, 260, 20, .{});
    try t.expectEvents("lostpointercapture@document#1 pointerover@other#1 pointermove@other#1 mousemove@other");
    // The pressed element left the document: no click.
    try triggerMouseRelease(t.frame, 260, 20, mouse_button.main, 1, .{});
    try t.expectEvents("pointerup@other#1 mouseup@other");
}

test "user_input: setPointerCapture on a disconnected element throws during a press" {
    var t: CaptureTest = undefined;
    try t.init(
        \\thumb.addEventListener('pointerdown', e => {
        \\  try { document.createElement('div').setPointerCapture(e.pointerId); } catch (err) { events.push(err.name); }
        \\});
    );
    defer t.deinit();
    try triggerMousePress(t.frame, 20, 20, mouse_button.main, 1, .{});
    try triggerMouseRelease(t.frame, 20, 20, mouse_button.main, 1, .{});
    try t.expectEvents("pointerdown@thumb#1 InvalidStateError mousedown@thumb pointerup@thumb#1 mouseup@thumb click@thumb");
}

test "user_input: a touch contact is implicitly captured by its pointerdown target" {
    var t: CaptureTest = undefined;
    try t.init("thumb.addEventListener('pointerdown', e => events.push('has=' + thumb.hasPointerCapture(e.pointerId)));");
    defer t.deinit();
    try touchStart(t.frame, null, .{ .x = 20, .y = 20 }, .{});
    try touchEnd(t.frame, null, .{});
    try t.expectEvents("pointerover@thumb#2 pointerdown@thumb#2 has=true gotpointercapture@thumb#2 pointerup@thumb#2 lostpointercapture@thumb#2 pointerout@thumb#2 " ++
        "mousemove@thumb mousedown@thumb mouseup@thumb click@thumb");
    try testing.expect(t.frame.page.input_touch.pointer == null);
}

test "user_input: a released touch pointer follows the element under it" {
    var t: CaptureTest = undefined;
    try t.init(
        \\thumb.style.touchAction = 'none';
        \\thumb.addEventListener('pointerdown', e => thumb.releasePointerCapture(e.pointerId));
    );
    defer t.deinit();
    try touchStart(t.frame, null, .{ .x = 20, .y = 20 }, .{});
    try touchMove(t.frame, null, .{ .x = 250, .y = 20 }, .{});
    try touchEnd(t.frame, null, .{});
    try t.expectEvents("pointerover@thumb#2 pointerdown@thumb#2 pointerout@thumb#2 pointerover@other#2 pointermove@other#2 pointerup@other#2 pointerout@other#2");
}

test "user_input: a touch pointer captured elsewhere goes there" {
    var t: CaptureTest = undefined;
    try t.init("thumb.addEventListener('pointerdown', e => other.setPointerCapture(e.pointerId));");
    defer t.deinit();
    try touchStart(t.frame, null, .{ .x = 20, .y = 20 }, .{});
    try touchEnd(t.frame, null, .{});
    try t.expectEvents("pointerover@thumb#2 pointerdown@thumb#2 pointerout@thumb#2 pointerover@other#2 gotpointercapture@other#2 " ++
        "pointerup@other#2 lostpointercapture@other#2 pointerout@other#2 mousemove@thumb mousedown@thumb mouseup@thumb click@thumb");
}

test "user_input: a cancelled touch pointer loses its capture" {
    var t: CaptureTest = undefined;
    try t.init("");
    defer t.deinit();
    try touchStart(t.frame, null, .{ .x = 20, .y = 20 }, .{});
    try touchMove(t.frame, null, .{ .x = 22, .y = 22 }, .{});
    try touchCancel(t.frame, .{});
    try t.expectEvents("pointerover@thumb#2 pointerdown@thumb#2 gotpointercapture@thumb#2 pointermove@thumb#2 pointercancel@thumb#2 lostpointercapture@thumb#2 pointerout@thumb#2");
    // The ended pointer is no longer active.
    try testing.expect((try t.ls.local.compileAndRun("try { thumb.setPointerCapture(2); false } catch (e) { e.name === 'NotFoundError' }", null)).isTrue());
}

test "user_input: a touch cancelled before it moves still gets and loses its capture" {
    var t: CaptureTest = undefined;
    try t.init("");
    defer t.deinit();
    try touchStart(t.frame, null, .{ .x = 20, .y = 20 }, .{});
    try touchCancel(t.frame, .{});
    try t.expectEvents("pointerover@thumb#2 pointerdown@thumb#2 gotpointercapture@thumb#2 pointercancel@thumb#2 lostpointercapture@thumb#2 pointerout@thumb#2");
}

test "user_input: a pan's pointercancel goes to the element just captured" {
    var t: CaptureTest = undefined;
    try t.init(
        \\thumb.addEventListener('pointermove', e => other.setPointerCapture(e.pointerId), { once: true });
    );
    defer t.deinit();
    try touchStart(t.frame, null, .{ .x = 20, .y = 20 }, .{});
    try touchMove(t.frame, null, .{ .x = 60, .y = 20 }, .{});
    try t.expectEvents("pointerover@thumb#2 pointerdown@thumb#2 gotpointercapture@thumb#2 pointermove@thumb#2 " ++
        "lostpointercapture@thumb#2 pointerout@thumb#2 pointerover@other#2 gotpointercapture@other#2 " ++
        "pointercancel@other#2 lostpointercapture@other#2 pointerout@other#2");
}
