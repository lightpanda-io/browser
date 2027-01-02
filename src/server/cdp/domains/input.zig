// Copyright (C) 2023-2024  Lightpanda (Selecy SAS)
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
const CDP = @import("../CDP.zig");
const Frame = @import("../../../browser/Frame.zig");
const Touch = @import("../../../browser/webapi/event/Touch.zig");

const log = lp.log;

const dom_button = Frame.user_input.mouse_button;

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        dispatchDragEvent,
        dispatchKeyEvent,
        dispatchMouseEvent,
        dispatchTouchEvent,
        insertText,
        setInterceptDrags,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .dispatchDragEvent => return dispatchDragEvent(cmd),
        .dispatchKeyEvent => return dispatchKeyEvent(cmd),
        .dispatchMouseEvent => return dispatchMouseEvent(cmd),
        .dispatchTouchEvent => return dispatchTouchEvent(cmd),
        .insertText => return insertText(cmd),
        .setInterceptDrags => return setInterceptDrags(cmd),
    }
}

// https://chromedevtools.github.io/devtools-protocol/tot/Input/#method-dispatchKeyEvent
fn dispatchKeyEvent(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        type: Type,
        key: []const u8 = "",
        code: ?[]const u8 = null,
        modifiers: u4 = 0,
        text: []const u8 = "",
        autoRepeat: bool = false,
        // Reported as keyCode and which by keydown and keyup, as in Chrome.
        windowsVirtualKeyCode: u32 = 0,
        // Editing commands to run as the keydown's default action, in place of
        // typing its text. Browser Use selects a field's text with `selectAll`
        // before typing over it; Puppeteer sends them on macOS.
        commands: []const []const u8 = &.{},
        // Many optional parameters are not implemented yet, see documentation url.

        const Type = enum {
            keyDown,
            keyUp,
            rawKeyDown,
            char,
        };
    })) orelse return error.InvalidParams;

    try cmd.sendResult(null, .{});

    const target = cmd.target() catch return;
    // Keys go to the focused frame, which is an iframe's when one has focus.
    const frame = Frame.user_input.focusedFrame(target.mainFrame() orelse return);

    // Chrome types text only for an event carrying it: a keyDown with `text`
    // (Puppeteer, Playwright) or a `char` (chromedp, after a text-less keyDown).
    // Puppeteer and Playwright send rawKeyDown, which never types text, for keys
    // like Backspace, the arrows and Escape.
    const text: ?[]const u8 = if (params.text.len == 0 or params.type == .rawKeyDown) null else params.text;
    const KeyboardEvent = @import("../../../browser/webapi/event/KeyboardEvent.zig");
    const modifiers = cdpModifiers(params.modifiers);
    const opts: KeyboardEvent.Options = .{
        .key = if (params.key.len > 0) params.key else params.text,
        .code = params.code,
        .keyCode = params.windowsVirtualKeyCode,
        .repeat = params.autoRepeat,
        .altKey = modifiers.alt,
        .ctrlKey = modifiers.ctrl,
        .metaKey = modifiers.meta,
        .shiftKey = modifiers.shift,
    };

    switch (params.type) {
        .keyDown, .rawKeyDown => {
            // Chrome runs commands up to the first it can't execute. One that
            // runs handles the keydown: no keypress, no text, and a following
            // `char` is dropped.
            const runs_command = params.commands.len > 0 and isSelectAll(params.commands[0]);
            const event = try KeyboardEvent.initTrusted(comptime .wrap("keydown"), opts, frame);
            const prevented = try Frame.user_input.triggerKeyDown(frame, event, if (runs_command) null else text);
            target.suppress_next_char = (prevented or runs_command) and text == null;
            if (!prevented) {
                try runEditingCommands(frame, params.commands);
            }
        },
        .keyUp => {
            const event = try KeyboardEvent.initTrusted(comptime .wrap("keyup"), opts, frame);
            try Frame.user_input.triggerKeyUp(frame, event);
        },
        .char => {
            const t = text orelse return;
            if (target.suppress_next_char) {
                target.suppress_next_char = false;
                return;
            }
            const element = Frame.user_input.focusedElement(frame) orelse return;
            const event = try KeyboardEvent.initTrusted(comptime .wrap("keypress"), opts, frame);
            try Frame.user_input.typeChar(frame, element, event, t);
        },
    }
}

// Chrome looks editing commands up by name, ignoring case, and stops at the
// first it can't execute.
fn runEditingCommands(frame: *Frame, commands: []const []const u8) !void {
    for (commands) |command| {
        if (!isSelectAll(command)) {
            log.debug(.not_implemented, "Input.dispatchKeyEvent", .{ .param = "commands", .command = command });
            return;
        }
        try Frame.user_input.selectAll(frame);
    }
}

fn isSelectAll(command: []const u8) bool {
    return std.ascii.eqlIgnoreCase(command, "selectAll");
}

// https://chromedevtools.github.io/devtools-protocol/tot/Input/#method-dispatchMouseEvent
fn dispatchMouseEvent(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        x: f64,
        y: f64,
        type: Type,
        button: Button = .none,
        clickCount: i32 = 0,
        // Alt=1, Ctrl=2, Meta=4, Shift=8, as for dispatchKeyEvent.
        modifiers: u4 = 0,
        deltaX: f64 = 0,
        deltaY: f64 = 0,
        // Many optional parameters are not implemented yet, see documentation url.

        const Type = enum {
            mousePressed,
            mouseReleased,
            mouseMoved,
            mouseWheel,
        };

        // https://chromedevtools.github.io/devtools-protocol/tot/Input/#type-MouseButton
        const Button = enum {
            none,
            left,
            middle,
            right,
            back,
            forward,
        };
    })) orelse return error.InvalidParams;

    try cmd.sendResult(null, .{});

    const target = cmd.target() catch return;
    const frame = target.mainFrame() orelse return;

    // Map the CDP button name to the DOM MouseEvent.button value.
    // https://developer.mozilla.org/en-US/docs/Web/API/MouseEvent/button
    const button: i32 = switch (params.button) {
        .none, .left => dom_button.main,
        .middle => dom_button.auxiliary,
        .right => dom_button.secondary,
        .back => dom_button.fourth,
        .forward => dom_button.fifth,
    };

    const modifiers = cdpModifiers(params.modifiers);
    switch (params.type) {
        .mousePressed => try Frame.user_input.triggerMousePress(frame, params.x, params.y, button, params.clickCount, modifiers),
        .mouseReleased => try Frame.user_input.triggerMouseRelease(frame, params.x, params.y, button, params.clickCount, modifiers),
        .mouseMoved => try Frame.user_input.triggerMouseMove(frame, params.x, params.y, modifiers),
        .mouseWheel => try Frame.user_input.triggerMouseWheel(frame, params.x, params.y, params.deltaX, params.deltaY, modifiers),
    }
    // result already sent
}

/// https://chromedevtools.github.io/devtools-protocol/tot/Input/#method-dispatchTouchEvent
///
/// Single contact only: more than one point is InvalidParams, where Chrome
/// would open more contacts. touchEnd takes zero or one point (Playwright
/// sends none, Puppeteer the released one); touchCancel must be empty, as in
/// Chrome. Touch.identifier is an i32, so a fractional or out-of-range id
/// fails to parse, where Chrome truncates.
fn dispatchTouchEvent(cmd: *CDP.Command) !void {
    const params = (cmd.params(struct {
        type: Type,
        modifiers: u4 = 0,
        touchPoints: []const Touch.Point,

        const Type = enum {
            touchStart,
            touchMove,
            touchEnd,
            touchCancel,
        };
    }) catch return error.InvalidParams) orelse return error.InvalidParams;

    switch (params.type) {
        .touchStart, .touchMove => if (params.touchPoints.len != 1) return error.InvalidParams,
        .touchEnd => if (params.touchPoints.len > 1) return error.InvalidParams,
        .touchCancel => if (params.touchPoints.len != 0) return error.InvalidParams,
    }

    const target = cmd.target() catch {
        try cmd.sendResult(null, .{});
        return;
    };
    const frame = target.mainFrame() orelse {
        try cmd.sendResult(null, .{});
        return;
    };

    switch (params.type) {
        .touchStart => {
            if (frame.page.input_touch.contact != null) return error.InvalidParams;
        },
        .touchMove, .touchEnd, .touchCancel => {
            const contact = frame.page.input_touch.contact orelse return error.InvalidParams;
            if (params.touchPoints.len == 1 and params.touchPoints[0].id != contact.point.id) {
                return error.InvalidParams;
            }
        },
    }

    try cmd.sendResult(null, .{});

    const point: ?Touch.Point = if (params.touchPoints.len == 1) params.touchPoints[0] else null;
    const modifiers = cdpModifiers(params.modifiers);

    switch (params.type) {
        .touchStart => try Frame.user_input.touchStart(frame, null, point.?, modifiers),
        .touchMove => try Frame.user_input.touchMove(frame, null, point.?, modifiers),
        .touchEnd => try Frame.user_input.touchEnd(frame, point, modifiers),
        .touchCancel => try Frame.user_input.touchCancel(frame, modifiers),
    }
}

// https://chromedevtools.github.io/devtools-protocol/tot/Input/#method-dispatchDragEvent
//
// A drag from outside the page. DragData.files is not implemented.
fn dispatchDragEvent(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        type: Type,
        x: f64,
        y: f64,
        data: Frame.user_input.DragData,
        modifiers: u4 = 0,

        const Type = enum {
            dragEnter,
            dragOver,
            drop,
            dragCancel,
        };
    })) orelse return error.InvalidParams;

    try cmd.sendResult(null, .{});

    const target = cmd.target() catch return;
    const frame = target.mainFrame() orelse return;

    const typ: Frame.user_input.DragType = switch (params.type) {
        .dragEnter => .enter,
        .dragOver => .over,
        .drop => .drop,
        .dragCancel => .cancel,
    };
    try Frame.user_input.triggerDrag(frame, typ, params.x, params.y, params.data, cdpModifiers(params.modifiers));
}

// https://chromedevtools.github.io/devtools-protocol/tot/Input/#method-setInterceptDrags
//
// Playwright enables this around every mouse move with the left button down.
// Mouse input never starts a drag here, so there is no Input.dragIntercepted
// to send, as in Chrome when the press is not on a draggable element.
fn setInterceptDrags(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        enabled: bool,
    })) orelse return error.InvalidParams;

    if (cmd.target()) |target| {
        target.intercept_drags = params.enabled;
    } else |_| {}
    try cmd.sendResult(null, .{});
}

fn cdpModifiers(bits: u4) Frame.user_input.Modifiers {
    return .{
        .alt = bits & 1 != 0,
        .ctrl = bits & 2 != 0,
        .meta = bits & 4 != 0,
        .shift = bits & 8 != 0,
    };
}

// https://chromedevtools.github.io/devtools-protocol/tot/Input/#method-insertText
fn insertText(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        text: []const u8, // The text to insert
    })) orelse return error.InvalidParams;

    const target = cmd.target() catch return;
    const frame = Frame.user_input.focusedFrame(target.mainFrame() orelse return);

    try Frame.user_input.insertText(frame, params.text);

    try cmd.sendResult(null, .{});
}

const testing = @import("../testing.zig");

test "cdp.input: insertText is a user edit for tooLong" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    try frame.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\const inp = document.getElementById('inp');
        \\inp.maxLength = 3;
        \\inp.value = 'abcdef';
        \\inp.focus();
    , null);
    try testing.expect((try ls.local.compileAndRun("inp.validity.tooLong === false", null)).isTrue());

    try ctx.processMessage(.{ .id = 1, .method = "Input.insertText", .params = .{ .text = "g" } });
    try testing.expect((try ls.local.compileAndRun("inp.value === 'abcdefg' && inp.validity.tooLong === true", null)).isTrue());

    _ = try ls.local.compileAndRun("inp.value = 'abcdefgh'", null);
    try testing.expect((try ls.local.compileAndRun("inp.validity.tooLong === false", null)).isTrue());
}

test "cdp.input: rawKeyDown dispatches keydown for keys without text" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    try frame.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\const inp = document.getElementById('inp');
        \\inp.value = 'abc';
        \\inp.focus();
        \\inp.setSelectionRange(3, 3);
        \\window.keys = [];
        \\inp.addEventListener('keydown', (e) => keys.push(e.key));
    , null);

    // What Puppeteer and Playwright send for keyboard.press('Backspace').
    try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchKeyEvent", .params = .{ .type = "rawKeyDown", .key = "Backspace", .code = "Backspace" } });
    try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyUp", .key = "Backspace", .code = "Backspace" } });
    try testing.expect((try ls.local.compileAndRun("keys.join() === 'Backspace' && inp.value === 'ab'", null)).isTrue());
}

test "cdp.input: dispatchKeyEvent exposes autoRepeat on keyboard events" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\document.getElementById('inp').focus();
        \\window.keys = [];
        \\for (const type of ['keydown', 'keypress', 'keyup']) {
        \\  document.addEventListener(type, (e) => keys.push(e.type + ':' + e.key + ':' + e.repeat));
        \\}
    , null);

    const Step = struct {
        type: []const u8,
        key: []const u8 = "Backspace",
        text: []const u8 = "",
        autoRepeat: ?bool = null,
    };
    const steps = [_]Step{
        .{ .type = "keyDown" },
        .{ .type = "keyDown", .autoRepeat = true },
        .{ .type = "keyUp" },
        .{ .type = "rawKeyDown", .autoRepeat = false },
        .{ .type = "rawKeyDown", .autoRepeat = true },
        .{ .type = "keyUp" },
        .{ .type = "keyDown", .key = "a", .text = "a", .autoRepeat = true },
        .{ .type = "keyUp", .key = "a", .autoRepeat = true },
        .{ .type = "char", .key = "a", .text = "a", .autoRepeat = true },
    };
    for (steps, 1..) |step, id| {
        const message = try std.json.Stringify.valueAlloc(testing.arena_allocator, .{
            .id = id,
            .method = "Input.dispatchKeyEvent",
            .params = step,
        }, .{ .emit_null_optional_fields = false });
        try ctx.processMessage(message);
        try ctx.expectSentResult(null, .{ .id = id });
    }

    const actual = try (try ls.local.compileAndRun("keys.join(',')", null)).toStringSlice();
    const expected = "keydown:Backspace:false,keydown:Backspace:true,keyup:Backspace:false," ++
        "keydown:Backspace:false,keydown:Backspace:true,keyup:Backspace:false,keydown:a:true,keypress:a:true,keyup:a:true,keypress:a:true";
    try testing.expectEqualSlices(u8, expected, actual);
}

test "cdp.input: dispatchKeyEvent runs the selectAll editing command" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    try frame.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\const inp = document.getElementById('inp');
        \\inp.value = 'old';
        \\inp.focus();
        \\inp.setSelectionRange(3, 3);
    , null);

    // Browser Use's agent recipe: a bare "a" carrying the command, no modifier.
    try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchKeyEvent", .params = .{ .type = "rawKeyDown", .key = "a", .code = "KeyA", .commands = &[_][]const u8{"selectAll"} } });
    try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyUp", .key = "a", .code = "KeyA" } });
    try testing.expect((try ls.local.compileAndRun("inp.selectionStart === 0 && inp.selectionEnd === 3", null)).isTrue());
    try ctx.processMessage(.{ .id = 3, .method = "Input.insertText", .params = .{ .text = "new" } });
    try testing.expect((try ls.local.compileAndRun("inp.value === 'new'", null)).isTrue());

    // Names are matched without case, as Chrome does ("SelectAll" from Browser Use's fill_input).
    _ = try ls.local.compileAndRun("inp.setSelectionRange(3, 3)", null);
    try ctx.processMessage(.{ .id = 4, .method = "Input.dispatchKeyEvent", .params = .{ .type = "rawKeyDown", .key = "a", .code = "KeyA", .commands = &[_][]const u8{"SelectAll"} } });
    try testing.expect((try ls.local.compileAndRun("inp.selectionStart === 0 && inp.selectionEnd === 3", null)).isTrue());

    // A cancelled keydown runs no command.
    _ = try ls.local.compileAndRun("inp.setSelectionRange(3, 3); inp.addEventListener('keydown', (e) => e.preventDefault())", null);
    try ctx.processMessage(.{ .id = 5, .method = "Input.dispatchKeyEvent", .params = .{ .type = "rawKeyDown", .key = "a", .code = "KeyA", .commands = &[_][]const u8{"selectAll"} } });
    try testing.expect((try ls.local.compileAndRun("inp.selectionStart === 3 && inp.selectionEnd === 3", null)).isTrue());
}

test "cdp.input: dispatchKeyEvent editing command replaces the key's text" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    try frame.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\const inp = document.getElementById('inp');
        \\inp.focus();
        \\var keypresses = 0;
        \\inp.addEventListener('keypress', () => keypresses += 1);
        \\function reset() { inp.value = 'old'; inp.setSelectionRange(3, 3); }
        \\reset();
    , null);

    // A command that runs takes the place of the keydown's text: no keypress, no "a".
    try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "a", .code = "KeyA", .text = "a", .commands = &[_][]const u8{"selectAll"} } });
    try testing.expect((try ls.local.compileAndRun("inp.value === 'old' && inp.selectionStart === 0 && inp.selectionEnd === 3 && keypresses === 0", null)).isTrue());

    // And drops the char that follows a rawKeyDown (chromedp).
    _ = try ls.local.compileAndRun("reset()", null);
    try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchKeyEvent", .params = .{ .type = "rawKeyDown", .key = "a", .code = "KeyA", .commands = &[_][]const u8{"selectAll"} } });
    try ctx.processMessage(.{ .id = 3, .method = "Input.dispatchKeyEvent", .params = .{ .type = "char", .key = "a", .text = "a" } });
    try testing.expect((try ls.local.compileAndRun("inp.value === 'old' && inp.selectionStart === 0 && inp.selectionEnd === 3 && keypresses === 0", null)).isTrue());

    // A command that can't run leaves the key's text alone and stops the commands after it.
    _ = try ls.local.compileAndRun("reset()", null);
    try ctx.processMessage(.{ .id = 4, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "a", .code = "KeyA", .text = "a", .commands = &[_][]const u8{ "bogus", "selectAll" } } });
    try testing.expect((try ls.local.compileAndRun("inp.value === 'olda' && inp.selectionStart === 4 && inp.selectionEnd === 4 && keypresses === 1", null)).isTrue());

    // Unless the command before it ran.
    _ = try ls.local.compileAndRun("reset()", null);
    try ctx.processMessage(.{ .id = 5, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "a", .code = "KeyA", .text = "a", .commands = &[_][]const u8{ "selectAll", "bogus" } } });
    try testing.expect((try ls.local.compileAndRun("inp.value === 'old' && inp.selectionStart === 0 && inp.selectionEnd === 3 && keypresses === 1", null)).isTrue());
}

test "cdp.input: insertText replaces select()ed value of email and number inputs" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    try frame.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    // What Playwright's fill() does: select() then Input.insertText.
    _ = try ls.local.compileAndRun(
        \\const inp = document.getElementById('inp');
        \\inp.type = 'email';
        \\inp.value = 'old@example.com';
        \\inp.select();
        \\inp.focus();
    , null);
    try ctx.processMessage(.{ .id = 1, .method = "Input.insertText", .params = .{ .text = "new@example.com" } });
    try testing.expect((try ls.local.compileAndRun("inp.value === 'new@example.com'", null)).isTrue());

    _ = try ls.local.compileAndRun("inp.type = 'number'; inp.value = '12'; inp.select();", null);
    try ctx.processMessage(.{ .id = 2, .method = "Input.insertText", .params = .{ .text = "345" } });
    try testing.expect((try ls.local.compileAndRun("inp.value === '345'", null)).isTrue());

    // The caret lands at the end of the sanitized value, not of the inserted text.
    _ = try ls.local.compileAndRun("inp.type = 'text'; inp.value = 'ab'; inp.select();", null);
    try ctx.processMessage(.{ .id = 3, .method = "Input.insertText", .params = .{ .text = "c\nd" } });
    try testing.expect((try ls.local.compileAndRun("inp.value === 'cd' && inp.selectionStart === 2", null)).isTrue());
}

test "cdp.input: keyboard input goes to the focused element inside an iframe" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/input_focused_frame.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    _ = try ls.local.compileAndRun("document.getElementById('f').contentDocument.getElementById('inner').focus()", null);

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.insertText",
        .params = .{ .text = "ab" },
    });
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "c", .text = "c" },
    });
    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyUp", .key = "c" },
    });

    const inner = try ls.local.compileAndRun("document.getElementById('f').contentDocument.getElementById('inner').value", null);
    try testing.expectEqual("abc", try inner.toStringSlice());
    const outer = try ls.local.compileAndRun("document.getElementById('outer').value", null);
    try testing.expectEqual("", try outer.toStringSlice());
}

test "cdp.input: keyboard input goes to the focused element inside a shadow root" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/input_shadow_keys.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    _ = try ls.local.compileAndRun("input.focus()", null);

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "a", .text = "a" },
    });
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyUp", .key = "a" },
    });
    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.insertText",
        .params = .{ .text = "bc" },
    });

    try testing.expect((try ls.local.compileAndRun(
        "input.value === 'abc' && keys.join() === 'a' && document.activeElement.id === 'host'",
        null,
    )).isTrue());
}

test "cdp.input: dispatchMouseEvent mouseMoved fires hover events" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    // Register listeners for the full enter sequence on #hoverTarget, then read
    // its (faux-layout) position so we can target it precisely.
    _ = try ls.local.compileAndRun(
        \\const t = document.getElementById('hoverTarget');
        \\t.addEventListener('mousemove', () => { window.moved = true; });
        \\t.addEventListener('mouseenter', () => { window.entered = true; });
    , null);

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseMoved", .x = rect_x, .y = rect_y },
    });

    const result = try ls.local.compileAndRun("window.hovered === true && window.entered === true && window.moved === true", null);
    try testing.expect(result.isTrue());
}

test "cdp.input: dispatchMouseEvent mouseReleased fires mouseup" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    _ = try ls.local.compileAndRun(
        \\document.getElementById('hoverTarget')
        \\  .addEventListener('mouseup', () => { window.released = true; });
    , null);

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseReleased", .x = rect_x, .y = rect_y },
    });

    const result = try ls.local.compileAndRun("window.released === true", null);
    try testing.expect(result.isTrue());
}

