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
const js = @import("../../../browser/js/js.zig");
const Frame = @import("../../../browser/Frame.zig");
const Notification = @import("../../../Notification.zig");
const repeat = @import("../../../string.zig").repeat;

const Allocator = std.mem.Allocator;

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        enable,
        disable,
        runIfWaitingForDebugger,
        evaluate,
        addBinding,
        callFunctionOn,
        releaseObject,
        getProperties,
        releaseObjectGroup,
        awaitPromise,
        compileScript,
        runScript,
        queryObjects,
        globalLexicalScopeNames,
        removeBinding,
        terminateExecution,
        getExceptionDetails,
        discardConsoleEntries,
        getHeapUsage,
        getIsolateId,
        setCustomObjectFormatterEnabled,
        setMaxCallStackSizeToCapture,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .runIfWaitingForDebugger => return runIfWaitingForDebugger(cmd),
        .enable => return enable(cmd),
        .disable => return disable(cmd),
        // Bookkeeping that can neither observe nor change the page's global.
        .releaseObjectGroup, .discardConsoleEntries, .getHeapUsage, .getIsolateId, .setCustomObjectFormatterEnabled, .setMaxCallStackSizeToCapture => return sendInspector(cmd),
        else => {
            const target = try cmd.target();
            target.main_world_touched = true;
            return sendInspector(cmd);
        },
    }
}

fn runIfWaitingForDebugger(cmd: *CDP.Command) !void {
    try cmd.sendResult(null, .{});
    const target = cmd.target() catch return;
    if (target.pending_popup_nav) |pending| {
        target.pending_popup_nav = null;
        if (target.mainFrame()) |popup| {
            popup.navigate(pending.url, pending.opts) catch |err| {
                lp.log.debug(.frame, "deferred popup nav failed", .{ .url = pending.url, .err = err });
            };
        }
    }
}

fn enable(cmd: *CDP.Command) !void {
    const target = try cmd.target();
    if (cmd.attachedSession()) |attached| {
        try target.runtimeEnable(attached);
    }
    return sendInspector(cmd);
}

fn disable(cmd: *CDP.Command) !void {
    const target = try cmd.target();
    if (cmd.attachedSession()) |attached| {
        target.runtimeDisable(attached);
    }
    return sendInspector(cmd);
}

fn sendInspector(cmd: *CDP.Command) !void {
    const target = try cmd.target();

    // the result to return is handled directly by the inspector.
    try target.callInspector(cmd);
}

// Object arguments stay remote handles; serializing them would execute page JS.
const RemoteObject = struct {
    type: []const u8,
    subtype: ?[]const u8,
    className: ?[]const u8,
    description: ?[]const u8,
    objectId: ?[]const u8,
    value: ?std.json.Value = null,
    unserializableValue: ?[]const u8 = null,

    // Wraps `value` on `inspector_session`: the object id resolves only on
    // that session.
    fn init(arena: Allocator, inspector_session: *js.Inspector.Session, local: *const js.Local, value: js.Value) !RemoteObject {
        const remote_object = try inspector_session.getRemoteObject(local, "", value) orelse return error.ContextNotFound;
        defer remote_object.deinit();

        var self = RemoteObject{
            .type = try remote_object.getType(arena),
            .subtype = try remote_object.getSubtype(arena),
            .className = try remote_object.getClassName(arena),
            .description = try remote_object.getDescription(arena),
            .objectId = try remote_object.getObjectId(arena),
        };
        try self.setPrimitive(arena, value);
        return self;
    }

    fn setPrimitive(self: *RemoteObject, arena: Allocator, value: js.Value) !void {
        if (value.isString()) |str| {
            self.value = .{ .string = try str.toSliceWithAlloc(arena) };
        } else if (value.isBoolean()) {
            self.value = .{ .bool = value.isTrue() };
        } else if (value.isNull()) {
            self.value = .null;
        } else if (value.isNumber()) {
            const n = try value.toF64();
            if (std.math.isNan(n)) {
                self.unserializableValue = "NaN";
            } else if (std.math.isInf(n)) {
                self.unserializableValue = if (n > 0) "Infinity" else "-Infinity";
            } else if (n == 0 and std.math.signbit(n)) {
                self.unserializableValue = "-0";
            } else if (value.isInt32()) {
                self.value = .{ .integer = @intFromFloat(n) };
            } else {
                self.value = .{ .float = n };
            }
        } else if (value.isBigInt()) {
            self.unserializableValue = try arena.print("{s}n", .{try value.toStringSliceWithAlloc(arena)});
        }
    }
};

// The frame an event happened in: its values are wrapped in that frame's
// context, and its executionContextId is that context's. The main frame when
// the frame is gone.
fn eventFrame(target: *CDP.Target, frame_id: u32) ?*Frame {
    return target.findFrame(frame_id) orelse target.mainFrame();
}

const ConsoleMessage = struct {
    type: []const u8,
    executionContextId: i32,
    timestamp: u64,
    args: []RemoteObject,
};

