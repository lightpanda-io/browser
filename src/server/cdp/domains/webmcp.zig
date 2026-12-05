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

// CDP WebMCP domain.
// https://chromedevtools.github.io/devtools-protocol/tot/WebMCP/
const std = @import("std");
const lp = @import("lightpanda");

const id = @import("../id.zig");
const CDP = @import("../CDP.zig");

const js = @import("../../../browser/js/js.zig");
const Notification = @import("../../../Notification.zig");
const ModelContext = @import("../../../browser/webapi/ModelContext.zig");
const AbortSignal = @import("../../../browser/webapi/AbortSignal.zig");

const log = lp.log;

pub const Invocation = struct {
    id: u32,
    bc: *CDP.BrowserContext,
    // The root frame of the tool's page: its target's frame_id.
    root_frame_id: u32,
    // The document the tool ran in, which owns the signal.
    loader_id: u32,
    signal: *AbortSignal,
};

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        enable,
        disable,
        invokeTool,
        cancelInvocation,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .enable => return enable(cmd),
        .disable => return disable(cmd),
        .invokeTool => return invokeTool(cmd),
        .cancelInvocation => return cancelInvocation(cmd),
    }
}

fn enable(cmd: *CDP.Command) !void {
    const target = try cmd.target();
    try target.webmcpEnable();

    // Replay any tools registered before enable. We walk the current
    // frame only; subframes will be added when they register.
    if (target.mainFrame()) |frame| {
        const tools = if (frame.window._model_context) |mc| mc.tools() else &.{};
        if (tools.len > 0) {
            const writer = ToolWriter{
                .frame_id = id.toFrameId(frame._frame_id),
                .tools = tools,
            };
            try target.cdp.sendEvent("WebMCP.toolsAdded", .{ .tools = writer }, .{ .session_id = target.session_id });
        }
    }

    return cmd.sendResult(null, .{});
}

fn disable(cmd: *CDP.Command) !void {
    const target = try cmd.target();
    target.webmcpDisable();
    return cmd.sendResult(null, .{});
}

const InvokeToolParams = struct {
    frameId: []const u8,
    toolName: []const u8,
    input: std.json.Value = .null,
};

fn invokeTool(cmd: *CDP.Command) !void {
    const params = (try cmd.params(InvokeToolParams)) orelse return error.InvalidParams;

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const target = try cmd.target();
    const frame_id = try id.parseFrameId(params.frameId);
    const frame = target.findFrame(frame_id) orelse return error.FrameNotFound;
    const mc = frame.window._model_context orelse return error.NotFound;
    const tool = mc.findTool(params.toolName) orelse return error.NotFound;
    const exec = &frame.js.execution;

    // Stringify the input once. We send it back to the client via
    // `toolInvoked.input` and pass the parsed form into the JS callback.
    const input_str = try std.json.Stringify.valueAlloc(cmd.arena, params.input, .{});

    const inv_id = bc.invocation_id_gen.incr();
    const inv_id_str = id.toInvocationId(inv_id);

    const invocation = try bc.arena.create(Invocation);
    invocation.* = .{
        .id = inv_id,
        .bc = bc,
        .root_frame_id = frame.page.frame._frame_id,
        .loader_id = frame._loader_id,
        .signal = try AbortSignal.init(exec),
    };
    try bc.webmcp_invocations.put(bc.arena, inv_id, invocation);

    // Send toolInvoked event before we run the JS, so the client sees
    // them in order even if the tool resolves synchronously.
    const session_id = target.session_id;
    try cmd.sendEvent("WebMCP.toolInvoked", .{
        .toolName = tool.name,
        .frameId = id.toFrameId(frame_id),
        .invocationId = &inv_id_str,
        .input = input_str,
    }, .{ .session_id = session_id });

    // Enter the frame's V8 context to invoke the stored callback.
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    var caught: js.TryCatch.Caught = .{};
    const result = tool.invoke(exec, local, input_str, invocation.signal, &caught) catch |err| {
        const msg = switch (err) {
            error.InvalidInput => "failed to parse input JSON",
            error.ToolThrew => caught.exception orelse "tool threw",
            error.OutOfMemory => return error.OutOfMemory,
        };
        try respondError(invocation, msg);
        return cmd.sendResult(.{ .invocationId = &inv_id_str }, .{});
    };

    // If the tool returned a non-promise value, settle immediately.
    if (!result.isPromise()) {
        try respondCompleted(invocation, result);
        return cmd.sendResult(.{ .invocationId = &inv_id_str }, .{});
    }

    const promise = result.toPromise();
    const on_fulfilled = local.newCallback(onPromiseFulfilled, invocation);
    const on_rejected = local.newCallback(onPromiseRejected, invocation);
    _ = promise.thenAndCatch(on_fulfilled, on_rejected) catch {
        // If we couldn't chain, settle as error. Map entry will be
        // cleaned up below.
        try respondError(invocation, "promise chain failed");
        return cmd.sendResult(.{ .invocationId = &inv_id_str }, .{});
    };

    return cmd.sendResult(.{ .invocationId = &inv_id_str }, .{});
}