test "cdp.input: dispatchMouseEvent modifiers reach the mouse events" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    _ = try ls.local.compileAndRun(
        \\window.seen = [];
        \\for (const t of ['mousemove', 'mousedown', 'mouseup', 'click', 'wheel']) {
        \\  document.getElementById('hoverTarget').addEventListener(t, (e) => {
        \\    window.seen.push(t + ':' + [e.altKey, e.ctrlKey, e.metaKey, e.shiftKey].map(Number).join(''));
        \\  });
        \\}
    , null);

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().y", null)).toF64();

    // Shift (8) on the move, Alt+Ctrl (1|2) on the press, Meta (4) on the release:
    // each event reports the modifiers its own message carried.
    try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchMouseEvent", .params = .{ .type = "mouseMoved", .x = rect_x, .y = rect_y, .modifiers = 8 } });
    try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchMouseEvent", .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 1, .modifiers = 3 } });
    try ctx.processMessage(.{ .id = 3, .method = "Input.dispatchMouseEvent", .params = .{ .type = "mouseReleased", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 1, .modifiers = 4 } });

    try ctx.processMessage(.{ .id = 4, .method = "Input.dispatchMouseEvent", .params = .{ .type = "mouseWheel", .x = rect_x, .y = rect_y, .deltaY = 1, .modifiers = 15 } });
    try ctx.processMessage(.{ .id = 5, .method = "Input.dispatchMouseEvent", .params = .{ .type = "mouseWheel", .x = rect_x, .y = rect_y, .deltaY = 1 } });

    const result = try ls.local.compileAndRun("window.seen.join(' ') === 'mousemove:0001 mousedown:1100 mouseup:0010 click:0010 wheel:1111 wheel:0000'", null);
    try testing.expect(result.isTrue());
}

test "cdp.input: dispatchMouseEvent button activation events match Chrome" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    _ = try ls.local.compileAndRun(
        \\window.clicks = [];
        \\for (const t of ['mousedown', 'mouseup', 'click', 'auxclick', 'contextmenu']) {
        \\  document.getElementById('hoverTarget')
        \\    .addEventListener(t, (e) => { window.clicks.push(t + ':' + e.button); });
        \\}
    , null);

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().y", null)).toF64();

    const presses = [_]struct { button: []const u8, click_count: i32, expected: []const u8 }{
        .{ .button = "middle", .click_count = 1, .expected = "mousedown:1 mouseup:1 auxclick:1" },
        .{ .button = "right", .click_count = 1, .expected = "mousedown:2 contextmenu:2 mouseup:2 auxclick:2" },
        .{ .button = "back", .click_count = 1, .expected = "mousedown:3 mouseup:3 auxclick:3" },
        .{ .button = "forward", .click_count = 1, .expected = "mousedown:4 mouseup:4 auxclick:4" },
        .{ .button = "left", .click_count = 0, .expected = "mousedown:0 mouseup:0" },
        .{ .button = "right", .click_count = 0, .expected = "mousedown:2 contextmenu:2 mouseup:2" },
    };
    var id: u32 = 1;
    for (presses) |press| {
        _ = try ls.local.compileAndRun("window.clicks = []", null);
        try ctx.processMessage(.{
            .id = id,
            .method = "Input.dispatchMouseEvent",
            .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = press.button, .clickCount = press.click_count },
        });
        try ctx.processMessage(.{
            .id = id + 1,
            .method = "Input.dispatchMouseEvent",
            .params = .{ .type = "mouseReleased", .x = rect_x, .y = rect_y, .button = press.button, .clickCount = press.click_count },
        });
        id += 2;

        const got = try (try ls.local.compileAndRun("window.clicks.join(' ')", null)).toStringSlice();
        try testing.expectEqual(press.expected, got);
    }
}

test "cdp.input: dispatchMouseEvent mousePressed honors preventDefault for focus" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    // The toolbar idiom: preventDefault() on mousedown keeps focus where it is.
    _ = try ls.local.compileAndRun(
        \\document.getElementById('hoverTarget')
        \\  .addEventListener('mousedown', (e) => { e.preventDefault(); });
        \\document.getElementById('inp').focus();
    , null);

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 1 },
    });

    const kept = try ls.local.compileAndRun("document.activeElement.id === 'inp'", null);
    try testing.expect(kept.isTrue());

    // Without preventDefault the same press moves focus, so the assertion above
    // is testing the gate and not just an inert default action.
    const focus_x = try (try ls.local.compileAndRun("document.getElementById('focusTarget').getBoundingClientRect().x", null)).toF64();
    const focus_y = try (try ls.local.compileAndRun("document.getElementById('focusTarget').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mousePressed", .x = focus_x, .y = focus_y, .button = "left", .clickCount = 1 },
    });

    const moved = try ls.local.compileAndRun("document.activeElement.id === 'focusTarget'", null);
    try testing.expect(moved.isTrue());
}

test "cdp.input: dispatchMouseEvent mouseWheel fires wheel event" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    _ = try ls.local.compileAndRun(
        \\document.getElementById('scrollbox')
        \\  .addEventListener('wheel', (e) => { window.wheelDeltaY = e.deltaY; });
    , null);

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('scrollbox').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('scrollbox').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseWheel", .x = rect_x, .y = rect_y, .deltaY = 40 },
    });

    const result = try ls.local.compileAndRun("window.wheelDeltaY === 40", null);
    try testing.expect(result.isTrue());
}

test "cdp.input: dispatchMouseEvent mouseWheel cancelability follows listener passivity" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    // Only passive listeners: the event is non-cancelable, preventDefault is
    // inert and the scroll happens. Blink's legacy mousewheel fires only on a
    // target with no wheel listener, and sees the event under that name.
    _ = try ls.local.compileAndRun(
        \\const box = document.getElementById('scrollbox');
        \\box.addEventListener('wheel', (e) => { window.passiveCancelable = e.cancelable; e.preventDefault(); }, { passive: true });
        \\box.addEventListener('mousewheel', () => { window.boxLegacy = true; });
        \\document.body.addEventListener('mousewheel', (e) => { window.legacyType = e.type; window.legacyDeltaY = e.deltaY; });
        \\window.bodyWheel = (e) => { window.bodyType = e.type; };
        \\document.body.addEventListener('wheel', window.bodyWheel, { passive: true });
    , null);

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('scrollbox').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('scrollbox').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseWheel", .x = rect_x, .y = rect_y, .deltaY = 40 },
    });
    var result = try ls.local.compileAndRun("window.passiveCancelable === false && window.boxLegacy === undefined && window.bodyType === 'wheel' && window.legacyType === undefined && document.getElementById('scrollbox').scrollTop === 40", null);
    try testing.expect(result.isTrue());

    // Without a wheel listener the body runs its mousewheel listener instead.
    _ = try ls.local.compileAndRun(
        \\document.body.removeEventListener('wheel', window.bodyWheel);
        \\window.bodyType = undefined;
    , null);
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseWheel", .x = rect_x, .y = rect_y, .deltaY = 40 },
    });
    result = try ls.local.compileAndRun("window.bodyType === undefined && window.legacyType === 'mousewheel' && window.legacyDeltaY === 40 && document.getElementById('scrollbox').scrollTop === 80", null);
    try testing.expect(result.isTrue());

    // A non-passive listener makes it cancelable, and preventDefault stops the scroll.
    _ = try ls.local.compileAndRun(
        \\document.getElementById('scrollbox').addEventListener('wheel', (e) => { window.activeCancelable = e.cancelable; e.preventDefault(); });
    , null);
    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseWheel", .x = rect_x, .y = rect_y, .deltaY = 40 },
    });
    result = try ls.local.compileAndRun("window.activeCancelable === true && document.getElementById('scrollbox').scrollTop === 80", null);
    try testing.expect(result.isTrue());

    // A mousewheel listener standing in for wheel is a listener like any
    // other: non-passive, it makes the event cancelable and can cancel the scroll.
    _ = try ls.local.compileAndRun(
        \\document.getElementById('sheetscroll').addEventListener('mousewheel', (e) => { window.sheetCancelable = e.cancelable; e.preventDefault(); });
    , null);
    const sheet_x = try (try ls.local.compileAndRun("document.getElementById('sheetleaf').getBoundingClientRect().x", null)).toF64();
    const sheet_y = try (try ls.local.compileAndRun("document.getElementById('sheetleaf').getBoundingClientRect().y", null)).toF64();
    try ctx.processMessage(.{
        .id = 4,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseWheel", .x = sheet_x, .y = sheet_y, .deltaY = 40 },
    });
    result = try ls.local.compileAndRun("window.sheetCancelable === true && document.getElementById('sheetscroll').scrollTop === 0", null);
    try testing.expect(result.isTrue());
}

test "cdp.input: dispatchMouseEvent mouseWheel scrolls a scroll container, not the viewport" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('scrollbox').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('scrollbox').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseWheel", .x = rect_x, .y = rect_y, .deltaY = 40 },
    });

    const box = try ls.local.compileAndRun("document.getElementById('scrollbox').scrollTop === 40 && window.scrollY === 0", null);
    try testing.expect(box.isTrue());

    // The scroll event is scheduled, not fired inline with the wheel.
    var runner = bc.session.runner(.{});
    try runner.waitForScript(frame._frame_id, "window.scrolled === true", 1000);

    // Per axis: x is not scrollable on the box, so it goes to the viewport.
    _ = try ls.local.compileAndRun("document.getElementById('scrollbox').style.overflow = 'hidden scroll'", null);
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseWheel", .x = rect_x, .y = rect_y, .deltaX = 30, .deltaY = 10 },
    });
    const split = try ls.local.compileAndRun("document.getElementById('scrollbox').scrollTop === 50 && document.getElementById('scrollbox').scrollLeft === 0 && window.scrollX === 30 && window.scrollY === 0", null);
    try testing.expect(split.isTrue());

    // The container may be declared in a stylesheet rather than inline.
    const sheet_x = try (try ls.local.compileAndRun("document.getElementById('sheetleaf').getBoundingClientRect().x", null)).toF64();
    const sheet_y = try (try ls.local.compileAndRun("document.getElementById('sheetleaf').getBoundingClientRect().y", null)).toF64();
    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseWheel", .x = sheet_x, .y = sheet_y, .deltaY = 40 },
    });
    const sheet = try ls.local.compileAndRun("document.getElementById('sheetscroll').scrollTop === 40 && document.getElementById('sheetleaf').scrollTop === 0 && window.scrollY === 0", null);
    try testing.expect(sheet.isTrue());
    try runner.waitForScript(frame._frame_id, "window.sheetScrolled === true", 1000);
}

test "cdp.input: dispatchMouseEvent mouseWheel chains once the container is saturated" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    const leaf_x = try (try ls.local.compileAndRun("document.getElementById('innerleaf').getBoundingClientRect().x", null)).toF64();
    const leaf_y = try (try ls.local.compileAndRun("document.getElementById('innerleaf').getBoundingClientRect().y", null)).toF64();

    // #outerscroll is a 100px box over 516px of content: 500px, below the
    // leaf <p>'s top margin. A wheel latches to one scroller: the container
    // takes the whole delta and keeps what doesn't fit, rather than passing
    // the rest on.
    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseWheel", .x = leaf_x, .y = leaf_y, .deltaY = 1000 },
    });
    const latched = try ls.local.compileAndRun("document.getElementById('outerscroll').scrollTop === 416 && window.scrollY === 0", null);
    try testing.expect(latched.isTrue());

    // Saturated now, so the next wheel latches to the viewport instead.
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseWheel", .x = leaf_x, .y = leaf_y, .deltaY = 100 },
    });
    const chained = try ls.local.compileAndRun("document.getElementById('outerscroll').scrollTop === 416 && window.scrollY === 100", null);
    try testing.expect(chained.isTrue());

    // The container's scroll moved the leaf out of its box, and the viewport
    // moved the box up: aim at the box itself from now on.
    const moved_y = try (try ls.local.compileAndRun("document.getElementById('outerscroll').getBoundingClientRect().y + 50", null)).toF64();

    // overscroll-behavior keeps the latch on a container that can't move, so
    // nothing scrolls at all.
    _ = try ls.local.compileAndRun("document.getElementById('outerscroll').style.overscrollBehavior = 'contain'", null);
    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseWheel", .x = leaf_x, .y = moved_y, .deltaY = 100 },
    });
    const contained = try ls.local.compileAndRun("document.getElementById('outerscroll').scrollTop === 416 && window.scrollY === 100", null);
    try testing.expect(contained.isTrue());

    // Reversing direction latches back to the container, which can move again.
    // The 100 it can't give back stays unscrolled: no split here either.
    _ = try ls.local.compileAndRun("document.getElementById('outerscroll').style.overscrollBehavior = 'auto'", null);
    try ctx.processMessage(.{
        .id = 4,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseWheel", .x = leaf_x, .y = moved_y, .deltaY = -500 },
    });
    const upward = try ls.local.compileAndRun("document.getElementById('outerscroll').scrollTop === 0 && window.scrollY === 100", null);
    try testing.expect(upward.isTrue());
}

test "cdp.input: dispatchMouseEvent mouseWheel on page content scrolls the viewport" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseWheel", .x = rect_x, .y = rect_y, .deltaX = 5, .deltaY = 600 },
    });
    var result = try ls.local.compileAndRun("window.scrollX === 5 && window.scrollY === 600", null);
    try testing.expect(result.isTrue());

    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseWheel", .x = rect_x, .y = rect_y, .deltaY = -200 },
    });
    result = try ls.local.compileAndRun("window.scrollY === 400", null);
    try testing.expect(result.isTrue());

    // No element under the point.
    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseWheel", .x = 100_000, .y = 100_000, .deltaY = 100 },
    });
    result = try ls.local.compileAndRun("window.scrollY === 500", null);
    try testing.expect(result.isTrue());
}

test "cdp.input: dispatchMouseEvent right button fires contextmenu, double-click fires dblclick" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    _ = try ls.local.compileAndRun(
        \\const t = document.getElementById('hoverTarget');
        \\t.addEventListener('mousedown', (e) => { window.downButton ??= e.button; });
        \\t.addEventListener('contextmenu', (e) => { window.ctxButton = e.button; });
        \\t.addEventListener('dblclick', () => { window.dbl = true; });
    , null);

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().y", null)).toF64();

    // Right button: press carries button=2 and fires contextmenu.
    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = "right" },
    });
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseReleased", .x = rect_x, .y = rect_y, .button = "right" },
    });

    // Left button with clickCount 2 fires dblclick.
    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 2 },
    });
    try ctx.processMessage(.{
        .id = 4,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseReleased", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 2 },
    });

    const result = try ls.local.compileAndRun("window.downButton === 2 && window.ctxButton === 2 && window.dbl === true", null);
    try testing.expect(result.isTrue());
}

// A CDP press/release pair fires the full pointer/mouse sequence, with
// mousedown carrying the message's clickCount as its detail (matches Chrome).
test "cdp.input: dispatchMouseEvent mousePressed/mouseReleased fires the full pointer/mouse sequence" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('btn').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('btn').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 1 },
    });
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseReleased", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 1 },
    });

    const result = try ls.local.compileAndRun(
        \\JSON.stringify(window.seq) === JSON.stringify([
        \\  'pointerdown:0:1:0:mouse:true', 'mousedown:0:1:1::true',
        \\  'pointerup:0:0:0:mouse:true', 'mouseup:0:0:1::true', 'click:0:0:1:mouse:true'
        \\])
    , null);
    try testing.expect(result.isTrue());
}

// clickCount 0 (omitted) is preserved as mousedown's detail, not forced to 1:
// Chrome and Firefox both fire detail 0 there, distinct from a detail-1 click.
test "cdp.input: dispatchMouseEvent mousePressed's mousedown detail matches the message's clickCount" {
    const cases = .{
        .{ .click_count = 0, .expect_detail = 0 },
        .{ .click_count = 1, .expect_detail = 1 },
        .{ .click_count = 2, .expect_detail = 2 },
    };
    inline for (cases) |case| {
        var ctx = try testing.context();
        defer ctx.deinit();

        const bc = try ctx.loadBrowserContext(.{});
        const page = try bc.session.createPage();
        const frame = page.frame().?;

        const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
        try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
        try testing.waitForPage(bc);

        var ls: lp.js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        var try_catch: lp.js.TryCatch = undefined;
        try_catch.init(&ls.local);
        defer try_catch.deinit();

        const rect_x = try (try ls.local.compileAndRun("document.getElementById('btn').getBoundingClientRect().x", null)).toF64();
        const rect_y = try (try ls.local.compileAndRun("document.getElementById('btn').getBoundingClientRect().y", null)).toF64();

        try ctx.processMessage(.{
            .id = 1,
            .method = "Input.dispatchMouseEvent",
            .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = "left", .clickCount = case.click_count },
        });

        const expected = std.fmt.comptimePrint("'pointerdown:0:1:0:mouse:true', 'mousedown:0:1:{d}::true'", .{case.expect_detail});
        const script = std.fmt.comptimePrint(
            "JSON.stringify(window.seq) === JSON.stringify([{s}])",
            .{expected},
        );
        const result = try ls.local.compileAndRun(script, null);
        try testing.expect(result.isTrue());
    }
}

// clickCount reaches the release half too: a clickCount-2 pair carries
// detail 2 on mousedown/mouseup/click and fires dblclick.
test "cdp.input: clickCount 2 on press and release puts detail 2 on mousedown, mouseup, click and fires dblclick" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    _ = try ls.local.compileAndRun(
        \\window.sawDbl = false;
        \\document.getElementById('btn').addEventListener('dblclick', () => { window.sawDbl = true; });
    , null);

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('btn').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('btn').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 2 },
    });
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseReleased", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 2 },
    });

    const result = try ls.local.compileAndRun(
        \\JSON.stringify(window.seq) === JSON.stringify([
        \\  'pointerdown:0:1:0:mouse:true', 'mousedown:0:1:2::true',
        \\  'pointerup:0:0:0:mouse:true', 'mouseup:0:0:2::true', 'click:0:0:2:mouse:true'
        \\]) && window.sawDbl === true
    , null);
    try testing.expect(result.isTrue());
}

// clickCount must reach the chorded-press mousedown, not only the first press.
test "cdp.input: a chorded mousedown carries the press message's clickCount as its detail" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('btn').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('btn').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 1 },
    });
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = "right", .clickCount = 2 },
    });

    const result = try ls.local.compileAndRun(
        \\JSON.stringify(window.seq) === JSON.stringify([
        \\  'pointerdown:0:1:0:mouse:true', 'mousedown:0:1:1::true',
        \\  'mousedown:2:3:2::true'
        \\])
    , null);
    try testing.expect(result.isTrue());
}

// A pointerdown cancelled on the press message must still suppress mouseup on
// the separate release message, with no state carried by the caller.
test "cdp.input: a cancelled pointerdown suppresses mousedown and mouseup across the split mousePressed/mouseReleased calls" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('btnPreventDefault').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('btnPreventDefault').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 1 },
    });
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseReleased", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 1 },
    });

    const result = try ls.local.compileAndRun(
        \\JSON.stringify(window.seqPrevented) === JSON.stringify(['pointerdown', 'pointerup', 'click'])
    , null);
    try testing.expect(result.isTrue());
}

// A disabled control gets the pointer events, contextmenu and auxclick, but no
// mouse events or click. Matches Chrome.
test "cdp.input: a disabled button gets only pointer and context events" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('btnDisabled').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('btnDisabled').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 1 },
    });
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseReleased", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 1 },
    });
    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = "right", .clickCount = 1 },
    });
    try ctx.processMessage(.{
        .id = 4,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseReleased", .x = rect_x, .y = rect_y, .button = "right", .clickCount = 1 },
    });

    const result = try ls.local.compileAndRun(
        \\JSON.stringify(window.disabledEvents) === JSON.stringify([
        \\  'pointerdown', 'pointerup', 'pointerdown', 'contextmenu', 'pointerup', 'auxclick'
        \\])
    , null);
    try testing.expect(result.isTrue());
}

// The pointerdown is cancelled, so no compat mouse events fire. Matches Chrome.
test "cdp.input: a mouse chord fires pointermove for the mid-gesture button change, not a second pointerdown/pointerup" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('btnChord').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('btnChord').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 1 },
    });
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = "right", .clickCount = 1 },
    });
    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseReleased", .x = rect_x, .y = rect_y, .button = "right", .clickCount = 1 },
    });
    try ctx.processMessage(.{
        .id = 4,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseReleased", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 1 },
    });

    const result = try ls.local.compileAndRun(
        \\JSON.stringify(window.seqChord) === JSON.stringify([
        \\  'pointerdown:1', 'pointermove:3', 'contextmenu:3', 'pointermove:1', 'auxclick:1', 'pointerup:0'
        \\])
    , null);
    try testing.expect(result.isTrue());
}

// A primary release mid-chord reports the still-held mask on its click, not 0
// (confirmed against Chrome and Firefox).
test "cdp.input: a primary click fired mid-chord carries the still-held buttons mask" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('btnChord').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('btnChord').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 1 },
    });
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mousePressed", .x = rect_x, .y = rect_y, .button = "right", .clickCount = 1 },
    });
    // Left releases first this time, while right is still held.
    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseReleased", .x = rect_x, .y = rect_y, .button = "left", .clickCount = 1 },
    });
    try ctx.processMessage(.{
        .id = 4,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseReleased", .x = rect_x, .y = rect_y, .button = "right", .clickCount = 1 },
    });

    const result = try ls.local.compileAndRun(
        \\JSON.stringify(window.seqChord) === JSON.stringify([
        \\  'pointerdown:1', 'pointermove:3', 'contextmenu:3', 'pointermove:2', 'click:2', 'pointerup:0'
        \\])
    , null);
    try testing.expect(result.isTrue());
}