// Each session that enabled Runtime gets the event, with the arguments
// minted on its own inspector session.
pub fn consoleMessage(arena: Allocator, target: *CDP.Target, event: *const Notification.ConsoleMessage) !void {
    // A closing target's sessions are already detached, and its page may be gone.
    if (!target.enabled(.runtime)) {
        return;
    }
    const frame = eventFrame(target, event.frame_id) orelse return error.FrameNotLoaded;

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const local = inspectedContext(target, event.local, &ls.local);
    const context_id = target.bc.inspector().getContextId(local);

    var it = target.sessionsWith(.runtime);
    while (it.next()) |attached| {
        const args = try arena.alloc(RemoteObject, event.values.len);
        for (event.values, args) |value, *arg| {
            arg.* = try .init(arena, &attached.inspector_session, local, value);
        }
        target.emitTo(attached, "Runtime.consoleAPICalled", ConsoleMessage{
            .type = @tagName(event.type),
            .timestamp = event.timestamp,
            .executionContextId = context_id,
            .args = args,
        });
    }
}

const ExceptionDetails = struct {
    exceptionId: u32,
    text: []const u8,
    lineNumber: u32,
    columnNumber: u32,
    url: ?[]const u8,
    exception: RemoteObject,
    executionContextId: i32,
};

// The context `local` belongs to (an iframe's, an isolated world's), or the
// page's when the inspector doesn't know it (a worker's): an unregistered
// context has id 0.
fn inspectedContext(target: *CDP.Target, local: *const js.Local, page: *const js.Local) *const js.Local {
    return if (target.bc.inspector().getContextId(local) == 0) page else local;
}

// Like consoleAPICalled: each session with Runtime on gets the exception
// minted on its own inspector session. The exception has one id on all.
pub fn exceptionThrown(arena: Allocator, target: *CDP.Target, event: *const Notification.ExceptionThrown) !void {
    if (!target.enabled(.runtime)) {
        return;
    }
    const frame = eventFrame(target, event.frame_id) orelse return error.FrameNotLoaded;

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const value = event.value;
    const local = inspectedContext(target, value.local, &ls.local);
    const context_id = target.bc.inspector().getContextId(local);

    // The location is 1-based, CDP's is 0-based.
    const location = event.location;
    const exception_id = target.next_exception_id;
    target.next_exception_id += 1;

    var it = target.sessionsWith(.runtime);
    while (it.next()) |attached| {
        const exception: RemoteObject = try .init(arena, &attached.inspector_session, local, value);
        target.emitTo(attached, "Runtime.exceptionThrown", .{
            .timestamp = event.timestamp,
            .exceptionDetails = ExceptionDetails{
                .exceptionId = exception_id,
                .text = switch (event.kind) {
                    .exception => "Uncaught",
                    .rejection => "Uncaught (in promise)",
                },
                .lineNumber = location.line -| 1,
                .columnNumber = location.column -| 1,
                .url = if (location.url.len == 0) null else location.url,
                .exception = exception,
                .executionContextId = context_id,
            },
        });
    }
}

const testing = @import("../testing.zig");

test "cdp.runtime: inspector-handled methods pass through" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .id = "BID-RT", .url = "hi.html", .target_id = "FID-0000000RTP".* });
    try ctx.processMessage(.{ .id = 50, .method = "Runtime.enable" });

    try ctx.processMessage(.{ .id = 51, .method = "Runtime.releaseObjectGroup", .params = .{ .objectGroup = "handles" } });
    try ctx.expectSentResult(null, .{ .id = 51 });

    try ctx.processMessage(.{ .id = 52, .method = "Runtime.discardConsoleEntries" });
    try ctx.expectSentResult(null, .{ .id = 52 });
}

// Playwright's browserContext.newCDPSession attaches a second session to the
// page and sends Runtime commands through it. The inspector's answer must
// carry that session's id: the driver keys its pending callbacks by session
// and asserts on a response it can't match (lightpanda-io/browser#1838).
test "cdp.runtime: inspector responses go to the session that sent the command" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RT2", .url = "hi.html", .target_id = "FID-0000000RT2".*, .session_id = "SID-PRIMARY" });
    _ = try bc.attachSession(try testing.firstTarget(bc), "SID-AUX", null, &bc.cdp.link);

    try ctx.processMessage(.{ .id = 60, .method = "Runtime.evaluate", .sessionId = "SID-AUX", .params = .{ .expression = "1 + 1", .returnByValue = true } });
    try ctx.expectSentResult(.{ .result = .{ .type = "number", .value = 2, .description = "2" } }, .{ .id = 60, .session_id = "SID-AUX" });

    // The primary session keeps working as before.
    try ctx.processMessage(.{ .id = 61, .method = "Runtime.evaluate", .sessionId = "SID-PRIMARY", .params = .{ .expression = "2 + 2", .returnByValue = true } });
    try ctx.expectSentResult(.{ .result = .{ .type = "number", .value = 4, .description = "4" } }, .{ .id = 61, .session_id = "SID-PRIMARY" });

    // A response the inspector produces after the dispatch (awaitPromise
    // answers from a microtask) still finds its session.
    try ctx.processMessage(.{ .id = 62, .method = "Runtime.evaluate", .sessionId = "SID-AUX", .params = .{ .expression = "Promise.resolve('late')", .awaitPromise = true, .returnByValue = true } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "late" } }, .{ .id = 62, .session_id = "SID-AUX" });

    // A command with no sessionId is answered on the primary session.
    try ctx.processMessage(.{ .id = 63, .method = "Runtime.evaluate", .params = .{ .expression = "3 + 3", .returnByValue = true } });
    try ctx.expectSentResult(.{ .result = .{ .type = "number", .value = 6, .description = "6" } }, .{ .id = 63, .session_id = "SID-PRIMARY" });
}