fn cancelInvocation(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        invocationId: []const u8,
    })) orelse return error.InvalidParams;

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const target = try cmd.target();

    const inv_id = CDP.InvocationIdGen.parse(params.invocationId) catch return error.InvalidParams;
    const entry = bc.webmcp_invocations.fetchRemove(inv_id) orelse return error.NotFound;
    const invocation = entry.value;

    try cmd.cdp.sendEvent("WebMCP.toolResponded", .{
        .invocationId = &id.toInvocationId(inv_id),
        .status = "Canceled",
    }, .{ .session_id = target.session_id });

    if (target.session.findFrameByLoaderId(invocation.loader_id)) |frame| {
        invocation.signal.abort(null, &frame.js.execution) catch |err| {
            log.debug(.cdp, "WebMCP cancel abort", .{ .err = err });
        };
    }

    return cmd.sendResult(null, .{});
}

// Called from Target.deinit. Sends `toolResponded { status: "Canceled" }` for
// every pending invocation of `target` so a CDP client waiting on `invokeTool`
// doesn't see the invocation go silent on teardown. The page, and its V8
// promise callbacks, can outlive the target (its destruction is queued): a
// late callback finds no entry in the map and does nothing.
pub fn cancelAllPending(target: *CDP.Target) void {
    const bc = target.bc;
    var it = bc.webmcp_invocations.iterator();
    while (it.next()) |entry| {
        const invocation = entry.value_ptr.*;
        // Only this target's: the map holds the invocations of every target.
        if (invocation.root_frame_id != target.frame_id) {
            continue;
        }
        target.cdp.sendEvent("WebMCP.toolResponded", .{
            .invocationId = &id.toInvocationId(invocation.id),
            .status = "Canceled",
        }, .{ .session_id = target.session_id }) catch |err| {
            log.debug(.cdp, "WebMCP cancelAllPending", .{ .err = err });
        };
        bc.webmcp_invocations.removeByPtr(entry.key_ptr);
    }
}

fn onPromiseFulfilled(invocation: *Invocation, value: js.Value) anyerror!void {
    // The map is the source of truth for "still active". cancelInvocation
    // removes it from the map and sends Canceled; we drop the late result.
    if (invocation.bc.webmcp_invocations.fetchRemove(invocation.id) == null) return;
    respondCompleted(invocation, value) catch |err| {
        log.debug(.cdp, "WebMCP fulfilled", .{ .err = err });
    };
}

fn onPromiseRejected(invocation: *Invocation, reason: js.Value) anyerror!void {
    if (invocation.bc.webmcp_invocations.fetchRemove(invocation.id) == null) return;
    const msg = reason.toStringSlice() catch "tool rejected";
    respondError(invocation, msg) catch |err| {
        log.debug(.cdp, "WebMCP rejected", .{ .err = err });
    };
}