test "cdp.input: chorded mousedown focuses its target unless pointerdown or mousedown was cancelled" {
    inline for (.{ "none", "mousedown", "pointerdown" }) |cancel| {
        var ctx = try testing.context();
        defer ctx.deinit();

        const bc = try ctx.loadBrowserContext(.{});
        const page = try bc.session.createPage();
        const frame = page.frame().?;
        try frame.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{ .reason = .address_bar, .kind = .{ .push = null } });
        try testing.waitForPage(bc);

        var ls: lp.js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        var try_catch: lp.js.TryCatch = undefined;
        try_catch.init(&ls.local);
        defer try_catch.deinit();

        _ = try ls.local.compileAndRun("window.cancelAt = '" ++ cancel ++ "';" ++
            \\document.getElementById('inp').focus();
            \\document.getElementById('inp').addEventListener('pointerdown', e => {
            \\  if (window.cancelAt === 'pointerdown') e.preventDefault();
            \\});
            \\window.chordMouseDowns = 0;
            \\document.getElementById('keyTarget').addEventListener('mousedown', e => {
            \\  window.chordMouseDowns++;
            \\  if (window.cancelAt === 'mousedown') e.preventDefault();
            \\});
        , null);

        const first_x = try (try ls.local.compileAndRun("document.getElementById('inp').getBoundingClientRect().x", null)).toF64();
        const first_y = try (try ls.local.compileAndRun("document.getElementById('inp').getBoundingClientRect().y", null)).toF64();
        const second_x = try (try ls.local.compileAndRun("document.getElementById('keyTarget').getBoundingClientRect().x", null)).toF64();
        const second_y = try (try ls.local.compileAndRun("document.getElementById('keyTarget').getBoundingClientRect().y", null)).toF64();
        try ctx.processMessage(.{
            .id = 1,
            .method = "Input.dispatchMouseEvent",
            .params = .{ .type = "mousePressed", .x = first_x, .y = first_y, .button = "left" },
        });
        try ctx.processMessage(.{
            .id = 2,
            .method = "Input.dispatchMouseEvent",
            .params = .{ .type = "mousePressed", .x = second_x, .y = second_y, .button = "right" },
        });

        // Check before any release/click activation can change focus.
        const result = try ls.local.compileAndRun(
            \\document.activeElement.id === (window.cancelAt === 'none' ? 'keyTarget' : 'inp') &&
            \\window.chordMouseDowns === (window.cancelAt === 'pointerdown' ? 0 : 1)
        , null);
        try testing.expect(result.isTrue());
    }
}

// Puppeteer sends radius and force 0.5; Chrome passes them through unchanged.
test "cdp.input: dispatchTouchEvent reports the client's radius, angle and force" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\window.seen = [];
        \\const target = document.getElementById('hoverTarget');
        \\for (const type of ['touchstart', 'touchend']) {
        \\  target.addEventListener(type, e => {
        \\    const t = e.changedTouches[0];
        \\    seen.push([t.radiusX, t.radiusY, t.rotationAngle, t.force]);
        \\  });
        \\}
    , null);
    const x = try (try ls.local.compileAndRun("target.getBoundingClientRect().x", null)).toF64();
    const y = try (try ls.local.compileAndRun("target.getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{
            .{ .x = x, .y = y, .radiusX = 0.5, .radiusY = 0.5, .force = 0.5 },
        } },
    });

    // Chrome defaults each omitted radius independently to 1.
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchEnd", .touchPoints = &.{
            .{ .x = x, .y = y, .radiusX = 3, .rotationAngle = 45 },
        } },
    });

    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{
            .{ .x = x, .y = y, .radiusY = 4 },
        } },
    });

    try testing.expect((try ls.local.compileAndRun(
        \\JSON.stringify(seen) === JSON.stringify([[0.5, 0.5, 0, 0.5], [3, 1, 45, 1], [1, 4, 0, 1]])
    , null)).isTrue());
}

test "cdp.input: dispatchTouchEvent touchStart populates touches/targetTouches/changedTouches" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    _ = try ls.local.compileAndRun(
        \\const t = document.getElementById('hoverTarget');
        \\t.addEventListener('touchstart', (e) => {
        \\  const touch = e.touches[0];
        \\  window.result = e.touches.length === 1 &&
        \\    e.targetTouches.length === 1 &&
        \\    e.changedTouches.length === 1 &&
        \\    touch.target === t &&
        \\    touch === e.changedTouches[0] &&
        \\    e.touches !== e.targetTouches &&
        \\    touch.pageX === touch.clientX &&
        \\    touch.pageY === touch.clientY &&
        \\    touch.screenX === touch.clientX &&
        \\    touch.screenY === touch.clientY &&
        \\    touch.radiusX === 1 &&
        \\    touch.radiusY === 1 &&
        \\    touch.rotationAngle === 0 &&
        \\    touch.force === 1;
        \\  window.touchX = touch.clientX;
        \\  window.touchY = touch.clientY;
        \\});
    , null);

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = rect_x, .y = rect_y }} },
    });

    const result = try ls.local.compileAndRun("window.result === true && window.touchX === document.getElementById('hoverTarget').getBoundingClientRect().x && window.touchY === document.getElementById('hoverTarget').getBoundingClientRect().y", null);
    try testing.expect(result.isTrue());
}

test "cdp.input: dispatchTouchEvent preserves each event's modifier keys" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\window.touchModifiers = [];
        \\for (const type of ['touchstart', 'touchmove', 'touchend', 'touchcancel']) {
        \\  document.addEventListener(type, e => {
        \\    touchModifiers.push([e.type, e.altKey, e.ctrlKey, e.metaKey, e.shiftKey]);
        \\  });
        \\}
    , null);

    // The move leaves the slop, or no touchmove would fire.
    const steps = .{
        .{ "touchStart", 1, 0 },
        .{ "touchMove", 2, 20 },
        .{ "touchEnd", 4, 0 },
        .{ "touchStart", 15, 0 },
        .{ "touchCancel", 8, 0 },
    };
    inline for (steps, 1..) |step, id| {
        const is_lift = comptime std.mem.eql(u8, step[0], "touchEnd") or std.mem.eql(u8, step[0], "touchCancel");
        try ctx.processMessage(.{
            .id = id,
            .method = "Input.dispatchTouchEvent",
            .params = .{ .type = step[0], .modifiers = step[1], .touchPoints = if (is_lift) &.{} else &.{.{ .x = 0, .y = step[2] }} },
        });
    }
    // Omitted modifiers reset to false, even after a modified gesture.
    try ctx.processMessage(.{
        .id = 6,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = 0, .y = 0 }} },
    });

    try testing.expect((try ls.local.compileAndRun(
        \\JSON.stringify(touchModifiers) === JSON.stringify([
        \\  ['touchstart', true, false, false, false],
        \\  ['touchmove', false, true, false, false],
        \\  ['touchend', false, false, true, false],
        \\  ['touchstart', true, true, true, true],
        \\  ['touchcancel', false, false, false, true],
        \\  ['touchstart', false, false, false, false]
        \\])
    , null)).isTrue());
}

test "cdp.input: dispatchTouchEvent touchEnd empties touches but keeps changedTouches" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    _ = try ls.local.compileAndRun(
        \\const t = document.getElementById('hoverTarget');
        \\t.addEventListener('touchend', (e) => {
        \\  window.result = e.touches.length === 0 &&
        \\    e.targetTouches.length === 0 &&
        \\    e.changedTouches.length === 1 &&
        \\    e.changedTouches[0].target === t &&
        \\    e.changedTouches[0].clientX === t.getBoundingClientRect().x &&
        \\    e.changedTouches[0].clientY === t.getBoundingClientRect().y;
        \\});
    , null);

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = rect_x, .y = rect_y }} },
    });
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchEnd", .touchPoints = &.{} },
    });

    const result = try ls.local.compileAndRun("window.result === true", null);
    try testing.expect(result.isTrue());
}

// Playwright's touchscreen.tap(400, 3000) on a short page; Chrome completes
// the sequence.
test "cdp.input: dispatchTouchEvent a touchStart past every element still opens a contact" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = 0, .y = 3000 }} },
    });
    try testing.expect(frame.page.input_touch.contact != null);

    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchEnd", .touchPoints = &.{} },
    });
    try testing.expect(frame.page.input_touch.contact == null);
}

test "cdp.input: dispatchTouchEvent empty touchStart is InvalidParams" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    _ = try bc.session.createPage();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{} },
    });
    try ctx.expectSentError(-31998, "InvalidParams", .{ .id = 1 });
}

test "cdp.input: dispatchTouchEvent a multi-contact touchStart/touchMove is InvalidParams" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    _ = try bc.session.createPage();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{ .{ .x = 0, .y = 0 }, .{ .x = 10, .y = 10 } } },
    });
    try ctx.expectSentError(-31998, "InvalidParams", .{ .id = 1 });

    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchMove", .touchPoints = &.{ .{ .x = 0, .y = 0 }, .{ .x = 10, .y = 10 } } },
    });
    try ctx.expectSentError(-31998, "InvalidParams", .{ .id = 2 });
}

test "cdp.input: dispatchTouchEvent empty touchEnd with no active contact is InvalidParams" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    _ = try bc.session.createPage();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchEnd", .touchPoints = &.{} },
    });
    try ctx.expectSentError(-31998, "InvalidParams", .{ .id = 1 });
}

test "cdp.input: dispatchTouchEvent touchMove with no active contact is InvalidParams" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    _ = try bc.session.createPage();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchMove", .touchPoints = &.{.{ .x = 0, .y = 0 }} },
    });
    try ctx.expectSentError(-31998, "InvalidParams", .{ .id = 1 });
}

test "cdp.input: dispatchTouchEvent tracks the client's chosen id and rejects mismatches" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\window.touchEvents = [];
        \\const target = document.getElementById('hoverTarget');
        \\for (const type of ['touchstart', 'touchmove', 'touchend']) {
        \\  target.addEventListener(type, e => {
        \\    const t = e.changedTouches[0];
        \\    touchEvents.push([e.type, t.identifier, t.clientX, t.clientY]);
        \\  });
        \\}
    , null);
    const x = try (try ls.local.compileAndRun("target.getBoundingClientRect().x", null)).toF64();
    const y = try (try ls.local.compileAndRun("target.getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = x, .y = y, .id = 0.5 }} },
    });
    try ctx.expectSentError(-31998, "InvalidParams", .{ .id = 1 });
    try testing.expect(frame.page.input_touch.contact == null);

    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = x, .y = y, .id = 7 }} },
    });
    try testing.expectEqual(@as(i32, 7), frame.page.input_touch.contact.?.point.id);

    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchMove", .touchPoints = &.{.{ .x = x + 100, .y = y + 100, .id = 8 }} },
    });
    try ctx.expectSentError(-31998, "InvalidParams", .{ .id = 3 });
    try testing.expectEqual(x, frame.page.input_touch.contact.?.point.x);
    try testing.expectEqual(y, frame.page.input_touch.contact.?.point.y);

    try ctx.processMessage(.{
        .id = 4,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchMove", .touchPoints = &.{.{ .x = x + 1, .y = y + 20, .id = 7 }} },
    });

    try ctx.processMessage(.{
        .id = 5,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchEnd", .touchPoints = &.{.{ .x = x + 1, .y = y + 20, .id = 8 }} },
    });
    try ctx.expectSentError(-31998, "InvalidParams", .{ .id = 5 });
    try testing.expect(frame.page.input_touch.contact != null);

    try ctx.processMessage(.{
        .id = 6,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchEnd", .touchPoints = &.{.{ .x = x + 1, .y = y + 20, .id = 7 }} },
    });
    try testing.expect(frame.page.input_touch.contact == null);
    try testing.expect((try ls.local.compileAndRun(
        \\JSON.stringify(touchEvents) === JSON.stringify([
        \\  ['touchstart', 7, target.getBoundingClientRect().x, target.getBoundingClientRect().y],
        \\  ['touchmove', 7, target.getBoundingClientRect().x + 1, target.getBoundingClientRect().y + 20],
        \\  ['touchend', 7, target.getBoundingClientRect().x + 1, target.getBoundingClientRect().y + 20]
        \\])
    , null)).isTrue());
}

test "cdp.input: dispatchTouchEvent a second touchStart while a contact is active is InvalidParams" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\document.getElementById('hoverTarget')
        \\  .addEventListener('touchstart', () => { window.starts = (window.starts || 0) + 1; });
    , null);

    const first_x = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().x", null)).toF64();
    const first_y = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().y", null)).toF64();
    const other_x = try (try ls.local.compileAndRun("document.getElementById('btn').getBoundingClientRect().x", null)).toF64();
    const other_y = try (try ls.local.compileAndRun("document.getElementById('btn').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = first_x, .y = first_y }} },
    });

    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = other_x, .y = other_y }} },
    });
    try ctx.expectSentError(-31998, "InvalidParams", .{ .id = 2 });

    _ = try ls.local.compileAndRun(
        \\document.getElementById('hoverTarget')
        \\  .addEventListener('touchend', (e) => {
        \\    window.endedOnOriginal = e.changedTouches[0].clientX === document.getElementById('hoverTarget').getBoundingClientRect().x;
        \\  });
    , null);
    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchEnd", .touchPoints = &.{} },
    });

    const result = try ls.local.compileAndRun("window.starts === 1 && window.endedOnOriginal === true", null);
    try testing.expect(result.isTrue());
}

// Puppeteer releases without an intervening touchMove.
test "cdp.input: dispatchTouchEvent a touchEnd carrying the released point is accepted" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\const t = document.getElementById('hoverTarget');
        \\t.addEventListener('touchend', (e) => {
        \\  const touch = e.changedTouches[0];
        \\  window.endTarget = touch.target === t;
        \\  window.endX = touch.clientX;
        \\  window.endY = touch.clientY;
        \\});
    , null);

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().y", null)).toF64();
    const end_x = rect_x + 5;
    const end_y = rect_y + 9;

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = rect_x, .y = rect_y }} },
    });

    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchEnd", .touchPoints = &.{.{ .x = end_x, .y = end_y }} },
    });
    try testing.expect(frame.page.input_touch.contact == null);

    const result = try ls.local.compileAndRun(
        "window.endTarget === true && window.endX === " ++ "document.getElementById('hoverTarget').getBoundingClientRect().x + 5" ++
            " && window.endY === document.getElementById('hoverTarget').getBoundingClientRect().y + 9",
        null,
    );
    try testing.expect(result.isTrue());

    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = rect_x, .y = rect_y }} },
    });
    try testing.expect(frame.page.input_touch.contact != null);
}

test "cdp.input: dispatchTouchEvent rejects populated touchCancel without lifting contact" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\const t = document.getElementById('hoverTarget');
        \\t.addEventListener('touchcancel', (e) => {
        \\  const touch = e.changedTouches[0];
        \\  window.cancelable = e.cancelable;
        \\  window.cancelX = touch.clientX;
        \\  window.cancelY = touch.clientY;
        \\});
    , null);

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().y", null)).toF64();
    const cancel_x = rect_x + 3;
    const cancel_y = rect_y + 4;

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = rect_x, .y = rect_y }} },
    });
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchCancel", .touchPoints = &.{.{ .x = cancel_x, .y = cancel_y }} },
    });
    try ctx.expectSentError(-31998, "InvalidParams", .{ .id = 2 });
    try testing.expect(frame.page.input_touch.contact != null);

    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchCancel", .touchPoints = &.{} },
    });
    try testing.expect(frame.page.input_touch.contact == null);

    const result = try ls.local.compileAndRun(
        "window.cancelable === false && window.cancelX === " ++ "document.getElementById('hoverTarget').getBoundingClientRect().x" ++
            " && window.cancelY === document.getElementById('hoverTarget').getBoundingClientRect().y",
        null,
    );
    try testing.expect(result.isTrue());
}

test "cdp.input: dispatchTouchEvent a multi-point touchEnd/touchCancel is InvalidParams" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const rect_x = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().y", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = rect_x, .y = rect_y }} },
    });

    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchEnd", .touchPoints = &.{ .{ .x = rect_x, .y = rect_y }, .{ .x = rect_x, .y = rect_y, .id = 1 } } },
    });
    try ctx.expectSentError(-31998, "InvalidParams", .{ .id = 2 });
}

test "cdp.input: dispatchKeyEvent Tab runs sequential focus navigation" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    // Three controls whose tabindex order (1, 2, 3) differs from document
    // order (2, 1, 3): focus order must follow tabindex, not the tree.
    _ = try ls.local.compileAndRun(
        \\document.body.innerHTML =
        \\  '<input id="i2" tabindex="2">' +
        \\  '<button id="b1" tabindex="1">b</button>' +
        \\  '<select id="s3" tabindex="3"></select>';
    , null);

    // Nothing focused yet → activeElement is <body>.
    try testing.expect((try ls.local.compileAndRun("document.activeElement === document.body", null)).isTrue());

    // First Tab → lowest positive tabindex (#b1), regardless of document order.
    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "Tab", .code = "Tab" },
    });
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'b1'", null)).isTrue());

    // Second Tab → next in tabindex order (#i2).
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "Tab", .code = "Tab" },
    });
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'i2'", null)).isTrue());

    // Shift+Tab (modifiers bit 8) walks backward → back to #b1.
    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "Tab", .code = "Tab", .modifiers = 8 },
    });
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'b1'", null)).isTrue());
}

test "cdp.input: Tab from negative tabindex moves forward in DOM order" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;
    try frame.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{
        .reason = .address_bar,
        .kind = .{ .push = null },
    });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.innerHTML = `<a href="/search">Edit search</a><h1 id="heading" tabindex="-1">Results</h1><button id="next">Sort results</button>`;
        \\document.getElementById('heading').focus();
    , null);
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'heading'", null)).isTrue());
    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "Tab", .code = "Tab" },
    });
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'next'", null)).isTrue());
}

test "cdp.input: Tab from negative tabindex moves backward in DOM order with positive stops" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;
    try frame.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{
        .reason = .address_bar,
        .kind = .{ .push = null },
    });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.innerHTML = `<button tabindex="4">Earlier tree stop</button><button id="next" tabindex="1">Edit search</button><h1 id="heading" tabindex="-2">Results</h1><button tabindex="-1">Skip</button><button>Sort results</button>`;
        \\document.getElementById('heading').focus();
    , null);
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'heading'", null)).isTrue());
    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "Tab", .code = "Tab", .modifiers = 8 },
    });
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'next'", null)).isTrue());
}

test "cdp.input: Tab from positive SVG tabindex uses sequential order" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;
    try frame.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{
        .reason = .address_bar,
        .kind = .{ .push = null },
    });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.innerHTML = `<button id="first" tabindex="1">First</button><svg><rect id="current" tabindex="2" width="20" height="20"/></svg><button id="next" tabindex="3">Next</button><button id="last">Last</button>`;
        \\document.getElementById('current').focus();
    , null);
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'current'", null)).isTrue());
    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "Tab", .code = "Tab" },
    });
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'next'", null)).isTrue());
    _ = try ls.local.compileAndRun("document.getElementById('current').focus()", null);
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "Tab", .code = "Tab", .modifiers = 8 },
    });
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'first'", null)).isTrue());
}

test "cdp.input: Tab from editing host without tabindex uses document order" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;
    try frame.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{
        .reason = .address_bar,
        .kind = .{ .push = null },
    });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.innerHTML = `<button id="first">First</button><div id="current" contenteditable="true">Edit</div><button id="next">Next</button>`;
        \\document.getElementById('current').focus();
    , null);
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'current'", null)).isTrue());
    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "Tab", .code = "Tab" },
    });
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'next'", null)).isTrue());
    _ = try ls.local.compileAndRun("document.getElementById('current').focus()", null);
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "Tab", .code = "Tab", .modifiers = 8 },
    });
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'first'", null)).isTrue());
}

test "cdp.input: dispatchKeyEvent Tab skips elements focus() refuses" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.innerHTML =
        \\  '<button id="a">a</button>' +
        \\  '<button id="hidden" style="display:none">h</button>' +
        \\  '<div inert><button id="inert">i</button></div>' +
        \\  '<button id="b">b</button>' +
        \\  '<button id="hidden_last" style="display:none">h</button>';
        \\document.getElementById('a').focus();
    , null);
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'a'", null)).isTrue());

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "Tab", .code = "Tab" },
    });
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'b'", null)).isTrue());

    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "Tab", .code = "Tab" },
    });
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'a'", null)).isTrue());

    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "Tab", .code = "Tab", .modifiers = 8 },
    });
    try testing.expect((try ls.local.compileAndRun("document.activeElement.id === 'b'", null)).isTrue());
}

test "cdp.input: dispatchKeyEvent beforeinput can veto the edit" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;
    try frame.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{
        .reason = .address_bar,
        .kind = .{ .push = null },
    });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    // A listener that rejects every keystroke, the way masked-input libraries
    // do. Records what it saw so we can assert the event was cancelable.
    _ = try ls.local.compileAndRun(
        \\const inp = document.getElementById('inp');
        \\inp.value = 'ab';
        \\inp.focus();
        \\window.seen = [];
        \\inp.addEventListener('beforeinput', (e) => {
        \\  window.seen.push(['beforeinput', e.cancelable].join(':'));
        \\  e.preventDefault();
        \\  window.seen.push(['defaultPrevented', e.defaultPrevented].join(':'));
        \\});
        \\inp.addEventListener('input', () => window.seen.push('input'));
    , null);

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "c", .text = "c" },
    });

    // The veto held: no character inserted and no `input` event followed.
    try testing.expect((try ls.local.compileAndRun(
        \\inp.value === 'ab' &&
        \\window.seen.join(',') === 'beforeinput:true,defaultPrevented:true'
    , null)).isTrue());

    // Backspace goes through the same pre-edit gate.
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "Backspace", .code = "Backspace" },
    });
    try testing.expect((try ls.local.compileAndRun("inp.value === 'ab'", null)).isTrue());

    // Without the veto, the edit goes through and `input` is dispatched — and
    // `input` itself is not cancelable.
    _ = try ls.local.compileAndRun(
        \\const clone = inp.cloneNode(true);
        \\inp.replaceWith(clone);
        \\clone.focus();
        \\window.seen = [];
        \\clone.addEventListener('input', (e) => window.seen.push(['input', e.cancelable].join(':')));
    , null);

    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "c", .text = "c" },
    });
    try testing.expect((try ls.local.compileAndRun(
        \\clone.value === 'abc' && window.seen.join(',') === 'input:false'
    , null)).isTrue());
}

test "cdp.input: editing keys honor the selection of a default-valued textarea" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    try frame.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    // This <textarea>'s value comes from its child text node — nothing assigns
    // to `value` — so the selection has to clamp against the parsed text.
    _ = try ls.local.compileAndRun(
        \\document.body.innerHTML = '<textarea id="ta">abcdef</textarea>';
        \\const ta = document.getElementById('ta');
        \\ta.focus();
        \\ta.setSelectionRange(2, 4);
    , null);
    try testing.expect((try ls.local.compileAndRun("ta.selectionStart === 2 && ta.selectionEnd === 4", null)).isTrue());

    // Backspace over a range deletes the range, leaving the caret at its start.
    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "Backspace", .code = "Backspace" },
    });
    try testing.expect((try ls.local.compileAndRun("ta.value === 'abef'", null)).isTrue());
    try testing.expect((try ls.local.compileAndRun("ta.selectionStart === 2 && ta.selectionEnd === 2", null)).isTrue());

    // Collapsed caret: Backspace removes the character on its left.
    _ = try ls.local.compileAndRun("ta.setSelectionRange(3, 3)", null);
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "Backspace", .code = "Backspace" },
    });
    try testing.expect((try ls.local.compileAndRun("ta.value === 'abf'", null)).isTrue());
}