// Number of `method` events the client received on `session_id`.
fn countSentEvents(ctx: *testing.TestContext, method: []const u8, session_id: []const u8) !usize {
    var count: usize = 0;
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |msg| : (i += 1) {
        const obj = switch (msg) {
            .object => |o| o,
            else => continue,
        };
        const sent_method = obj.get("method") orelse continue;
        if (sent_method != .string or !std.mem.eql(u8, sent_method.string, method)) {
            continue;
        }
        const sent_session_id = obj.get("sessionId") orelse continue;
        if (sent_session_id == .string and std.mem.eql(u8, sent_session_id.string, session_id)) {
            count += 1;
        }
    }
    return count;
}

// V8 keeps Runtime.enable per inspector session: a session only gets the
// executionContextCreated events it asked for, stamped with its own id.
test "cdp.runtime: inspector events go to the session that enabled them" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RT3", .url = "hi.html", .target_id = "FID-0000000RT3".*, .session_id = "SID-PRIMARY" });
    _ = try bc.attachSession(try testing.firstTarget(bc), "SID-AUX", null, &bc.cdp.link);

    try ctx.processMessage(.{ .id = 70, .method = "Runtime.enable", .sessionId = "SID-AUX" });
    try ctx.expectSentResult(null, .{ .id = 70, .session_id = "SID-AUX" });
    try ctx.expectSentEvent("Runtime.executionContextCreated", .{ .context = .{ .auxData = .{ .isDefault = true, .type = "default" } } }, .{ .session_id = "SID-AUX" });
    try testing.expectEqual(1, try countSentEvents(&ctx, "Runtime.executionContextCreated", "SID-AUX"));
    try testing.expectEqual(0, try countSentEvents(&ctx, "Runtime.executionContextCreated", "SID-PRIMARY"));

    try ctx.processMessage(.{ .id = 71, .method = "Runtime.enable", .sessionId = "SID-PRIMARY" });
    try ctx.expectSentResult(null, .{ .id = 71, .session_id = "SID-PRIMARY" });
    try ctx.expectSentEvent("Runtime.executionContextCreated", .{ .context = .{ .auxData = .{ .isDefault = true, .type = "default" } } }, .{ .session_id = "SID-PRIMARY" });
    try testing.expectEqual(1, try countSentEvents(&ctx, "Runtime.executionContextCreated", "SID-AUX"));
    try testing.expectEqual(1, try countSentEvents(&ctx, "Runtime.executionContextCreated", "SID-PRIMARY"));
}

// Lightpanda reports console calls and uncaught exceptions itself. As in
// Chrome, each session that enabled Runtime gets its own copy, with the
// objects minted on its own inspector session, so their ids resolve there.
test "cdp.runtime: console and exception events go to each session that enabled Runtime" {
    testing.silenceLog(&.{.js});
    testing.expectLog(&.{ .page_error, .page_error, .page_error });

    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RTS", .url = "hi.html", .target_id = "FID-0000000RTS".*, .session_id = "SID-PRIMARY" });
    const target = try testing.firstTarget(bc);
    _ = try bc.attachSession(target, "SID-AUX", null, &bc.cdp.link);

    const frame = target.mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    // Only the second session enables Runtime.
    try ctx.processMessage(.{ .id = 1, .method = "Runtime.enable", .sessionId = "SID-AUX" });
    _ = try ls.local.exec("console.log('aux', { tag: 'aux' }); reportError(new TypeError('aux'))", null);
    try testing.expectEqual(1, try countSentEvents(&ctx, "Runtime.consoleAPICalled", "SID-AUX"));
    try testing.expectEqual(1, try countSentEvents(&ctx, "Runtime.exceptionThrown", "SID-AUX"));
    try testing.expectEqual(0, try countSentEvents(&ctx, "Runtime.consoleAPICalled", "SID-PRIMARY"));
    try testing.expectEqual(0, try countSentEvents(&ctx, "Runtime.exceptionThrown", "SID-PRIMARY"));
    const aux_logged = try loggedObjectId(&ctx, "SID-AUX");
    try testing.expectEqual("aux", try stringProperty(&ctx, 2, "SID-AUX", aux_logged, "tag"));
    try testing.expectEqual(null, try stringProperty(&ctx, 3, "SID-PRIMARY", aux_logged, "tag"));

    // Both enable it. The first session's handles are minted on its own
    // inspector session, so they name the objects just logged and thrown.
    try ctx.processMessage(.{ .id = 4, .method = "Runtime.enable", .sessionId = "SID-PRIMARY" });
    _ = try ls.local.exec("console.log('both', { tag: 'both' }); reportError(new TypeError('both'))", null);
    try testing.expectEqual(2, try countSentEvents(&ctx, "Runtime.consoleAPICalled", "SID-AUX"));
    try testing.expectEqual(2, try countSentEvents(&ctx, "Runtime.exceptionThrown", "SID-AUX"));
    try testing.expectEqual(1, try countSentEvents(&ctx, "Runtime.consoleAPICalled", "SID-PRIMARY"));
    try testing.expectEqual(1, try countSentEvents(&ctx, "Runtime.exceptionThrown", "SID-PRIMARY"));
    var msg_id: usize = 5;
    for ([_][]const u8{ "SID-AUX", "SID-PRIMARY" }) |session_id| {
        try testing.expectEqual("both", try stringProperty(&ctx, msg_id, session_id, try loggedObjectId(&ctx, session_id), "tag"));
        const thrown = (try lastSentEvent(&ctx, "Runtime.exceptionThrown", session_id)).get("exceptionDetails").?.object;
        const thrown_id = thrown.get("exception").?.object.get("objectId").?.string;
        try testing.expectEqual("both", try stringProperty(&ctx, msg_id + 1, session_id, thrown_id, "message"));
        msg_id += 2;
    }
    // One exception has one id on every session.
    const aux_thrown = (try lastSentEvent(&ctx, "Runtime.exceptionThrown", "SID-AUX")).get("exceptionDetails").?.object;
    const primary_thrown = (try lastSentEvent(&ctx, "Runtime.exceptionThrown", "SID-PRIMARY")).get("exceptionDetails").?.object;
    try testing.expectEqual(aux_thrown.get("exceptionId").?.integer, primary_thrown.get("exceptionId").?.integer);

    // The first disables it. The second keeps getting them.
    try ctx.processMessage(.{ .id = 20, .method = "Runtime.disable", .sessionId = "SID-PRIMARY" });
    _ = try ls.local.exec("console.log('disabled', { tag: 'disabled' }); reportError(new TypeError('disabled'))", null);
    try testing.expectEqual(3, try countSentEvents(&ctx, "Runtime.consoleAPICalled", "SID-AUX"));
    try testing.expectEqual(3, try countSentEvents(&ctx, "Runtime.exceptionThrown", "SID-AUX"));
    try testing.expectEqual(1, try countSentEvents(&ctx, "Runtime.consoleAPICalled", "SID-PRIMARY"));
    try testing.expectEqual(1, try countSentEvents(&ctx, "Runtime.exceptionThrown", "SID-PRIMARY"));
}