fn respondCompleted(
    invocation: *Invocation,
    value: js.Value,
) !void {
    const bc = invocation.bc;
    defer {
        _ = bc.webmcp_invocations.remove(invocation.id);
    }

    const target = bc.findTargetByRootFrameId(invocation.root_frame_id) orelse return;
    try bc.cdp.sendEvent("WebMCP.toolResponded", .{
        .invocationId = &id.toInvocationId(invocation.id),
        .status = "Completed",
        .output = value,
    }, .{ .session_id = target.session_id });
}

fn respondError(
    invocation: *Invocation,
    err_text: []const u8,
) !void {
    const bc = invocation.bc;
    defer {
        _ = bc.webmcp_invocations.remove(invocation.id);
    }

    const target = bc.findTargetByRootFrameId(invocation.root_frame_id) orelse return;
    try bc.cdp.sendEvent("WebMCP.toolResponded", .{
        .invocationId = &id.toInvocationId(invocation.id),
        .status = "Error",
        .errorText = err_text,
    }, .{ .session_id = target.session_id });
}

pub fn onToolAdded(
    target: *CDP.Target,
    event: *const Notification.ModelContextToolEvent,
) !void {
    const writer = ToolWriter{
        .frame_id = id.toFrameId(event.exec.frameId()),
        .tools = &.{event.tool},
    };
    try target.cdp.sendEvent("WebMCP.toolsAdded", .{
        .tools = writer,
    }, .{ .session_id = target.session_id });
}

pub fn onToolRemoved(
    target: *CDP.Target,
    event: *const Notification.ModelContextToolEvent,
) !void {
    const frame_id = event.exec.frameId();
    try target.cdp.sendEvent("WebMCP.toolsRemoved", .{
        .tools = &.{
            .{ .name = event.tool.name, .frameId = id.toFrameId(frame_id) },
        },
    }, .{ .session_id = target.session_id });
}

const testing = @import("../testing.zig");

test "cdp.WebMCP: enable replays existing tools" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{
        .id = "BID-M",
        .session_id = "SID-M",
        .target_id = "TID-000000000M".*,
        .url = "cdp/webmcp_fixture.html",
    });
    _ = bc;

    try ctx.processMessage(.{
        .id = 1,
        .method = "WebMCP.enable",
        .session_id = "SID-M",
    });
    try ctx.expectSentResult(null, .{ .id = 1 });

    // The fixture registered `greet` before enable — should be replayed.
    try ctx.expectSentEvent("WebMCP.toolsAdded", .{
        .tools = &.{
            .{
                .name = "greet",
                .description = "Returns a greeting for the given person",
                .annotations = .{
                    .readOnly = true,
                    .untrustedContent = false,
                    .consequential = false,
                    .debugging = false,
                },
            },
        },
    }, .{ .session_id = "SID-M" });
}

test "cdp.WebMCP: register fires toolsAdded after enable" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{
        .id = "BID-M",
        .session_id = "SID-M",
        .target_id = "TID-000000000M".*,
        .url = "cdp/webmcp_fixture.html",
    });

    try ctx.processMessage(.{ .id = 1, .method = "WebMCP.enable", .session_id = "SID-M" });
    try ctx.expectSentResult(null, .{ .id = 1 });

    // Drain the initial replay.
    try ctx.expectSentEvent("WebMCP.toolsAdded", .{
        .tools = &.{.{ .name = "greet" }},
    }, .{ .session_id = "SID-M" });

    // Register a fresh tool from JS, expect a new toolsAdded event.
    var ls: js.Local.Scope = undefined;
    (try testing.firstTarget(bc)).mainFrame().?.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.exec(
        \\navigator.modelContext.registerTool({
        \\  name: 'echo',
        \\  description: 'echo input back',
        \\  execute: async (input) => input,
        \\});
    , "register-echo");

    try ctx.expectSentEvent("WebMCP.toolsAdded", .{
        .tools = &.{.{ .name = "echo", .description = "echo input back" }},
    }, .{ .session_id = "SID-M" });
}