test "cdp.input: dispatchKeyEvent caret movement keys move the text entry cursor" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.innerHTML = '<input id="t" type="text"><textarea id="ta"></textarea>';
        \\const t = document.getElementById('t');
        \\const ta = document.getElementById('ta');
        \\const sel = (e) => [e.selectionStart, e.selectionEnd, e.selectionDirection].join(',');
        \\t.focus(); t.value = 'abcdef'; t.setSelectionRange(6, 6);
    , null);

    const Step = struct { key: []const u8, modifiers: u4 = 0, expect: []const u8 };
    const shift = 8;

    // <input>: plain moves collapse, Shift extends from the anchor, a plain
    // arrow on a selection collapses to its edge, ArrowUp/ArrowDown reach the
    // ends of a single-line value.
    const input_steps = [_]Step{
        .{ .key = "ArrowLeft", .expect = "5,5,none" },
        .{ .key = "ArrowRight", .expect = "6,6,none" },
        .{ .key = "Home", .expect = "0,0,none" },
        .{ .key = "End", .expect = "6,6,none" },
        .{ .key = "ArrowUp", .expect = "0,0,none" },
        .{ .key = "ArrowDown", .expect = "6,6,none" },
        .{ .key = "ArrowRight", .expect = "6,6,none" },
        .{ .key = "ArrowLeft", .modifiers = shift, .expect = "5,6,backward" },
        .{ .key = "Home", .modifiers = shift, .expect = "0,6,backward" },
        .{ .key = "ArrowLeft", .expect = "0,0,none" },
        .{ .key = "ArrowLeft", .expect = "0,0,none" },
        .{ .key = "End", .modifiers = shift, .expect = "0,6,forward" },
        .{ .key = "ArrowLeft", .modifiers = shift, .expect = "0,5,forward" },
        .{ .key = "ArrowRight", .expect = "5,5,none" },
    };
    var id: u32 = 1;
    for (input_steps) |step| {
        try ctx.processMessage(.{
            .id = id,
            .method = "Input.dispatchKeyEvent",
            .params = .{ .type = "keyDown", .key = step.key, .code = step.key, .modifiers = step.modifiers },
        });
        id += 1;
        const got = try (try ls.local.compileAndRun("sel(t)", null)).toStringSlice();
        try testing.expectEqualSlices(u8, step.expect, got);
    }

    // Type-then-correct: move back two characters and insert in the middle.
    _ = try ls.local.compileAndRun("t.setSelectionRange(6, 6)", null);
    for (0..2) |_| {
        try ctx.processMessage(.{
            .id = id,
            .method = "Input.dispatchKeyEvent",
            .params = .{ .type = "keyDown", .key = "ArrowLeft", .code = "ArrowLeft" },
        });
        id += 1;
    }
    try ctx.processMessage(.{ .id = id, .method = "Input.insertText", .params = .{ .text = "X" } });
    id += 1;
    try testing.expect((try ls.local.compileAndRun("t.value === 'abcdXef' && sel(t) === '5,5,none'", null)).isTrue());

    // Moves step over whole UTF-8 sequences, never landing inside one.
    _ = try ls.local.compileAndRun("t.value = 'aé'; t.setSelectionRange(t.value.length, t.value.length)", null);
    try ctx.processMessage(.{
        .id = id,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "ArrowLeft", .code = "ArrowLeft" },
    });
    id += 1;
    try ctx.processMessage(.{ .id = id, .method = "Input.insertText", .params = .{ .text = "X" } });
    id += 1;
    try testing.expect((try ls.local.compileAndRun("t.value === 'aXé'", null)).isTrue());

    // A caret set from JS counts UTF-16 code units, so text goes after the é.
    _ = try ls.local.compileAndRun("t.value = 'éa'; t.setSelectionRange(1, 1)", null);
    try ctx.processMessage(.{ .id = id, .method = "Input.insertText", .params = .{ .text = "X" } });
    id += 1;
    try testing.expect((try ls.local.compileAndRun("t.value === 'éXa' && sel(t) === '2,2,none'", null)).isTrue());

    // <textarea>: Home/End stop at the enclosing line break, ArrowLeft crosses it.
    _ = try ls.local.compileAndRun("ta.focus(); ta.value = 'ab\\ncd'; ta.setSelectionRange(5, 5)", null);
    const textarea_steps = [_]Step{
        .{ .key = "Home", .expect = "3,3,none" },
        .{ .key = "End", .expect = "5,5,none" },
        .{ .key = "Home", .modifiers = shift, .expect = "3,5,backward" },
        .{ .key = "ArrowLeft", .expect = "3,3,none" },
        .{ .key = "ArrowLeft", .expect = "2,2,none" },
    };
    for (textarea_steps) |step| {
        try ctx.processMessage(.{
            .id = id,
            .method = "Input.dispatchKeyEvent",
            .params = .{ .type = "keyDown", .key = step.key, .code = step.key, .modifiers = step.modifiers },
        });
        id += 1;
        const got = try (try ls.local.compileAndRun("sel(ta)", null)).toStringSlice();
        try testing.expectEqualSlices(u8, step.expect, got);
    }
}

test "cdp.input: dispatchKeyEvent Ctrl+A selects the whole value" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.innerHTML = '<input id="t" type="text"><textarea id="ta"></textarea>';
        \\const t = document.getElementById('t');
        \\const ta = document.getElementById('ta');
        \\const sel = (e) => [e.selectionStart, e.selectionEnd].join(',');
    , null);

    const alt = 1;
    const ctrl = 2;
    const meta = 4;
    const shift = 8;
    const Step = struct { setup: [:0]const u8, key: []const u8, modifiers: u4, expect: [:0]const u8 };
    const steps = [_]Step{
        // the Puppeteer/Playwright way to clear a field: select all, then delete
        .{ .setup = "t.focus(); t.value = 'hello'; t.setSelectionRange(2, 2)", .key = "a", .modifiers = ctrl, .expect = "sel(t) === '0,5'" },
        .{ .setup = "t.focus(); t.value = 'hello'; t.setSelectionRange(2, 2)", .key = "A", .modifiers = ctrl, .expect = "sel(t) === '0,5'" },
        .{ .setup = "ta.focus(); ta.value = 'ab\\ncd'; ta.setSelectionRange(1, 1)", .key = "a", .modifiers = ctrl, .expect = "sel(ta) === '0,5'" },
        // Meta+A, Ctrl+Alt+A and Ctrl+Shift+A do nothing in Chrome on Linux
        .{ .setup = "t.focus(); t.value = 'hello'; t.setSelectionRange(2, 2)", .key = "a", .modifiers = meta, .expect = "sel(t) === '2,2'" },
        .{ .setup = "t.focus(); t.value = 'hello'; t.setSelectionRange(2, 2)", .key = "a", .modifiers = ctrl | alt, .expect = "sel(t) === '2,2'" },
        .{ .setup = "t.focus(); t.value = 'hello'; t.setSelectionRange(2, 2)", .key = "A", .modifiers = ctrl | shift, .expect = "sel(t) === '2,2'" },
    };

    var id: u32 = 1;
    for (steps) |step| {
        _ = try ls.local.compileAndRun(step.setup, null);
        try ctx.processMessage(.{
            .id = id,
            .method = "Input.dispatchKeyEvent",
            .params = .{ .type = "keyDown", .key = step.key, .code = "KeyA", .modifiers = step.modifiers },
        });
        id += 1;
        try testing.expect((try ls.local.compileAndRun(step.expect, null)).isTrue());
    }

    // a keydown from script has no default action, as in Chrome
    try testing.expect((try ls.local.compileAndRun(
        \\t.focus(); t.value = 'hello'; t.setSelectionRange(2, 2);
        \\t.dispatchEvent(new KeyboardEvent('keydown', { key: 'a', ctrlKey: true, bubbles: true, cancelable: true }));
        \\t.dispatchEvent(new KeyboardEvent('keydown', { key: 'Backspace', bubbles: true, cancelable: true }));
        \\t.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', bubbles: true, cancelable: true }));
        \\t.value === 'hello' && sel(t) === '2,2' && document.activeElement === t
    , null)).isTrue());

    _ = try ls.local.compileAndRun("t.focus(); t.value = 'hello'; t.setSelectionRange(5, 5)", null);
    try ctx.processMessage(.{
        .id = id,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "a", .code = "KeyA", .modifiers = ctrl },
    });
    id += 1;
    try ctx.processMessage(.{
        .id = id,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "Backspace", .code = "Backspace" },
    });
    try testing.expect((try ls.local.compileAndRun("t.value === ''", null)).isTrue());
}

// chromedp's SendKeys shape: a text-less keyDown, the char with the text, keyUp.
test "cdp.input: dispatchKeyEvent text-less keyDown then char types once" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\const inp = document.getElementById('inp');
        \\inp.value = '';
        \\inp.focus();
        \\window.events = [];
        \\for (const t of ['keydown', 'keypress', 'input', 'keyup']) {
        \\  inp.addEventListener(t, (e) => window.events.push(t + ':' + (e.key ?? inp.value)));
        \\}
    , null);

    try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "h", .code = "KeyH" } });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try testing.expect((try ls.local.compileAndRun("inp.value === '' && window.events.join(',') === 'keydown:h'", null)).isTrue());

    try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchKeyEvent", .params = .{ .type = "char", .key = "h", .text = "h" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ctx.processMessage(.{ .id = 3, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyUp", .key = "h", .code = "KeyH" } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try testing.expect((try ls.local.compileAndRun(
        \\inp.value === 'h' && window.events.join(',') === 'keydown:h,keypress:h,input:h,keyup:h'
    , null)).isTrue());

    // A char without text has nothing to type.
    try ctx.processMessage(.{ .id = 4, .method = "Input.dispatchKeyEvent", .params = .{ .type = "char", .key = "Enter" } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try testing.expect((try ls.local.compileAndRun("inp.value === 'h' && window.events.length === 4", null)).isTrue());

    // A keyDown with text but no key (Puppeteer's shape for some keys) types it.
    try ctx.processMessage(.{ .id = 5, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .text = "z" } });
    try ctx.expectSentResult(null, .{ .id = 5 });
    try testing.expect((try ls.local.compileAndRun("inp.value === 'hz'", null)).isTrue());

    // Enter's char is "\r": a line break in a <textarea>, never a literal "\r".
    _ = try ls.local.compileAndRun(
        \\const ta = document.createElement('textarea');
        \\document.body.appendChild(ta);
        \\ta.value = 'one';
        \\ta.focus();
        \\ta.addEventListener('input', (e) => window.taInput = e.inputType + ':' + e.data);
    , null);
    try ctx.processMessage(.{ .id = 6, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "Enter", .code = "Enter" } });
    try ctx.expectSentResult(null, .{ .id = 6 });
    try ctx.processMessage(.{ .id = 7, .method = "Input.dispatchKeyEvent", .params = .{ .type = "char", .key = "Enter", .text = "\r" } });
    try ctx.expectSentResult(null, .{ .id = 7 });
    try ctx.processMessage(.{ .id = 8, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyUp", .key = "Enter", .code = "Enter" } });
    try ctx.expectSentResult(null, .{ .id = 8 });
    try testing.expect((try ls.local.compileAndRun("ta.value === 'one\\n' && window.taInput === 'insertLineBreak:null'", null)).isTrue());
}

test "cdp.input: a readonly textarea fires beforeinput for typed text only, a disabled one nothing" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    // As in Chrome, typed text reaches beforeinput before the readonly
    // control refuses it; Backspace and Enter fire no edit event.
    _ = try ls.local.compileAndRun(
        \\const ta = document.createElement('textarea');
        \\document.body.appendChild(ta);
        \\ta.value = 'ro';
        \\ta.readOnly = true;
        \\ta.focus();
        \\window.edits = [];
        \\for (const t of ['beforeinput', 'input']) ta.addEventListener(t, (e) => window.edits.push(t + ':' + e.inputType));
    , null);
    try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "x", .text = "x" } });
    try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "Backspace", .code = "Backspace" } });
    try ctx.processMessage(.{ .id = 3, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "Enter", .code = "Enter", .text = "\r" } });
    try ctx.processMessage(.{ .id = 4, .method = "Input.insertText", .params = .{ .text = "y" } });
    try testing.expect((try ls.local.compileAndRun(
        \\ta.value === 'ro' && window.edits.join() === 'beforeinput:insertText,beforeinput:insertText'
    , null)).isTrue());

    // A disabled control fires nothing, not even for typed text.
    _ = try ls.local.compileAndRun("ta.readOnly = false; ta.disabled = true; window.edits = [];", null);
    try ctx.processMessage(.{ .id = 5, .method = "Input.insertText", .params = .{ .text = "z" } });
    try testing.expect((try ls.local.compileAndRun("ta.value === 'ro' && window.edits.length === 0", null)).isTrue());
}

test "cdp.input: dispatchKeyEvent char honors keypress and beforeinput vetoes" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    // keypress fires before beforeinput, so it sees the digits the latter vetoes.
    _ = try ls.local.compileAndRun(
        \\const inp = document.getElementById('inp');
        \\inp.value = '';
        \\inp.focus();
        \\window.keypresses = [];
        \\inp.addEventListener('keypress', (e) => {
        \\  window.keypresses.push(e.key);
        \\  if (e.key === 'x') e.preventDefault();
        \\});
        \\inp.addEventListener('beforeinput', (e) => {
        \\  if (/[0-9]/.test(e.data)) e.preventDefault();
        \\});
    , null);

    var id: u32 = 1;
    for ("a1x2b") |c| {
        const key: []const u8 = &.{c};
        try ctx.processMessage(.{ .id = id, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = key } });
        try ctx.expectSentResult(null, .{ .id = id });
        id += 1;
        try ctx.processMessage(.{ .id = id, .method = "Input.dispatchKeyEvent", .params = .{ .type = "char", .key = key, .text = key } });
        try ctx.expectSentResult(null, .{ .id = id });
        id += 1;
    }
    try testing.expect((try ls.local.compileAndRun(
        \\inp.value === 'ab' && window.keypresses.join('') === 'a1x2b'
    , null)).isTrue());
}

test "cdp.input: dispatchKeyEvent legacy keyCode, which and charCode" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    // Editors such as ProseMirror read keyCode on keydown and cancel what
    // they take for Delete (46) or an arrow key (37-40).
    _ = try ls.local.compileAndRun(
        \\const inp = document.getElementById('inp');
        \\inp.value = '';
        \\inp.focus();
        \\window.events = [];
        \\for (const t of ['keydown', 'keypress', 'keyup']) {
        \\  inp.addEventListener(t, (e) => window.events.push(t + ':' + e.keyCode + '/' + e.which + '/' + e.charCode));
        \\}
        \\inp.addEventListener('keydown', (e) => {
        \\  if (e.keyCode === 46 || (e.keyCode >= 37 && e.keyCode <= 40)) e.preventDefault();
        \\});
    , null);

    // Puppeteer and Playwright send windowsVirtualKeyCode with every key:
    // keydown and keyup report it, keypress reports the character's code point.
    try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = ".", .code = "Period", .text = ".", .windowsVirtualKeyCode = 190 } });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyUp", .key = ".", .code = "Period", .windowsVirtualKeyCode = 190 } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ctx.processMessage(.{ .id = 3, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "%", .code = "Digit5", .text = "%", .modifiers = 8, .windowsVirtualKeyCode = 53 } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.processMessage(.{ .id = 4, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyUp", .key = "%", .code = "Digit5", .modifiers = 8, .windowsVirtualKeyCode = 53 } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try testing.expect((try ls.local.compileAndRun(
        \\inp.value === '.%' && window.events.join() ===
        \\  'keydown:190/190/0,keypress:46/46/46,keyup:190/190/0,' +
        \\  'keydown:53/53/0,keypress:37/37/37,keyup:53/53/0'
    , null)).isTrue());

    // Without windowsVirtualKeyCode the code comes from `code`, then from the
    // US layout position of `key`, never from the character itself.
    _ = try ls.local.compileAndRun("inp.value = ''; window.events = [];", null);
    try ctx.processMessage(.{ .id = 5, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "-", .code = "NumpadSubtract", .text = "-" } });
    try ctx.expectSentResult(null, .{ .id = 5 });
    try ctx.processMessage(.{ .id = 6, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "(", .text = "(" } });
    try ctx.expectSentResult(null, .{ .id = 6 });
    try ctx.processMessage(.{ .id = 7, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "ж", .text = "ж" } });
    try ctx.expectSentResult(null, .{ .id = 7 });
    try ctx.processMessage(.{ .id = 8, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "a", .text = "a" } });
    try ctx.expectSentResult(null, .{ .id = 8 });
    try testing.expect((try ls.local.compileAndRun(
        \\inp.value === '-(жa' && window.events.join() ===
        \\  'keydown:109/109/0,keypress:45/45/45,' +
        \\  'keydown:57/57/0,keypress:40/40/40,' +
        \\  'keydown:0/0/0,keypress:1078/1078/1078,' +
        \\  'keydown:65/65/0,keypress:97/97/97'
    , null)).isTrue());
}

test "cdp.input: dispatchKeyEvent cancelled keyDown suppresses its char" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\const inp = document.getElementById('inp');
        \\inp.value = '';
        \\inp.focus();
        \\window.keypresses = [];
        \\inp.addEventListener('keydown', (e) => { if (e.key === 'x') e.preventDefault(); });
        \\inp.addEventListener('keypress', (e) => window.keypresses.push(e.key));
    , null);

    // The char in the same message (keyDown with text) and in the next one
    // (chromedp) are both dropped.
    try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "x", .text = "x" } });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "x" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ctx.processMessage(.{ .id = 3, .method = "Input.dispatchKeyEvent", .params = .{ .type = "char", .key = "x", .text = "x" } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try testing.expect((try ls.local.compileAndRun("inp.value === '' && window.keypresses.length === 0", null)).isTrue());

    try ctx.processMessage(.{ .id = 4, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "y" } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try ctx.processMessage(.{ .id = 5, .method = "Input.dispatchKeyEvent", .params = .{ .type = "char", .key = "y", .text = "y" } });
    try ctx.expectSentResult(null, .{ .id = 5 });
    try testing.expect((try ls.local.compileAndRun("inp.value === 'y' && window.keypresses.join('') === 'y'", null)).isTrue());
}

// Enter, as chromedp sends it: keyDown, a "\r" char, keyUp. Buttons click
// after their keypress; the form submits at most once.
test "cdp.input: dispatchKeyEvent Enter clicks buttons and submits once" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.insertAdjacentHTML('beforeend', '<form id=f>' +
        \\  '<input id=text><input id=check type=checkbox><input id=submit type=submit>' +
        \\  '<button id=button>go</button><input id=ibutton type=button><input id=reset type=reset></form>');
        \\const form = document.getElementById('f');
        \\form.addEventListener('submit', (e) => {
        \\  e.preventDefault();
        \\  window.events.push('submit');
        \\});
        \\// Only the focused control's keypress and click are recorded.
        \\for (const t of ['keypress', 'click']) {
        \\  form.addEventListener(t, (e) => {
        \\    if (e.target === document.activeElement) window.events.push(t);
        \\  }, true);
        \\}
        \\window.arm = (id) => {
        \\  window.events = [];
        \\  document.getElementById(id).focus();
        \\};
    , null);

    const cases = [_]struct { id: []const u8, expect: []const u8 }{
        .{ .id = "text", .expect = "keypress submit" },
        .{ .id = "check", .expect = "keypress submit" },
        .{ .id = "submit", .expect = "keypress click submit" },
        .{ .id = "button", .expect = "keypress click submit" },
        .{ .id = "ibutton", .expect = "keypress click" },
        .{ .id = "reset", .expect = "keypress click" },
    };

    var id: u32 = 1;
    for (cases) |c| {
        var buf: [32]u8 = undefined;
        _ = try ls.local.compileAndRun(try std.mem.print(&buf, "arm('{s}')", .{c.id}), null);

        try ctx.processMessage(.{ .id = id, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "Enter", .code = "Enter" } });
        try ctx.expectSentResult(null, .{ .id = id });
        id += 1;
        try ctx.processMessage(.{ .id = id, .method = "Input.dispatchKeyEvent", .params = .{ .type = "char", .key = "Enter", .text = "\r" } });
        try ctx.expectSentResult(null, .{ .id = id });
        id += 1;
        try ctx.processMessage(.{ .id = id, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyUp", .key = "Enter", .code = "Enter" } });
        try ctx.expectSentResult(null, .{ .id = id });
        id += 1;

        const got = try (try ls.local.compileAndRun("window.events.join(' ')", null)).toStringSlice();
        try testing.expectEqualSlices(u8, c.expect, got);
    }
}

// Enter in a text field clicks the form's default button (its first submit
// button in tree order), which then submits with itself as the submitter.
// Without a default button the form submits itself, unless more than one
// field blocks implicit submission.
test "cdp.input: dispatchKeyEvent Enter in a field submits through the default button" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.insertAdjacentHTML('beforeend',
        \\  '<form id=a><input id=a_text name=q><input id=a_go type=submit name=search value=Go><button id=a_go2>2</button></form>' +
        \\  '<form id=b><input id=b_text><button id=b_go disabled>go</button></form>' +
        \\  '<form id=c><fieldset disabled><button id=c_go>go</button></fieldset><input id=c_text></form>' +
        \\  '<form id=d><input id=d_text name=q><input type=checkbox><input type=hidden></form>' +
        \\  '<form id=e><input id=e_text><input type=email></form>' +
        \\  '<input id=f_go type=submit form=f name=out value=1><form id=f><input id=f_text><button id=f_go2>2</button></form>');
        \\window.events = [];
        \\document.addEventListener('click', (e) => window.events.push('click:' + e.target.id), true);
        \\document.addEventListener('submit', (e) => {
        \\  e.preventDefault();
        \\  const s = e.submitter;
        \\  const entries = Array.from(new FormData(e.target, s)).map(([k, v]) => k + '=' + v).join('&');
        \\  window.events.push('submit:' + (s ? s.id : 'null') + ':' + entries);
        \\}, true);
        \\window.arm = (id) => {
        \\  window.events = [];
        \\  document.getElementById(id).focus();
        \\};
    , null);

    const cases = [_]struct { id: []const u8, expect: []const u8 }{
        .{ .id = "a_text", .expect = "click:a_go submit:a_go:q=&search=Go" },
        .{ .id = "b_text", .expect = "" },
        .{ .id = "c_text", .expect = "" },
        .{ .id = "d_text", .expect = "submit:null:q=" },
        .{ .id = "e_text", .expect = "" },
        .{ .id = "f_text", .expect = "click:f_go submit:f_go:out=1" },
    };

    var id: u32 = 1;
    for (cases) |c| {
        var buf: [32]u8 = undefined;
        _ = try ls.local.compileAndRun(try std.mem.print(&buf, "arm('{s}')", .{c.id}), null);

        try ctx.processMessage(.{ .id = id, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "Enter", .code = "Enter" } });
        try ctx.expectSentResult(null, .{ .id = id });
        id += 1;
        try ctx.processMessage(.{ .id = id, .method = "Input.dispatchKeyEvent", .params = .{ .type = "char", .key = "Enter", .text = "\r" } });
        try ctx.expectSentResult(null, .{ .id = id });
        id += 1;
        try ctx.processMessage(.{ .id = id, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyUp", .key = "Enter", .code = "Enter" } });
        try ctx.expectSentResult(null, .{ .id = id });
        id += 1;

        const got = try (try ls.local.compileAndRun("window.events.join(' ')", null)).toStringSlice();
        try testing.expectEqualSlices(u8, c.expect, got);
    }
}