test "cdp.runtime: a session that never enabled Runtime gets no console or exception events" {
    testing.silenceLog(&.{.js});
    testing.expectLog(&.{.page_error});

    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RTN", .url = "hi.html", .target_id = "FID-0000000RTN".*, .session_id = "SID-PRIMARY" });
    const target = try testing.firstTarget(bc);
    _ = try bc.attachSession(target, "SID-AUX", null, &bc.cdp.link);

    try ctx.processMessage(.{ .id = 1, .method = "Runtime.enable", .sessionId = "SID-AUX" });
    try ctx.processMessage(.{ .id = 2, .method = "Target.detachFromTarget", .params = .{ .sessionId = "SID-AUX" } });
    try ctx.expectSentResult(null, .{ .id = 2 });

    const frame = target.mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.exec("console.log('detached', { tag: 'detached' }); reportError(new TypeError('detached'))", null);
    try testing.expectEqual(0, try countSentEvents(&ctx, "Runtime.consoleAPICalled", "SID-PRIMARY"));
    try testing.expectEqual(0, try countSentEvents(&ctx, "Runtime.exceptionThrown", "SID-PRIMARY"));
}

test "cdp.runtime: executionContextsCleared goes to each session that enabled Runtime" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.processMessage(.{ .id = 2, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const target = try testing.firstTarget(bc);
    const primary = try testing.arena_allocator.dupe(u8, target.session_id.?);
    _ = try bc.attachSession(target, "SID-AUX", null, &bc.cdp.link);

    // Only the second session enables Runtime. The first navigation of a
    // pristine about:blank keeps its contexts, so V8 resets nothing and the
    // event is Lightpanda's own.
    try ctx.processMessage(.{ .id = 3, .method = "Runtime.enable", .sessionId = "SID-AUX" });
    try navigate(&ctx, target, 4, "?aux");
    try testing.expectEqual(1, try countSentEvents(&ctx, "Runtime.executionContextsCleared", "SID-AUX"));
    try testing.expectEqual(0, try countSentEvents(&ctx, "Runtime.executionContextsCleared", primary));

    // Both enable it: each gets the same events.
    try ctx.processMessage(.{ .id = 5, .method = "Runtime.enable", .sessionId = primary });
    try navigate(&ctx, target, 6, "?both");
    const primary_cleared = try countSentEvents(&ctx, "Runtime.executionContextsCleared", primary);
    try testing.expect(primary_cleared > 0);
    try testing.expectEqual(1 + primary_cleared, try countSentEvents(&ctx, "Runtime.executionContextsCleared", "SID-AUX"));
}

// The params of the last `method` event the client received on `session_id`.
fn lastSentEvent(ctx: *testing.TestContext, method: []const u8, session_id: []const u8) !std.json.ObjectMap {
    var last: ?std.json.ObjectMap = null;
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |msg| : (i += 1) {
        const sent_method = msg.object.get("method") orelse continue;
        const sent_session_id = msg.object.get("sessionId") orelse continue;
        if (std.mem.eql(u8, sent_method.string, method) and std.mem.eql(u8, sent_session_id.string, session_id)) {
            last = msg.object.get("params").?.object;
        }
    }
    return last orelse error.EventNotSent;
}

// The object id of the second argument of the last console call `session_id` got.
fn loggedObjectId(ctx: *testing.TestContext, session_id: []const u8) ![]const u8 {
    const params = try lastSentEvent(ctx, "Runtime.consoleAPICalled", session_id);
    return params.get("args").?.array.items[1].object.get("objectId").?.string;
}

// Resolves `object_id` with Runtime.getProperties through `session_id`. The
// string value of its own property `name`, or null when the session doesn't
// know the id.
fn stringProperty(ctx: *testing.TestContext, msg_id: usize, session_id: []const u8, object_id: []const u8, name: []const u8) !?[]const u8 {
    try ctx.processMessage(.{ .id = msg_id, .method = "Runtime.getProperties", .sessionId = session_id, .params = .{ .objectId = object_id, .ownProperties = true } });
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |msg| : (i += 1) {
        const reply_id = msg.object.get("id") orelse continue;
        if (reply_id.integer != msg_id) continue;
        const result = msg.object.get("result") orelse return null;
        for (result.object.get("result").?.array.items) |property| {
            if (std.mem.eql(u8, property.object.get("name").?.string, name)) {
                return property.object.get("value").?.object.get("value").?.string;
            }
        }
        return error.PropertyNotFound;
    }
    return error.NoReply;
}

// Navigates the target to cdp/dom1.html plus `query` from its first session.
fn navigate(ctx: *testing.TestContext, target: *CDP.Target, msg_id: usize, comptime query: []const u8) !void {
    try ctx.processMessage(.{ .id = msg_id, .method = "Page.navigate", .sessionId = target.session_id.?, .params = .{
        .url = "http://127.0.0.1:9582/src/browser/tests/cdp/dom1.html" ++ query,
    } });
    var runner = target.session.runner(.{});
    try runner.waitForFrame(target.frame_id.?, 2000, .{ .until = .done });
}

test "cdp.runtime: an uncaught exception emits Runtime.exceptionThrown" {
    testing.expectLog(&.{.page_error});

    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-EXC", .url = "hi.html", .target_id = "FID-0000000EXC".* });
    try ctx.processMessage(.{ .id = 60, .method = "Runtime.enable" });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    // An inline handler's exception is reported to the window and nothing
    // cancels it: uncaught.
    _ = try ls.local.exec(
        \\document.body.setAttribute('onclick', "throw new TypeError('boom')");
        \\document.body.click();
    , null);

    try ctx.expectSentEvent("Runtime.exceptionThrown", .{
        .exceptionDetails = .{
            .text = "Uncaught",
            .exception = .{ .type = "object", .subtype = "error", .className = "TypeError" },
        },
    }, .{});
}

test "cdp.runtime: Runtime.exceptionThrown locates an Error where it was created" {
    testing.expectLog(&.{.page_error});

    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-EXC3", .url = "hi.html", .target_id = "FID-000000EXC3".* });
    try ctx.processMessage(.{ .id = 62, .method = "Runtime.enable" });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.exec(
        \\const unused = 1;
        \\const err = new Error('here');
        \\reportError(err);
    , "exc.js");

    try ctx.expectSentEvent("Runtime.exceptionThrown", .{
        .exceptionDetails = .{ .lineNumber = 1, .columnNumber = 12, .url = "exc.js" },
    }, .{});
}

test "cdp.runtime: an exception whose error event is cancelled is not reported" {
    testing.expectLog(&.{.page_error});

    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-EXC2", .url = "hi.html", .target_id = "FID-000000EXC2".* });
    try ctx.processMessage(.{ .id = 61, .method = "Runtime.enable" });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    // preventDefault() on the error event marks the exception handled, as
    // in Chrome; only the second report is uncaught.
    _ = try ls.local.exec(
        \\const quiet = (e) => e.preventDefault();
        \\window.addEventListener('error', quiet);
        \\reportError('quiet');
        \\window.removeEventListener('error', quiet);
        \\reportError('loud');
    , null);

    try ctx.expectSentEvent("Runtime.exceptionThrown", .{
        .exceptionDetails = .{ .exception = .{ .type = "string", .value = "loud" } },
    }, .{});
    try testing.expectEqual(1, try countSentEvents(&ctx, "Runtime.exceptionThrown", "SID-X"));
}

test "cdp.runtime: an exception reported while reporting is still uncaught" {
    testing.expectLog(&.{ .page_error, .page_error });

    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-EXC4", .url = "hi.html", .target_id = "FID-000000EXC4".* });
    try ctx.processMessage(.{ .id = 63, .method = "Runtime.enable" });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    // The error listener's own exception fires no second error event, as in
    // Chrome, but is still sent; then the outer one, left uncancelled.
    _ = try ls.local.exec(
        \\window.events = 0;
        \\window.addEventListener('error', () => { window.events += 1; throw 'inner'; });
        \\reportError('outer');
    , null);

    try ctx.expectSentEvent("Runtime.exceptionThrown", .{
        .exceptionDetails = .{ .exception = .{ .type = "string", .value = "inner" } },
    }, .{});
    try ctx.expectSentEvent("Runtime.exceptionThrown", .{
        .exceptionDetails = .{ .exception = .{ .type = "string", .value = "outer" } },
    }, .{});
    try testing.expectEqual(2, try countSentEvents(&ctx, "Runtime.exceptionThrown", "SID-X"));
    try testing.expectEqual(1, try (try ls.local.exec("window.events", null)).toI32());
}

test "cdp.runtime: an unhandled rejection emits Runtime.exceptionThrown once" {
    testing.expectLog(&.{.page_error});

    var ctx = try testing.context();
    defer ctx.deinit();

    var bc = try ctx.loadBrowserContext(.{ .id = "BID-REJ1", .url = "hi.html", .target_id = "FID-000000REJ1".* });
    try ctx.processMessage(.{ .id = 70, .method = "Runtime.enable" });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.exec(
        \\window.unhandled = 0;
        \\window.addEventListener('unhandledrejection', () => window.unhandled += 1);
        \\Promise.reject(new TypeError('nope'));
    , null);
    // Reported at the end of the microtask checkpoint, not when rejected.
    try testing.expectEqual(0, try countSentEvents(&ctx, "Runtime.exceptionThrown", "SID-X"));
    ls.local.runMicrotasks();

    try ctx.expectSentEvent("Runtime.exceptionThrown", .{
        .exceptionDetails = .{
            .text = "Uncaught (in promise)",
            .exception = .{ .type = "object", .subtype = "error", .className = "TypeError" },
            .executionContextId = bc.inspector().getContextId(&ls.local),
        },
    }, .{});

    // A later checkpoint doesn't report it again.
    ls.local.runMicrotasks();
    try testing.expectEqual(1, try countSentEvents(&ctx, "Runtime.exceptionThrown", "SID-X"));
    try testing.expectEqual(1, try (try ls.local.exec("window.unhandled", null)).toI32());
}

test "cdp.runtime: a rejection handled before the checkpoint ends is not reported" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-REJ2", .url = "hi.html", .target_id = "FID-000000REJ2".* });
    try ctx.processMessage(.{ .id = 71, .method = "Runtime.enable" });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    // V8 sees each promise rejected with no handler, then gets one: in the
    // same script, from a microtask, and on an async function's promise.
    _ = try ls.local.exec(
        \\window.events = [];
        \\window.addEventListener('unhandledrejection', (e) => window.events.push(e.type));
        \\window.addEventListener('rejectionhandled', (e) => window.events.push(e.type));
        \\Promise.reject(new Error('now')).catch(() => {});
        \\const later = Promise.reject(new Error('later'));
        \\Promise.resolve().then(() => later.catch(() => {}));
        \\async function f() { throw new Error('async'); }
        \\f().catch(() => {});
    , null);
    ls.local.runMicrotasks();

    try testing.expectEqual(0, try countSentEvents(&ctx, "Runtime.exceptionThrown", "SID-X"));
    try testing.expectEqual(0, try (try ls.local.exec("window.events.length", null)).toI32());
}

