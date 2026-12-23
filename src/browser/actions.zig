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
const lp = @import("../lightpanda.zig");
const DOMNode = @import("webapi/Node.zig");
const Element = @import("webapi/Element.zig");
const Event = @import("webapi/Event.zig");
const Frame = @import("Frame.zig");
const keyboard = @import("frame/keyboard.zig");
const Session = @import("Session.zig");

pub fn dispatchInputAndChangeEvents(el: *Element, frame: *Frame) !void {
    try dispatchTrusted(el, "input", frame);
    try dispatchTrusted(el, "change", frame);
}

fn dispatchTrusted(el: *Element, comptime typ: []const u8, frame: *Frame) !void {
    const event: *Event = try .initTrusted(comptime .wrap(typ), .{ .bubbles = true }, frame.page);
    frame._event_manager.dispatch(el.asEventTarget(), event) catch |err| {
        lp.log.debug(.app, "dispatch " ++ typ ++ " event failed", .{ .err = err });
    };
}

/// An element itself, or the element containing a text node (as `tree` emits
/// text-node ids that a pointer action still hits).
pub fn pointerTarget(node: *DOMNode) ?*Element {
    if (node.is(Element)) |el| return el;
    if (node.is(DOMNode.CData.Text) != null) return node.parentElement();
    return null;
}

pub fn click(node: *DOMNode, frame: *Frame) !void {
    const el = pointerTarget(node) orelse return error.InvalidNodeType;

    Frame.user_input.triggerClick(frame, el, .{}) catch |err| {
        lp.log.debug(.app, "click failed", .{ .err = err });
        return error.ActionFailed;
    };
}

pub fn hover(node: *DOMNode, frame: *Frame) !void {
    const el = pointerTarget(node) orelse return error.InvalidNodeType;

    const point = Frame.user_input.gesturePoint(frame, el);
    // The point is in the owner frame's viewport, as updateHoverTarget expects.
    Frame.user_input.moveSequence(el.ownerFrame(frame) orelse frame, el, .{ .x = point.x, .y = point.y }) catch |err| {
        lp.log.debug(.app, "hover failed", .{ .err = err });
        return error.ActionFailed;
    };
}

pub fn press(node: ?*DOMNode, key: []const u8, frame: *Frame) !void {
    const target: *Element = if (node) |n|
        (n.is(Element) orelse return error.InvalidNodeType)
    else
        Frame.user_input.focusedElement(frame) orelse return error.ActionRefused;
    const info = keyboard.named(alias(key));

    for ([_]keyboard.Direction{ .down, .up }) |direction| {
        keyboard.dispatch(frame, target, direction, &info, &.{}) catch |err| {
            lp.log.debug(.app, "press failed", .{ .err = err, .direction = direction });
            return error.ActionFailed;
        };
    }
}

/// `keyboard.named` takes WebDriver's own key names, in any case.
fn alias(key: []const u8) []const u8 {
    const aliases = [_]struct { []const u8, []const u8 }{
        .{ "return", "Enter" },
        .{ "\n", "Enter" },
        .{ "\\n", "Enter" },
        .{ "esc", "Escape" },
        .{ "\t", "Tab" },
        .{ "space", " " },
        .{ "del", "Delete" },
        .{ "up", "ArrowUp" },
        .{ "down", "ArrowDown" },
        .{ "left", "ArrowLeft" },
        .{ "right", "ArrowRight" },
    };
    for (aliases) |entry| {
        const from, const to = entry;
        if (std.ascii.eqlIgnoreCase(key, from)) {
            return to;
        }
    }
    return key;
}

pub fn selectOption(node: *DOMNode, value: []const u8, frame: *Frame) !void {
    const el = node.is(Element) orelse return error.InvalidNodeType;
    const select = el.is(Element.Html.Select) orelse return error.InvalidNodeType;

    select.setValue(value, frame) catch |err| {
        lp.log.debug(.app, "select setValue failed", .{ .err = err });
        return error.ActionFailed;
    };

    try dispatchInputAndChangeEvents(el, frame);
}

pub fn setChecked(node: *DOMNode, checked: bool, frame: *Frame) !void {
    const el = node.is(Element) orelse return error.InvalidNodeType;
    const input = el.is(Element.Html.Input) orelse return error.InvalidNodeType;

    if (input._input_type != .checkbox and input._input_type != .radio) {
        return error.InvalidNodeType;
    }

    if (input.getChecked() == checked) {
        return;
    }
    if (input._input_type == .radio and !checked) {
        // A click can never uncheck a radio.
        return error.ActionRefused;
    }

    // The click's activation behavior (EventManager.ActivationState) toggles
    // the state and fires input and change; setting the state up front would
    // make the click undo it, and dispatching input/change here would double
    // them up.
    try click(node, frame);

    if (input.getChecked() != checked) {
        lp.log.debug(.app, "setChecked click prevented", .{});
        return error.ActionRefused;
    }
}