// Typed text is committed with a change event when the field loses focus or
// Enter submits it, and only when the value differs. Expectations match Chrome.
test "cdp.input: typed text fires change on blur and Enter" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.innerHTML = '<form id=f><input id=t><textarea id=ta></textarea></form><input id=o>';
        \\window.events = [];
        \\for (const id of ['t', 'ta']) {
        \\  const el = document.getElementById(id);
        \\  for (const type of ['change', 'blur']) {
        \\    el.addEventListener(type, () => window.events.push(id + ':' + type + ':' + el.value));
        \\  }
        \\}
        \\document.getElementById('f').addEventListener('submit', (e) => {
        \\  e.preventDefault();
        \\  window.events.push('submit');
        \\});
        \\window.arm = (id) => {
        \\  const el = document.getElementById(id);
        \\  el.focus();
        \\  el.value = '';
        \\  window.events = [];
        \\};
    , null);

    var id: u32 = 1;

    // typed, then Tab
    _ = try ls.local.compileAndRun("arm('t')", null);
    try ctx.processMessage(.{ .id = id, .method = "Input.insertText", .params = .{ .text = "ab" } });
    id += 1;
    try ctx.processMessage(.{ .id = id, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "Tab", .code = "Tab" } });
    id += 1;
    try testing.expectEqualSlices(u8, "t:change:ab t:blur:ab", try (try ls.local.compileAndRun("window.events.join(' ')", null)).toStringSlice());

    // typed into a textarea, then focus moves away
    _ = try ls.local.compileAndRun("arm('ta')", null);
    try ctx.processMessage(.{ .id = id, .method = "Input.insertText", .params = .{ .text = "x" } });
    id += 1;
    _ = try ls.local.compileAndRun("document.getElementById('o').focus()", null);
    try testing.expectEqualSlices(u8, "ta:change:x ta:blur:x", try (try ls.local.compileAndRun("window.events.join(' ')", null)).toStringSlice());

    // typed and deleted again: the value is unchanged
    _ = try ls.local.compileAndRun("arm('t')", null);
    try ctx.processMessage(.{ .id = id, .method = "Input.insertText", .params = .{ .text = "a" } });
    id += 1;
    try ctx.processMessage(.{ .id = id, .method = "Input.dispatchKeyEvent", .params = .{ .type = "rawKeyDown", .key = "Backspace", .code = "Backspace" } });
    id += 1;
    _ = try ls.local.compileAndRun("document.getElementById('t').blur()", null);
    try testing.expectEqualSlices(u8, "t:blur:", try (try ls.local.compileAndRun("window.events.join(' ')", null)).toStringSlice());

    // a value set by script is not a user edit
    _ = try ls.local.compileAndRun("arm('t'); document.getElementById('t').value = 'js'; document.getElementById('t').blur()", null);
    try testing.expectEqualSlices(u8, "t:blur:js", try (try ls.local.compileAndRun("window.events.join(' ')", null)).toStringSlice());

    // Enter commits before the implicit submission, and blur has nothing left to commit
    _ = try ls.local.compileAndRun("arm('t')", null);
    try ctx.processMessage(.{ .id = id, .method = "Input.insertText", .params = .{ .text = "q" } });
    id += 1;
    try ctx.processMessage(.{ .id = id, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "Enter", .code = "Enter" } });
    id += 1;
    try ctx.processMessage(.{ .id = id, .method = "Input.dispatchKeyEvent", .params = .{ .type = "char", .key = "Enter", .text = "\r" } });
    id += 1;
    _ = try ls.local.compileAndRun("document.getElementById('t').blur()", null);
    try testing.expectEqualSlices(u8, "t:change:q submit t:blur:q", try (try ls.local.compileAndRun("window.events.join(' ')", null)).toStringSlice());
}

// Enter on a checkbox or a radio clicks the form's default button like a text
// field does, but without a default button it never submits the form: only a
// text field can trigger the submission. Enter on a select never submits.
// Expectations match Chrome.
test "cdp.input: dispatchKeyEvent Enter on a checkbox, radio or select" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.insertAdjacentHTML('beforeend',
        \\  '<form id=g><input id=g_text name=q><input id=g_cb type=checkbox name=c checked><input id=g_radio type=radio name=r value=1 checked><select id=g_sel name=s><option>x</option></select></form>' +
        \\  '<form id=h><input id=h_cb type=checkbox name=c checked><input id=h_radio type=radio name=r value=1 checked><select id=h_sel name=s><option>x</option></select><button id=h_go name=go value=1>go</button></form>' +
        \\  '<form id=i><input id=i_cb type=checkbox name=c checked><input id=i_radio type=radio name=r value=1 checked><select id=i_sel name=s><option>x</option></select></form>');
        \\window.events = [];
        \\document.addEventListener('click', (e) => window.events.push('click:' + e.target.id), true);
        \\document.addEventListener('submit', (e) => {
        \\  e.preventDefault();
        \\  const s = e.submitter;
        \\  const entries = Array.from(new FormData(e.target, s)).map(([k, v]) => k + '=' + v).join('&');
        \\  window.events.push('submit:' + (s ? s.id : 'null') + ':' + entries);
        \\}, true);
        \\window.arm = (id) => {
        \\  window.events = [];
        \\  document.getElementById(id).focus();
        \\};
    , null);

    const cases = [_]struct { id: []const u8, expect: []const u8 }{
        // no default button, one text field
        .{ .id = "g_text", .expect = "submit:null:q=&c=on&r=1&s=x" },
        .{ .id = "g_cb", .expect = "" },
        .{ .id = "g_radio", .expect = "" },
        .{ .id = "g_sel", .expect = "" },
        // a default button
        .{ .id = "h_cb", .expect = "click:h_go submit:h_go:c=on&r=1&s=x&go=1" },
        .{ .id = "h_radio", .expect = "click:h_go submit:h_go:c=on&r=1&s=x&go=1" },
        .{ .id = "h_sel", .expect = "" },
        // no default button, no text field
        .{ .id = "i_cb", .expect = "" },
        .{ .id = "i_radio", .expect = "" },
        .{ .id = "i_sel", .expect = "" },
    };

    var id: u32 = 1;
    for (cases) |c| {
        var buf: [32]u8 = undefined;
        _ = try ls.local.compileAndRun(try std.mem.print(&buf, "arm('{s}')", .{c.id}), null);

        try ctx.processMessage(.{ .id = id, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyDown", .key = "Enter", .code = "Enter" } });
        try ctx.expectSentResult(null, .{ .id = id });
        id += 1;
        try ctx.processMessage(.{ .id = id, .method = "Input.dispatchKeyEvent", .params = .{ .type = "char", .key = "Enter", .text = "\r" } });
        try ctx.expectSentResult(null, .{ .id = id });
        id += 1;
        try ctx.processMessage(.{ .id = id, .method = "Input.dispatchKeyEvent", .params = .{ .type = "keyUp", .key = "Enter", .code = "Enter" } });
        try ctx.expectSentResult(null, .{ .id = id });
        id += 1;

        const got = try (try ls.local.compileAndRun("window.events.join(' ')", null)).toStringSlice();
        try testing.expectEqualSlices(u8, c.expect, got);
    }
}

test "cdp.input: touch stays in the nested iframe's viewport through release and cancellation" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "input_mouse_frames.html" });
    const main = (try testing.firstTarget(bc)).mainFrame().?;
    const child = main.child_frames.items[0];
    const nested = child.child_frames.items[0];
    const outer = child.iframe.?.asElement().boundingClientRectValues(main);
    const inner = nested.iframe.?.asElement().boundingClientRectValues(child);
    const rect = nested.document.getElementById("inner").?.boundingClientRectValues(nested);
    const x = outer.x + inner.x + rect.x + 1;
    const y = outer.y + inner.y + rect.y + 1;
    var ls: lp.js.Local.Scope = undefined;
    nested.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\const events = [], target = document.getElementById('inner');
        \\const rect = target.getBoundingClientRect();
        \\for (const type of ['touchstart','pointermove','touchmove','touchcancel','touchend','click']) {
        \\  target.addEventListener(type, e => {
        \\    const p = e.changedTouches?.[0] ?? e;
        \\    events.push([type, p.clientX - rect.x, p.clientY - rect.y]);
        \\  });
        \\}
    , null);
    const start = .{ .type = "touchStart", .touchPoints = &.{.{ .x = x, .y = y }} };
    try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchTouchEvent", .params = start });
    try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchEnd", .touchPoints = &.{.{ .x = x + 2, .y = y + 1 }} } });
    try ctx.processMessage(.{ .id = 3, .method = "Input.dispatchTouchEvent", .params = start });
    try ctx.processMessage(.{ .id = 4, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchEnd", .touchPoints = &.{} } });
    try ctx.processMessage(.{ .id = 5, .method = "Input.dispatchTouchEvent", .params = start });
    try ctx.processMessage(.{ .id = 6, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchMove", .touchPoints = &.{.{ .x = x, .y = y + 30 }} } });
    try ctx.processMessage(.{ .id = 7, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchCancel", .touchPoints = &.{} } });
    try testing.expect((try ls.local.compileAndRun(
        \\JSON.stringify(events) === JSON.stringify([
        \\  ['touchstart',1,1], ['touchend',3,2], ['click',3,2],
        \\  ['touchstart',1,1], ['touchend',1,1], ['click',1,1],
        \\  ['touchstart',1,1], ['pointermove',1,31], ['touchmove',1,31], ['touchcancel',1,31]
        \\])
    , null)).isTrue());
}

test "cdp.input: touch tap emits pointer and compatibility activation in order" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\window.tapEvents = [];
        \\const tapTarget = document.getElementById('btn');
        \\for (const type of ['pointerover', 'pointerenter', 'pointerdown', 'touchstart', 'pointerup', 'pointerout', 'pointerleave', 'touchend', 'mouseover', 'mouseenter', 'mousemove', 'mousedown', 'focus', 'mouseup', 'click']) {
        \\  tapTarget.addEventListener(type, e => tapEvents.push({type: e.type, pointerType: e.pointerType, id: e.pointerId, button: e.button, buttons: e.buttons, detail: e.detail, trusted: e.isTrusted, x: e.clientX, y: e.clientY, width: e.width, height: e.height, pressure: e.pressure, shift: e.shiftKey}));
        \\}
    , null);
    const x = try (try ls.local.compileAndRun("tapTarget.getBoundingClientRect().x + 1", null)).toF64();
    const y = try (try ls.local.compileAndRun("tapTarget.getBoundingClientRect().y + 1", null)).toF64();
    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .modifiers = 8, .touchPoints = &.{.{ .x = x, .y = y, .id = 7, .radiusX = 3, .radiusY = 4, .force = 0.7 }} },
    });
    try testing.expect((try ls.local.compileAndRun("!window.clicked && tapEvents.map(e => e.type).join(',') === 'pointerover,pointerenter,pointerdown,touchstart'", null)).isTrue());
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchEnd", .modifiers = 8, .touchPoints = &.{} },
    });
    try testing.expect((try ls.local.compileAndRun(
        \\tapEvents.map(e => e.type).join(',') === 'pointerover,pointerenter,pointerdown,touchstart,pointerup,pointerout,pointerleave,touchend,mouseover,mouseenter,mousemove,mousedown,focus,mouseup,click' && window.clicked && document.activeElement === tapTarget &&
        \\tapEvents.every(e => e.trusted) &&
        \\tapEvents.filter(e => e.pointerType).every(e => e.pointerType === 'touch' && e.id === 2 && e.shift) &&
        \\tapEvents.find(e => e.type === 'pointerdown').width === 6 && tapEvents.find(e => e.type === 'pointerdown').height === 8 && tapEvents.find(e => e.type === 'pointerdown').pressure === 0.7 &&
        \\tapEvents.find(e => e.type === 'pointerup').buttons === 0 && tapEvents.find(e => e.type === 'pointerup').pressure === 0 &&
        \\tapEvents.find(e => e.type === 'mousedown').buttons === 1 && tapEvents.find(e => e.type === 'mousedown').detail === 1 &&
        \\tapEvents.find(e => e.type === 'mouseup').buttons === 0 && tapEvents.find(e => e.type === 'click').detail === 1
    , null)).isTrue());
    try testing.expect(frame.page.input_touch.contact == null);
    try testing.expectEqual(@as(u16, 0), frame.page.input_pointer.held);
}

test "cdp.input: touch tap cancellation distinguishes touch pointer and mouse defaults" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\const tapTarget = document.getElementById('chk');
        \\window.preventType = '';
        \\window.tapEvents = [];
        \\for (const type of ['pointerdown', 'pointerup', 'pointercancel', 'touchstart', 'touchmove', 'touchend', 'touchcancel', 'mousemove', 'mousedown', 'mouseup', 'click']) {
        \\  tapTarget.addEventListener(type, e => { tapEvents.push(e.type); if (e.type === preventType) e.preventDefault(); }, {passive: false});
        \\}
    , null);
    const x = try (try ls.local.compileAndRun("tapTarget.getBoundingClientRect().x + 1", null)).toF64();
    const y = try (try ls.local.compileAndRun("tapTarget.getBoundingClientRect().y + 1", null)).toF64();
    const cases = .{
        .{ "touchstart", "!tapTarget.checked && !tapEvents.includes('mousedown') && !tapEvents.includes('click')" },
        .{ "touchmove", "!tapTarget.checked && !tapEvents.includes('pointercancel') && tapEvents.includes('pointerup') && !tapEvents.includes('click')" },
        .{ "touchend", "!tapTarget.checked && !tapEvents.includes('mousedown') && !tapEvents.includes('click')" },
        .{ "pointerdown", "tapTarget.checked && tapEvents.includes('click') && !tapEvents.includes('mousedown') && !tapEvents.includes('mouseup') && !tapEvents.includes('mousemove') && document.activeElement.id === 'inp'" },
        .{ "pointerup", "tapTarget.checked && tapEvents.includes('mousedown') && tapEvents.includes('mouseup')" },
        .{ "mousedown", "tapTarget.checked && document.activeElement.id === 'inp'" },
        .{ "click", "!tapTarget.checked && tapEvents.includes('mousedown') && tapEvents.includes('mouseup')" },
        .{ "touchcancel", "!tapTarget.checked && tapEvents.includes('pointercancel') && !tapEvents.includes('pointerup') && !tapEvents.includes('mousedown') && !tapEvents.includes('click')" },
        .{ "", "tapTarget.checked && tapEvents.includes('mousedown') && tapEvents.includes('mouseup') && document.activeElement === tapTarget" },
    };
    inline for (cases) |case| {
        _ = try ls.local.compileAndRun("tapTarget.checked = false; tapEvents = []; document.getElementById('inp').focus(); preventType = '" ++ case[0] ++ "';", null);
        try ctx.processMessage(.{
            .id = 1,
            .method = "Input.dispatchTouchEvent",
            .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = x, .y = y }} },
        });
        if (comptime std.mem.eql(u8, case[0], "touchmove")) {
            try ctx.processMessage(.{
                .id = 2,
                .method = "Input.dispatchTouchEvent",
                .params = .{ .type = "touchMove", .touchPoints = &.{.{ .x = x + 20, .y = y }} },
            });
        }
        try ctx.processMessage(.{
            .id = 3,
            .method = "Input.dispatchTouchEvent",
            .params = .{ .type = if (comptime std.mem.eql(u8, case[0], "touchcancel")) "touchCancel" else "touchEnd", .touchPoints = &.{} },
        });
        const passed = (try ls.local.compileAndRun(case[1], null)).isTrue();
        if (!passed) std.debug.print("failed prevention case: {s}\n", .{case[0]});
        try testing.expect(passed);
        try testing.expect(frame.page.input_touch.contact == null);
    }
}

test "cdp.input: touch pointer retains its target while compatibility events hit test release" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;
    try frame.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);
    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\const startTarget = document.getElementById('btn');
        \\const releaseTarget = document.getElementById('inp');
        \\startTarget.style.width = '70px';
        \\window.tapEvents = [];
        \\for (const type of ['pointerdown', 'pointermove', 'pointerup', 'pointercancel', 'touchstart', 'touchmove', 'touchend', 'mousedown', 'mouseup', 'click']) {
        \\  document.addEventListener(type, e => tapEvents.push(e.type + ':' + e.target.id), {passive: false});
        \\}
    , null);
    const x = try (try ls.local.compileAndRun("startTarget.getBoundingClientRect().x + 1", null)).toF64();
    const y = try (try ls.local.compileAndRun("startTarget.getBoundingClientRect().y + 1", null)).toF64();
    const release_x = try (try ls.local.compileAndRun("releaseTarget.getBoundingClientRect().x + 1", null)).toF64();
    const release_y = try (try ls.local.compileAndRun("releaseTarget.getBoundingClientRect().y + 1", null)).toF64();
    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = x, .y = y }} },
    });
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchEnd", .touchPoints = &.{.{ .x = release_x, .y = release_y }} },
    });
    try testing.expect((try ls.local.compileAndRun("tapEvents.join(',') === 'pointerdown:btn,touchstart:btn,pointerup:btn,touchend:btn,mousedown:inp,mouseup:inp,click:inp'", null)).isTrue());

    // A drag scrolls: the touch events stay on the start target, the pointer is
    // cancelled, and the release doesn't activate.
    _ = try ls.local.compileAndRun("tapEvents = [];", null);
    try ctx.processMessage(.{
        .id = 3,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = x, .y = y }} },
    });
    try ctx.processMessage(.{
        .id = 4,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchMove", .touchPoints = &.{.{ .x = release_x, .y = release_y }} },
    });
    try ctx.processMessage(.{
        .id = 5,
        .method = "Input.dispatchTouchEvent",
        .params = .{ .type = "touchEnd", .touchPoints = &.{} },
    });
    try testing.expect((try ls.local.compileAndRun("tapEvents.join(',') === 'pointerdown:btn,touchstart:btn,pointermove:btn,touchmove:btn,pointercancel:btn,touchend:btn'", null)).isTrue());
}

// Expectations recorded from Chrome over CDP. Inside the 15px slop only the
// pointer moves. Past it, a drag the page doesn't cancel scrolls: the touch
// events stop being cancelable, and where touch-action allows the pan, the
// pointer is cancelled instead of released.
test "cdp.input: touch slop, scroll and touch-action" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\const t = document.getElementById('btn');
        \\window.log = [];
        \\window.preventType = '';
        \\for (const type of ['pointerdown', 'pointermove', 'pointerup', 'pointercancel', 'touchstart', 'touchmove', 'touchend', 'click']) {
        \\  t.addEventListener(type, e => {
        \\    log.push(e.type + (e.type.startsWith('touch') && !e.cancelable ? '(nc)' : ''));
        \\    if (e.type === preventType) e.preventDefault();
        \\  }, {passive: false});
        \\}
    , null);
    const x = try (try ls.local.compileAndRun("t.getBoundingClientRect().x + 1", null)).toF64();
    const y = try (try ls.local.compileAndRun("t.getBoundingClientRect().y + 1", null)).toF64();

    const Move = struct { f64, f64 };
    const cancelled = "pointerdown touchstart pointermove touchmove pointercancel touchmove(nc) touchend(nc)";
    const held = "pointerdown touchstart pointermove touchmove pointermove touchmove(nc) pointerup touchend(nc)";
    const cases = [_]struct { setup: []const u8, moves: []const Move, expect: []const u8 }{
        .{ .setup = "", .moves = &.{.{ 10, 0 }}, .expect = "pointerdown touchstart pointermove pointerup touchend click" },
        .{ .setup = "", .moves = &.{.{ 15, 0 }}, .expect = "pointerdown touchstart pointermove pointerup touchend click" },
        .{ .setup = "", .moves = &.{ .{ 5, 0 }, .{ 20, 0 }, .{ 2, 0 } }, .expect = "pointerdown touchstart pointermove pointermove touchmove pointercancel touchmove(nc) touchend(nc)" },
        .{ .setup = "", .moves = &.{ .{ 0, 20 }, .{ 0, 40 } }, .expect = cancelled },
        .{ .setup = "t.style.touchAction = 'none'", .moves = &.{ .{ 0, 20 }, .{ 0, 40 } }, .expect = held },
        .{ .setup = "t.parentElement.style.touchAction = 'none'", .moves = &.{ .{ 0, 20 }, .{ 0, 40 } }, .expect = held },
        .{ .setup = "t.style.touchAction = 'pan-x'", .moves = &.{ .{ 0, 20 }, .{ 0, 40 } }, .expect = held },
        .{ .setup = "t.style.touchAction = 'pan-x'", .moves = &.{ .{ 20, 0 }, .{ 40, 0 } }, .expect = cancelled },
        .{ .setup = "t.style.touchAction = 'pinch-zoom'", .moves = &.{.{ 0, 20 }}, .expect = "pointerdown touchstart pointermove touchmove pointerup touchend(nc)" },
        .{ .setup = "preventType = 'touchstart'", .moves = &.{ .{ 0, 20 }, .{ 0, 40 } }, .expect = "pointerdown touchstart pointermove touchmove pointermove touchmove pointerup touchend" },
        .{ .setup = "preventType = 'touchmove'", .moves = &.{ .{ 0, 20 }, .{ 0, 40 } }, .expect = "pointerdown touchstart pointermove touchmove pointermove touchmove pointerup touchend" },
    };

    for (cases) |c| {
        _ = try ls.local.compileAndRun("log = []; preventType = ''; t.style.touchAction = ''; t.parentElement.style.touchAction = '';", null);
        if (c.setup.len > 0) _ = try ls.local.compileAndRun(c.setup, null);
        frame.page.input_touch.last_tap = null;
        try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = x, .y = y }} } });
        for (c.moves) |m| {
            try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchMove", .touchPoints = &.{.{ .x = x + m[0], .y = y + m[1] }} } });
        }
        // Released where it started: the faux layout's button is too small
        // for the release point to stay on it.
        try ctx.processMessage(.{ .id = 3, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchEnd", .touchPoints = &.{.{ .x = x, .y = y }} } });
        const got = try (try ls.local.compileAndRun("log.join(' ')", null)).toStringSlice();
        try testing.expectEqualSlices(u8, c.expect, got);
    }
}