test "cdp.WebMCP: invokeTool fires toolInvoked + toolResponded" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{
        .id = "BID-M",
        .session_id = "SID-M",
        .target_id = "TID-000000000M".*,
        .url = "cdp/webmcp_fixture.html",
    });
    const frame_id = id.toFrameId((try testing.firstTarget(bc)).mainFrame().?._frame_id);

    try ctx.processMessage(.{ .id = 1, .method = "WebMCP.enable", .session_id = "SID-M" });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try ctx.expectSentEvent("WebMCP.toolsAdded", null, .{ .session_id = "SID-M" });

    try ctx.processMessage(.{
        .id = 2,
        .method = "WebMCP.invokeTool",
        .session_id = "SID-M",
        .params = .{
            .frameId = &frame_id,
            .toolName = "greet",
            .input = .{ .who = "world" },
        },
    });
    try ctx.expectSentResult(.{ .invocationId = "INV-0000000001" }, .{ .id = 2 });

    try ctx.expectSentEvent("WebMCP.toolInvoked", .{
        .toolName = "greet",
        .frameId = &frame_id,
        .invocationId = "INV-0000000001",
    }, .{ .session_id = "SID-M" });

    try ctx.expectSentEvent("WebMCP.toolResponded", .{
        .invocationId = "INV-0000000001",
        .status = "Completed",
    }, .{ .session_id = "SID-M" });
}

test "cdp.WebMCP: invokeTool passes the explainer-era client" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{
        .id = "BID-M",
        .session_id = "SID-M",
        .target_id = "TID-000000000M".*,
        .url = "cdp/webmcp_fixture.html",
    });
    const frame_id = id.toFrameId((try testing.firstTarget(bc)).mainFrame().?._frame_id);

    var ls: js.Local.Scope = undefined;
    (try testing.firstTarget(bc)).mainFrame().?.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.exec(
        \\document.modelContext.registerTool({
        \\  name: 'legacy',
        \\  description: 'asks the user first',
        \\  execute: (input, client) => client.requestUserInteraction(() => 'confirmed'),
        \\});
    , "register-legacy");

    try ctx.processMessage(.{ .id = 1, .method = "WebMCP.enable", .session_id = "SID-M" });
    try ctx.expectSentResult(null, .{ .id = 1 });

    try ctx.processMessage(.{
        .id = 2,
        .method = "WebMCP.invokeTool",
        .session_id = "SID-M",
        .params = .{ .frameId = &frame_id, .toolName = "legacy", .input = .{} },
    });
    try ctx.expectSentResult(.{ .invocationId = "INV-0000000001" }, .{ .id = 2 });
    try ctx.expectSentEvent("WebMCP.toolResponded", .{
        .invocationId = "INV-0000000001",
        .status = "Completed",
        .output = "confirmed",
    }, .{ .session_id = "SID-M" });
}

test "cdp.WebMCP: invokeTool unknown name" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{
        .id = "BID-M",
        .session_id = "SID-M",
        .target_id = "TID-000000000M".*,
        .url = "cdp/webmcp_fixture.html",
    });
    const frame_id = id.toFrameId((try testing.firstTarget(bc)).mainFrame().?._frame_id);

    try ctx.processMessage(.{ .id = 1, .method = "WebMCP.enable", .session_id = "SID-M" });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try ctx.expectSentEvent("WebMCP.toolsAdded", null, .{ .session_id = "SID-M" });

    try ctx.processMessage(.{
        .id = 2,
        .method = "WebMCP.invokeTool",
        .session_id = "SID-M",
        .params = .{
            .frameId = &frame_id,
            .toolName = "does_not_exist",
            .input = .{},
        },
    });
    try ctx.expectSentError(-31998, "NotFound", .{ .id = 2 });
}