test "cdp.runtime: a rejection whose unhandledrejection event is cancelled is not reported" {
    testing.expectLog(&.{.page_error});

    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-REJ3", .url = "hi.html", .target_id = "FID-000000REJ3".* });
    try ctx.processMessage(.{ .id = 72, .method = "Runtime.enable" });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    // preventDefault() on unhandledrejection marks the rejection handled, as
    // in Chrome; only the second one is uncaught.
    _ = try ls.local.exec(
        \\const quiet = (e) => e.preventDefault();
        \\window.addEventListener('unhandledrejection', quiet);
        \\Promise.reject('quiet');
    , null);
    ls.local.runMicrotasks();
    _ = try ls.local.exec(
        \\window.removeEventListener('unhandledrejection', quiet);
        \\Promise.reject('loud');
    , null);
    ls.local.runMicrotasks();

    try ctx.expectSentEvent("Runtime.exceptionThrown", .{
        .exceptionDetails = .{ .text = "Uncaught (in promise)", .exception = .{ .type = "string", .value = "loud" } },
    }, .{});
    try testing.expectEqual(1, try countSentEvents(&ctx, "Runtime.exceptionThrown", "SID-X"));
}

test "cdp.runtime: an exception carries the id of the context it was thrown in" {
    testing.expectLog(&.{ .page_error, .page_error });

    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-EXC4", .url = "cdp/input_iframe.html", .target_id = "FID-000000EXC4".* });
    try ctx.processMessage(.{ .id = 63, .method = "Runtime.enable" });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    const child = frame.child_frames.items[0];

    var page_ls: js.Local.Scope = undefined;
    frame.js.localScope(&page_ls);
    defer page_ls.deinit();
    const page_context_id = bc.inspector().getContextId(&page_ls.local);
    _ = try page_ls.local.exec("reportError(new RangeError('page'))", null);
    try ctx.expectSentEvent("Runtime.exceptionThrown", .{
        .exceptionDetails = .{ .executionContextId = page_context_id, .exception = .{ .className = "RangeError" } },
    }, .{});

    var child_ls: js.Local.Scope = undefined;
    child.js.localScope(&child_ls);
    defer child_ls.deinit();
    const child_context_id = bc.inspector().getContextId(&child_ls.local);
    try testing.expect(child_context_id != page_context_id);
    _ = try child_ls.local.exec("reportError(new SyntaxError('child'))", null);
    try ctx.expectSentEvent("Runtime.exceptionThrown", .{
        .exceptionDetails = .{ .executionContextId = child_context_id, .exception = .{ .className = "SyntaxError" } },
    }, .{});
}