// As in Chrome: taps within 400ms and 20px of the last one count 1, 2, 3 and
// start over, and the second fires a dblclick. A drag in between resets.
test "cdp.input: consecutive taps count up" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\window.log = [];
        \\for (const type of ['mousedown', 'click', 'dblclick']) {
        \\  document.addEventListener(type, e => log.push(e.type + ':' + e.detail));
        \\}
    , null);
    const x = try (try ls.local.compileAndRun("document.getElementById('btn').getBoundingClientRect().x + 1", null)).toF64();
    const y = try (try ls.local.compileAndRun("document.getElementById('btn').getBoundingClientRect().y + 1", null)).toF64();

    const Tap = struct {
        fn run(c: anytype, tx: f64, ty: f64, drag: bool) !void {
            try c.processMessage(.{ .id = 1, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = tx, .y = ty }} } });
            if (drag) {
                try c.processMessage(.{ .id = 2, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchMove", .touchPoints = &.{.{ .x = tx, .y = ty + 30 }} } });
            }
            try c.processMessage(.{ .id = 3, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchEnd", .touchPoints = &.{} } });
        }
    };

    for (0..4) |_| try Tap.run(&ctx, x, y, false);
    try testing.expectEqualSlices(u8, "mousedown:1 click:1 mousedown:2 click:2 dblclick:2 mousedown:3 click:3 mousedown:1 click:1", try (try ls.local.compileAndRun("log.join(' ')", null)).toStringSlice());

    _ = try ls.local.compileAndRun("log = []", null);
    try Tap.run(&ctx, x + 20, y, false);
    try Tap.run(&ctx, x + 20, y + 21, false);
    try testing.expectEqualSlices(u8, "mousedown:2 click:2 dblclick:2 mousedown:1 click:1", try (try ls.local.compileAndRun("log.join(' ')", null)).toStringSlice());

    _ = try ls.local.compileAndRun("log = []", null);
    frame.page.input_touch.last_tap.?.released_ms -= 401;
    try Tap.run(&ctx, x + 20, y + 21, false);
    try Tap.run(&ctx, x + 20, y + 21, true);
    try Tap.run(&ctx, x + 20, y + 21, false);
    try testing.expectEqualSlices(u8, "mousedown:1 click:1 mousedown:1 click:1", try (try ls.local.compileAndRun("log.join(' ')", null)).toStringSlice());
}

test "cdp.input: passive prevention and finger jitter do not suppress repeated taps" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\const tapTarget = document.getElementById('btn');
        \\window.clickIds = [];
        \\tapTarget.addEventListener('touchstart', e => e.preventDefault(), {passive: true});
        \\tapTarget.addEventListener('click', e => clickIds.push(e.pointerId));
    , null);
    const x = try (try ls.local.compileAndRun("tapTarget.getBoundingClientRect().x + 1", null)).toF64();
    const y = try (try ls.local.compileAndRun("tapTarget.getBoundingClientRect().y + 1", null)).toF64();
    for (0..2) |_| {
        try ctx.processMessage(.{
            .id = 1,
            .method = "Input.dispatchTouchEvent",
            .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = x, .y = y, .id = 2147483647 }} },
        });
        try ctx.processMessage(.{
            .id = 2,
            .method = "Input.dispatchTouchEvent",
            .params = .{ .type = "touchMove", .touchPoints = &.{.{ .x = x + 1, .y = y, .id = 2147483647 }} },
        });
        try ctx.processMessage(.{
            .id = 3,
            .method = "Input.dispatchTouchEvent",
            .params = .{ .type = "touchEnd", .touchPoints = &.{} },
        });
    }
    try testing.expect((try ls.local.compileAndRun("clickIds.join(',') === '2,3'", null)).isTrue());
}

test "cdp.input: touch tap respects disabled controls across compatibility handlers" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const cases = .{
        .{ "t.disabled = true;", "clicks === 0 && !t.checked && !events.includes('mousedown') && !events.includes('mouseup')", 1 },
        .{ "fieldset.disabled = true;", "clicks === 0 && !t.checked", 1 },
        .{ "fieldset.disabled = true; const legend = document.createElement('legend'); fieldset.prepend(legend); legend.append(t);", "clicks === 1 && t.checked", 1 },
        .{ "t.disabled = true; t.addEventListener('pointerdown', e => e.preventDefault());", "clicks === 0 && !t.checked", 1 },
        .{ "t.disabled = true; t.addEventListener('mousemove', () => t.disabled = false);", "clicks === 1 && t.checked", 1 },
        .{ "t.addEventListener('pointerup', () => t.disabled = true);", "clicks === 0 && !t.checked", 1 },
        .{ "t.addEventListener('touchend', () => t.disabled = true);", "clicks === 0 && !t.checked", 1 },
        .{ "t.addEventListener('mouseover', () => t.disabled = true);", "clicks === 0 && !t.checked", 1 },
        .{ "t.addEventListener('mousemove', () => t.disabled = true);", "clicks === 0 && !t.checked", 1 },
        .{ "t.addEventListener('mousedown', () => t.disabled = true);", "clicks === 0 && !t.checked && !events.includes('mouseup')", 1 },
        .{ "t.addEventListener('focus', () => t.disabled = true);", "clicks === 0 && !t.checked", 1 },
        .{ "t.addEventListener('mouseup', () => t.disabled = true);", "clicks === 0 && !t.checked", 1 },
        .{ "t.addEventListener('click', () => t.disabled = true);", "clicks === 1", 2 },
    };
    inline for (cases) |case| {
        _ = try ls.local.compileAndRun(
            \\document.body.innerHTML = '<fieldset id="fieldset"><input id="t" type="checkbox"></fieldset>';
            \\window.t = document.getElementById('t'); window.fieldset = document.getElementById('fieldset');
            \\window.clicks = 0; window.events = [];
            \\t.addEventListener('click', () => clicks++);
            \\for (const type of ['mousemove', 'mousedown', 'mouseup']) t.addEventListener(type, e => events.push(e.type));
        ++ case[0], null);
        const x = try (try ls.local.compileAndRun("t.getBoundingClientRect().x + 1", null)).toF64();
        const y = try (try ls.local.compileAndRun("t.getBoundingClientRect().y + 1", null)).toF64();
        for (0..case[2]) |_| {
            try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = x, .y = y }} } });
            try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchEnd", .touchPoints = &.{} } });
        }
        const passed = (try ls.local.compileAndRun(case[1], null)).isTrue();
        if (!passed) std.debug.print("disabled tap case: {s}\n", .{case[0]});
        try testing.expect(passed);
        try testing.expect(frame.page.input_touch.contact == null);
    }
}

test "cdp.input: touch tap revalidates targets between compatibility events" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const cases = .{
        .{ "t.addEventListener('mouseover', replace);", "clicks === 0 && replacementClicks === 1 && ups === 0" },
        .{ "t.addEventListener('mousemove', replace);", "clicks === 0 && replacementClicks === 1 && ups === 0" },
        .{ "t.addEventListener('mousedown', () => t.remove());", "clicks === 0 && replacementClicks === 0 && ups === 0" },
        .{ "t.addEventListener('mousedown', replace);", "clicks === 0 && replacementClicks === 0 && ups === 0" },
        .{ "t.addEventListener('focus', replace);", "clicks === 0 && replacementClicks === 0 && ups === 0" },
        .{ "old.focus(); old.addEventListener('blur', replace);", "clicks === 0 && replacementClicks === 0 && ups === 0" },
        .{ "t.addEventListener('mouseup', () => t.remove());", "clicks === 1 && replacementClicks === 0 && ups === 1" },
        .{ "t.addEventListener('mouseup', replace);", "clicks === 1 && replacementClicks === 0 && ups === 1" },
        .{ "t.addEventListener('mouseup', () => t.style.display = 'none');", "clicks === 1 && ups === 1" },
        .{ "t.addEventListener('mousedown', () => t.style.display = 'none');", "clicks === 0 && ups === 0" },
        .{ "t.addEventListener('mousedown', () => { const b = document.createElement('button'); b.textContent = 'New'; b.addEventListener('click', () => replacementClicks++); t.parentNode.append(b); t.style.display = 'none'; });", "clicks === 0 && replacementClicks === 0 && parentClicks === 1 && ups === 0" },
    };
    inline for (cases) |case| {
        _ = try ls.local.compileAndRun(
            \\document.body.innerHTML = '<input id="old"><div style="height:50px;width:200px"><button id="t">Send</button></div>';
            \\window.t = document.getElementById('t'); window.old = document.getElementById('old');
            \\window.clicks = 0; window.replacementClicks = 0; window.ups = 0; window.parentClicks = 0;
            \\t.addEventListener('click', () => clicks++); t.addEventListener('mouseup', () => ups++);
            \\t.parentNode.addEventListener('click', e => { if (e.target === e.currentTarget) parentClicks++; });
            \\window.replace = () => { const b = document.createElement('button'); b.textContent = 'New'; b.addEventListener('click', () => replacementClicks++); t.replaceWith(b); };
        ++ case[0], null);
        const x = try (try ls.local.compileAndRun("t.getBoundingClientRect().x + 1", null)).toF64();
        const y = try (try ls.local.compileAndRun("t.getBoundingClientRect().y + 1", null)).toF64();
        try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = x, .y = y }} } });
        try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchEnd", .touchPoints = &.{} } });
        const passed = (try ls.local.compileAndRun(case[1], null)).isTrue();
        if (!passed) std.debug.print("mutating tap case: {s}\n", .{case[0]});
        try testing.expect(passed);
        try testing.expect(frame.page.input_touch.contact == null);
    }
}

test "cdp.input: touch cancellation retains last contact geometry through pointer leave" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\window.t = document.getElementById('btn'); window.events = [];
        \\for (const type of ['pointercancel', 'pointerout', 'pointerleave', 'click']) {
        \\  t.addEventListener(type, e => events.push({type: e.type, button: e.button, buttons: e.buttons, width: e.width, height: e.height, pressure: e.pressure, cancelable: e.cancelable, id: e.pointerId}));
        \\}
    , null);
    const x = try (try ls.local.compileAndRun("t.getBoundingClientRect().x + 1", null)).toF64();
    const y = try (try ls.local.compileAndRun("t.getBoundingClientRect().y + 1", null)).toF64();
    try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = x, .y = y, .radiusX = 1, .radiusY = 2 }} } });
    try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchMove", .touchPoints = &.{.{ .x = x + 1, .y = y, .radiusX = 3, .radiusY = 4, .force = 0.7 }} } });
    try ctx.processMessage(.{ .id = 3, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchCancel", .touchPoints = &.{} } });
    try testing.expect((try ls.local.compileAndRun(
        \\events.map(e => e.type).join(',') === 'pointercancel,pointerout,pointerleave' &&
        \\events.every(e => e.button === -1 && e.buttons === 0 && e.width === 6 && e.height === 8 && e.pressure === 0 && e.id === 2) &&
        \\!events[0].cancelable && events[1].cancelable && !events[2].cancelable
    , null)).isTrue());
    try testing.expect(frame.page.input_touch.contact == null);
}

test "cdp.input: re-navigating an iframe drops the pointer state on its elements" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/input_iframe.html" });
    const main = (try testing.firstTarget(bc)).mainFrame().?;
    const page = main.page;
    const child = main.child_frames.items[0];
    const text = child.document.getElementById("text") orelse unreachable;

    try lp.actions.click(text.asNode(), child);
    try page.input_pointer.press(child, text, .{});
    try Frame.user_input.setPointerCapture(text, 1, child);
    try testing.expect(page.input_hover_target == text);
    try testing.expect(page.input_pointer.down_target == text);
    try testing.expect(page.input_pointer.capture.pending == text);

    var ls: lp.js.Local.Scope = undefined;
    main.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun("document.querySelector('iframe').src = 'iframe/input_child.html?again'", null);
    _ = try bc.session.processQueuedNavigation();

    try testing.expect(page.input_hover_target == null);
    try testing.expect(page.input_pointer.down_target == null);
    try testing.expectEqual(0, page.input_pointer.held);
    try testing.expect(page.input_pointer.capture.pending == null);
}

test "cdp.input: a rejected touchEnd keeps the touch contact and an empty touchEnd recovers it" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\window.touchLog = [];
        \\for (const type of ['touchstart', 'touchend']) {
        \\  document.addEventListener(type, e => touchLog.push(type + ':' + e.changedTouches[0].identifier));
        \\}
    , null);
    const x = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().x", null)).toF64();
    const y = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().y", null)).toF64();
    try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = x, .y = y, .id = 7 }} } });
    try ctx.expectSentResult(null, .{ .id = 1 });
    const original = frame.page.input_touch.contact.?;
    // Single-contact policy: Chrome ignores the unknown-id touchEnd and opens
    // a second contact on the touchStart. Both rejections below are deliberate
    // and must leave contact 7 untouched.
    try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchEnd", .touchPoints = &.{.{ .x = x + 30, .y = y, .id = 8 }} } });
    try ctx.expectSentError(-31998, "InvalidParams", .{ .id = 2 });
    try ctx.processMessage(.{ .id = 3, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = x + 30, .y = y, .id = 8 }} } });
    try ctx.expectSentError(-31998, "InvalidParams", .{ .id = 3 });
    try testing.expect(frame.page.input_touch.contact.?.target == original.target);
    try testing.expectEqual(original.point.id, frame.page.input_touch.contact.?.point.id);
    try testing.expectEqual(original.point.x, frame.page.input_touch.contact.?.point.x);
    try testing.expectEqual(original.point.y, frame.page.input_touch.contact.?.point.y);
    try testing.expectEqual(original.pointer_id, frame.page.input_touch.contact.?.pointer_id);
    try testing.expect((try ls.local.compileAndRun("touchLog.join(',') === 'touchstart:7'", null)).isTrue());
    try ctx.processMessage(.{ .id = 4, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchEnd", .touchPoints = &.{} } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try testing.expect(frame.page.input_touch.contact == null);
    try ctx.processMessage(.{ .id = 5, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = x, .y = y, .id = 8 }} } });
    try ctx.expectSentResult(null, .{ .id = 5 });
    try ctx.processMessage(.{ .id = 6, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchEnd", .touchPoints = &.{} } });
    try ctx.expectSentResult(null, .{ .id = 6 });
    try testing.expect((try ls.local.compileAndRun("touchLog.join(',') === 'touchstart:7,touchend:7,touchstart:8,touchend:8'", null)).isTrue());
}

test "cdp.input: parent capture moves the pointer but keeps touch events in the iframe" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/input_iframe.html" });
    const main = (try testing.firstTarget(bc)).mainFrame().?;
    const rect = main.child_frames.items[0].iframe.?.asElement().boundingClientRectValues(main);
    var ls: lp.js.Local.Scope = undefined;
    main.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\const iframe = document.querySelector('iframe'), child = iframe.contentDocument;
        \\const events = [];
        \\child.addEventListener('pointerdown', e => document.body.setPointerCapture(e.pointerId));
        \\child.addEventListener('touchstart', e => events.push(e.changedTouches[0].clientX));
        \\document.addEventListener('pointermove', e => events.push(e.clientX));
        \\document.addEventListener('pointerup', () => iframe.remove());
        \\child.addEventListener('touchend', () => events.push('stale'));
    , null);
    try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = rect.x + 1, .y = rect.y + 1 }} } });
    try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchMove", .touchPoints = &.{.{ .x = rect.x + 3, .y = rect.y + 1 }} } });
    try ctx.processMessage(.{ .id = 3, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchEnd", .touchPoints = &.{} } });
    try testing.expect((try ls.local.compileAndRun("!iframe.isConnected && events.length === 2 && events[0] === 1", null)).isTrue());
    try testing.expectEqual(rect.x + 3, try (try ls.local.compileAndRun("events[1]", null)).toF64());
}

test "cdp.input: removing an iframe during touchstart cannot activate its replacement" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/input_iframe.html" });
    const main = (try testing.firstTarget(bc)).mainFrame().?;
    const rect = main.child_frames.items[0].iframe.?.asElement().boundingClientRectValues(main);
    var ls: lp.js.Local.Scope = undefined;
    main.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(
        \\const iframe = document.querySelector('iframe');
        \\let clicks = 0;
        \\document.addEventListener('click', () => clicks++);
        \\iframe.contentDocument.addEventListener('touchstart', () => iframe.replaceWith(document.createElement('button')));
    , null);
    try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = rect.x + 1, .y = rect.y + 1 }} } });
    try testing.expect(main.page.input_touch.pointer == null);
    try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchEnd", .touchPoints = &.{} } });
    try ctx.expectSentError(-31998, "InvalidParams", .{ .id = 2 });
    try testing.expect((try ls.local.compileAndRun("!iframe.isConnected && clicks === 0", null)).isTrue());
}

test "cdp.input: navigating an iframe clears a touch contact on its child document" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/input_iframe.html" });
    const main = (try testing.firstTarget(bc)).mainFrame().?;
    const child = main.child_frames.items[0];
    const target = child.document.getElementById("text") orelse unreachable;
    const outer = child.iframe.?.asElement().boundingClientRectValues(main);
    const rect = target.boundingClientRectValues(child);
    try ctx.processMessage(.{ .id = 0, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = outer.x + rect.x + 1, .y = outer.y + rect.y + 1, .id = 7 }} } });
    try ctx.expectSentResult(null, .{ .id = 0 });
    // Lightpanda clears the contact on navigation even though Chrome keeps it.
    try testing.expect(main.page.input_touch.contact.?.target == target);
    var ls: lp.js.Local.Scope = undefined;
    main.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun("document.querySelector('iframe').src = 'iframe/input_child.html?touch-nav'", null);
    _ = try bc.session.processQueuedNavigation();
    try testing.expect(std.mem.endsWith(u8, main.child_frames.items[0].url, "?touch-nav"));
    try testing.expect(main.page.input_touch.contact == null);
    try testing.expect(main.page.input_touch.pointer == null);
    // A fresh contact is accepted: aim at the parent's own #text input so the
    // hit-test does not depend on where the iframe is laid out.
    const x = try (try ls.local.compileAndRun("document.getElementById('text').getBoundingClientRect().x", null)).toF64();
    const y = try (try ls.local.compileAndRun("document.getElementById('text').getBoundingClientRect().y", null)).toF64();
    try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = x, .y = y, .id = 8 }} } });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try testing.expectEqual(@as(i32, 8), main.page.input_touch.contact.?.point.id);
    try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchEnd", .touchPoints = &.{} } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try testing.expect(main.page.input_touch.contact == null);
}

test "cdp.input: navigating an iframe keeps a touch contact on the parent document" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/input_iframe.html" });
    const main = (try testing.firstTarget(bc)).mainFrame().?;
    // The client box excludes its right edge, so this contact belongs to the parent.
    const target = main.child_frames.items[0].iframe.?.asElement();
    const rect = target.boundingClientRectValues(main);
    try ctx.processMessage(.{ .id = 0, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchStart", .touchPoints = &.{.{ .x = rect.x + target.getClientWidth(main), .y = rect.y + 1, .id = 7 }} } });
    try ctx.expectSentResult(null, .{ .id = 0 });
    var ls: lp.js.Local.Scope = undefined;
    main.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun("document.querySelector('iframe').src = 'iframe/input_child.html?parent-touch-nav'", null);
    _ = try bc.session.processQueuedNavigation();
    try testing.expect(std.mem.endsWith(u8, main.child_frames.items[0].url, "?parent-touch-nav"));
    try testing.expect(main.page.input_touch.contact != null);
    try testing.expect(main.page.input_touch.contact.?.target == target);
    try testing.expectEqual(@as(i32, 7), main.page.input_touch.contact.?.point.id);
    try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchTouchEvent", .params = .{ .type = "touchEnd", .touchPoints = &.{} } });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try testing.expect(main.page.input_touch.contact == null);
}

test "cdp.input: mouse activation rechecks disabled state between events" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;
    try frame.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);
    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const cases = .{
        .{ "t.disabled = true;", "clicks === 0 && !t.checked && events.join(',') === 'pointerdown,pointerup'", 1 },
        .{ "fieldset.disabled = true;", "clicks === 0 && !t.checked", 1 },
        .{ "fieldset.disabled = true; const legend = document.createElement('legend'); fieldset.prepend(legend); legend.append(t);", "clicks === 1 && t.checked", 1 },
        .{ "t.disabled = true; t.addEventListener('pointerdown', e => e.preventDefault());", "clicks === 0 && !t.checked", 1 },
        .{ "t.addEventListener('pointerdown', () => t.disabled = true);", "clicks === 0 && !t.checked && !events.includes('mousedown')", 1 },
        .{ "t.addEventListener('mousedown', () => t.disabled = true);", "clicks === 0 && !t.checked && !events.includes('mouseup')", 1 },
        .{ "t.addEventListener('pointerup', () => t.disabled = true);", "clicks === 0 && !t.checked && !events.includes('mouseup')", 1 },
        .{ "t.addEventListener('mouseup', () => t.disabled = true);", "clicks === 0 && !t.checked", 1 },
        .{ "t.disabled = true; t.addEventListener('pointerdown', () => t.disabled = false);", "clicks === 1 && t.checked && events.includes('mousedown')", 1 },
        .{ "t.disabled = true; t.addEventListener('pointerup', () => t.disabled = false);", "clicks === 1 && t.checked && !events.includes('mousedown') && events.includes('mouseup')", 1 },
        .{ "t.addEventListener('click', () => t.disabled = true);", "clicks === 1", 2 },
    };
    inline for (cases) |case| {
        _ = try ls.local.compileAndRun(
            \\document.body.innerHTML = '<fieldset id="fieldset"><input id="t" type="checkbox"></fieldset>';
            \\window.t = document.getElementById('t'); window.fieldset = document.getElementById('fieldset');
            \\window.clicks = 0; window.events = [];
            \\t.addEventListener('click', () => clicks++);
            \\for (const type of ['pointerdown', 'mousedown', 'pointerup', 'mouseup']) t.addEventListener(type, e => events.push(e.type));
        ++ case[0], null);
        const x = try (try ls.local.compileAndRun("t.getBoundingClientRect().x + 1", null)).toF64();
        const y = try (try ls.local.compileAndRun("t.getBoundingClientRect().y + 1", null)).toF64();
        for (0..case[2]) |_| {
            try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchMouseEvent", .params = .{ .type = "mousePressed", .x = x, .y = y, .button = "left", .clickCount = 1 } });
            try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchMouseEvent", .params = .{ .type = "mouseReleased", .x = x, .y = y, .button = "left", .clickCount = 1 } });
        }
        const passed = (try ls.local.compileAndRun(case[1], null)).isTrue();
        if (!passed) std.debug.print("disabled mouse case: {s}\n", .{case[0]});
        try testing.expect(passed);
        try testing.expectEqual(@as(u16, 0), frame.page.input_pointer.held);
        try testing.expect(frame.page.input_pointer.down_target == null);
    }
    // Explicit script dispatch is not trusted input and must still reach listeners.
    try testing.expect((try ls.local.compileAndRun("t.disabled = true; clicks = 0; t.dispatchEvent(new MouseEvent('click')); clicks === 1", null)).isTrue());
}