test "cdp.WebMCP: cancelInvocation" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{
        .id = "BID-M",
        .session_id = "SID-M",
        .target_id = "TID-000000000M".*,
        .url = "cdp/webmcp_fixture.html",
    });

    try ctx.processMessage(.{ .id = 1, .method = "WebMCP.enable", .session_id = "SID-M" });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try ctx.expectSentEvent("WebMCP.toolsAdded", null, .{ .session_id = "SID-M" });

    // Register a never-settling tool so we have an invocation to cancel.
    var ls: js.Local.Scope = undefined;
    const target = try testing.firstTarget(bc);
    target.mainFrame().?.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.exec(
        \\navigator.modelContext.registerTool({
        \\  name: 'hang',
        \\  description: 'never settles',
        \\  execute: (input, { signal }) => new Promise(() => {
        \\    signal.onabort = () => { globalThis.__hang_aborted = signal.reason.name; };
        \\  }),
        \\});
    , "register-hang");
    try ctx.expectSentEvent("WebMCP.toolsAdded", .{
        .tools = &.{.{ .name = "hang" }},
    }, .{ .session_id = "SID-M" });

    const frame_id = id.toFrameId(target.mainFrame().?._frame_id);
    try ctx.processMessage(.{
        .id = 2,
        .method = "WebMCP.invokeTool",
        .session_id = "SID-M",
        .params = .{
            .frameId = &frame_id,
            .toolName = "hang",
            .input = .{},
        },
    });
    try ctx.expectSentResult(.{ .invocationId = "INV-0000000001" }, .{ .id = 2 });
    try ctx.expectSentEvent("WebMCP.toolInvoked", .{ .invocationId = "INV-0000000001" }, .{ .session_id = "SID-M" });

    try ctx.processMessage(.{
        .id = 3,
        .method = "WebMCP.cancelInvocation",
        .session_id = "SID-M",
        .params = .{ .invocationId = "INV-0000000001" },
    });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.expectSentEvent("WebMCP.toolResponded", .{
        .invocationId = "INV-0000000001",
        .status = "Canceled",
    }, .{ .session_id = "SID-M" });

    const aborted = try ls.local.exec("globalThis.__hang_aborted", "check-abort");
    try std.testing.expectEqualStrings("AbortError", try aborted.toStringSlice());
}