test "cdp.runtime: consoleAPICalled carries the id of the context it was logged in" {
    testing.silenceLog(&.{.js});

    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-CON2", .url = "cdp/input_iframe.html", .target_id = "FID-0000000CO2".* });
    try ctx.processMessage(.{ .id = 64, .method = "Runtime.enable" });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    const child = frame.child_frames.items[0];

    var page_ls: js.Local.Scope = undefined;
    frame.js.localScope(&page_ls);
    defer page_ls.deinit();
    const page_context_id = bc.inspector().getContextId(&page_ls.local);
    _ = try page_ls.local.exec("console.log('page')", null);
    try ctx.expectSentEvent("Runtime.consoleAPICalled", .{ .executionContextId = page_context_id }, .{});

    var child_ls: js.Local.Scope = undefined;
    child.js.localScope(&child_ls);
    defer child_ls.deinit();
    const child_context_id = bc.inspector().getContextId(&child_ls.local);
    try testing.expect(child_context_id != page_context_id);
    // no arguments: the context comes from the caller, not the values
    _ = try child_ls.local.exec("console.log('child'); console.log()", null);
    try ctx.expectSentEvent("Runtime.consoleAPICalled", .{ .executionContextId = child_context_id, .args = &.{.{ .value = "child" }} }, .{});
    try ctx.expectSentEvent("Runtime.consoleAPICalled", .{ .executionContextId = child_context_id, .args = &.{} }, .{});
}