const MouseStep = struct {
    type: []const u8,
    button: []const u8,
    x: ?f64 = null,
    y: ?f64 = null,
};

/// Dispatches `steps` as Input.dispatchMouseEvent at #btn unless overridden,
/// clickCount 2 throughout,
/// and checks the whole `window.seq` log against `expected` (JS array elements).
/// `setup` runs first, e.g. to add listeners that log into `window.seq`.
fn expectMouseSequence(setup: []const u8, steps: []const MouseStep, comptime expected: []const u8) !void {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    _ = try ls.local.compileAndRun(setup, null);
    const rect_x = try (try ls.local.compileAndRun("document.getElementById('btn').getBoundingClientRect().x", null)).toF64();
    const rect_y = try (try ls.local.compileAndRun("document.getElementById('btn').getBoundingClientRect().y", null)).toF64();

    for (steps, 1..) |step, id| {
        try ctx.processMessage(.{
            .id = @as(i32, @intCast(id)),
            .method = "Input.dispatchMouseEvent",
            .params = .{ .type = step.type, .x = step.x orelse rect_x, .y = step.y orelse rect_y, .button = step.button, .clickCount = 2 },
        });
    }

    const result = try ls.local.compileAndRun("JSON.stringify(window.seq) === JSON.stringify([" ++ expected ++ "])", null);
    try testing.expect(result.isTrue());
}

test "cdp.input: the release that ends a chord reports detail 0" {
    try expectMouseSequence("", &.{
        .{ .type = "mousePressed", .button = "left" },
        .{ .type = "mousePressed", .button = "right" },
        .{ .type = "mouseReleased", .button = "right" },
        .{ .type = "mouseReleased", .button = "left" },
    },
        \\'pointerdown:0:1:0:mouse:true', 'mousedown:0:1:2::true',
        \\'mousedown:2:3:2::true', 'mouseup:2:1:2::true',
        \\'pointerup:0:0:0:mouse:true', 'mouseup:0:0:0::true'
    );
}

test "cdp.input: the release that ends a chord reports detail 0 when the secondary button ends it" {
    try expectMouseSequence("", &.{
        .{ .type = "mousePressed", .button = "right" },
        .{ .type = "mousePressed", .button = "left" },
        .{ .type = "mouseReleased", .button = "left" },
        .{ .type = "mouseReleased", .button = "right" },
    },
        \\'pointerdown:2:2:0:mouse:true', 'mousedown:2:2:2::true',
        \\'mousedown:0:3:2::true', 'mouseup:0:2:2::true', 'click:0:2:2:mouse:true',
        \\'pointerup:2:0:0:mouse:true', 'mouseup:2:0:0::true'
    );
}

test "cdp.input: every release after the first of a three-button chord reports detail 0" {
    try expectMouseSequence("", &.{
        .{ .type = "mousePressed", .button = "left" },
        .{ .type = "mousePressed", .button = "right" },
        .{ .type = "mousePressed", .button = "middle" },
        .{ .type = "mouseReleased", .button = "right" },
        .{ .type = "mouseReleased", .button = "middle" },
        .{ .type = "mouseReleased", .button = "left" },
    },
        \\'pointerdown:0:1:0:mouse:true', 'mousedown:0:1:2::true',
        \\'mousedown:2:3:2::true', 'mousedown:1:7:2::true',
        \\'mouseup:2:5:2::true', 'mouseup:1:1:0::true',
        \\'pointerup:0:0:0:mouse:true', 'mouseup:0:0:0::true'
    );
}

test "cdp.input: a release with no press behind it reports detail 0" {
    try expectMouseSequence("", &.{
        .{ .type = "mouseReleased", .button = "left" },
    },
        \\'pointerup:0:0:0:mouse:true', 'mouseup:0:0:0::true'
    );
}

test "cdp.input: pressing a button again mid-chord re-arms its auxclick" {
    try expectMouseSequence(
        \\document.getElementById('btn').addEventListener('auxclick', e => window.seq.push(`auxclick:${e.button}:${e.buttons}:${e.detail}`));
    , &.{
        .{ .type = "mousePressed", .button = "left" },
        .{ .type = "mousePressed", .button = "right" },
        .{ .type = "mouseReleased", .button = "right" },
        .{ .type = "mousePressed", .button = "right" },
        .{ .type = "mouseReleased", .button = "right" },
        .{ .type = "mouseReleased", .button = "left" },
    },
        \\'pointerdown:0:1:0:mouse:true', 'mousedown:0:1:2::true',
        \\'mousedown:2:3:2::true', 'mouseup:2:1:2::true', 'auxclick:2:1:2',
        \\'mousedown:2:3:2::true', 'mouseup:2:1:2::true', 'auxclick:2:1:2',
        \\'pointerup:0:0:0:mouse:true', 'mouseup:0:0:0::true'
    );
}

test "cdp.input: a release that misses every element consumes the latest press" {
    const points = [_]struct { x: f64, y: f64 }{
        .{ .x = -1000, .y = -1000 },
        .{ .x = 700, .y = 500 },
    };
    for (points) |point| {
        try expectMouseSequence(
            // Bound the fixture's root boxes so (700,500) is a genuine miss.
            \\document.body.lastElementChild.remove();
            \\for (const el of [document.documentElement, document.body]) {
            \\  el.style.width = '200px'; el.style.height = '100px';
            \\}
            \\if (document.elementFromPoint(700, 500) !== null) throw new Error('expected an empty hit-test point');
            \\document.getElementById('btn').addEventListener('dblclick', e => window.seq.push(`dblclick:${e.detail}`));
        , &.{
            .{ .type = "mousePressed", .button = "left" },
            .{ .type = "mousePressed", .button = "right" },
            .{ .type = "mouseReleased", .button = "right", .x = point.x, .y = point.y },
            .{ .type = "mouseReleased", .button = "left" },
        },
            \\'pointerdown:0:1:0:mouse:true', 'mousedown:0:1:2::true',
            \\'mousedown:2:3:2::true',
            \\'pointerup:0:0:0:mouse:true', 'mouseup:0:0:0::true'
        );
    }
}

test "cdp.input: a missed release preserves held buttons and mouse suppression" {
    try expectMouseSequence(
        \\{
        \\  const button = document.getElementById('btn');
        \\  button.addEventListener('pointerdown', e => e.preventDefault());
        \\  button.addEventListener('pointermove', e => window.seq.push(`pointermove:${e.button}:${e.buttons}:${e.detail}`));
        \\  button.addEventListener('auxclick', e => window.seq.push(`auxclick:${e.button}:${e.buttons}:${e.detail}`));
        \\}
    , &.{
        .{ .type = "mousePressed", .button = "left" },
        .{ .type = "mousePressed", .button = "right" },
        .{ .type = "mouseReleased", .button = "right", .x = -1000, .y = -1000 },
        .{ .type = "mousePressed", .button = "middle" },
        .{ .type = "mouseReleased", .button = "middle" },
        .{ .type = "mouseReleased", .button = "left" },
    },
        \\'pointerdown:0:1:0:mouse:true', 'pointermove:2:3:0',
        \\'pointermove:1:5:0', 'pointermove:1:1:0', 'auxclick:1:1:2',
        \\'pointerup:0:0:0:mouse:true'
    );
}

const EditingHostInput = union(enum) {
    key: []const u8,
    insert_text: []const u8,
    // a keyDown with no text, like Backspace or Ctrl+A
    raw_key: struct { key: []const u8, code: []const u8, modifiers: u4 = 0 },
    // Enter, with its "\r" text, and these modifiers
    enter: u4,
};

// Loads a page, runs `setup` (which builds an editing host and a selection),
// sends `input` to the focused element and checks `expected`, a JS expression.
// Every test records the events the document sees in `window.seen` as
// `type:target id:inputType or key:data:cancelable:composed:bubbles:isTrusted`;
// `window.types()` lists only `type:target id`.
fn expectEditingHostInput(setup: []const u8, input: EditingHostInput, expected: []const u8) !void {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    _ = try ls.local.compileAndRun(
        \\window.seen = [];
        \\for (const t of ['keypress', 'beforeinput', 'textInput', 'input', 'selectstart']) {
        \\  document.addEventListener(t, (e) => window.seen.push(
        \\    `${t}:${e.target.id}:${e.inputType || e.key}:${e.data}:${e.cancelable}:${e.composed}:${e.bubbles}:${e.isTrusted}`));
        \\}
        \\window.types = () => window.seen.map((s) => s.split(':', 2).join(':')).join(',');
    , null);
    _ = try ls.local.compileAndRun(setup, null);

    switch (input) {
        .key => |text| try ctx.processMessage(.{
            .id = 1,
            .method = "Input.dispatchKeyEvent",
            .params = .{ .type = "keyDown", .key = text, .text = text },
        }),
        .insert_text => |text| try ctx.processMessage(.{
            .id = 1,
            .method = "Input.insertText",
            .params = .{ .text = text },
        }),
        .raw_key => |k| try ctx.processMessage(.{
            .id = 1,
            .method = "Input.dispatchKeyEvent",
            .params = .{ .type = "keyDown", .key = k.key, .code = k.code, .modifiers = k.modifiers },
        }),
        .enter => |modifiers| try ctx.processMessage(.{
            .id = 1,
            .method = "Input.dispatchKeyEvent",
            .params = .{ .type = "keyDown", .key = "Enter", .code = "Enter", .text = "\r", .modifiers = modifiers },
        }),
    }

    try testing.expect((try ls.local.compileAndRun(expected, null)).isTrue());
}

test "cdp.input: typing into an editing host without a selection inserts at its start" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable="true">ab</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().removeAllRanges();
    , .{ .key = "c" },
        \\host.innerHTML === 'cab' &&
        \\JSON.stringify(window.seen) === JSON.stringify([
        \\  'keypress:host:c:undefined:true:true:true:true',
        \\  'beforeinput:host:insertText:c:true:true:true:true',
        \\  'textInput:host:undefined:c:true:false:true:true',
        \\  'input:host:insertText:c:false:true:true:true',
        \\]) &&
        \\getSelection().isCollapsed &&
        \\getSelection().anchorNode === host.firstChild && getSelection().anchorOffset === 1
    );
}

test "cdp.input: typing into a focused editing host goes into its first paragraph" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable><p id="p">hello</p><p>x</p></div>');
        \\const host = document.getElementById('host');
        \\const p = document.getElementById('p');
        \\host.focus();
    , .{ .key = "c" },
        \\host.innerHTML === '<p id="p">chello</p><p>x</p>' &&
        \\window.types() === 'keypress:host,beforeinput:host,textInput:host,input:host' &&
        \\getSelection().anchorNode === p.firstChild && getSelection().anchorOffset === 1
    );
}

test "cdp.input: the first caret position of an editing host skips whitespace and descends" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>\n  <!--c--><p>\n<b id="b">bold</b> rest</p></div>');
        \\const host = document.getElementById('host');
        \\const b = document.getElementById('b');
        \\host.focus();
    , .{ .insert_text = "X" },
        \\b.textContent === 'Xbold' &&
        \\getSelection().anchorNode === b.firstChild && getSelection().anchorOffset === 1
    );
}

test "cdp.input: the first caret position of an editing host stops at a void element" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable><img>t</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
    , .{ .insert_text = "X" },
        \\host.innerHTML === 'X<img>t'
    );
}

test "cdp.input: text typed into an editing host's descendant targets the host" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable><span id="s" tabindex="0">ab</span></div>');
        \\const host = document.getElementById('host');
        \\const s = document.getElementById('s');
        \\s.focus();
        \\getSelection().collapse(s.firstChild, 1);
    , .{ .key = "c" },
        \\document.activeElement === s && s.textContent === 'acb' &&
        \\window.types() === 'keypress:s,beforeinput:host,textInput:host,input:host'
    );
}

test "cdp.input: insertText into an editing host inserts at the caret" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>abcd</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 2);
    , .{ .insert_text = "XY" },
        \\host.innerHTML === 'abXYcd' &&
        \\window.types() === 'beforeinput:host,textInput:host,input:host' &&
        \\getSelection().anchorNode === host.firstChild && getSelection().anchorOffset === 4
    );
}

test "cdp.input: insertText into an editing host counts the caret in UTF-16 code units" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>abcd</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 2);
    , .{ .insert_text = "é😀" },
        \\host.textContent === 'abé😀cd' &&
        \\getSelection().anchorNode === host.firstChild && getSelection().anchorOffset === 5
    );
}

test "cdp.input: typing after non-ASCII text in an editing host" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>é😀x</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 3);
    , .{ .key = "Z" },
        \\host.textContent === 'é😀Zx' &&
        \\getSelection().anchorNode === host.firstChild && getSelection().anchorOffset === 4
    );
}

test "cdp.input: a caret inside a surrogate pair inserts before the pair" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>a😀b</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 2);
    , .{ .insert_text = "X" },
        \\host.textContent === 'aX😀b' &&
        \\window.types() === 'beforeinput:host,textInput:host,input:host' &&
        \\getSelection().anchorNode === host.firstChild && getSelection().anchorOffset === 2
    );
}

test "cdp.input: typing into an empty editing element creates a text node" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable><p id="p"></p></div>');
        \\const host = document.getElementById('host');
        \\const p = document.getElementById('p');
        \\host.focus();
        \\getSelection().collapse(p, 0);
    , .{ .key = "z" },
        \\host.innerHTML === '<p id="p">z</p>' &&
        \\getSelection().anchorNode === p.firstChild && getSelection().anchorOffset === 1
    );
}

test "cdp.input: text before a text node in an editing host joins it" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable><b>x</b>tail</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host, 1);
    , .{ .insert_text = "Y" },
        \\host.innerHTML === '<b>x</b>Ytail' && host.childNodes.length === 2 &&
        \\getSelection().anchorNode === host.lastChild && getSelection().anchorOffset === 1
    );
}

test "cdp.input: a caret in a comment of an editing host inserts after the comment" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>ab<!--c--><b>cd</b></div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.childNodes[1], 1);
    , .{ .insert_text = "X" },
        \\host.innerHTML === 'ab<!--c-->X<b>cd</b>' &&
        \\getSelection().anchorNode === host.childNodes[2] && getSelection().anchorOffset === 1
    );
}

test "cdp.input: insertText into an editing host replaces a non-collapsed selection" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>ab<b>cd</b>ef</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\const range = document.createRange();
        \\range.setStart(host.firstChild, 1);
        \\range.setEnd(host.lastChild, 1);
        \\getSelection().removeAllRanges();
        \\getSelection().addRange(range);
    , .{ .insert_text = "Z" },
        \\host.textContent === 'aZf' &&
        \\getSelection().isCollapsed &&
        \\getSelection().anchorNode.data.slice(0, getSelection().anchorOffset) === 'aZ'
    );
}

test "cdp.input: a cancelled beforeinput leaves an editing host unchanged" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>ab</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 1);
        \\host.addEventListener('beforeinput', (e) => e.preventDefault());
    , .{ .key = "c" },
        \\host.innerHTML === 'ab' &&
        \\window.types() === 'keypress:host,beforeinput:host'
    );
}

test "cdp.input: a beforeinput listener that ends editing leaves an editing host unchanged" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>ab</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 1);
        \\host.addEventListener('beforeinput', () => host.removeAttribute('contenteditable'));
    , .{ .insert_text = "c" },
        \\host.innerHTML === 'ab' &&
        \\window.types() === 'beforeinput:host,textInput:host'
    );
}

test "cdp.input: a beforeinput listener that removes an editing host leaves it unchanged" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>ab</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 1);
        \\host.addEventListener('beforeinput', () => host.remove());
    , .{ .insert_text = "c" },
        \\host.innerHTML === 'ab' && !host.isConnected &&
        \\!window.seen.some((s) => s.startsWith('input:'))
    );
}

test "cdp.input: a cancelled keypress fires no beforeinput on an editing host" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>ab</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 1);
        \\host.addEventListener('keypress', (e) => e.preventDefault());
    , .{ .key = "c" },
        \\host.innerHTML === 'ab' &&
        \\window.types() === 'keypress:host'
    );
}

test "cdp.input: text for an editing host stays out of a contenteditable=false island" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable><span id="island" contenteditable="false">lock</span>tail</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(document.getElementById('island').firstChild, 2);
    , .{ .insert_text = "X" },
        \\document.getElementById('island').textContent === 'lock' &&
        \\host.textContent === 'Xlocktail' && host.firstChild.data === 'X'
    );
}

test "cdp.input: beforeinput in an editing host reports what the edit replaces" {
    // Chrome 157: one StaticRange, empty again after dispatch; input has none.
    const record =
        \\window.R = (r) => (r.startContainer.nodeType === 3 ? r.startContainer.data : r.startContainer.nodeName) + ':' + r.startOffset + '-' +
        \\  (r.endContainer.nodeType === 3 ? r.endContainer.data : r.endContainer.nodeName) + ':' + r.endOffset;
        \\window.ranges = null;
        \\document.addEventListener('beforeinput', (e) => {
        \\  window.ranges = e.getTargetRanges().map(R).join(',');
        \\  window.beforeEvent = e;
        \\});
        \\// no input when there's nothing to delete
        \\document.addEventListener('input', (e) => { window.inputRanges = e.getTargetRanges().length; });
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable></div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\
    ;
    const cases = [_]struct { html: []const u8, caret: []const u8, input: EditingHostInput, ranges: []const u8 }{
        .{ .html = "<p>abc</p>", .caret = "collapse(host.firstChild.firstChild, 3)", .input = .{ .key = "x" }, .ranges = "abc:3-abc:3" },
        .{ .html = "<p>abcd</p>", .caret = "setBaseAndExtent(host.firstChild.firstChild, 1, host.firstChild.firstChild, 3)", .input = .{ .key = "x" }, .ranges = "abcd:1-abcd:3" },
        .{ .html = "<p>abc</p>", .caret = "collapse(host.firstChild.firstChild, 3)", .input = .{ .insert_text = "xy" }, .ranges = "abc:3-abc:3" },
        .{ .html = "<p><br></p>", .caret = "collapse(host.firstChild, 0)", .input = .{ .key = "x" }, .ranges = "P:0-P:0" },
        .{ .html = "<p>abc</p>", .caret = "collapse(host.firstChild.firstChild, 3)", .input = backspace, .ranges = "abc:2-abc:3" },
        .{ .html = "<p>abc</p>", .caret = "collapse(host.firstChild.firstChild, 1)", .input = delete, .ranges = "abc:1-abc:2" },
        .{ .html = "<p>a\u{1F44B}</p>", .caret = "collapse(host.firstChild.firstChild, 3)", .input = backspace, .ranges = "a\u{1F44B}:1-a\u{1F44B}:3" },
        .{ .html = "<p>abc</p>", .caret = "collapse(host.firstChild.firstChild, 0)", .input = backspace, .ranges = "abc:0-abc:0" },
        .{ .html = "<p>abcd</p>", .caret = "setBaseAndExtent(host.firstChild.firstChild, 1, host.firstChild.firstChild, 3)", .input = backspace, .ranges = "abcd:1-abcd:3" },
        .{ .html = "<p>ab</p><p>cd</p>", .caret = "collapse(host.lastChild.firstChild, 0)", .input = backspace, .ranges = "ab:2-P:0" },
        .{ .html = "<p>ab</p><p>cd</p>", .caret = "collapse(host.firstChild.firstChild, 2)", .input = delete, .ranges = "ab:2-P:0" },
        .{ .html = "<p>ab<br>cd</p>", .caret = "collapse(host.firstChild.lastChild, 0)", .input = backspace, .ranges = "P:1-P:2" },
        .{ .html = "<p>a<b>bc</b>d</p>", .caret = "collapse(host.firstChild.lastChild, 0)", .input = backspace, .ranges = "bc:1-bc:2" },
        .{ .html = "<p>abc</p>", .caret = "collapse(host.firstChild.firstChild, 1)", .input = .{ .enter = 0 }, .ranges = "abc:1-abc:1" },
        .{ .html = "<p>abc</p>", .caret = "collapse(host.firstChild.firstChild, 1)", .input = .{ .enter = 8 }, .ranges = "abc:1-abc:1" },
    };
    for (cases) |c| {
        const setup = try std.fmt.allocPrint(testing.allocator, "{s}host.innerHTML = '{s}';\ngetSelection().{s};", .{ record, c.html, c.caret });
        defer testing.allocator.free(setup);
        const expected = try std.fmt.allocPrint(testing.allocator,
            \\window.ranges === '{s}' && !window.inputRanges && window.beforeEvent.getTargetRanges().length === 0
        , .{c.ranges});
        defer testing.allocator.free(expected);
        expectEditingHostInput(setup, c.input, expected) catch |err| {
            std.debug.print("case: {s} {s}\n", .{ c.html, c.caret });
            return err;
        };
    }
}