test "cdp.WebMCP: popup registration events belong to the popup target" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{
        .session_id = "SID-M",
        .url = "cdp/webmcp_fixture.html",
    });
    try ctx.processMessage(.{ .id = 1, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.processMessage(.{ .id = 2, .method = "Runtime.evaluate", .sessionId = "SID-M", .params = .{
        .expression = "window.open('about:blank'); void 0",
    } });
    const popup = bc.targets.items[1];
    const popup_session_id = popup.session_id.?;
    const frame_id = id.toFrameId(popup.frame_id.?);
    try ctx.processMessage(.{ .id = 3, .method = "WebMCP.enable", .sessionId = "SID-M" });
    try ctx.processMessage(.{ .id = 4, .method = "WebMCP.enable", .sessionId = popup_session_id });
    try ctx.processMessage(.{ .id = 5, .method = "Runtime.evaluate", .sessionId = popup_session_id, .params = .{
        .expression = "globalThis.registration = new AbortController(); navigator.modelContext.registerTool({name: 'echo', description: 'echo input', execute: input => input}, {signal: registration.signal})",
    } });
    try ctx.expectSentEvent("WebMCP.toolsAdded", .{
        .tools = &.{.{ .name = "echo", .frameId = &frame_id }},
    }, .{ .session_id = popup_session_id });

    try ctx.processMessage(.{ .id = 6, .method = "Runtime.evaluate", .sessionId = popup_session_id, .params = .{
        .expression = "registration.abort()",
    } });
    try ctx.expectSentEvent("WebMCP.toolsRemoved", .{
        .tools = &.{.{ .name = "echo", .frameId = &frame_id }},
    }, .{ .session_id = popup_session_id });
}

test "cdp.WebMCP: popup invocation responses and cancellation belong to the popup target" {
    const Mode = enum { immediate, promise, cancel, close };
    inline for ([_]Mode{ .immediate, .promise, .cancel, .close }) |mode| {
        const execute = switch (mode) {
            .immediate => "input => input",
            .promise => "async input => input",
            .cancel, .close => "() => new Promise(() => {})",
        };
        var ctx = try testing.context();
        defer ctx.deinit();

        const bc = try ctx.loadBrowserContext(.{
            .session_id = "SID-M",
            .url = "cdp/webmcp_fixture.html",
        });
        try ctx.processMessage(.{ .id = 1, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
        try ctx.processMessage(.{ .id = 2, .method = "Runtime.evaluate", .sessionId = "SID-M", .params = .{
            .expression = "window.open('about:blank'); void 0",
        } });
        const popup = bc.targets.items[1];
        const popup_session_id = try testing.arena_allocator.dupe(u8, popup.session_id.?);
        const frame_id = id.toFrameId(popup.frame_id.?);
        const popup_target_id = popup.target_id.?;
        try ctx.processMessage(.{ .id = 3, .method = "Runtime.evaluate", .sessionId = popup_session_id, .params = .{
            .expression = "navigator.modelContext.registerTool({name: 'echo', description: 'echo input', execute: " ++ execute ++ "})",
        } });
        try ctx.processMessage(.{ .id = 4, .method = "WebMCP.invokeTool", .sessionId = popup_session_id, .params = .{
            .frameId = &frame_id,
            .toolName = "echo",
            .input = "hello",
        } });
        try ctx.expectSentResult(.{ .invocationId = "INV-0000000001" }, .{ .id = 4 });
        try ctx.expectSentEvent("WebMCP.toolInvoked", .{
            .toolName = "echo",
            .frameId = &frame_id,
            .invocationId = "INV-0000000001",
        }, .{ .session_id = popup_session_id });

        if (mode == .immediate or mode == .promise) {
            try ctx.expectSentEvent("WebMCP.toolResponded", .{
                .invocationId = "INV-0000000001",
                .status = "Completed",
                .output = "hello",
            }, .{ .session_id = popup_session_id });
        } else {
            if (mode == .cancel) {
                try ctx.processMessage(.{ .id = 5, .method = "WebMCP.cancelInvocation", .sessionId = popup_session_id, .params = .{
                    .invocationId = "INV-0000000001",
                } });
            } else {
                try ctx.processMessage(.{ .id = 5, .method = "Target.closeTarget", .params = .{ .targetId = &popup_target_id } });
            }
            try ctx.expectSentResult(null, .{ .id = 5 });
            try ctx.expectSentEvent("WebMCP.toolResponded", .{
                .invocationId = "INV-0000000001",
                .status = "Canceled",
            }, .{ .session_id = popup_session_id });
        }
    }
}

// Serializes a slice of `*const ModelContext.Tool` as the
// `WebMCP.toolsAdded.params.tools` array.
const ToolWriter = struct {
    frame_id: [14]u8,
    tools: []const *const ModelContext.Tool,

    pub fn jsonStringify(self: *const ToolWriter, w: anytype) !void {
        try w.beginArray();
        for (self.tools) |t| {
            try w.beginObject();

            try w.objectField("name");
            try w.write(t.name);

            try w.objectField("description");
            try w.write(t.description);

            try w.objectField("inputSchema");
            if (t.input_schema) |schema| {
                try w.beginWriteRaw();
                try w.writer.writeAll(schema);
                w.endWriteRaw();
            } else {
                try w.beginObject();
                try w.endObject();
            }

            if (t.annotations) |a| {
                try w.objectField("annotations");
                try w.write(.{
                    .readOnly = a.readOnlyHint,
                    .untrustedContent = a.untrustedContentHint,
                    .consequential = a.consequentialHint,
                    .debugging = a.debugging,
                });
            }

            try w.objectField("frameId");
            try w.write(&self.frame_id);

            try w.endObject();
        }
        try w.endArray();
    }
};