test "cdp.runtime: consoleAPICalled and exceptionThrown are stamped in milliseconds since the epoch" {
    testing.expectLog(&.{.page_error});

    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-TS", .url = "hi.html", .target_id = "FID-00000000TS".* });
    try ctx.processMessage(.{ .id = 60, .method = "Runtime.enable" });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const before = lp.datetime.milliTimestamp(.real);
    _ = try ls.local.exec(
        \\console.log('hi');
        \\document.body.setAttribute('onclick', "throw new Error('boom')");
        \\document.body.click();
    , null);
    const after = lp.datetime.milliTimestamp(.real);

    var found: usize = 0;
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |msg| : (i += 1) {
        if (msg != .object) continue;
        const method = msg.object.get("method") orelse continue;
        if (method != .string) continue;
        if (!std.mem.eql(u8, method.string, "Runtime.consoleAPICalled") and !std.mem.eql(u8, method.string, "Runtime.exceptionThrown")) continue;
        const ts = msg.object.get("params").?.object.get("timestamp").?;
        const value: u64 = switch (ts) {
            .integer => |n| @intCast(n),
            .float => |f| @intFromFloat(f),
            else => return error.BadTimestamp,
        };
        try testing.expect(value >= before and value <= after);
        found += 1;
    }
    try testing.expectEqual(2, found);
}

test "cdp.runtime: consoleAPICalled type matches the console method" {
    testing.silenceLog(&.{.js});

    // Wire types per the CDP protocol: console.log -> "log",
    // console.warn -> "warning" (not "warn"), console.info -> "info",
    // console.error -> "error", console.debug -> "debug".
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-CONS", .url = "hi.html", .target_id = "FID-0000000CON".* });
    try ctx.processMessage(.{ .id = 60, .method = "Runtime.enable" });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.exec("console.log('l'); console.warn('w'); console.info('i'); console.error('e'); console.debug('d');", null);

    try ctx.expectSentEvent("Runtime.consoleAPICalled", .{ .type = "log" }, .{});
    try ctx.expectSentEvent("Runtime.consoleAPICalled", .{ .type = "warning" }, .{});
    try ctx.expectSentEvent("Runtime.consoleAPICalled", .{ .type = "info" }, .{});
    try ctx.expectSentEvent("Runtime.consoleAPICalled", .{ .type = "error" }, .{});
    try ctx.expectSentEvent("Runtime.consoleAPICalled", .{ .type = "debug" }, .{});
}