pub fn fill(node: *DOMNode, text: []const u8, frame: *Frame) !void {
    const el = node.is(Element) orelse return error.InvalidNodeType;

    el.focus(frame) catch |err| {
        lp.log.debug(.app, "fill focus failed", .{ .err = err });
    };

    if (el.is(Element.Html.Input)) |input| {
        return fillControl(input, text, frame);
    }
    if (el.is(Element.Html.TextArea)) |textarea| {
        return fillControl(textarea, text, frame);
    }
    if (el.is(Element.Html.Select) != null) {
        return selectOption(node, text, frame);
    }
    return error.InvalidNodeType;
}

/// A control without a caret (date, color, range) takes the value whole, as
/// its picker would. `change` fires right away: nothing commits it on blur.
fn fillControl(ctl: anytype, text: []const u8, frame: *Frame) !void {
    const el = ctl.asElement();
    if (!ctl.acceptsTextEntry()) return error.InvalidNodeType;
    if (!Frame.user_input.acceptsEdit(el)) return error.ActionRefused;

    if (ctl.tracksSelection()) {
        try ctl.select(frame);
        const edited = Frame.user_input.applyEdit(frame, ctl, .{ .insert = text }) catch |err| {
            lp.log.debug(.app, "fill insert failed", .{ .err = err });
            return error.ActionFailed;
        };
        if (!edited) {
            return error.ActionRefused;
        }
        return ctl.dispatchChangeIfEdited(frame);
    }

    ctl.setUserValue(text, frame) catch |err| {
        lp.log.debug(.app, "fill setValue failed", .{ .err = err });
        return error.ActionFailed;
    };
    return dispatchInputAndChangeEvents(el, frame);
}

pub const ScrollResult = struct {
    /// What scrolled. Always the node the caller named, its nearest scroll
    /// container, or the window.
    target: union(enum) {
        window,
        node: *DOMNode,
        container: *DOMNode,
    },
    x: u32,
    y: u32,
};

pub fn scroll(node: ?*DOMNode, x: ?i32, y: ?i32, frame: *Frame) !ScrollResult {
    const n = node orelse {
        frame.window.scrollTo(.{ .opts = .{ .left = x, .top = y } }, null) catch |err| {
            lp.log.debug(.app, "scroll failed", .{ .err = err });
            return error.ActionFailed;
        };
        return .{ .target = .window, .x = frame.window.getScrollX(), .y = frame.window.getScrollY() };
    };
    const el = n.is(Element) orelse return error.InvalidNodeType;

    // A node with no scroll container scrolls itself, not the viewport: the
    // caller named it.
    const target = switch (el.scrollContainer(.{ .x = x != null, .y = y != null }, frame)) {
        .container => |container| container,
        .viewport => el,
    };
    target.scrollTo(.{ .opts = .{ .left = x, .top = y } }, null, frame) catch |err| {
        lp.log.debug(.app, "scroll failed", .{ .err = err });
        return error.ActionFailed;
    };
    return .{
        .target = if (target == el) .{ .node = n } else .{ .container = target.asNode() },
        .x = target.getScrollLeft(frame),
        .y = target.getScrollTop(frame),
    };
}

// Floored to 1 so timeout_ms=0 still gets one check instead of failing outright.
fn remainingMs(timeout_ms: u32, timer: std.Io.Timestamp) u32 {
    const elapsed: u32 = @intCast(timer.untilNow(lp.io, .boot).toMilliseconds());
    return @max(1, timeout_ms -| elapsed);
}

pub fn waitForSelector(selector: [:0]const u8, timeout_ms: u32, frame_id: u32, session: *Session) !*DOMNode {
    const timer: std.Io.Timestamp = .now(lp.io, .boot);
    var runner = session.runner(.{});
    // Polling needs a parsed document, nothing more. Gating on `.load` would
    // re-wait the late-script tail a `waitUntil: domcontentloaded` navigation
    // deliberately skipped.
    try runner.waitForFrame(frame_id, timeout_ms, .{ .until = .domcontentloaded });

    const el = try runner.waitForSelector(frame_id, selector, remainingMs(timeout_ms, timer));
    return el.asNode();
}

pub fn waitForScript(script: [:0]const u8, timeout_ms: u32, frame_id: u32, session: *Session) !void {
    const timer: std.Io.Timestamp = .now(lp.io, .boot);
    var runner = session.runner(.{});
    try runner.waitForFrame(frame_id, timeout_ms, .{ .until = .domcontentloaded });

    return runner.waitForScript(frame_id, script, remainingMs(timeout_ms, timer));
}

/// Fails with `error.Timeout` when the page doesn't reach `state` in time.
pub fn waitForState(state: lp.Config.WaitUntil, timeout_ms: u32, frame_id: u32, session: *Session) !void {
    var runner = session.runner(.{});
    if (try runner.waitForFrameResult(frame_id, timeout_ms, .{ .until = state }) == .timeout) {
        return error.Timeout;
    }
}