test "cdp.input: beforeinput in a text control has no target range" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<textarea id="ta">abc</textarea>');
        \\const ta = document.getElementById('ta');
        \\ta.focus();
        \\ta.setSelectionRange(3, 3);
        \\document.addEventListener('beforeinput', (e) => { window.ranges = e.getTargetRanges().length; });
    , .{ .key = "x" },
        \\ta.value === 'abcx' && window.ranges === 0
    );
}

// Presses the mouse in the middle of the element `selector` matches, after
// `setup`, and checks `expected`, a JS expression. `window.seen` records
// focus and selectstart with the selection's anchor at the time.
fn expectEditingHostPress(setup: []const u8, selector: []const u8, expected: []const u8) !void {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;

    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    try frame.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    _ = try ls.local.compileAndRun(setup, null);
    _ = try ls.local.compileAndRun(
        \\window.seen = [];
        \\window.anchor = () => { const s = getSelection(); return s.anchorNode ? (s.anchorNode.data || s.anchorNode.nodeName) + ':' + s.anchorOffset : 'none'; };
        \\for (const t of ['focus', 'selectstart']) {
        \\  document.addEventListener(t, () => window.seen.push(t + '@' + anchor()), true);
        \\}
    , null);

    const rect = try std.fmt.allocPrint(testing.allocator, "window.pressRect = document.querySelector('{s}').getBoundingClientRect()", .{selector});
    defer testing.allocator.free(rect);
    _ = try ls.local.compileAndRun(rect, null);
    const x = try (try ls.local.compileAndRun("pressRect.x + pressRect.width / 2", null)).toF64();
    const y = try (try ls.local.compileAndRun("pressRect.y + pressRect.height / 2", null)).toF64();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mousePressed", .x = x, .y = y, .button = "left", .clickCount = 1 },
    });
    try ctx.processMessage(.{
        .id = 2,
        .method = "Input.dispatchMouseEvent",
        .params = .{ .type = "mouseReleased", .x = x, .y = y, .button = "left", .clickCount = 1 },
    });

    try testing.expect((try ls.local.compileAndRun(expected, null)).isTrue());
}

test "cdp.input: a press in an editing host puts the caret at the end of the pressed element" {
    // Chrome: focus, then selectstart, then the caret; for a press in the
    // middle of a short line that's the line's end.
    try expectEditingHostPress(
        \\document.body.insertAdjacentHTML('afterbegin', '<div id="host" contenteditable><p>one</p><p id="two">two<br></p></div>');
    , "#two",
        \\document.activeElement.id === 'host' &&
        \\window.seen.join(',') === 'focus@none,selectstart@none' &&
        \\anchor() === 'two:3' && getSelection().isCollapsed
    );
}

test "cdp.input: a press in an empty line of an editing host puts the caret before its placeholder" {
    try expectEditingHostPress(
        \\document.body.insertAdjacentHTML('afterbegin', '<div id="host" contenteditable><p id="p"><br></p></div>');
    , "#p",
        \\anchor() === 'P:0'
    );
}

test "cdp.input: a press in an editing host moves an existing caret" {
    try expectEditingHostPress(
        \\document.body.insertAdjacentHTML('afterbegin', '<div id="host" contenteditable><p id="p">hello world</p></div>');
        \\document.getElementById('host').focus();
        \\getSelection().collapse(document.getElementById('p').firstChild, 2);
    , "#p",
        \\window.seen.join(',') === 'selectstart@hello world:2' && anchor() === 'hello world:11'
    );
}

test "cdp.input: a cancelled selectstart leaves the caret where focus puts it" {
    try expectEditingHostPress(
        \\document.body.insertAdjacentHTML('afterbegin', '<div id="host" contenteditable><p id="p">hello</p></div>');
        \\document.addEventListener('selectstart', (e) => e.preventDefault());
    , "#p",
        \\document.activeElement.id === 'host' && anchor() === 'hello:0'
    );
}

test "cdp.input: a cancelled mousedown in an editing host places no caret" {
    try expectEditingHostPress(
        \\document.body.insertAdjacentHTML('afterbegin', '<div id="host" contenteditable><p id="p">hello</p></div>');
        \\document.addEventListener('mousedown', (e) => e.preventDefault());
    , "#p",
        \\document.activeElement.id !== 'host' && window.seen.length === 0 && anchor() === 'none'
    );
}

const backspace: EditingHostInput = .{ .raw_key = .{ .key = "Backspace", .code = "Backspace" } };
const delete: EditingHostInput = .{ .raw_key = .{ .key = "Delete", .code = "Delete" } };
const ctrl_a: EditingHostInput = .{ .raw_key = .{ .key = "a", .code = "KeyA", .modifiers = 2 } };

test "cdp.input: Backspace in an editing host deletes before the caret" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>ab<b>cd</b>ef</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 1);
    , backspace,
        \\host.innerHTML === 'b<b>cd</b>ef' &&
        \\JSON.stringify(window.seen) === JSON.stringify([
        \\  'beforeinput:host:deleteContentBackward:null:true:true:true:true',
        \\  'input:host:deleteContentBackward:null:false:true:true:true',
        \\]) &&
        \\getSelection().anchorNode === host.firstChild && getSelection().anchorOffset === 0
    );
}

test "cdp.input: Delete in an editing host deletes after the caret" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>ab<b>cd</b>ef</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 1);
    , delete,
        \\host.innerHTML === 'a<b>cd</b>ef' &&
        \\window.types() === 'beforeinput:host,input:host' &&
        \\getSelection().anchorNode === host.firstChild && getSelection().anchorOffset === 1
    );
}

test "cdp.input: Backspace in an editing host deletes the selection" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>ab<b>cd</b>ef</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().setBaseAndExtent(host.firstChild, 1, host.lastChild, 1);
    , backspace,
        \\host.innerHTML === 'af' && window.types() === 'beforeinput:host,input:host'
    );
}

test "cdp.input: Backspace at the start of an editing host fires only beforeinput" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>ab</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 0);
    , backspace,
        \\host.innerHTML === 'ab' && window.types() === 'beforeinput:host'
    );
}

test "cdp.input: a cancelled beforeinput keeps Backspace from editing a host" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>ab</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 1);
        \\host.addEventListener('beforeinput', (e) => e.preventDefault());
    , backspace,
        \\host.innerHTML === 'ab' && window.types() === 'beforeinput:host'
    );
}

test "cdp.input: a cancelled keydown keeps Backspace from editing a host" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>ab</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 1);
        \\host.addEventListener('keydown', (e) => e.preventDefault());
    , backspace,
        \\host.innerHTML === 'ab' && window.seen.length === 0
    );
}

test "cdp.input: Backspace at the start of a block merges it into the one before" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable><p>one</p><p id="p">two</p></div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(document.getElementById('p').firstChild, 0);
    , backspace,
        \\host.innerHTML === '<p>onetwo</p>' &&
        \\JSON.stringify(window.seen) === JSON.stringify([
        \\  'beforeinput:host:deleteContentBackward:null:true:true:true:true',
        \\  'input:host:deleteContentBackward:null:false:true:true:true',
        \\]) &&
        \\getSelection().anchorNode === host.firstChild.firstChild && getSelection().anchorOffset === 3
    );
}

test "cdp.input: Delete at the end of a block merges the next one into it" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable><p id="p">one</p><ul><li>two</li><li>three</li></ul></div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(document.getElementById('p').firstChild, 3);
    , delete,
        \\host.innerHTML === '<p id="p">onetwo</p><ul><li>three</li></ul>' &&
        \\window.types() === 'beforeinput:host,input:host'
    );
}

test "cdp.input: Backspace at the start of the first block fires only beforeinput" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable><p id="p">one</p><p>two</p></div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(document.getElementById('p').firstChild, 0);
    , backspace,
        \\host.innerHTML === '<p id="p">one</p><p>two</p>' && window.types() === 'beforeinput:host'
    );
}

test "cdp.input: Ctrl+Backspace in an editing host does nothing" {
    // Chrome deletes a word (deleteWordBackward)
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>ab cd</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 5);
    , .{ .raw_key = .{ .key = "Backspace", .code = "Backspace", .modifiers = 2 } },
        \\host.innerHTML === 'ab cd' && window.seen.length === 0
    );
}

test "cdp.input: Backspace on a non-editable focused element deletes nothing" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" tabindex="0">ab</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 1);
    , backspace,
        \\host.innerHTML === 'ab' && window.seen.length === 0
    );
}

test "cdp.input: Enter in an editing host splits the paragraph" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable><p>a<b>bc</b>d</p></div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.querySelector('b').firstChild, 1);
    , .{ .enter = 0 },
        \\host.innerHTML === '<p>a<b>b</b></p><p><b>c</b>d</p>' &&
        \\JSON.stringify(window.seen) === JSON.stringify([
        \\  'keypress:host:Enter:undefined:true:true:true:true',
        \\  'beforeinput:host:insertParagraph:null:true:true:true:true',
        \\  'textInput:host:undefined:\n:true:false:true:true',
        \\  'input:host:insertParagraph:null:false:true:true:true',
        \\]) &&
        \\getSelection().anchorNode === host.lastChild.firstChild.firstChild && getSelection().anchorOffset === 0
    );
}

test "cdp.input: Shift+Enter in an editing host inserts a line break" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable><p>abc</p></div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild.firstChild, 1);
    , .{ .enter = 8 },
        \\host.innerHTML === '<p>a<br>bc</p>' &&
        \\JSON.stringify(window.seen) === JSON.stringify([
        \\  'keypress:host:Enter:undefined:true:true:true:true',
        \\  'beforeinput:host:insertLineBreak:null:true:true:true:true',
        \\  'textInput:host:undefined:\n:true:false:true:true',
        \\  'input:host:insertLineBreak:null:false:true:true:true',
        \\])
    );
}

test "cdp.input: Enter in an inline editing host inserts a <br>" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<span id="host" contenteditable>abc</span>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 1);
    , .{ .enter = 0 },
        \\host.innerHTML === 'a<br>bc' &&
        \\window.types() === 'keypress:host,beforeinput:host,textInput:host,input:host' &&
        \\window.seen[3].startsWith('input:host:insertParagraph:')
    );
}

test "cdp.input: Enter in an editing host without a selection does nothing" {
    // no beforeinput either, as in Chrome (WPT no-beforeinput-when-no-selection)
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable><p>abc</p></div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().removeAllRanges();
    , .{ .enter = 0 },
        \\host.innerHTML === '<p>abc</p>' && window.types() === 'keypress:host'
    );
}

test "cdp.input: a cancelled beforeinput keeps Enter from editing a host" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable><p>abc</p></div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild.firstChild, 1);
        \\host.addEventListener('beforeinput', (e) => e.preventDefault());
    , .{ .enter = 0 },
        \\host.innerHTML === '<p>abc</p>' && window.types() === 'keypress:host,beforeinput:host'
    );
}

test "cdp.input: Ctrl+A in an editing host selects its contents" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<p>before</p><div id="host" contenteditable>ab<b>cd</b>ef</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 1);
    , ctrl_a,
        \\getSelection().toString() === 'abcdef' &&
        \\JSON.stringify(window.seen) === JSON.stringify(['selectstart:host:undefined:undefined:true:false:true:true'])
    );
}

test "cdp.input: Ctrl+A with nothing focused selects the body" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>ab</div>');
        \\document.activeElement.blur();
        \\getSelection().removeAllRanges();
    , ctrl_a,
        \\window.types() === 'selectstart:' && document.activeElement === document.body &&
        \\getSelection().containsNode(document.getElementById('host'), true) &&
        \\getSelection().anchorNode === document.body
    );
}

test "cdp.input: Ctrl+A on a focused checkbox selects the body" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<input id="cb" type="checkbox"><div id="host" contenteditable>ab</div>');
        \\document.getElementById('cb').focus();
    , ctrl_a,
        \\window.types() === 'selectstart:' && getSelection().anchorNode === document.body
    );
}

test "cdp.input: Ctrl+A in a text input fires selectstart" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<input id="field" value="hello">');
        \\const field = document.getElementById('field');
        \\field.focus();
        \\field.setSelectionRange(2, 2);
    , ctrl_a,
        \\window.types() === 'selectstart:field' && field.selectionStart === 0 && field.selectionEnd === 5
    );
}

test "cdp.input: a cancelled selectstart keeps Ctrl+A from selecting" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" contenteditable>ab</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 1);
        \\document.addEventListener('selectstart', (e) => e.preventDefault());
    , ctrl_a,
        \\window.types() === 'selectstart:host' && getSelection().isCollapsed &&
        \\getSelection().anchorNode === host.firstChild && getSelection().anchorOffset === 1
    );
}

test "cdp.input: typing into a non-editable focused element inserts nothing" {
    try expectEditingHostInput(
        \\document.body.insertAdjacentHTML('beforeend', '<div id="host" tabindex="0">ab</div>');
        \\const host = document.getElementById('host');
        \\host.focus();
        \\getSelection().collapse(host.firstChild, 1);
    , .{ .key = "c" },
        \\host.innerHTML === 'ab' && window.types() === 'keypress:host'
    );
}

test "cdp.input: setInterceptDrags keeps a held-button mouse move a plain mouse move" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;
    try frame.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\window.moves = [];
        \\for (const t of ['pointermove', 'mousemove', 'dragstart']) document.addEventListener(t, e => moves.push(e.type + ':' + e.buttons));
    , null);
    const x = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().x + 1", null)).toF64();
    const y = try (try ls.local.compileAndRun("document.getElementById('hoverTarget').getBoundingClientRect().y + 1", null)).toF64();

    // Playwright's sequence for page.mouse.down() then page.mouse.move().
    try ctx.processMessage(.{ .id = 1, .method = "Input.dispatchMouseEvent", .params = .{ .type = "mousePressed", .x = x, .y = y, .button = "left", .clickCount = 1 } });
    try ctx.processMessage(.{ .id = 2, .method = "Input.setInterceptDrags", .params = .{ .enabled = true } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try testing.expect((try testing.firstTarget(bc)).intercept_drags);
    try ctx.processMessage(.{ .id = 3, .method = "Input.dispatchMouseEvent", .params = .{ .type = "mouseMoved", .x = x + 5, .y = y, .button = "left" } });
    try ctx.processMessage(.{ .id = 4, .method = "Input.setInterceptDrags", .params = .{ .enabled = false } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try testing.expect(!(try testing.firstTarget(bc)).intercept_drags);
    try ctx.processMessage(.{ .id = 5, .method = "Input.dispatchMouseEvent", .params = .{ .type = "mouseReleased", .x = x + 5, .y = y, .button = "left", .clickCount = 1 } });

    try testing.expect((try ls.local.compileAndRun("moves.join(',') === 'pointermove:1,mousemove:1'", null)).isTrue());
    for (ctx.received_raw.items) |msg| {
        try testing.expect(std.mem.indexOf(u8, msg, "dragIntercepted") == null);
    }
}

const DragStep = struct {
    type: []const u8,
    over: enum { a, b, outside } = .b,
    mask: u32 = 1,
    modifiers: u4 = 0,
};

/// Dispatches `steps` as Input.dispatchDragEvent, carrying text/plain "hello"
/// and a text/uri-list, over #a or #b, and checks the drag events that
/// reached the document (each `type|target|relatedTarget|cancelable|isTrusted|
/// shiftKey|types|getData('text/plain')|dropEffect|effectAllowed`) against
/// `expected`. `accept` is the id whose dragenter/dragover/drop listeners
/// call preventDefault().
fn expectDragSequence(accept: []const u8, steps: []const DragStep, comptime expected: []const u8) !void {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{});
    const page = try bc.session.createPage();
    const frame = page.frame().?;
    try frame.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{ .reason = .address_bar, .kind = .{ .push = null } });
    try testing.waitForPage(bc);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.compileAndRun(
        \\document.body.innerHTML = '<div id="a">A</div><div id="b">B</div>';
        \\window.drags = [];
        \\for (const t of ['dragenter', 'dragover', 'dragleave', 'drop']) document.addEventListener(t, e => {
        \\  const dt = e.dataTransfer;
        \\  // Only a dragstart may change the items.
        \\  dt.setData('text/x-added', 'x');
        \\  drags.push([e.type, e.target.id, e.relatedTarget?.id ?? '-', e.cancelable, e.isTrusted, e.shiftKey,
        \\    dt.types.join('+'), dt.getData('text/plain'), dt.dropEffect, dt.effectAllowed].join('|'));
        \\  if (e.type !== 'dragleave' && e.target.id === window.accept) e.preventDefault();
        \\}, true);
    , null);
    const accept_js = try std.fmt.allocPrint(testing.arena_allocator, "window.accept = '{s}'", .{accept});
    _ = try ls.local.compileAndRun(accept_js, null);

    const ax = try (try ls.local.compileAndRun("document.getElementById('a').getBoundingClientRect().x + 1", null)).toF64();
    const ay = try (try ls.local.compileAndRun("document.getElementById('a').getBoundingClientRect().y + 1", null)).toF64();
    const bx = try (try ls.local.compileAndRun("document.getElementById('b').getBoundingClientRect().x + 1", null)).toF64();
    const by = try (try ls.local.compileAndRun("document.getElementById('b').getBoundingClientRect().y + 1", null)).toF64();

    for (steps, 1..) |step, id| {
        const x: f64, const y: f64 = switch (step.over) {
            .a => .{ ax, ay },
            .b => .{ bx, by },
            .outside => .{ -1000, -1000 },
        };
        try ctx.processMessage(.{
            .id = @as(i32, @intCast(id)),
            .method = "Input.dispatchDragEvent",
            .params = .{
                .type = step.type,
                .x = x,
                .y = y,
                .modifiers = step.modifiers,
                .data = .{
                    .items = &.{
                        .{ .mimeType = "text/plain", .data = "hello" },
                        .{ .mimeType = "text/uri-list", .data = "http://example.com/" },
                    },
                    .dragOperationsMask = step.mask,
                },
            },
        });
        try ctx.expectSentResult(null, .{ .id = id });
    }

    const result = try ls.local.compileAndRun("JSON.stringify(drags) === JSON.stringify([" ++ expected ++ "])", null);
    if (!result.isTrue()) {
        const actual = try ls.local.compileAndRun("JSON.stringify(drags)", null);
        std.debug.print("drag events: {s}\n", .{try actual.toStringSlice()});
    }
    try testing.expect(result.isTrue());
}

test "cdp.input: dispatchDragEvent enters, moves between targets and drops" {
    try expectDragSequence("b", &.{
        .{ .type = "dragEnter", .over = .a },
        .{ .type = "dragEnter", .over = .a },
        .{ .type = "dragOver", .over = .a },
        .{ .type = "dragOver", .over = .b },
        .{ .type = "drop", .over = .b },
    },
        \\'dragenter|a|-|true|true|false|text/plain+text/uri-list||copy|copy',
        \\'dragover|a|-|true|true|false|text/plain+text/uri-list||copy|copy',
        \\'dragover|a|-|true|true|false|text/plain+text/uri-list||copy|copy',
        \\'dragenter|b|a|true|true|false|text/plain+text/uri-list||copy|copy',
        \\'dragleave|a|b|false|true|false|text/plain+text/uri-list||none|copy',
        \\'dragover|b|-|true|true|false|text/plain+text/uri-list||copy|copy',
        \\'drop|b|-|true|true|false|text/plain+text/uri-list|hello|copy|copy'
    );
}

test "cdp.input: dispatchDragEvent drop runs a dragover at the target first" {
    try expectDragSequence("b", &.{
        .{ .type = "dragEnter", .mask = 17, .modifiers = 8 },
        .{ .type = "drop", .mask = 17, .modifiers = 8 },
    },
        \\'dragenter|b|-|true|true|true|text/plain+text/uri-list||move|copyMove',
        \\'dragover|b|-|true|true|true|text/plain+text/uri-list||move|copyMove',
        \\'drop|b|-|true|true|true|text/plain+text/uri-list|hello|move|copyMove'
    );
    // Dropped on a new target: its dragenter decides.
    try expectDragSequence("b", &.{
        .{ .type = "dragEnter", .over = .a },
        .{ .type = "drop", .over = .b },
    },
        \\'dragenter|a|-|true|true|false|text/plain+text/uri-list||copy|copy',
        \\'dragenter|b|a|true|true|false|text/plain+text/uri-list||copy|copy',
        \\'dragleave|a|b|false|true|false|text/plain+text/uri-list||none|copy',
        \\'drop|b|-|true|true|false|text/plain+text/uri-list|hello|copy|copy'
    );
}

test "cdp.input: dispatchDragEvent a drop nobody accepted" {
    // Ignored by the page: nothing fires.
    try expectDragSequence("a", &.{
        .{ .type = "dragEnter", .over = .a },
        .{ .type = "dragOver", .over = .b },
        .{ .type = "drop", .over = .b },
    },
        \\'dragenter|a|-|true|true|false|text/plain+text/uri-list||copy|copy',
        \\'dragenter|b|a|true|true|false|text/plain+text/uri-list||copy|copy',
        \\'dragleave|a|b|false|true|false|text/plain+text/uri-list||none|copy',
        \\'dragover|b|-|true|true|false|text/plain+text/uri-list||copy|copy'
    );
    // Accepted, but with no operation the source allows: dragleave.
    try expectDragSequence("b", &.{
        .{ .type = "dragEnter", .mask = 0 },
        .{ .type = "drop", .mask = 0 },
    },
        \\'dragenter|b|-|true|true|false|text/plain+text/uri-list||none|none',
        \\'dragover|b|-|true|true|false|text/plain+text/uri-list||none|none',
        \\'dragleave|b|-|false|true|false|text/plain+text/uri-list||none|none'
    );
}

test "cdp.input: dispatchDragEvent dragCancel ends the drag without events" {
    try expectDragSequence("b", &.{
        .{ .type = "dragEnter", .mask = 65535 },
        .{ .type = "dragCancel", .mask = 65535 },
        .{ .type = "dragOver", .mask = 65535 },
        .{ .type = "drop", .mask = 65535 },
        .{ .type = "dragCancel", .mask = 65535 },
        .{ .type = "dragEnter", .over = .a, .mask = 2 },
        .{ .type = "dragOver", .over = .outside, .mask = 2 },
        .{ .type = "drop", .over = .outside, .mask = 2 },
        .{ .type = "dragOver", .over = .a, .mask = 2 },
    },
        \\'dragenter|b|-|true|true|false|text/plain+text/uri-list||copy|all',
        \\'dragenter|a|-|true|true|false|text/plain+text/uri-list||link|link',
        \\'dragleave|a|-|false|true|false|text/plain+text/uri-list||none|link'
    );
}