test "cdp.runtime: consoleAPICalled only carries values for primitives" {
    testing.silenceLog(&.{.js});

    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-CONS", .url = "hi.html", .target_id = "FID-0000000CON".* });
    try ctx.processMessage(.{ .id = 60, .method = "Runtime.enable" });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.exec(
        \\globalThis.probed = 0;
        \\const div = document.createElement('div');
        \\Object.defineProperty(div, 'id', { get() { globalThis.probed++; return 'x'; }, enumerable: true });
        \\const obj = { toJSON() { globalThis.probed++; return 'x'; } };
        \\const cycle = {}; cycle.self = cycle;
        \\console.log(div, obj, 'str', 12, 1.5, true, null, undefined, NaN, -0, 10n,
        \\    Infinity, -Infinity, false, 0, 2 ** 40, -9007199254740993n, Symbol('test'),
        \\    function named() {}, cycle, new Number(42));
    , null);

    try ctx.expectSentEvent("Runtime.consoleAPICalled", .{ .type = "log", .args = .{
        .{ .type = "object", .className = "HTMLDivElement" },
        .{ .type = "object", .className = "Object" },
        .{ .type = "string", .value = "str" },
        .{ .type = "number", .value = 12 },
        .{ .type = "number", .value = 1.5 },
        .{ .type = "boolean", .value = true },
        .{ .type = "object", .subtype = "null", .value = null },
        .{ .type = "undefined" },
        .{ .type = "number", .unserializableValue = "NaN" },
        .{ .type = "number", .unserializableValue = "-0" },
        .{ .type = "bigint", .unserializableValue = "10n" },
        .{ .type = "number", .unserializableValue = "Infinity" },
        .{ .type = "number", .unserializableValue = "-Infinity" },
        .{ .type = "boolean", .value = false },
        .{ .type = "number", .value = 0 },
        .{ .type = "number", .value = @as(f64, 1099511627776) },
        .{ .type = "bigint", .unserializableValue = "-9007199254740993n" },
        .{ .type = "symbol" },
        .{ .type = "function" },
        .{ .type = "object" },
        .{ .type = "object", .className = "Number" },
    } }, .{});

    const event = ctx.received.items[ctx.received.items.len - 1];
    const args = event.object.get("params").?.object.get("args").?.array.items;
    try testing.expectEqual(21, args.len);
    try testing.expect(args[6].object.get("value").? == .null);
    for ([_]usize{ 0, 1, 7, 8, 9, 10, 11, 12, 16, 17, 18, 19, 20 }) |i| {
        try testing.expectEqual(null, args[i].object.get("value"));
    }
    for ([_]usize{ 0, 1, 18, 19, 20 }) |i| {
        try testing.expect(args[i].object.contains("objectId"));
    }
    for ([_]usize{ 0, 1, 2, 3, 4, 5, 6, 7, 13, 14, 15, 17, 18, 19, 20 }) |i| {
        try testing.expectEqual(null, args[i].object.get("unserializableValue"));
    }

    const probed = try ls.local.exec("globalThis.probed", null);
    try testing.expectEqual(0, try probed.toF64());
}

test "cdp.runtime: console notifications run no page JS" {
    testing.silenceLog(&.{.js});

    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-CONS", .url = "hi.html", .target_id = "FID-0000000CON".* });
    try ctx.processMessage(.{ .id = 60, .method = "Runtime.enable" });
    try ctx.processMessage(.{ .id = 61, .method = "Console.enable" });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.exec(
        \\globalThis.probed = 0;
        \\const probe = { toString() { globalThis.probed++; console.log('inner'); return 'outer'; } };
        \\console.log('head-marker', probe, 'tail-marker-'.repeat(20));
    , null);

    const tail = repeat("tail-marker-", 20);
    try ctx.expectSentEvent("Console.messageAdded", .{ .level = "log", .text = "head-marker [object Object] " ++ tail }, .{});
    try ctx.expectSentEvent("Runtime.consoleAPICalled", .{ .type = "log", .args = .{ .{ .type = "string", .value = "head-marker" }, .{ .type = "object", .className = "Object" }, .{ .type = "string", .value = tail } } }, .{});
    const probed = try ls.local.exec("globalThis.probed", null);
    try testing.expectEqual(0, try probed.toF64());
    try testing.expectEqual(0, ctx.cdp().notification_depth);
    try testing.expectEqual(0, ctx.cdp().link.send_depth);
    try ctx.processMessage(.{ .id = 62, .method = "Runtime.evaluate", .params = .{ .expression = "6 * 7" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "number", .value = 42 } }, .{ .id = 62 });
}

test "cdp.runtime: only nodes have the node subtype, DOMExceptions are errors" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .id = "BID-SUBT", .url = "hi.html", .target_id = "FID-000000SUBT".* });
    try ctx.processMessage(.{ .id = 70, .method = "Runtime.enable" });

    try ctx.processMessage(.{ .id = 71, .method = "Runtime.evaluate", .params = .{ .expression = "document.body" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "object", .subtype = "node", .className = "HTMLBodyElement" } }, .{ .id = 71 });

    try ctx.processMessage(.{ .id = 72, .method = "Runtime.evaluate", .params = .{ .expression = "new DOMException('custom', 'NotFoundError')" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "object", .subtype = "error", .className = "DOMException", .description = "NotFoundError: custom" } }, .{ .id = 72 });

    try ctx.processMessage(.{ .id = 73, .method = "Runtime.evaluate", .params = .{ .expression = "location" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "object", .className = "Location", .description = "Location" } }, .{ .id = 73 });
    try ctx.processMessage(.{ .id = 74, .method = "Runtime.evaluate", .params = .{ .expression = "window" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "object", .className = "Window" } }, .{ .id = 74 });
    for (ctx.received.items) |msg| {
        const id = msg.object.get("id") orelse continue;
        if (id.integer != 73 and id.integer != 74) continue;
        const result = msg.object.get("result").?.object.get("result").?.object;
        try testing.expectEqual(null, result.get("subtype"));
    }
}
