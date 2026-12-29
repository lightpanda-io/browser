const std = @import("std");

const lp = @import("lightpanda");
const js = lp.js;
const log = lp.log;
const browser_tools = lp.tools;
const BrowserTool = browser_tools.Tool;

const cli = @import("../cli.zig");
const protocol = @import("protocol.zig");
const Server = @import("Server.zig");
const McpTool = protocol.Tool;

/// Convert browser tool_defs to MCP wire-protocol tools (comptime).
/// Tool identity comes from the `BrowserTool` tag — `tool_defs` only
/// carries the LLM-facing description and JSON schema.
pub const browser_tool_list = blk: {
    const field_names = @typeInfo(BrowserTool).@"enum".field_names;
    var tools: [field_names.len]McpTool = undefined;
    for (browser_tools.tool_defs, field_names, 0..) |td, field_name, i| {
        tools[i] = .{
            .name = field_name,
            .title = td.summary,
            .description = td.description,
            .inputSchema = td.input_schema,
            .outputSchema = if (@field(BrowserTool, field_name).reportsPageState()) page_state_schema else null,
            .annotations = annotations(@field(BrowserTool, field_name)),
        };
    }
    break :blk tools;
};

const read_only: protocol.ToolAnnotations = .{ .readOnlyHint = true, .destructiveHint = false, .idempotentHint = true, .openWorldHint = false };

/// Exhaustive so a new tool must classify itself. Read-only means the call
/// cannot change page or session state: navigation writes cookies and
/// storage, and waiting lets page scripts run, so neither qualifies.
fn annotations(tool: BrowserTool) protocol.ToolAnnotations {
    return switch (tool) {
        .nodeDetails, .findElement, .getUrl, .getCookies, .getClipboard, .getEnv, .extract => read_only,
        // Changes nothing on the page, but a third-party model answers it:
        // not closed-world, and not the same twice.
        .classify => .{ .readOnlyHint = true, .destructiveHint = false },
        // Drains the buffer: a second call returns something else.
        .consoleLogs => .{ .readOnlyHint = true, .destructiveHint = false, .openWorldHint = false },
        // Listing is read-only, but `follow` makes a different window current.
        .popups => .{ .destructiveHint = false, .idempotentHint = true, .openWorldHint = false },
        .goto, .search, .markdown, .html, .links, .tree, .interactiveElements, .structuredData, .detectForms => .{ .destructiveHint = false, .idempotentHint = true },
        // Overwrite `path`.
        .screenshot, .download => .{ .idempotentHint = true },
        .waitForSelector, .waitForScript, .waitForState => .{ .destructiveHint = false, .idempotentHint = true, .openWorldHint = false },
        .evaluate, .click, .press => .{},
        // Clicks a control it chooses, and `login` sends credentials.
        .acceptCookies, .login => .{},
        .fill, .selectOption, .setChecked, .hover => .{ .destructiveHint = false, .idempotentHint = true, .openWorldHint = false },
        .scroll => .{ .destructiveHint = false, .openWorldHint = false },
        // A cookie it replaces, a login among them, is gone.
        .setCookies => .{ .idempotentHint = true, .openWorldHint = false },
        .pageTools => read_only,
        // Runs the site's own code, which can do anything.
        .callPageTool => .{},
    };
}

/// Mirrors `browser_tools.PageState`. Inlined once per declaring tool, so it
/// stays terse: every client pays for it on `tools/list`.
const page_state_schema = browser_tools.minify(
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "url": { "type": "string", "description": "URL of the page the call left loaded." },
    \\    "httpStatus": { "type": "integer", "description": "Response status of that page's own document. Absent when no response has arrived. 4xx/5xx means an error page, not the content." },
    \\    "title": { "type": "string", "description": "Document title. Empty or absent when the page has none." }
    \\  },
    \\  "required": ["url"]
    \\}
);

const save_schema = browser_tools.minify(
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "path": { "type": "string", "description": "Relative path (no '..' segments) to write the script to. Created or overwritten. The response reports the absolute location." },
    \\    "script": { "type": "string", "description": "The agent script to write. Omit it to get how to distill the session into one." }
    \\  },
    \\  "required": ["path"]
    \\}
);

const session_new_schema = browser_tools.minify(
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "name": { "type": "string", "description": "Optional id for the new session. Omit to get an auto-generated one. Reusing an existing id returns that session (a way to share one browsing context between agents)." }
    \\  }
    \\}
);

const session_id_schema = browser_tools.minify(
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "id": { "type": "string", "description": "The session id." }
    \\  },
    \\  "required": ["id"]
    \\}
);

const run_schema = browser_tools.minify(
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "script": { "type": "string", "description": "The agent script source, as `save` writes it or `lightpanda run` takes it. Pass this or `path`." },
    \\    "path": { "type": "string", "description": "A script file to run instead of `script`, such as one `save` wrote. Relative to the server's working directory." },
    \\    "timeout": { "type": "integer", "description": "Optional. Milliseconds before the script is stopped and reported as an error with its output so far. At least 1; defaults to 60000." }
    \\  }
    \\}
);

/// MCP-only tools, absent from the agent and scripts.
pub const extra_tools = [_]McpTool{
    .{
        .name = "save",
        .title = "Save the session as an agent script",
        .annotations = .{ .idempotentHint = true, .openWorldHint = false },
        .description = "Save the session as a reusable Lightpanda agent script. You hold the conversation, so you write the `script`: `const page = new Page(); await page.goto(url);` then the builtins you used as tools (extract, click, fill, …) as methods on `page` with the same object arguments. Keep `$LP_*` placeholders; never inline a resolved secret. Call it first with `path` alone: it answers with how to distill the session into the script and writes nothing. Then call it again with the same `path` and the `script`.\n\n" ++ browser_tools.save_script_rules,
        .inputSchema = save_schema,
    },
    .{
        .name = "run",
        .title = "Run an agent script",
        .annotations = .{},
        .description = "Run a Lightpanda agent script in this session, as `lightpanda run` does, and return its console output followed by the value it returns. Pass the source as `script`, or the `path` of a file `save` wrote. The script drives pages through `const page = new Page(); await page.goto(url);` and the builtins as methods on `page`; `$LP_*` placeholders are resolved. To read several URLs, make one `new Page()` per URL and `await Promise.all(pages.map((p, i) => p.goto(urls[i])))` so they load in parallel, then read each with `page.extract` or `await page.evaluate`. Pages the script opens are closed when it ends; cookies and storage stay in the session, so a login carries over to the next call. Script variables do not carry over. A thrown error, a failed step or the timeout ends the script and is reported as an error after the output so far.",
        .inputSchema = run_schema,
    },
    .{
        .name = "session_new",
        .title = "Create an isolated browser session",
        .annotations = .{ .destructiveHint = false, .idempotentHint = true, .openWorldHint = false },
        .description = "Create a new isolated browser session (its own page, cookies and memory) and return its id. Use it to give a separate agent its own browsing context, or to obtain an id to share. Pass that id back as the `Mcp-Session-Id` header to route calls to it. Needs the HTTP transport (`lightpanda mcp --port <PORT>`); over stdio only the `default` session exists and this call returns an error.",
        .inputSchema = session_new_schema,
    },
    .{
        .name = "session_list",
        .title = "List browser sessions",
        .annotations = read_only,
        .description = "List the active browser sessions with their id and current URL. The `default` session always exists. Needs the HTTP transport (`lightpanda mcp --port <PORT>`); over stdio only the `default` session exists and this call returns an error.",
        .inputSchema = browser_tools.minify("{ \"type\": \"object\", \"properties\": {} }"),
    },
    .{
        .name = "session_close",
        .title = "Close a browser session",
        .annotations = .{ .openWorldHint = false },
        .description = "Close a browser session, freeing its page and memory. The `default` session cannot be closed. Needs the HTTP transport (`lightpanda mcp --port <PORT>`); over stdio only the `default` session exists and this call returns an error.",
        .inputSchema = session_id_schema,
    },
};

const all_tools = browser_tool_list ++ extra_tools;

/// Tools that bypass the browser-tool dispatch and have their own handlers.
/// Values are telemetry wire ids, kept clear of `browser_tools.Tool`'s.
const ExtraTool = enum(u8) {
    save = 200,
    session_new = 201,
    session_list = 202,
    session_close = 203,
    run = 204,
};

pub const tool_names = blk: {
    var names: [all_tools.len][]const u8 = undefined;
    for (all_tools, 0..) |tool, i| names[i] = tool.name;
    break :blk names;
};

/// Which of `all_tools` a server exposes, by index.
pub const Enabled = std.StaticBitSet(all_tools.len);

/// Parses the comma-separated names `--tools` takes. An unknown name, or
/// no name at all, is logged here.
pub fn parseEnabled(names: []const u8) error{InvalidArgument}!Enabled {
    var enabled: Enabled = .empty;
    var it = std.mem.tokenizeAny(u8, names, ", ");
    while (it.next()) |name| {
        const index = indexOf(name) orelse return cli.invalidChoice("--tools", "", name, &tool_names);
        enabled.set(index);
    }
    if (enabled.count() == 0) {
        log.fatal(.app, "invalid option value", .{ .arg = "--tools", .value = names, .hint = "expected tool names, see --list-tools" });
        return error.InvalidArgument;
    }
    return enabled;
}

/// Writes every tool name in the format `--tools` takes.
pub fn writeNames(writer: *std.Io.Writer) !void {
    for (tool_names, 0..) |name, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.writeAll(name);
    }
    try writer.writeByte('\n');
}

fn indexOf(name: []const u8) ?usize {
    for (tool_names, 0..) |tool_name, i| {
        if (std.mem.eql(u8, tool_name, name)) return i;
    }
    return null;
}

pub fn handleList(server: *Server, arena: std.mem.Allocator, req: protocol.Request) !void {
    const id = req.id orelse return;
    var enabled: std.ArrayList(McpTool) = try .initCapacity(arena, all_tools.len);
    for (all_tools, 0..) |tool, i| {
        if (server.enabled_tools.isSet(i)) enabled.appendAssumeCapacity(tool);
    }
    try server.sendResult(id, .{ .tools = enabled.items });
}

pub fn handleCall(server: *Server, arena: std.mem.Allocator, req: protocol.Request) !void {
    const id = req.id orelse return;
    const params = req.params orelse return server.sendError(id, .InvalidParams, "Missing params");

    const call_params = browser_tools.parseValue(protocol.CallParams, arena, params) catch {
        return server.sendError(id, .InvalidParams, "Invalid params");
    };

    if (indexOf(call_params.name)) |index| {
        if (!server.enabled_tools.isSet(index)) {
            return server.sendError(id, .MethodNotFound, "Tool not enabled: the server was started with --tools and this one is not in its list");
        }
    }

    if (std.meta.stringToEnum(ExtraTool, call_params.name)) |tool| {
        const start = lp.datetime.milliTimestamp(.awake);
        const result: ExtraResult = switch (tool) {
            .save => handleSave(arena, call_params.arguments),
            .session_new => handleSessionNew(server, arena, call_params.arguments),
            .session_list => handleSessionList(server, arena),
            .session_close => handleSessionClose(server, arena, call_params.arguments),
            .run => handleRun(server, arena, call_params.arguments),
        };
        server.app.telemetry.recordTool(@backingInt(tool), .mcp, switch (result) {
            .ok => .ok,
            .fail => .is_error,
            .invalid_params => .invalid_params,
        }, start);
        return switch (result) {
            .ok => |text| sendToolResult(server, id, .{ .text = text }),
            .fail => |text| sendToolResult(server, id, .{ .text = text, .is_error = true }),
            .invalid_params => |msg| sendToolResult(server, id, .{ .text = msg, .is_error = true, .failure = .invalid_params }),
        };
    }

    return dispatchBrowserTool(server, arena, id, call_params.name, call_params.arguments);
}

fn dispatchBrowserTool(
    server: *Server,
    arena: std.mem.Allocator,
    id: std.json.Value,
    name: []const u8,
    arguments: ?std.json.Value,
) !void {
    const tool = std.meta.stringToEnum(BrowserTool, name) orelse {
        return server.sendError(id, .MethodNotFound, "Tool not found");
    };

    const active = server.active_session;
    if (Server.clearTerminated(active) == .heap_limit) {
        return sendToolResult(server, id, terminatedResult(.heap_limit));
    }
    // Only advertise WebMCP tools when callPageTool is enabled; otherwise --tools
    // exclusions would still surface untrusted page tool descriptions and point at a disabled tool.
    const page_tools_seen = if (server.enabled_tools.isSet(comptime indexOf(@tagName(BrowserTool.callPageTool)).?))
        &active.page_tools_seen
    else
        null;
    var result = browser_tools.call(arena, active.session, &active.registry, name, arguments, .{ .inline_image = true, .nav_note = true, .page_tools_seen = page_tools_seen, .tree_seen = &active.tree_seen, .source = .mcp }) catch |err| {
        switch (Server.clearTerminated(active)) {
            .none => {},
            else => |kind| return sendToolResult(server, id, terminatedResult(kind)),
        }
        // Bad arguments too: the spec asks for them in-band, so the model can
        // correct the call.
        return sendToolResult(server, id, .{ .text = browser_tools.errorMessage(err), .is_error = true, .failure = browser_tools.errorCode(err) });
    };
    switch (Server.clearTerminated(active)) {
        .none => {},
        else => |kind| return sendToolResult(server, id, terminatedResult(kind)),
    }

    // Here and not in the tool: scripts and the agent read the status
    // themselves, and a 404 must not throw in `page.goto`.
    if (tool == .goto and !result.is_error) {
        if (active.session.currentFrame()) |frame| if (browser_tools.navError(frame)) |nav_error| {
            result.is_error = true;
            result.failure = switch (nav_error) {
                .http_error => .http_error,
                .blocked => .blocked,
            };
        };
    }
    try sendToolResult(server, id, result);
}

const watchdog_terminated_message = "Script execution was terminated by the watchdog. JavaScript has been reset for subsequent calls.";
const heap_limit_terminated_message = "Script execution was terminated because the JS heap limit was reached. Restart the MCP server to continue running JavaScript.";

fn terminatedResult(kind: Server.Termination) browser_tools.ToolResult {
    return switch (kind) {
        .watchdog => .{ .text = watchdog_terminated_message, .is_error = true, .failure = .timeout },
        .heap_limit => .{ .text = heap_limit_terminated_message, .is_error = true },
        .none => unreachable,
    };
}

fn sendToolResult(server: *Server, id: std.json.Value, result: browser_tools.ToolResult) !void {
    const error_code: ?[]const u8 = if (result.errorCode()) |code| @tagName(code) else null;
    const meta: ?protocol.ResultMeta = if (result.search_engine != null or error_code != null or result.truncated_note != null) .{
        .@"io.lightpanda/searchEngine" = result.search_engine,
        .@"io.lightpanda/errorCode" = error_code,
        .@"io.lightpanda/truncated" = if (result.truncated_note != null) true else null,
    } else null;
    if (result.image) |image| {
        const Content = struct { protocol.ImageContent(lp.screenshot.Prepared), protocol.TextContent([]const u8) };
        return server.sendResult(id, protocol.CallToolResult(Content){
            .content = .{ .{ .data = image, .mimeType = "image/png" }, .{ .text = result.text } },
            .isError = result.is_error,
            ._meta = meta,
        });
    }
    const Content = []const protocol.TextContent([]const u8);
    if (result.truncated_note) |note| {
        const content = [_]protocol.TextContent([]const u8){ .{ .text = result.text }, .{ .text = note } };
        return sendTextResult(server, id, Content, &content, result, meta);
    }
    const content = [_]protocol.TextContent([]const u8){.{ .text = result.text }};
    return sendTextResult(server, id, Content, &content, result, meta);
}

fn sendTextResult(
    server: *Server,
    id: std.json.Value,
    comptime Content: type,
    content: Content,
    result: browser_tools.ToolResult,
    meta: ?protocol.ResultMeta,
) !void {
    if (result.page_state) |page_state| {
        return server.sendResult(id, protocol.StructuredCallToolResult(Content, browser_tools.PageState){
            .content = content,
            .structuredContent = page_state,
            .isError = result.is_error,
            ._meta = meta,
        });
    }
    try server.sendResult(id, protocol.CallToolResult(Content){ .content = content, .isError = result.is_error, ._meta = meta });
}

/// An MCP-only tool's reply: a tool result, or a protocol-level InvalidParams.
const ExtraResult = union(enum) {
    ok: []const u8,
    fail: []const u8,
    invalid_params: []const u8,
};

/// Answers a `save` without a script. Kept out of the tool's description,
/// which every client loads whether it saves or not; the script rules stay
/// there, since a script written without them fails when it is run.
const save_guidance = browser_tools.save_synthesis_prompt ++
    "\n\nNow call save again with the same `path` and the `script`.";

fn handleSave(arena: std.mem.Allocator, arguments: ?std.json.Value) ExtraResult {
    const Args = struct { path: []const u8, script: ?[]const u8 = null };
    const args = browser_tools.parseArgs(Args, arena, arguments) catch
        return .{ .invalid_params = "expected { path: string, script?: string }" };

    if (!browser_tools.isPathSafe(args.path)) {
        return .{ .fail = browser_tools.unsafe_path_message };
    }
    const source = args.script orelse return .{ .ok = save_guidance };

    // The client never sees resolved secrets, but scrub any literal LP_* value
    // back to its `$LP_*` placeholder as a safety net before persisting.
    const script = browser_tools.reverseSubstituteEnvVars(arena, source) catch
        return .{ .fail = "out of memory" };

    lp.script_file.write(args.path, script, false) catch |err| {
        const msg = arena.print("could not write {s}: {s}", .{ args.path, @errorName(err) }) catch
            return .{ .fail = "could not write script file" };
        return .{ .fail = msg };
    };

    const where = browser_tools.absolutePath(arena, args.path);
    const lines = std.mem.count(u8, script, "\n") + 1;
    return okFmt(arena, "saved {d} line(s) to {s}", .{ lines, where });
}

const default_run_timeout_ms = 60_000;
const max_run_console_bytes = 64 * 1024;

fn handleRun(server: *Server, arena: std.mem.Allocator, arguments: ?std.json.Value) ExtraResult {
    const Args = struct { script: ?[]const u8 = null, path: ?[]const u8 = null, timeout: ?u32 = null };
    const usage = "expected { script: string } or { path: string }, with an optional timeout: integer";
    const args = browser_tools.parseArgs(Args, arena, arguments) catch return .{ .invalid_params = usage };
    if ((args.script == null) == (args.path == null)) return .{ .invalid_params = usage };
    if (args.timeout == 0) return .{ .invalid_params = "timeout must be at least 1 ms" };

    const script = args.script orelse blk: {
        const path = args.path.?;
        if (!browser_tools.isPathSafe(path)) return .{ .fail = browser_tools.unsafe_path_message };
        break :blk lp.script_file.read(arena, path) catch |err| {
            const msg = arena.print("could not read {s}: {s}", .{ path, @errorName(err) }) catch
                return .{ .fail = "could not read script file" };
            return .{ .fail = msg };
        };
    };
    return runScript(server, arena, script, args.path orelse "<mcp>", args.timeout orelse default_run_timeout_ms) catch .{ .fail = "out of memory" };
}

/// Streams each console line while the script runs, up to the cap the
/// result's console output has.
const ConsoleStream = struct {
    server: *Server,
    bytes: usize = 0,

    fn observe(context: *anyopaque, method: lp.Runtime.ConsoleMethod, line: []const u8) void {
        const self: *ConsoleStream = @ptrCast(@alignCast(context));
        self.bytes += line.len + 1;
        if (self.bytes > max_run_console_bytes) return;
        self.server.reportConsoleLine(switch (method) {
            .debug => .debug,
            .info, .log => .info,
            .warn => .warning,
            .@"error" => .@"error",
        }, line);
    }
};

fn runScript(server: *Server, arena: std.mem.Allocator, script: []const u8, name: []const u8, timeout_ms: u32) error{OutOfMemory}!ExtraResult {
    const active = server.active_session;
    const session = active.session;

    // A long-lived session would keep every page a script opens, so those are
    // closed after it, on success and on error. Cookies and storage stay.
    const before = try browser_tools.pageIds(arena, session);
    defer browser_tools.closePagesOpenedSince(arena, session, &active.registry, before);

    const runtime = lp.Runtime.init(server.allocator, server.app, session, &active.registry) catch |err|
        return .{ .fail = @errorName(err) };
    defer runtime.deinit();

    var stream: ConsoleStream = .{ .server = server };
    runtime.console_observer = .{ .context = &stream, .notify = ConsoleStream.observe };
    runtime.timeout_ms = timeout_ms;
    const run = try runtime.runCaptured(arena, script, name, max_run_console_bytes);

    var output: std.ArrayList(u8) = .empty;
    try output.appendSlice(arena, run.console);
    try output.appendSlice(arena, run.returned);
    if (run.timed_out) {
        try output.print(arena, "script timed out after {d} ms\n", .{timeout_ms});
    } else if (run.message) |m| {
        try output.print(arena, "{s}\n", .{m});
    }
    return if (run.timed_out or run.message != null) .{ .fail = output.items } else .{ .ok = output.items };
}

/// The session tools need a transport that routes by session id (HTTP's
/// `Mcp-Session-Id`). Over stdio they are all unsupported, kept uniform so
/// clients see one consistent rule.
const multi_session_required: ExtraResult = .{ .fail = "multiple sessions require the HTTP transport (start with --port)" };

fn handleSessionNew(server: *Server, arena: std.mem.Allocator, arguments: ?std.json.Value) ExtraResult {
    const directory = server.directory orelse return multi_session_required;
    const Args = struct { name: ?[]const u8 = null };
    const args = browser_tools.parseArgsOrDefault(Args, arena, arguments) catch
        return .{ .invalid_params = "expected { name?: string }" };

    const requested: ?[]const u8 = if (args.name) |n| (if (n.len > 0) n else null) else null;
    const sid = directory.createSession(arena, requested) catch |err|
        return .{ .fail = @errorName(err) };

    return okFmt(arena, "session {s}", .{sid});
}

fn handleSessionList(server: *Server, arena: std.mem.Allocator) ExtraResult {
    const directory = server.directory orelse return multi_session_required;
    const list = directory.listSessions(arena) catch return .{ .fail = "out of memory" };

    // The others are as of their last call; this one is live.
    for (list) |*entry| {
        if (std.mem.eql(u8, entry.id, server.session_id)) {
            entry.url = if (server.active_session.session.currentFrame()) |frame| frame.url else null;
        }
    }

    const json = std.json.Stringify.valueAlloc(arena, list, .{ .emit_null_optional_fields = false }) catch
        return .{ .fail = "out of memory" };
    return .{ .ok = json };
}

fn handleSessionClose(server: *Server, arena: std.mem.Allocator, arguments: ?std.json.Value) ExtraResult {
    const directory = server.directory orelse return multi_session_required;
    const Args = struct { id: []const u8 };
    const args = browser_tools.parseArgs(Args, arena, arguments) catch
        return .{ .invalid_params = "expected { id: string }" };

    if (Server.isDefault(args.id)) {
        return .{ .fail = "the default session cannot be closed" };
    }
    // A client closes its own session with DELETE.
    if (std.mem.eql(u8, args.id, server.session_id)) {
        return .{ .fail = "cannot close the session you are attached to" };
    }
    if (!directory.closeSession(args.id)) {
        return .{ .fail = "no such session" };
    }

    return okFmt(arena, "closed session {s}", .{args.id});
}

fn okFmt(arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) ExtraResult {
    const msg = arena.print(fmt, args) catch return .{ .fail = "out of memory" };
    return .{ .ok = msg };
}

const router = @import("router.zig");
const testing = @import("../testing.zig");

test "MCP - tool telemetry ids are distinct" {
    var seen: std.StaticBitSet(256) = .empty;
    for (std.enums.values(BrowserTool)) |t| {
        const id = t.telemetryId();
        try testing.expect(id != 0 and id < @backingInt(ExtraTool.save));
        try testing.expect(!seen.isSet(id));
        seen.set(id);
    }
    for (std.enums.values(ExtraTool)) |t| {
        try testing.expect(!seen.isSet(@backingInt(t)));
        seen.set(@backingInt(t));
    }
}

test "MCP - --tools exposes only the tools it names" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/list"}
    );
    try testing.expectEqual(all_tools.len, std.mem.count(u8, out.written(), "\"inputSchema\""));
    out.clearRetainingCapacity();

    server.enabled_tools = try parseEnabled("getUrl, session_list,goto");

    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/list"}
    );
    try testing.expectJson(.{ .id = 2, .result = .{
        .tools = &.{ .{ .name = "goto" }, .{ .name = "getUrl" }, .{ .name = "session_list" } },
    } }, out.written());
    try testing.expectEqual(3, std.mem.count(u8, out.written(), "\"inputSchema\""));
    out.clearRetainingCapacity();

    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"getUrl","arguments":{}}}
    );
    try testing.expectJson(.{ .id = 3, .result = .{ .isError = false } }, out.written());
    out.clearRetainingCapacity();

    inline for (.{ "evaluate", "save" }) |name| {
        try router.handleMessage(server, testing.arena_allocator, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"" ++ name ++ "\",\"arguments\":{\"script\":\"1\",\"path\":\"x.js\"}}}");
        try testing.expectJson(.{ .id = 4, .@"error" = .{ .code = -32601 } }, out.written());
        try testing.expect(std.mem.find(u8, out.written(), "--tools") != null);
        out.clearRetainingCapacity();
    }
}

test "MCP - --tools gates the WebMCP banner on callPageTool" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const goto =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"goto","arguments":{"url":"http://localhost:9582/src/browser/tests/webmcp/page_tools.html"}}}
    ;
    const goto_blank =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"goto","arguments":{"url":"about:blank"}}}
    ;
    const markdown =
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"markdown","arguments":{"url":"http://localhost:9582/src/browser/tests/webmcp/page_tools.html"}}}
    ;
    const page_tools =
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"pageTools","arguments":{}}}
    ;

    server.enabled_tools = try parseEnabled("goto,markdown");
    try router.handleMessage(server, testing.arena_allocator, goto);
    try testing.expectJson(.{ .id = 1, .result = .{ .isError = false } }, out.written());
    try testing.expectEqual(null, std.mem.find(u8, out.written(), "WebMCP tools"));
    try testing.expectEqual(null, std.mem.find(u8, out.written(), "callPageTool"));
    out.clearRetainingCapacity();

    try router.handleMessage(server, testing.arena_allocator, goto_blank);
    try testing.expectJson(.{ .id = 2, .result = .{ .isError = false } }, out.written());
    out.clearRetainingCapacity();

    try router.handleMessage(server, testing.arena_allocator, markdown);
    try testing.expectJson(.{ .id = 3, .result = .{ .isError = false } }, out.written());
    try testing.expectEqual("http://localhost:9582/src/browser/tests/webmcp/page_tools.html", server.active_session.session.currentFrame().?.url);
    try testing.expectEqual(null, std.mem.find(u8, out.written(), "WebMCP tools"));
    try testing.expectEqual(null, std.mem.find(u8, out.written(), "callPageTool"));
    out.clearRetainingCapacity();

    server.enabled_tools = try parseEnabled("goto,pageTools");
    try router.handleMessage(server, testing.arena_allocator, goto);
    try testing.expectJson(.{ .id = 1, .result = .{ .isError = false } }, out.written());
    try testing.expectEqual(null, std.mem.find(u8, out.written(), "WebMCP tools"));
    out.clearRetainingCapacity();

    try router.handleMessage(server, testing.arena_allocator, page_tools);
    try testing.expectJson(.{ .id = 4, .result = .{ .isError = false } }, out.written());
    try testing.expect(std.mem.find(u8, out.written(), "greet") != null);
    out.clearRetainingCapacity();

    server.enabled_tools = try parseEnabled("goto,callPageTool");
    try router.handleMessage(server, testing.arena_allocator, goto);
    try testing.expectJson(.{ .id = 1, .result = .{ .isError = false } }, out.written());
    try testing.expect(std.mem.find(u8, out.written(), "The page registers WebMCP tools; callPageTool runs one:") != null);
}

test "MCP - --tools rejects a name that is not a tool" {
    log.expectLog(&.{ .app, .app });
    try testing.expectError(error.InvalidArgument, parseEnabled("goto,markdwon"));
    try testing.expectError(error.InvalidArgument, parseEnabled(" ,"));

    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    try writeNames(&out.writer);
    const listed = std.mem.trimEnd(u8, out.written(), "\n");
    try testing.expectEqual(all_tools.len, (try parseEnabled(listed)).count());
}

test "MCP - tools/list carries titles and annotations" {
    const json = try std.json.Stringify.valueAlloc(testing.allocator, all_tools, .{});
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();

    const Expect = struct { name: []const u8, title: []const u8, read_only: bool, destructive: bool };
    const expected = [_]Expect{
        .{ .name = "getUrl", .title = "Show the current page URL", .read_only = true, .destructive = false },
        .{ .name = "markdown", .title = "Render the page or a subtree as markdown", .read_only = false, .destructive = false },
        .{ .name = "click", .title = "Click an element", .read_only = false, .destructive = true },
        .{ .name = "save", .title = "Save the session as an agent script", .read_only = false, .destructive = true },
        .{ .name = "run", .title = "Run an agent script", .read_only = false, .destructive = true },
        .{ .name = "session_list", .title = "List browser sessions", .read_only = true, .destructive = false },
    };

    var found: usize = 0;
    for (parsed.value.array.items) |tool| {
        const name = tool.object.get("name").?.string;
        for (expected) |e| {
            if (!std.mem.eql(u8, name, e.name)) continue;
            found += 1;
            try testing.expectEqual(e.title, tool.object.get("title").?.string);
            const a = tool.object.get("annotations").?.object;
            try testing.expectEqual(e.read_only, a.get("readOnlyHint").?.bool);
            try testing.expectEqual(e.destructive, a.get("destructiveHint").?.bool);
        }
    }
    try testing.expectEqual(expected.len, found);
}

test "MCP - outputSchema is declared exactly where structuredContent follows" {
    const json = try std.json.Stringify.valueAlloc(testing.allocator, all_tools, .{});
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();

    for (parsed.value.array.items) |tool| {
        const name = tool.object.get("name").?.string;
        const declares = tool.object.get("outputSchema") != null;
        // `save`/`session_*` are MCP-only and have no `BrowserTool` tag.
        const expected = if (std.meta.stringToEnum(BrowserTool, name)) |t| t.reportsPageState() else false;
        try testing.expectEqual(expected, declares);
        if (!declares) continue;
        const schema = tool.object.get("outputSchema").?.object;
        try testing.expectEqual("object", schema.get("type").?.string);
        try testing.expectEqual(@as(usize, 1), schema.get("required").?.array.items.len);
        try testing.expectEqual("url", schema.get("required").?.array.items[0].string);
    }
}

test "MCP - goto to an error page is an error, with its page state" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"goto","arguments":{"url":"http://localhost:9582/status/404"}}}
    );
    try testing.expectJson(.{ .id = 1, .result = .{
        .isError = true,
        ._meta = .{ .@"io.lightpanda/errorCode" = "http_error" },
        .structuredContent = .{ .url = "http://localhost:9582/status/404", .httpStatus = 404 },
    } }, out.written());
}

test "MCP - goto waitSelector returns before hanging subresource and handles errors" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    // /xhr/hang takes 2000 ms, so succeeding with timeout 1200 proves waitSelector
    // completed without waiting for `load`.
    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"goto","arguments":{"url":"http://localhost:9582/src/browser/tests/mcp_wait_selector.html","waitSelector":"#ready","timeout":1200}}}
    );
    try testing.expectJson(.{ .id = 1, .result = .{
        .content = &.{.{ .type = "text", .text = "Navigated (matched waitSelector \"#ready\"). HTTP 200 OK." }},
        .isError = false,
    } }, out.written());

    out.clearRetainingCapacity();
    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"goto","arguments":{"url":"http://localhost:9582/src/browser/tests/mcp_wait_selector.html","waitSelector":"#late","timeout":1200}}}
    );
    try testing.expectJson(.{ .id = 2, .result = .{
        .content = &.{.{ .type = "text", .text = "Navigated (matched waitSelector \"#late\"). HTTP 200 OK." }},
        .isError = false,
    } }, out.written());

    out.clearRetainingCapacity();
    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"goto","arguments":{"url":"http://localhost:9582/src/browser/tests/mcp_wait_selector.html","waitSelector":"#missing","timeout":150}}}
    );
    try testing.expectJson(.{ .id = 3, .result = .{
        .content = &.{.{ .type = "text", .text = "Navigation started (HTTP 200 OK) but waitSelector \"#missing\" did not match before the timeout." }},
        .isError = true,
        ._meta = .{ .@"io.lightpanda/errorCode" = "timeout" },
    } }, out.written());

    // Fragment navigation still waits for waitSelector rather than returning immediately.
    out.clearRetainingCapacity();
    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"goto","arguments":{"url":"#section","waitSelector":"#ready","timeout":1200}}}
    );
    try testing.expectJson(.{ .id = 4, .result = .{
        .content = &.{.{ .type = "text", .text = "Navigated within the page (matched waitSelector \"#ready\"). HTTP 200 OK." }},
        .isError = false,
    } }, out.written());

    out.clearRetainingCapacity();
    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"goto","arguments":{"url":"#section","waitSelector":"#missing-frag","timeout":150}}}
    );
    try testing.expectJson(.{ .id = 5, .result = .{
        .content = &.{.{ .type = "text", .text = "Navigated within the page (HTTP 200 OK) but waitSelector \"#missing-frag\" did not match before the timeout." }},
        .isError = true,
        ._meta = .{ .@"io.lightpanda/errorCode" = "timeout" },
    } }, out.written());

    const bad_selectors = [_][]const u8{ ":::", "::before", "", "   " };
    for (bad_selectors, 6..) |sel, id| {
        out.clearRetainingCapacity();
        const msg = try testing.arena_allocator.print(
            \\{{"jsonrpc":"2.0","id":{d},"method":"tools/call","params":{{"name":"goto","arguments":{{"url":"http://localhost:9582/src/browser/tests/mcp_wait_selector.html","waitSelector":"{s}","timeout":1200}}}}}}
        , .{ id, sel });
        try router.handleMessage(server, testing.arena_allocator, msg);
        try testing.expectJson(.{ .id = id, .result = .{
            .isError = true,
            ._meta = .{ .@"io.lightpanda/errorCode" = "invalid_selector" },
        } }, out.written());
    }
}

test "MCP - structuredContent on a navigation" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const goto =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "goto",
        \\    "arguments": { "url": "http://localhost:9582/src/browser/tests/mcp_actions.html" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, goto);
    // The fixture has no <title>, so `title` is empty rather than absent.
    try testing.expectJson(.{ .id = 1, .result = .{
        .content = &.{.{ .type = "text", .text = "Navigated. HTTP 200 OK." }},
        .isError = false,
        .structuredContent = .{
            .url = "http://localhost:9582/src/browser/tests/mcp_actions.html",
            .httpStatus = 200,
            .title = "",
        },
    } }, out.written());

    // A read tool reports no page state, so no `structuredContent` to mistake
    // for its payload.
    out.clearRetainingCapacity();
    const get_url =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 2,
        \\  "method": "tools/call",
        \\  "params": { "name": "getUrl", "arguments": {} }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, get_url);
    try testing.expect(std.mem.find(u8, out.written(), "structuredContent") == null);

    // An action reports where it left the page, navigation or not.
    out.clearRetainingCapacity();
    const click =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 3,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "click",
        \\    "arguments": { "selector": "#btn" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, click);
    try testing.expectJson(.{ .id = 3, .result = .{
        .structuredContent = .{
            .url = "http://localhost:9582/src/browser/tests/mcp_actions.html",
            .httpStatus = 200,
            .title = "",
        },
    } }, out.written());
}

test "MCP - a search result names its engine in _meta" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    try sendToolResult(server, .{ .integer = 1 }, .{ .text = "1. **a** — https://a.test", .search_engine = "brave" });
    try testing.expectJson(.{ .id = 1, .result = .{
        .content = &.{.{ .type = "text", .text = "1. **a** — https://a.test" }},
        ._meta = .{ .@"io.lightpanda/searchEngine" = "brave" },
    } }, out.written());

    out.clearRetainingCapacity();
    try sendToolResult(server, .{ .integer = 2 }, .{ .text = "No results." });
    try testing.expect(std.mem.find(u8, out.written(), "_meta") == null);
}

test "MCP - evaluate error reporting" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    // Call evaluate with a script that throws an error
    const msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": {
        \\      "script": "throw new Error('test error')"
        \\    }
        \\  }
        \\}
    ;

    try router.handleMessage(server, testing.arena_allocator, msg);

    try testing.expectJson(.{ .id = 1, .result = .{
        .isError = true,
        .content = &.{.{ .type = "text" }},
    } }, out.written());
}

test "MCP - missing required argument is named in the error" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();

    // A caller guessing the wrong argument name used to get a bare
    // InvalidParams; the diagnosis names the field to add.
    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"evaluate","arguments":{"expression":"1+1"}}}
    );
    try testing.expectJson(.{ .id = 1, .result = .{
        .isError = true,
        .content = &.{.{ .text = "missing required argument 'script'" }},
    } }, out.written());
    out.clearRetainingCapacity();

    // No arguments at all: same diagnosis.
    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"evaluate"}}
    );
    try testing.expectJson(.{ .id = 2, .result = .{
        .isError = true,
        .content = &.{.{ .text = "missing required argument 'script'" }},
    } }, out.written());
    out.clearRetainingCapacity();

    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"press","arguments":{"selector":"#chk"}}}
    );
    try testing.expectJson(.{ .id = 3, .result = .{
        .isError = true,
        .content = &.{.{ .text = "missing required argument 'key'" }},
    } }, out.written());
    out.clearRetainingCapacity();

    // setChecked.checked is default-true: omitted is not "missing" — the call
    // runs and checks the box.
    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"setChecked","arguments":{"selector":"#chk"}}}
    );
    try testing.expectJson(.{ .id = 4, .result = .{ .isError = false } }, out.written());
    out.clearRetainingCapacity();

    // PascalCase keys normalize before the check, so `Url` is not "missing".
    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"goto","arguments":{"Url":"about:blank"}}}
    );
    try testing.expectJson(.{ .id = 5, .result = .{ .isError = false } }, out.written());
    out.clearRetainingCapacity();

    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"evaluate","arguments":{"script":null}}}
    );
    try testing.expectJson(.{ .id = 6, .result = .{
        .isError = true,
        .content = &.{.{ .text = "missing required argument 'script'" }},
    } }, out.written());
}

test "MCP - a wrong-typed argument is named instead of bare InvalidParams" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();

    // std.json coerces numeric strings, so `timeout: "60"` parses — the type
    // check must not reject it.
    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"waitForSelector","arguments":{"selector":"#btn","timeout":"60"}}}
    );
    try testing.expectJson(.{ .id = 1, .result = .{ .isError = false } }, out.written());
    out.clearRetainingCapacity();

    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"waitForSelector","arguments":{"selector":"#btn","timeout":"many"}}}
    );
    try testing.expectJson(.{ .id = 2, .result = .{
        .isError = true,
        .content = &.{.{ .text = "argument 'timeout' must be an integer, got string \"many\"" }},
    } }, out.written());
    out.clearRetainingCapacity();

    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"waitForSelector","arguments":{"selector":"#btn","timeout":-1}}}
    );
    try testing.expectJson(.{ .id = 3, .result = .{
        .isError = true,
        .content = &.{.{ .text = "argument 'timeout' must be an integer from 0 to 4294967295, got integer -1" }},
    } }, out.written());
}

test "MCP - a non-CSS selector and a wrong element type name the fix" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();

    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"click","arguments":{"selector":"text=S-Pankki"}}}
    );
    try expectToolError(out.written(), 1, error.InvalidSelector);
    try testing.expect(std.mem.find(u8, out.written(), "findElement(role, name)") != null);
    out.clearRetainingCapacity();

    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"fill","arguments":{"selector":"#plain","value":"x"}}}
    );
    try expectToolError(out.written(), 2, error.InvalidNodeType);
}

test "MCP - evaluate: top-level return runs in an async wrapper" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "const x = 41; return x + 1;" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);

    try testing.expectJson(.{ .id = 1, .result = .{
        .content = &.{.{ .type = "text", .text = "42" }},
    } }, out.written());
}

test "MCP - evaluate: top-level await runs in an async wrapper" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "const v = await Promise.resolve(41); return v + 1;" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);

    try testing.expectJson(.{ .id = 1, .result = .{
        .content = &.{.{ .type = "text", .text = "42" }},
    } }, out.written());
}

test "MCP - evaluate: let declaration does not leak across calls" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const first =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "let leaky = 1; leaky" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, first);

    out.clearRetainingCapacity();
    const second =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 2,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "let leaky = 2; leaky" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, second);

    try testing.expectJson(.{ .id = 2, .result = .{
        .content = &.{.{ .type = "text", .text = "2" }},
    } }, out.written());
}

test "MCP - callPageTool returns the WebMCP tool's text content" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/webmcp/page_tools.html", &out.writer);
    defer server.deinit();

    // Shows the tools, so the call's result doesn't open with them.
    try router.handleMessage(server, testing.arena_allocator,
        \\{"jsonrpc":"2.0","id":0,"method":"tools/call","params":{"name":"pageTools"}}
    );
    out.clearRetainingCapacity();

    const msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "callPageTool",
        \\    "arguments": { "name": "mcp_error" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);

    try testing.expectJson(.{ .id = 1, .result = .{
        .content = &.{.{ .type = "text", .text = "no such order" }},
        .isError = true,
    } }, out.written());
}

test "MCP - evaluate: bare expression still returns its value" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "1 + 1" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);

    try testing.expectJson(.{ .id = 1, .result = .{
        .content = &.{.{ .type = "text", .text = "2" }},
    } }, out.written());
}

test "MCP - evaluate: object return serializes as JSON" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "return { n: 42, items: [1, 2] };" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);

    try testing.expectJson(.{ .id = 1, .result = .{
        .content = &.{.{ .type = "text", .text = "{\"n\":42,\"items\":[1,2]}" }},
    } }, out.written());
}

test "MCP - click on a target=_blank link follows the new window" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_target_blank.html", &out.writer);
    defer server.deinit();

    const click =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "click",
        \\    "arguments": { "selector": "#nt" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, click);
    try testing.expect(std.mem.find(u8, out.written(), "Opened a new window; tools now act on it. Page url: http://localhost:9582/src/browser/tests/mcp_actions.html") != null);

    out.clearRetainingCapacity();
    const get_url =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 2,
        \\  "method": "tools/call",
        \\  "params": { "name": "getUrl", "arguments": {} }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, get_url);
    try testing.expectJson(.{ .id = 2, .result = .{
        .content = &.{.{ .type = "text", .text = "http://localhost:9582/src/browser/tests/mcp_actions.html" }},
    } }, out.written());

    // navigation from inside the followed popup
    out.clearRetainingCapacity();
    const navigate =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 3,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "location.href = 'mcp_target_blank.html'" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, navigate);
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":false") != null);

    out.clearRetainingCapacity();
    try router.handleMessage(server, testing.arena_allocator, get_url);
    try testing.expectJson(.{ .id = 2, .result = .{
        .content = &.{.{ .type = "text", .text = "http://localhost:9582/src/browser/tests/mcp_target_blank.html" }},
    } }, out.written());
}

test "MCP - submitting a target=_blank form follows the new window" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_target_blank.html", &out.writer);
    defer server.deinit();

    const click =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "click",
        \\    "arguments": { "selector": "#fs" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, click);
    try testing.expect(std.mem.find(u8, out.written(), "Opened a new window; tools now act on it. Page url: http://localhost:9582/src/browser/tests/mcp_actions.html?q=1") != null);
}

test "MCP - click follows a window opened by a timer" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_async_popup.html", &out.writer);
    defer server.deinit();

    const click =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "click",
        \\    "arguments": { "selector": "#delayed" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, click);
    try testing.expect(std.mem.find(u8, out.written(), "Opened a new window; tools now act on it. Page url: http://localhost:9582/src/browser/tests/mcp_actions.html") != null);
}

test "MCP - click and press can skip delayed popups while still following synchronous ones" {
    const opened = "Opened a new window; tools now act on it. Page url: http://localhost:9582/src/browser/tests/mcp_actions.html";
    // The title proves the handler ran even when we return before its timer fires.
    const scheduled = "title: popup scheduled";
    const cases = .{
        .{ "click", .{ .selector = "#delayed", .waitForPopup = false }, scheduled },
        .{ "click", .{ .selector = "#sync", .waitForPopup = false }, opened },
        .{ "press", .{ .key = "Enter", .selector = "#delayed" }, opened },
        .{ "press", .{ .key = "Enter", .selector = "#delayed", .waitForPopup = false }, scheduled },
    };
    inline for (cases) |case| {
        const name, const args, const expected = case;
        var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
        const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_async_popup.html", &out.writer);
        defer server.deinit();
        const msg = try std.json.Stringify.valueAlloc(testing.arena_allocator, .{
            .jsonrpc = "2.0",
            .id = 1,
            .method = "tools/call",
            .params = .{ .name = name, .arguments = args },
        }, .{});
        try router.handleMessage(server, testing.arena_allocator, msg);
        try testing.expect(std.mem.find(u8, out.written(), expected) != null);
    }
}

test "MCP - click doesn't watch for a popup no timer can open inside the budget" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_async_popup.html", &out.writer);
    defer server.deinit();

    const click =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "click",
        \\    "arguments": { "selector": "#too_late" }
        \\  }
        \\}
    ;
    const started = std.Io.Timestamp.now(lp.io, .boot);
    try router.handleMessage(server, testing.arena_allocator, click);
    try testing.expect(started.untilNow(lp.io, .boot).toMilliseconds() < 500);
    try testing.expect(std.mem.find(u8, out.written(), "Page url: http://localhost:9582/src/browser/tests/mcp_async_popup.html") != null);
}

test "MCP - fill and selectOption settle short timers before returning" {
    const cases = .{
        .{ "fill", .{ .selector = "#async_fill", .value = "hello" }, "title: filled:hello" },
        .{ "selectOption", .{ .selector = "#async_select", .value = "b" }, "title: selected:b" },
        // A timer past the settle budget must not hold fill open.
        .{ "fill", .{ .selector = "#slow_fill", .value = "x" }, "title: selected:b" },
    };
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_async_popup.html", &out.writer);
    defer server.deinit();

    inline for (cases) |case| {
        const name, const args, const expected = case;
        out.clearRetainingCapacity();
        const msg = try std.json.Stringify.valueAlloc(testing.arena_allocator, .{
            .jsonrpc = "2.0",
            .id = 1,
            .method = "tools/call",
            .params = .{ .name = name, .arguments = args },
        }, .{});
        const started = std.Io.Timestamp.now(lp.io, .boot);
        try router.handleMessage(server, testing.arena_allocator, msg);
        try testing.expect(started.untilNow(lp.io, .boot).toMilliseconds() < 500);
        try testing.expect(std.mem.find(u8, out.written(), expected) != null);
    }
}

test "MCP - click follows a window opened after a fetch" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_async_popup.html", &out.writer);
    defer server.deinit();

    const click =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "click",
        \\    "arguments": { "selector": "#fetched" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, click);
    try testing.expect(std.mem.find(u8, out.written(), "Opened a new window; tools now act on it. Page url: http://localhost:9582/src/browser/tests/mcp_actions.html?f=1") != null);
}

test "MCP - click with a late navigation reports the page it landed on" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_async_popup.html", &out.writer);
    defer server.deinit();

    // The navigation commits during the late-popup watch; the result must
    // describe the new page.
    const click =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "click",
        \\    "arguments": { "selector": "#late_nav" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, click);
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":false") != null);
    try testing.expect(std.mem.find(u8, out.written(), "Page url: http://localhost:9582/src/browser/tests/mcp_actions.html") != null);
    try testing.expect(std.mem.find(u8, out.written(), "mcp_async_popup.html") == null);
    try testing.expect(std.mem.find(u8, out.written(), "Opened a new window") == null);
}

test "MCP - popups lists opened windows and follows one" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_async_popup.html", &out.writer);
    defer server.deinit();

    // The click auto-follows the first popup.
    const click =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "click",
        \\    "arguments": { "selector": "#sync" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, click);
    try testing.expect(std.mem.find(u8, out.written(), "Opened a new window; tools now act on it.") != null);

    // A second window.open, from the followed popup: evaluate settles
    // nothing, so the window is only visible through popups.
    out.clearRetainingCapacity();
    const open_second =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 2,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "return window.open('mcp_actions.html?q=2', 'second') != null;" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, open_second);
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":false") != null);

    out.clearRetainingCapacity();
    const list =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 3,
        \\  "method": "tools/call",
        \\  "params": { "name": "popups", "arguments": {} }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, list);
    const Entry = struct { id: u32, url: []const u8, title: ?[]const u8, popup: bool, current: bool };
    const text = try testToolText(testing.arena_allocator, out.written());
    const entries = try std.json.parseFromSliceLeaky([]Entry, testing.arena_allocator, text, .{});
    try testing.expectEqual(@as(usize, 3), entries.len);
    try testing.expect(std.mem.endsWith(u8, entries[0].url, "mcp_async_popup.html"));
    try testing.expectEqual(false, entries[0].popup);
    try testing.expect(std.mem.endsWith(u8, entries[1].url, "mcp_actions.html"));
    try testing.expectEqual(true, entries[1].current);
    try testing.expect(std.mem.endsWith(u8, entries[2].url, "mcp_actions.html?q=2"));
    try testing.expectEqual(false, entries[2].current);
    const second_id = entries[2].id;
    const root_id = entries[0].id;

    out.clearRetainingCapacity();
    const follow = try testing.arena_allocator.print("{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{{\"name\":\"popups\",\"arguments\":{{\"follow\":{d}}}}}}}", .{second_id});
    try router.handleMessage(server, testing.arena_allocator, follow);
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":false") != null);

    const get_url =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 5,
        \\  "method": "tools/call",
        \\  "params": { "name": "getUrl", "arguments": {} }
        \\}
    ;
    out.clearRetainingCapacity();
    try router.handleMessage(server, testing.arena_allocator, get_url);
    try testing.expect(std.mem.find(u8, out.written(), "mcp_actions.html?q=2") != null);

    out.clearRetainingCapacity();
    const back = try testing.arena_allocator.print("{{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{{\"name\":\"popups\",\"arguments\":{{\"follow\":{d}}}}}}}", .{root_id});
    try router.handleMessage(server, testing.arena_allocator, back);
    out.clearRetainingCapacity();
    try router.handleMessage(server, testing.arena_allocator, get_url);
    try testing.expect(std.mem.find(u8, out.written(), "mcp_async_popup.html") != null);
}

test "MCP - evaluate: localStorage persists across navigations and is origin-scoped" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();

    // 1. Set a value in localStorage on localhost
    const first =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "localStorage.setItem('foo', 'bar'); localStorage.getItem('foo')" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, first);
    try testing.expectJson(.{ .id = 1, .result = .{
        .content = &.{.{ .type = "text", .text = "bar" }},
    } }, out.written());

    // 2. Navigate to another origin (127.0.0.1)
    out.clearRetainingCapacity();
    const navigate_other =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 2,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "goto",
        \\    "arguments": { "url": "http://127.0.0.1:9582/src/browser/tests/mcp_actions.html" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, navigate_other);

    // 3. Get the value on 127.0.0.1, verify it is null (isolated origin storage)
    out.clearRetainingCapacity();
    const second =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 3,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "localStorage.getItem('foo')" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, second);
    try testing.expectJson(.{ .id = 3, .result = .{
        .content = &.{.{ .type = "text", .text = "null" }},
    } }, out.written());

    // 4. Navigate back to localhost
    out.clearRetainingCapacity();
    const navigate_back =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 4,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "goto",
        \\    "arguments": { "url": "http://localhost:9582/src/browser/tests/mcp_actions.html" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, navigate_back);

    // 5. Get the value on localhost, verify it is still 'bar'
    out.clearRetainingCapacity();
    const third =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 5,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "localStorage.getItem('foo')" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, third);
    try testing.expectJson(.{ .id = 5, .result = .{
        .content = &.{.{ .type = "text", .text = "bar" }},
    } }, out.written());
}

test "MCP - evaluate: save= value is readable via lp.<name> in next evaluate" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const save_msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "JSON.stringify('hello')", "save": "greeting" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, save_msg);

    out.clearRetainingCapacity();
    const read_msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 2,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "lp.greeting" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, read_msg);
    try testing.expectJson(.{ .id = 2, .result = .{
        .content = &.{.{ .type = "text", .text = "hello" }},
    } }, out.written());
}

test "MCP - evaluate: save= a bare string round-trips without JSON.stringify" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const save_msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "return document.title || 'untitled';", "save": "title" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, save_msg);

    out.clearRetainingCapacity();
    const read_msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 2,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "lp.title" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, read_msg);
    try testing.expectJson(.{ .id = 2, .result = .{
        .content = &.{.{ .type = "text", .text = "untitled" }},
    } }, out.written());
}

test "MCP - evaluate: lp.* mutations auto-sync between evaluates" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const first =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "lp.counter = 7; lp.counter" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, first);

    out.clearRetainingCapacity();
    const second =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 2,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "lp.counter + 1" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, second);
    try testing.expectJson(.{ .id = 2, .result = .{
        .content = &.{.{ .type = "text", .text = "8" }},
    } }, out.written());
}

test "MCP - evaluate: lp.* survives navigation" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();

    const set_msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "lp.token = 'abc'" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, set_msg);

    out.clearRetainingCapacity();
    const nav_msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 2,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "goto",
        \\    "arguments": { "url": "http://127.0.0.1:9582/src/browser/tests/mcp_actions.html" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, nav_msg);

    out.clearRetainingCapacity();
    const read_msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 3,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "lp.token" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, read_msg);
    try testing.expectJson(.{ .id = 3, .result = .{
        .content = &.{.{ .type = "text", .text = "abc" }},
    } }, out.written());
}

test "MCP - evaluate: delete lp.<key> removes from bridge store" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const set_msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "lp.tmp = 1" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, set_msg);

    out.clearRetainingCapacity();
    const del_msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 2,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "delete lp.tmp; 0" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, del_msg);

    out.clearRetainingCapacity();
    const check_msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 3,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "typeof lp.tmp" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, check_msg);
    try testing.expectJson(.{ .id = 3, .result = .{
        .content = &.{.{ .type = "text", .text = "undefined" }},
    } }, out.written());
}

test "MCP - extract: save= exposes the result as lp.<name>" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();

    const extract_msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "extract",
        \\    "arguments": {
        \\      "schema": "{\"btn\":\"#btn\"}",
        \\      "save": "page"
        \\    }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, extract_msg);

    out.clearRetainingCapacity();
    const read_msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 2,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "lp.page.btn" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, read_msg);
    try testing.expectJson(.{ .id = 2, .result = .{
        .content = &.{.{ .type = "text", .text = "Click Me" }},
    } }, out.written());
}

test "MCP - evaluate: Promise.resolve return value is awaited" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "Promise.resolve(7)" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);
    try testing.expectJson(.{ .id = 1, .result = .{
        .content = &.{.{ .type = "text", .text = "7" }},
    } }, out.written());
}

test "MCP - evaluate: async IIFE resolves to returned value" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "(async () => { const xs = [1,2,3]; let s = 0; for (const x of xs) s += await Promise.resolve(x); return s; })()" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);
    try testing.expectJson(.{ .id = 1, .result = .{
        .content = &.{.{ .type = "text", .text = "6" }},
    } }, out.written());
}

test "MCP - evaluate: rejected Promise surfaces as is_error" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "(async () => { throw new Error('nope'); })()" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":true") != null);
    try testing.expect(std.mem.find(u8, out.written(), "nope") != null);
}

test "MCP - evaluate: async IIFE without explicit return resolves to empty text" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const msg =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "(async () => { lp.touched = true; })()" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);
    try testing.expectJson(.{ .id = 1, .result = .{
        .content = &.{.{ .type = "text", .text = "" }},
    } }, out.written());
}

test "MCP - evaluate: lp.* mutations inside async IIFE survive to the next evaluate" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const first =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 1,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "(async () => { lp.total = 0; for (const n of [10, 20, 30]) lp.total += await Promise.resolve(n); })()" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, first);

    out.clearRetainingCapacity();
    const second =
        \\{
        \\  "jsonrpc": "2.0",
        \\  "id": 2,
        \\  "method": "tools/call",
        \\  "params": {
        \\    "name": "evaluate",
        \\    "arguments": { "script": "lp.total" }
        \\  }
        \\}
    ;
    try router.handleMessage(server, testing.arena_allocator, second);
    try testing.expectJson(.{ .id = 2, .result = .{
        .content = &.{.{ .type = "text", .text = "60" }},
    } }, out.written());
}

test "MCP - save rejects unsafe path" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const msg =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"save","arguments":{"path":"../escape.js","script":"goto(\"x\");"}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);
    try testing.expect(std.mem.find(u8, out.written(), "must be relative") != null);
}

test "MCP - save without a script answers the guidance and writes nothing" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testing.tmpPath(&tmp, "script.js");

    const msg = try testing.arena_allocator.print(
        \\{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"save","arguments":{{"path":"{s}"}}}}}}
    , .{path});
    try router.handleMessage(server, testing.arena_allocator, msg);
    try testing.expect(std.mem.find(u8, out.written(), "Distill this session") != null);
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":true") == null);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(lp.io, path, .{}));
}

test "MCP - save writes the script to disk" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testing.tmpPath(&tmp, "script.js");

    const msg = try testing.arena_allocator.print(
        \\{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"save","arguments":{{"path":"{s}","script":"const page = new Page();\nawait page.goto(\"https://example.com\");"}}}}}}
    , .{path});
    try router.handleMessage(server, testing.arena_allocator, msg);
    try testing.expect(std.mem.find(u8, out.written(), "saved 2 line") != null);

    const written = try std.Io.Dir.cwd().readFileAlloc(lp.io, path, testing.arena_allocator, .limited(4096));
    try std.testing.expectEqualStrings("const page = new Page();\nawait page.goto(\"https://example.com\");\n", written);
}

test "MCP - run: runs a script that save wrote" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    var server = try Server.init(testing.allocator, testing.test_app, &out.writer);
    defer server.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testing.tmpPath(&tmp, "script.js");

    try router.handleMessage(server, aa, try aa.print(
        \\{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"save","arguments":{{"path":"{s}","script":"const page = new Page();\nawait page.goto('http://localhost:9582/src/browser/tests/mcp_actions.html');\nreturn page.evaluate(\"document.getElementById('btn').textContent\");"}}}}}}
    , .{path}));
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":false") != null);

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa, try aa.print(
        \\{{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{{"name":"run","arguments":{{"path":"{s}"}}}}}}
    , .{path}));
    try testing.expectEqual("Click Me\n", try testToolText(aa, out.written()));

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"run","arguments":{"path":"../script.js"}}}
    );
    try testing.expectEqual(browser_tools.unsafe_path_message, try testToolText(aa, out.written()));

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa, try aa.print(
        \\{{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{{"name":"run","arguments":{{"path":"{s}","script":"return 1;"}}}}}}
    , .{path}));
    try testing.expectJson(.{ .id = 4, .result = .{ .isError = true, ._meta = .{ .@"io.lightpanda/errorCode" = "invalid_params" } } }, out.written());
}

test "MCP - run: a script drives the session and returns its output" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    var server = try Server.init(testing.allocator, testing.test_app, &out.writer);
    defer server.deinit();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"run","arguments":{"script":"const page = new Page();\nawait page.goto('http://localhost:9582/src/browser/tests/mcp_actions.html');\nconsole.log('btn:', await page.evaluate(\"document.getElementById('btn').textContent\"));\nreturn page.extract({ btn: '#btn' });"}}}
    );
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    try testing.expectJson(.{
        .method = "notifications/message",
        .params = .{ .level = "info", .logger = "console", .data = "btn: Click Me" },
    }, lines.next().?);
    try testing.expectJson(.{ .id = 1, .result = .{
        .isError = false,
        .content = &.{.{ .type = "text", .text = "btn: Click Me\n{\"btn\":\"Click Me\"}\n" }},
    } }, lines.next().?);
    try testing.expectEqual("", lines.rest());

    try testing.expectEqual(0, server.active_session.session.pages.items.len);
}

test "MCP - run: logging/setLevel filters console notifications" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    var server = try Server.init(testing.allocator, testing.test_app, &out.writer);
    defer server.deinit();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":1,"method":"logging/setLevel","params":{"level":"verbose"}}
    );
    try testing.expectJson(.{ .id = 1, .@"error" = .{ .code = -32602 } }, out.written());

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":2,"method":"logging/setLevel","params":{"level":"warning"}}
    );
    try testing.expectJson("{\"id\":2,\"result\":{}}", out.written());

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"run","arguments":{"script":"console.log('quiet');\nconsole.error('loud');"}}}
    );
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    try testing.expectJson(.{ .method = "notifications/message", .params = .{ .level = "error", .data = "loud" } }, lines.next().?);
    try testing.expectEqual("quiet\nloud\n", try testToolText(aa, lines.next().?));
}

test "MCP - run: closes the pages it opened, keeps cookies and earlier pages" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    var server = try Server.init(testing.allocator, testing.test_app, &out.writer);
    defer server.deinit();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"goto","arguments":{"url":"http://localhost:9582/src/browser/tests/mcp_actions.html"}}}
    );
    const session = server.active_session.session;
    try testing.expectEqual(1, session.pages.items.len);

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"run","arguments":{"script":"const page = new Page();\nawait page.goto('http://localhost:9582/src/browser/tests/mcp_actions.html');\nawait page.evaluate(\"document.cookie = 'login=1'\");\nthrow new Error('stop');"}}}
    );
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":true") != null);
    try testing.expectEqual(1, session.pages.items.len);

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"run","arguments":{"script":"const page = new Page();\nawait page.goto('http://localhost:9582/src/browser/tests/mcp_actions.html');\nreturn page.evaluate('document.cookie');"}}}
    );
    try testing.expectEqual("login=1\n", try testToolText(aa, out.written()));
    try testing.expectEqual(1, session.pages.items.len);
}

test "MCP - run: closing its pages drops their registry nodes" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    var server = try Server.init(testing.allocator, testing.test_app, &out.writer);
    defer server.deinit();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"run","arguments":{"script":"const page = new Page();\nawait page.goto('http://localhost:9582/src/browser/tests/mcp_actions.html');\nreturn page.waitForSelector({ selector: '#btn' });"}}}
    );
    try testing.expectEqual(0, server.active_session.registry.lookup_by_id.count());

    // A re-goto runs resetFrame over every registry entry.
    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"run","arguments":{"script":"const page = new Page();\nawait page.goto('http://localhost:9582/src/browser/tests/mcp_actions.html');\nawait page.goto('http://localhost:9582/src/browser/tests/mcp_actions.html');\nreturn 'ok';"}}}
    );
    try testing.expectEqual("ok\n", try testToolText(aa, out.written()));
}

test "MCP - run: console output is capped" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    var server = try Server.init(testing.allocator, testing.test_app, &out.writer);
    defer server.deinit();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"run","arguments":{"script":"for (let i = 0; i < 100; i++) console.log('x'.repeat(1000));\nreturn 'done';"}}}
    );
    const text = try testToolText(aa, out.written());
    const note = "\n[console output truncated at 65536 bytes]\ndone\n";
    try testing.expect(std.mem.endsWith(u8, text, note));
    try testing.expectEqual(max_run_console_bytes, text.len - note.len);
}

test "MCP - run: a zero timeout is rejected" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    var server = try Server.init(testing.allocator, testing.test_app, &out.writer);
    defer server.deinit();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"run","arguments":{"timeout":0,"script":"return 1;"}}}
    );
    try testing.expectJson(.{ .id = 1, .result = .{ .isError = true, ._meta = .{ .@"io.lightpanda/errorCode" = "invalid_params" } } }, out.written());
}

test "MCP - run: a script that outlives its timeout is stopped" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    var server = try Server.init(testing.allocator, testing.test_app, &out.writer);
    defer server.deinit();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"run","arguments":{"timeout":200,"script":"console.log('before');\nwhile (true) {}"}}}
    );
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":true") != null);
    try testing.expectEqual("before\nscript timed out after 200 ms\n", try testToolText(aa, out.written()));

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"run","arguments":{"timeout":150,"script":"const page = new Page();\nawait page.goto('http://localhost:9582/src/browser/tests/mcp_actions.html');\nawait page.evaluate('while (true) {}');"}}}
    );
    try testing.expect(std.mem.find(u8, out.written(), "script timed out after 150 ms") != null);
    try testing.expectEqual(0, server.active_session.session.pages.items.len);

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"run","arguments":{"timeout":200,"script":"console.log('before');\nawait null;\nwhile (true) {}"}}}
    );
    try testing.expectEqual("before\nscript timed out after 200 ms\n", try testToolText(aa, out.written()));

    // /xhr/hang replies after 2 s.
    out.clearRetainingCapacity();
    const started = std.Io.Timestamp.now(lp.io, .boot);
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"run","arguments":{"timeout":100,"script":"await new Page().goto('http://localhost:9582/xhr/hang');"}}}
    );
    try testing.expectEqual("script timed out after 100 ms\n", try testToolText(aa, out.written()));
    try testing.expect(started.untilNow(lp.io, .boot).toMilliseconds() < 1500);

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"run","arguments":{"script":"const page = new Page();\nawait page.goto('http://localhost:9582/src/browser/tests/mcp_actions.html');\nreturn page.evaluate(\"document.getElementById('btn').textContent\");"}}}
    );
    try testing.expectEqual("Click Me\n", try testToolText(aa, out.written()));
}

test "MCP - run: an error ends the script and follows its output" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    var server = try Server.init(testing.allocator, testing.test_app, &out.writer);
    defer server.deinit();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"run","arguments":{"script":"console.log('before');\nthrow new Error('boom');\nconsole.log('after');"}}}
    );
    const text = try testToolText(aa, out.written());
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":true") != null);
    try testing.expect(std.mem.startsWith(u8, text, "before\n"));
    try testing.expect(std.mem.find(u8, text, "boom") != null);
    try testing.expect(std.mem.find(u8, text, "after") == null);

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"run","arguments":{"script":"new Page().click('#btn');"}}}
    );
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":true") != null);
    try testing.expect(std.mem.find(u8, out.written(), "call page.goto(url) first") != null);

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"run","arguments":{}}}
    );
    try testing.expectJson(.{ .id = 3, .result = .{ .isError = true, ._meta = .{ .@"io.lightpanda/errorCode" = "invalid_params" } } }, out.written());
}

test "MCP - run: script variables do not carry over between calls" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    var server = try Server.init(testing.allocator, testing.test_app, &out.writer);
    defer server.deinit();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"run","arguments":{"script":"globalThis.seen = 1; return typeof seen;"}}}
    );
    try testing.expectEqual("number\n", try testToolText(aa, out.written()));

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"run","arguments":{"script":"return typeof seen;"}}}
    );
    try testing.expectEqual("undefined\n", try testToolText(aa, out.written()));
}

test "MCP - run: acts on the caller's session only" {
    const aa = testing.arena_allocator;
    var out_a: std.Io.Writer.Allocating = .init(aa);
    var a = try Server.init(testing.allocator, testing.test_app, &out_a.writer);
    defer a.deinit();
    var out_b: std.Io.Writer.Allocating = .init(aa);
    var b = try Server.init(testing.allocator, testing.test_app, &out_b.writer);
    defer b.deinit();

    const set_cookie =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"run","arguments":{"script":"const page = new Page();\nawait page.goto('http://localhost:9582/src/browser/tests/mcp_actions.html');\nawait page.evaluate(\"document.cookie = 'who=a'\");"}}}
    ;
    const read_cookie =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"run","arguments":{"script":"const page = new Page();\nawait page.goto('http://localhost:9582/src/browser/tests/mcp_actions.html');\nreturn (await page.evaluate('document.cookie')) || '(none)';"}}}
    ;
    try router.handleMessage(a, aa, set_cookie);
    try testing.expect(std.mem.find(u8, out_a.written(), "\"isError\":false") != null);

    out_a.clearRetainingCapacity();
    try router.handleMessage(a, aa, read_cookie);
    try testing.expectEqual("who=a\n", try testToolText(aa, out_a.written()));
    try router.handleMessage(b, aa, read_cookie);
    try testing.expectEqual("(none)\n", try testToolText(aa, out_b.written()));
}

test "MCP - tree rejects stale backendNodeId instead of dumping whole document" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const msg =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"tree","arguments":{"backendNodeId":999999}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);
    const written = out.written();
    try testing.expect(std.mem.find(u8, written, "NodeNotFound") != null);
}

test "MCP - tree treats zero-filled backendNodeId as omitted" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();

    const msg =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"tree","arguments":{"backendNodeId":0,"maxDepth":3}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);
    const written = out.written();
    try testing.expect(std.mem.find(u8, written, "NodeNotFound") == null);
    try testing.expect(std.mem.find(u8, written, "\"isError\":true") == null);
}

test "MCP - tree delta answers against the session's last full tree" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();

    const msg =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"tree","arguments":{"delta":true}}}
    ;
    try router.handleMessage(server, aa, msg);
    try testing.expect(std.mem.startsWith(u8, try testToolText(aa, out.written()), "[full tree]\n"));
    out.clearRetainingCapacity();
    try router.handleMessage(server, aa, msg);
    try testing.expectEqual("[unchanged since the last full tree]\n", try testToolText(aa, out.written()));
}

test "MCP - stale backendNodeId surfaces recovery guidance" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();

    const msg =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"tree","arguments":{"backendNodeId":999999}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);
    const written = out.written();
    try testing.expect(std.mem.find(u8, written, "NodeNotFound") != null);
    try testing.expect(std.mem.find(u8, written, "omit backendNodeId") != null);
}

test "MCP - actions reject a stale backendNodeId pointing at a detached node" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();
    server.active_session.enterIsolate();
    defer server.active_session.exitIsolate();

    const frame = server.active_session.session.currentFrame().?;
    const inp = frame.document.getElementById("inp").?.asNode();
    const inp_id = (try server.active_session.registry.register(inp)).id;
    var id_buf: [12]u8 = undefined;
    const inp_id_str = std.mem.print(&id_buf, "{d}", .{inp_id}) catch unreachable;

    // Sanity: the fresh id fills the live input.
    const fill_by_id = try std.mem.concat(aa, u8, &.{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"fill\",\"arguments\":{\"backendNodeId\":", inp_id_str, ",\"value\":\"first\"}}}",
    });
    try router.handleMessage(server, aa, fill_by_id);
    try testing.expect(std.mem.find(u8, out.written(), "Filled element") != null);
    out.clearRetainingCapacity();

    // Simulate a re-render: replace the input with a fresh clone — same
    // markup and selector, new node. The old id stays registered but now
    // points at the detached element.
    const rerender =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"evaluate","arguments":{"script":"const i = document.getElementById('inp'); i.replaceWith(i.cloneNode(false));"}}}
    ;
    try router.handleMessage(server, aa, rerender);
    out.clearRetainingCapacity();

    // The stale id must be rejected instead of silently filling the
    // detached node: it resolves but is no longer connected, so it comes
    // back as NodeNotFound with the recovery guidance.
    try router.handleMessage(server, aa, fill_by_id);
    const stale = out.written();
    try testing.expect(std.mem.find(u8, stale, "NodeNotFound") != null);
    try testing.expect(std.mem.find(u8, stale, "\"io.lightpanda/errorCode\":\"node_not_found\"") != null);
    out.clearRetainingCapacity();

    const press_by_id = try std.mem.concat(aa, u8, &.{
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"press\",\"arguments\":{\"key\":\"Enter\",\"backendNodeId\":", inp_id_str, "}}}",
    });
    try router.handleMessage(server, aa, press_by_id);
    try testing.expect(std.mem.find(u8, out.written(), "NodeNotFound") != null);
    out.clearRetainingCapacity();

    // The CSS selector re-resolves the fresh node and fills it.
    const sel_fill =
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"fill","arguments":{"selector":"#inp","value":"second"}}}
    ;
    try router.handleMessage(server, aa, sel_fill);
    try testing.expect(std.mem.find(u8, out.written(), "Filled element") != null);
}

test "MCP - reads still accept a detached backendNodeId" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();
    server.active_session.enterIsolate();
    defer server.active_session.exitIsolate();

    const frame = server.active_session.session.currentFrame().?;
    const btn = frame.document.getElementById("btn").?.asNode();
    const btn_id = (try server.active_session.registry.register(btn)).id;
    var id_buf: [12]u8 = undefined;
    const btn_id_str = std.mem.print(&id_buf, "{d}", .{btn_id}) catch unreachable;

    const detach =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"evaluate","arguments":{"script":"document.getElementById('btn').remove()"}}}
    ;
    try router.handleMessage(server, aa, detach);

    // A disconnected node stays a legitimate read target — it can be out of
    // the document yet still matter (e.g. a tab panel kept for re-attachment),
    // so only actions reject detached ids.
    const tree_msg = try std.mem.concat(aa, u8, &.{
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"tree\",\"arguments\":{\"backendNodeId\":", btn_id_str, "}}}",
    });
    try router.handleMessage(server, aa, tree_msg);
    try testing.expect(std.mem.find(u8, out.written(), "Click Me") != null);
    try testing.expect(std.mem.find(u8, out.written(), "\"error\"") == null);
    out.clearRetainingCapacity();

    const details_msg = try std.mem.concat(aa, u8, &.{
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"nodeDetails\",\"arguments\":{\"backendNodeId\":", btn_id_str, "}}}",
    });
    try router.handleMessage(server, aa, details_msg);
    try testing.expect(std.mem.find(u8, out.written(), "\"error\"") == null);
    out.clearRetainingCapacity();

    for ([_][]const u8{ "markdown", "html" }) |tool| {
        const msg = try std.mem.concat(aa, u8, &.{
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"", tool, "\",\"arguments\":{\"backendNodeId\":", btn_id_str, "}}}",
        });
        try router.handleMessage(server, aa, msg);
        try testing.expect(std.mem.find(u8, out.written(), "Click Me") != null);
        try testing.expect(std.mem.find(u8, out.written(), "\"error\"") == null);
        out.clearRetainingCapacity();
    }
}

test "MCP - PascalCase argument keys from LLMs are normalized to canonical" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();

    const msg =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"fill","arguments":{"Selector":"#inp","Value":"hello"}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);
    const written = out.written();
    try testing.expect(std.mem.find(u8, written, "\"isError\":true") == null);
    try testing.expect(std.mem.find(u8, written, "InvalidParams") == null);
}

test "MCP - Actions: click, fill, scroll, hover, press, selectOption, setChecked" {
    const aa = testing.arena_allocator;

    var out: std.Io.Writer.Allocating = .init(aa);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();
    // Poking the page directly (node registration, JS) needs its isolate
    // entered, as a tool dispatch would.
    server.active_session.enterIsolate();
    defer server.active_session.exitIsolate();

    const frame = server.active_session.session.currentFrame().?;

    {
        const btn = frame.document.getElementById("btn").?.asNode();
        const btn_id = (try server.active_session.registry.register(btn)).id;
        var btn_id_buf: [12]u8 = undefined;
        const btn_id_str = std.mem.print(&btn_id_buf, "{d}", .{btn_id}) catch unreachable;
        const click_msg = try std.mem.concat(aa, u8, &.{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"click\",\"arguments\":{\"backendNodeId\":", btn_id_str, "}}}" });
        try router.handleMessage(server, aa, click_msg);
        try testing.expect(std.mem.find(u8, out.written(), "Clicked element") != null);
        try testing.expect(std.mem.find(u8, out.written(), "Page url: http://localhost:9582/src/browser/tests/mcp_actions.html") != null);
        out.clearRetainingCapacity();
    }

    for ([_][]const u8{ "#btnPreventDefault", "#btnDisabled", "#focusTarget", "#plain" }) |selector| {
        const msg = try aa.print("{{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{{\"name\":\"click\",\"arguments\":{{\"selector\":\"{s}\"}}}}}}", .{selector});
        try router.handleMessage(server, aa, msg);
        try testing.expect(std.mem.find(u8, out.written(), "Clicked element") != null);
        out.clearRetainingCapacity();
    }

    {
        const inp = frame.document.getElementById("inp").?.asNode();
        const inp_id = (try server.active_session.registry.register(inp)).id;
        var inp_id_buf: [12]u8 = undefined;
        const inp_id_str = std.mem.print(&inp_id_buf, "{d}", .{inp_id}) catch unreachable;
        const fill_msg = try std.mem.concat(aa, u8, &.{ "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"fill\",\"arguments\":{\"backendNodeId\":", inp_id_str, ",\"value\":\"hello\"}}}" });
        try router.handleMessage(server, aa, fill_msg);
        try testing.expect(std.mem.find(u8, out.written(), "Filled element") != null);
        try testing.expect(std.mem.find(u8, out.written(), "with \\\"hello\\\"") != null);
        out.clearRetainingCapacity();
    }

    {
        const sel = frame.document.getElementById("sel").?.asNode();
        const sel_id = (try server.active_session.registry.register(sel)).id;
        var sel_id_buf: [12]u8 = undefined;
        const sel_id_str = std.mem.print(&sel_id_buf, "{d}", .{sel_id}) catch unreachable;
        const fill_sel_msg = try std.mem.concat(aa, u8, &.{ "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"fill\",\"arguments\":{\"backendNodeId\":", sel_id_str, ",\"value\":\"opt2\"}}}" });
        try router.handleMessage(server, aa, fill_sel_msg);
        try testing.expect(std.mem.find(u8, out.written(), "Filled element") != null);
        try testing.expect(std.mem.find(u8, out.written(), "with \\\"opt2\\\"") != null);
        out.clearRetainingCapacity();
    }

    // A scroll container, and a node with no scroll-container ancestor, are
    // scrolled themselves. The plain one has nothing to scroll: it stays at 0.
    const scrollbox = frame.document.getElementById("scrollbox").?.asNode();
    const scrollbox_id = (try server.active_session.registry.register(scrollbox)).id;
    const plain = frame.document.getElementById("plain").?.asNode();
    const plain_id = (try server.active_session.registry.register(plain)).id;
    for ([_]struct { id: lp.NodeRegistry.Id, y: i32, lands: i32 }{ .{ .id = scrollbox_id, .y = 50, .lands = 50 }, .{ .id = plain_id, .y = 7, .lands = 0 } }) |c| {
        const msg = try aa.print("{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{{\"name\":\"scroll\",\"arguments\":{{\"backendNodeId\":{d},\"y\":{d}}}}}}}", .{ c.id, c.y });
        try router.handleMessage(server, aa, msg);
        const expected = try aa.print("Scrolled element (backendNodeId: {d}) to x: 0, y: {d}", .{ c.id, c.lands });
        try testing.expect(std.mem.find(u8, out.written(), expected) != null);
        out.clearRetainingCapacity();
    }

    // A leaf inside a scroll container scrolls the container, not the leaf.
    {
        const leaf = frame.document.getElementById("innerleaf").?.asNode();
        const leaf_id = (try server.active_session.registry.register(leaf)).id;
        const outer = frame.document.getElementById("outerscroll").?.asNode();
        const outer_id = (try server.active_session.registry.register(outer)).id;
        const msg = try aa.print("{{\"jsonrpc\":\"2.0\",\"id\":40,\"method\":\"tools/call\",\"params\":{{\"name\":\"scroll\",\"arguments\":{{\"backendNodeId\":{d},\"y\":30}}}}}}", .{leaf_id});
        try router.handleMessage(server, aa, msg);
        const expected = try aa.print("Scrolled scroll container (backendNodeId: {d}) of element (backendNodeId: {d}) to x: 0, y: 30", .{ outer_id, leaf_id });
        try testing.expect(std.mem.find(u8, out.written(), expected) != null);
        out.clearRetainingCapacity();
    }

    // A selector targets the element as a backendNodeId does.
    {
        const outer = frame.document.getElementById("outerscroll").?.asNode();
        const outer_id = (try server.active_session.registry.register(outer)).id;
        try router.handleMessage(server, aa,
            \\{"jsonrpc":"2.0","id":41,"method":"tools/call","params":{"name":"scroll","arguments":{"selector":"#innerleaf","y":30}}}
        );
        const expected = try aa.print("Scrolled scroll container (backendNodeId: {d}) of element (selector: #innerleaf) to x: 0, y: 30", .{outer_id});
        try testing.expect(std.mem.find(u8, out.written(), expected) != null);
        out.clearRetainingCapacity();
    }

    // The container may be declared in a stylesheet rather than inline.
    {
        const leaf = frame.document.getElementById("sheetleaf").?.asNode();
        const leaf_id = (try server.active_session.registry.register(leaf)).id;
        const outer = frame.document.getElementById("sheetscroll").?.asNode();
        const outer_id = (try server.active_session.registry.register(outer)).id;
        const msg = try aa.print("{{\"jsonrpc\":\"2.0\",\"id\":44,\"method\":\"tools/call\",\"params\":{{\"name\":\"scroll\",\"arguments\":{{\"backendNodeId\":{d},\"y\":30}}}}}}", .{leaf_id});
        try router.handleMessage(server, aa, msg);
        const expected = try aa.print("Scrolled scroll container (backendNodeId: {d}) of element (backendNodeId: {d}) to x: 0, y: 30", .{ outer_id, leaf_id });
        try testing.expect(std.mem.find(u8, out.written(), expected) != null);
        out.clearRetainingCapacity();
    }

    // Without a node the window scrolls; an omitted axis keeps its offset.
    {
        try router.handleMessage(server, aa,
            \\{"jsonrpc":"2.0","id":42,"method":"tools/call","params":{"name":"scroll","arguments":{"y":20}}}
        );
        try testing.expect(std.mem.find(u8, out.written(), "Scrolled window to x: 0, y: 20") != null);
        out.clearRetainingCapacity();
        try router.handleMessage(server, aa,
            \\{"jsonrpc":"2.0","id":43,"method":"tools/call","params":{"name":"scroll","arguments":{"x":5}}}
        );
        try testing.expect(std.mem.find(u8, out.written(), "Scrolled window to x: 5, y: 20") != null);
        out.clearRetainingCapacity();
    }

    {
        const el = frame.document.getElementById("hoverTarget").?.asNode();
        const el_id = (try server.active_session.registry.register(el)).id;
        var id_buf: [12]u8 = undefined;
        const id_str = std.mem.print(&id_buf, "{d}", .{el_id}) catch unreachable;
        const msg = try std.mem.concat(aa, u8, &.{ "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"hover\",\"arguments\":{\"backendNodeId\":", id_str, "}}}" });
        try router.handleMessage(server, aa, msg);
        try testing.expect(std.mem.find(u8, out.written(), "Hovered element") != null);
        out.clearRetainingCapacity();
    }

    {
        const el = frame.document.getElementById("keyTarget").?.asNode();
        const el_id = (try server.active_session.registry.register(el)).id;
        var id_buf: [12]u8 = undefined;
        const id_str = std.mem.print(&id_buf, "{d}", .{el_id}) catch unreachable;
        const msg = try std.mem.concat(aa, u8, &.{ "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"press\",\"arguments\":{\"key\":\"Enter\",\"backendNodeId\":", id_str, "}}}" });
        try router.handleMessage(server, aa, msg);
        try testing.expect(std.mem.find(u8, out.written(), "Pressed key") != null);
        out.clearRetainingCapacity();
    }

    {
        const el = frame.document.getElementById("sel2").?.asNode();
        const el_id = (try server.active_session.registry.register(el)).id;
        var id_buf: [12]u8 = undefined;
        const id_str = std.mem.print(&id_buf, "{d}", .{el_id}) catch unreachable;
        const msg = try std.mem.concat(aa, u8, &.{ "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"selectOption\",\"arguments\":{\"backendNodeId\":", id_str, ",\"value\":\"b\"}}}" });
        try router.handleMessage(server, aa, msg);
        try testing.expect(std.mem.find(u8, out.written(), "Selected option") != null);
        out.clearRetainingCapacity();
    }

    {
        const el = frame.document.getElementById("chk").?.asNode();
        const el_id = (try server.active_session.registry.register(el)).id;
        var id_buf: [12]u8 = undefined;
        const id_str = std.mem.print(&id_buf, "{d}", .{el_id}) catch unreachable;
        const msg = try std.mem.concat(aa, u8, &.{ "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"setChecked\",\"arguments\":{\"backendNodeId\":", id_str, ",\"checked\":true}}}" });
        try router.handleMessage(server, aa, msg);
        try testing.expect(std.mem.find(u8, out.written(), "checked") != null);
        out.clearRetainingCapacity();
    }

    {
        const el = frame.document.getElementById("rad").?.asNode();
        const el_id = (try server.active_session.registry.register(el)).id;
        var id_buf: [12]u8 = undefined;
        const id_str = std.mem.print(&id_buf, "{d}", .{el_id}) catch unreachable;
        const msg = try std.mem.concat(aa, u8, &.{ "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"setChecked\",\"arguments\":{\"backendNodeId\":", id_str, ",\"checked\":true}}}" });
        try router.handleMessage(server, aa, msg);
        try testing.expect(std.mem.find(u8, out.written(), "checked") != null);
        out.clearRetainingCapacity();
    }

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    // Scroll events are scheduled, not fired inline with the tool.
    var runner = server.active_session.session.runner(.{});
    try runner.waitForScript(frame._frame_id, "window.scrolled === true && window.outerScrolled === true", 1000);

    const result = try ls.local.exec(
        \\ JSON.stringify(window.seq) === JSON.stringify([
        \\   'pointerdown:0:1:0:mouse:true', 'mousedown:0:1:1::true',
        \\   'pointerup:0:0:0:mouse:true', 'mouseup:0:0:1::true', 'click:0:0:1:mouse:true'
        \\ ]) &&
        \\ JSON.stringify(window.seqPrevented) === JSON.stringify(['pointerdown', 'pointerup', 'click']) &&
        \\ JSON.stringify(window.disabledEvents) === JSON.stringify(['pointerdown', 'pointerup']) &&
        \\ window.focusTargetFocused === true && window.plainBlurred === true &&
        \\ window.clicked === true && window.inputVal === 'hello' &&
        \\ window.changed === true && window.selChanged === 'opt2' &&
        \\ document.getElementById('outerscroll').scrollTop === 30 &&
        \\ document.getElementById('innerleaf').scrollTop === 0 &&
        \\ document.getElementById('sheetscroll').scrollTop === 30 &&
        \\ document.getElementById('plain').scrollTop === 0 &&
        \\ window.scrollX === 5 && window.scrollY === 20 &&
        \\ window.hovered === true &&
        \\ window.keyPressed === 'Enter' && window.keyCode === 'Enter' && window.keyReleased === 'Enter' &&
        \\ window.sel2Changed === 'b' &&
        \\ window.chkClicked === true && window.chkChanged === true &&
        \\ window.radClicked === true && window.radChanged === true
    , null);

    try testing.expect(result.isTrue());
}

// Regression for the segfault Karl hit on PR #2520: clicking a link via
// `backendNodeId` queued a navigation, `finalizeAction` swapped pages but
// left the registry intact, and a second click on the same id dereferenced
// a freed DOMNode.
test "MCP - click that navigates clears node registry" {
    const aa = testing.arena_allocator;

    var out: std.Io.Writer.Allocating = .init(aa);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_nav.html", &out.writer);
    defer server.deinit();
    // Poking the page directly (node registration, JS) needs its isolate
    // entered, as a tool dispatch would.
    server.active_session.enterIsolate();
    defer server.active_session.exitIsolate();

    const before_frame = server.active_session.session.currentFrame().?;
    const link = before_frame.document.getElementById("navlink").?.asNode();
    const link_id = (try server.active_session.registry.register(link)).id;
    try testing.expect(server.active_session.registry.lookup_by_id.contains(link_id));

    var id_buf: [12]u8 = undefined;
    const id_str = std.mem.print(&id_buf, "{d}", .{link_id}) catch unreachable;
    const click_msg = try std.mem.concat(aa, u8, &.{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"click\",\"arguments\":{\"backendNodeId\":",
        id_str,
        "}}}",
    });
    try router.handleMessage(server, aa, click_msg);

    try testing.expect(server.active_session.session.currentFrame().? != before_frame);
    try testing.expect(!server.active_session.registry.lookup_by_id.contains(link_id));
}

test "MCP - Actions by selector: hover, selectOption, setChecked" {
    const aa = testing.arena_allocator;

    var out: std.Io.Writer.Allocating = .init(aa);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();
    // Poking the page directly (node registration, JS) needs its isolate
    // entered, as a tool dispatch would.
    server.active_session.enterIsolate();
    defer server.active_session.exitIsolate();

    // Single-page test: reach straight into the live page.
    const page = server.active_session.session.pages.items[0];

    {
        const msg =
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"hover","arguments":{"selector":"#hoverTarget"}}}
        ;
        try router.handleMessage(server, aa, msg);
        try testing.expect(std.mem.find(u8, out.written(), "Hovered element") != null);
        try testing.expect(std.mem.find(u8, out.written(), "selector: #hoverTarget") != null);
        out.clearRetainingCapacity();
    }

    {
        const msg =
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"selectOption","arguments":{"selector":"#sel2","value":"c"}}}
        ;
        try router.handleMessage(server, aa, msg);
        try testing.expect(std.mem.find(u8, out.written(), "Selected option") != null);
        try testing.expect(std.mem.find(u8, out.written(), "selector: #sel2") != null);
        out.clearRetainingCapacity();
    }

    {
        const msg =
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"setChecked","arguments":{"selector":"#chk","checked":true}}}
        ;
        try router.handleMessage(server, aa, msg);
        try testing.expect(std.mem.find(u8, out.written(), "checked") != null);
        try testing.expect(std.mem.find(u8, out.written(), "selector: #chk") != null);
        out.clearRetainingCapacity();
    }

    {
        const msg =
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"setChecked","arguments":{"selector":"#rad","checked":true}}}
        ;
        try router.handleMessage(server, aa, msg);
        try testing.expect(std.mem.find(u8, out.written(), "checked") != null);
        try testing.expect(std.mem.find(u8, out.written(), "selector: #rad") != null);
        out.clearRetainingCapacity();
    }

    const fills = [_]struct { []const u8, []const u8, bool }{
        .{ "#fillPre", "new", true },
        .{ "#fillCancel", "new", false },
        .{ "#fillRo", "new", false },
        .{ "#fillDate", "2024-05-06", true },
    };
    for (fills) |f| {
        const selector, const value, const ok = f;
        try router.handleMessage(server, aa, try aa.print(
            \\{{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{{"name":"fill","arguments":{{"selector":"{s}","value":"{s}"}}}}}}
        , .{ selector, value }));
        try testing.expectEqual(ok, std.mem.find(u8, out.written(), "Filled element") != null);
        out.clearRetainingCapacity();
    }

    var ls: js.Local.Scope = undefined;
    page.frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    const result = try ls.local.exec(
        \\ window.hovered === true &&
        \\ window.sel2Changed === 'c' &&
        \\ document.getElementById('fillPre').value === 'new' &&
        \\ fillLog.join(' ') === 'beforeinput:insertText input:insertText change' &&
        \\ document.getElementById('fillCancel').value === '' &&
        \\ document.getElementById('fillRo').value === 'ro' &&
        \\ document.getElementById('fillDate').value === '2024-05-06' &&
        \\ window.chkClicked === true && window.chkChanged === true &&
        \\ window.radClicked === true && window.radChanged === true
    , null);

    try testing.expect(result.isTrue());
}

test "MCP - hover moves the pointer between elements" {
    const aa = testing.arena_allocator;

    var out: std.Io.Writer.Allocating = .init(aa);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();
    server.active_session.enterIsolate();
    defer server.active_session.exitIsolate();

    const page = server.active_session.session.pages.items[0];

    var ls: js.Local.Scope = undefined;
    page.frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    _ = try ls.local.exec(
        \\ window.hoverLog = [];
        \\ for (const t of ['mouseover', 'mouseenter', 'mouseout', 'mouseleave', 'mousemove']) {
        \\   document.addEventListener(t, (e) => window.hoverLog.push(t + ':' + (e.target.id || e.target.localName)), true);
        \\ }
    , null);

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"hover","arguments":{"selector":"#hoverTarget"}}}
    );
    _ = try ls.local.exec("window.hoverLog.push('|')", null);
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hover","arguments":{"selector":"#keyTarget"}}}
    );

    // The second hover leaves the first target, and <body>, their common
    // ancestor, is neither left nor re-entered.
    const result = try ls.local.exec(
        \\ window.hoverLog.join(' ') === [
        \\   'mouseover:hoverTarget', 'mouseenter:html', 'mouseenter:body', 'mouseenter:hoverTarget', 'mousemove:hoverTarget', '|',
        \\   'mouseout:hoverTarget', 'mouseleave:hoverTarget', 'mouseover:keyTarget', 'mouseenter:keyTarget', 'mousemove:keyTarget',
        \\ ].join(' ')
    , null);
    try testing.expect(result.isTrue());
}

test "MCP - click and hover accept a text node's backendNodeId and reject document/comment nodes" {
    const aa = testing.arena_allocator;

    var out: std.Io.Writer.Allocating = .init(aa);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();

    const ids = blk: {
        server.active_session.enterIsolate();
        defer server.active_session.exitIsolate();
        const doc = server.active_session.session.pages.items[0].frame.document;
        const registry = &server.active_session.registry;
        const btn_text = doc.getElementById("btn").?.asNode().firstChild().?;
        const hover_text = doc.getElementById("hoverTarget").?.asNode().firstChild().?;
        const disabled_text = doc.getElementById("btnDisabled").?.asNode().firstChild().?;
        const comment = try doc.createComment("not clickable");
        _ = try doc.getBody().?.asNode().appendChild(comment, &server.active_session.session.pages.items[0].frame);
        break :blk .{
            .btn_text = (try registry.register(btn_text)).id,
            .hover_text = (try registry.register(hover_text)).id,
            .disabled_text = (try registry.register(disabled_text)).id,
            .comment = (try registry.register(comment)).id,
            .document = (try registry.register(doc.asNode())).id,
        };
    };

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa, try std.fmt.allocPrint(aa,
        \\{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"click","arguments":{{"backendNodeId":{d}}}}}}}
    , .{ids.btn_text}));
    try testing.expect(std.mem.find(u8, out.written(), "Clicked element") != null);

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa, try std.fmt.allocPrint(aa,
        \\{{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{{"name":"hover","arguments":{{"backendNodeId":{d}}}}}}}
    , .{ids.hover_text}));
    try testing.expect(std.mem.find(u8, out.written(), "Hovered element") != null);

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa, try std.fmt.allocPrint(aa,
        \\{{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{{"name":"click","arguments":{{"backendNodeId":{d}}}}}}}
    , .{ids.disabled_text}));
    try testing.expect(std.mem.find(u8, out.written(), "it is disabled") != null);

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa, try std.fmt.allocPrint(aa,
        \\{{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{{"name":"click","arguments":{{"backendNodeId":{d}}}}}}}
    , .{ids.comment}));
    try expectToolError(out.written(), 4, error.InvalidNodeType);

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa, try std.fmt.allocPrint(aa,
        \\{{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{{"name":"hover","arguments":{{"backendNodeId":{d}}}}}}}
    , .{ids.document}));
    try expectToolError(out.written(), 5, error.InvalidNodeType);

    server.active_session.enterIsolate();
    defer server.active_session.exitIsolate();
    const page = server.active_session.session.pages.items[0];
    var ls: js.Local.Scope = undefined;
    page.frame.js.localScope(&ls);
    defer ls.deinit();
    var try_catch: js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();
    const result = try ls.local.exec("window.clicked === true && window.hovered === true", null);
    try testing.expect(result.isTrue());
}

test "MCP - recovers JS execution after watchdog termination" {
    testing.expectLog(&.{.watchdog});
    const aa = testing.arena_allocator;

    var out: std.Io.Writer.Allocating = .init(aa);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const Hook = struct {
        env: *lp.js.Env,
        fn onConsole(ctx: *anyopaque, _: *const lp.Notification.ConsoleMessage) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.env.requestTerminateForStall(31_000);
        }
    };
    var hook: Hook = .{ .env = &server.active_session.browser.env };
    try server.active_session.session.notification.register(.console_message, &hook, Hook.onConsole);
    defer server.active_session.session.notification.unregister(.console_message, &hook);

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"evaluate","arguments":{"script":"console.log('stall'); for (;;) {}"}}}
    );
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":true") != null);
    try testing.expect(std.mem.find(u8, out.written(), "watchdog") != null);

    // Unregister before loading the next page so recovery is tested cleanly.
    server.active_session.session.notification.unregister(.console_message, &hook);

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"markdown","arguments":{"url":"data:text/html,<h1>Tent</h1><p id=price>Loading the price...</p><script>price.textContent = 'Price: 42 EUR'</script>"}}}
    );
    try testing.expect(std.mem.find(u8, out.written(), "Price: 42 EUR") != null);

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"evaluate","arguments":{"script":"price.textContent"}}}
    );
    try testing.expectEqual("Price: 42 EUR", try testToolText(aa, out.written()));
}

test "MCP - does not reset isolate after JS heap limit termination" {
    const aa = testing.arena_allocator;

    var out: std.Io.Writer.Allocating = .init(aa);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const env = &server.active_session.browser.env;
    env.heap_limit_reached.store(true, .release);
    env.requestTerminate();
    defer {
        env.heap_limit_reached.store(false, .release);
        env.cancelTerminate();
    }

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"evaluate","arguments":{"script":"1 + 1"}}}
    );
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":true") != null);
    try testing.expect(std.mem.find(u8, out.written(), "JS heap limit") != null);
    try testing.expect(env.terminatePending());
    try testing.expect(env.heapLimitReached());

    // Subsequent calls stay stopped instead of clearing and risking a crash.
    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"evaluate","arguments":{"script":"1 + 1"}}}
    );
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":true") != null);
    try testing.expect(std.mem.find(u8, out.written(), "JS heap limit") != null);
    try testing.expect(env.terminatePending());
}

test "MCP - findElement" {
    const aa = testing.arena_allocator;

    var out: std.Io.Writer.Allocating = .init(aa);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"findElement","arguments":{"role":"button"}}}
    );
    try testing.expectJson(.{
        .{ .name = "Click Me", .listeners = &.{ "click", "pointerdown", "mousedown", "pointerup", "mouseup" } },
        .{ .name = "Prevent Default" },
        .{ .name = "Chord" },
        .{ .name = "Disabled", .disabled = true },
    }, try testToolText(aa, out.written()));
    out.clearRetainingCapacity();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"findElement","arguments":{"name":"click"}}}
    );
    try testing.expectJson(.{.{ .name = "Click Me", .id = "btn" }}, try testToolText(aa, out.written()));
    out.clearRetainingCapacity();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"findElement","arguments":{"role":"slider"}}}
    );
    try testing.expectEqual("[]", try testToolText(aa, out.written()));
    out.clearRetainingCapacity();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"findElement","arguments":{}}}
    );
    try expectToolError(out.written(), 4, error.InvalidParams);
    out.clearRetainingCapacity();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"findElement","arguments":{"name":"/^PREVENT.*default$/i"}}}
    );
    try testing.expectJson(.{.{ .name = "Prevent Default", .id = "btnPreventDefault" }}, try testToolText(aa, out.written()));
    out.clearRetainingCapacity();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"findElement","arguments":{"name":"/(/"}}}
    );
    try testing.expectJson(.{ .id = 6, .result = .{
        .isError = true,
        .content = &.{.{ .text = "findElement: invalid name regex '(': missing closing parenthesis at offset 1" }},
    } }, out.written());
    out.clearRetainingCapacity();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"findElement","arguments":{"name":"/prevent/g"}}}
    );
    try testing.expectJson(.{ .id = 7, .result = .{
        .isError = true,
        .content = &.{.{ .text = "findElement: unsupported regex flag 'g' in '/prevent/g'" }},
    } }, out.written());
}

test "MCP - waitForSelector: existing element" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage(
        "http://localhost:9582/src/browser/tests/mcp_wait_for_selector.html",
        &out.writer,
    );
    defer server.deinit();

    // waitForSelector on an element that already exists returns immediately
    const msg =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"waitForSelector","arguments":{"selector":"#existing","timeout":2000}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);

    try testing.expectJson(.{ .id = 1, .result = .{ .content = &.{.{ .type = "text" }} } }, out.written());
}

test "MCP - waitForSelector: delayed element" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage(
        "http://localhost:9582/src/browser/tests/mcp_wait_for_selector.html",
        &out.writer,
    );
    defer server.deinit();

    // waitForSelector on an element added after 200ms via setTimeout
    const msg =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"waitForSelector","arguments":{"selector":"#delayed","timeout":5000}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);

    try testing.expectJson(.{ .id = 1, .result = .{ .content = &.{.{ .type = "text" }} } }, out.written());
}

test "MCP - waitForSelector: timeout" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage(
        "http://localhost:9582/src/browser/tests/mcp_wait_for_selector.html",
        &out.writer,
    );
    defer server.deinit();

    // Missing element after the timeout surfaces as NodeNotFound, matching
    // the error /hover, /click, etc. produce when their selector misses.
    const msg =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"waitForSelector","arguments":{"selector":"#nonexistent","timeout":20}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);
    try expectToolError(out.written(), 1, error.NodeNotFound);
}

test "MCP - markdown: full page, selector scope, maxBytes truncation" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();

    const full =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"markdown"}}
    ;
    try router.handleMessage(server, testing.arena_allocator, full);
    try testing.expect(std.mem.find(u8, out.written(), "Click Me") != null);
    try testing.expect(std.mem.find(u8, out.written(), "Hover Me") != null);

    out.clearRetainingCapacity();
    const scoped =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"markdown","arguments":{"selector":"#hoverTarget"}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, scoped);
    try testing.expect(std.mem.find(u8, out.written(), "Hover Me") != null);
    try testing.expect(std.mem.find(u8, out.written(), "Click Me") == null);

    out.clearRetainingCapacity();
    const capped =
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"markdown","arguments":{"maxBytes":4}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, capped);
    try testing.expect(std.mem.find(u8, out.written(), "[truncated]") != null);
}

test "MCP - html: full document, selector subtree, backendNodeId subtree" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_press_form.html", &out.writer);
    defer server.deinit();

    // No args → full document (doctype + form + input).
    const full =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"html"}}
    ;
    try router.handleMessage(server, testing.arena_allocator, full);
    try testing.expect(std.mem.find(u8, out.written(), "<!DOCTYPE html>") != null);
    try testing.expect(std.mem.find(u8, out.written(), "<form id=\\\"f\\\"") != null);
    try testing.expect(std.mem.find(u8, out.written(), "<input id=\\\"q\\\"") != null);

    // selector → just that element's outerHTML, no doctype.
    out.clearRetainingCapacity();
    const sel =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"html","arguments":{"selector":"#q"}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, sel);
    try testing.expect(std.mem.find(u8, out.written(), "<!DOCTYPE html>") == null);
    try testing.expect(std.mem.find(u8, out.written(), "<input id=\\\"q\\\"") != null);
    try testing.expect(std.mem.find(u8, out.written(), "<form") == null);
}

test "MCP - html: maxBytes truncation and strip" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/dump.html", &out.writer);
    defer server.deinit();

    const full =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"html"}}
    ;
    try router.handleMessage(server, testing.arena_allocator, full);
    try testing.expect(std.mem.find(u8, out.written(), "<script>") != null);
    try testing.expect(std.mem.find(u8, out.written(), "<style>") != null);
    try testing.expect(std.mem.find(u8, out.written(), "[truncated]") == null);

    out.clearRetainingCapacity();
    const stripped =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"html","arguments":{"strip":{"js":true,"css":true}}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, stripped);
    try testing.expect(std.mem.find(u8, out.written(), "<script>") == null);
    try testing.expect(std.mem.find(u8, out.written(), "<style>") == null);
    try testing.expect(std.mem.find(u8, out.written(), "<h1>Title</h1>") != null);

    out.clearRetainingCapacity();
    const capped =
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"html","arguments":{"maxBytes":20}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, capped);
    try testing.expect(std.mem.find(u8, out.written(), "<!DOCTYPE html>") != null);
    try testing.expect(std.mem.find(u8, out.written(), "<h1>") == null);
    try testing.expect(std.mem.find(u8, out.written(), "[truncated]") != null);
}

test "MCP - screenshot: inline image, file, unsafe path" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_actions.html", &out.writer);
    defer server.deinit();

    const inline_call =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"screenshot"}}
    ;
    try router.handleMessage(server, testing.arena_allocator, inline_call);
    try testing.expect(std.mem.find(u8, out.written(), "\"type\":\"image\"") != null);
    try testing.expect(std.mem.find(u8, out.written(), "\"mimeType\":\"image/png\"") != null);
    // base64 of the PNG signature
    try testing.expect(std.mem.find(u8, out.written(), "\"data\":\"iVBORw0KGgo") != null);
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":false") != null);
    // Inline images are narrowed to the model-facing limit.
    try testing.expect(std.mem.find(u8, out.written(), "PNG, 1280x") != null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testing.tmpPath(&tmp, "screenshot.png");

    out.clearRetainingCapacity();
    const to_file = try testing.arena_allocator.print("{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{{\"name\":\"screenshot\",\"arguments\":{{\"path\":\"{s}\",\"selector\":\"#hoverTarget\"}}}}}}", .{path});
    try router.handleMessage(server, testing.arena_allocator, to_file);
    try testing.expect(std.mem.find(u8, out.written(), "Saved 1920x") != null);
    try testing.expect(std.mem.find(u8, out.written(), "\"type\":\"image\"") == null);
    const png = try std.Io.Dir.cwd().readFileAlloc(lp.io, path, testing.arena_allocator, .limited(1024 * 1024));
    try testing.expect(std.mem.startsWith(u8, png, "\x89PNG\r\n\x1a\n"));

    out.clearRetainingCapacity();
    const unsafe =
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"screenshot","arguments":{"path":"../escape.png"}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, unsafe);
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":true") != null);
}

test "MCP - links: dedup, hidden, text fallback, limit" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_links.html", &out.writer);
    defer server.deinit();

    const all =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"links"}}
    ;
    try router.handleMessage(server, testing.arena_allocator, all);
    try testing.expectEqual(2, std.mem.count(u8, out.written(), "href"));
    try testing.expect(std.mem.find(u8, out.written(), "/second") == null);
    try testing.expect(std.mem.find(u8, out.written(), "Third") != null);

    out.clearRetainingCapacity();
    const limited =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"links","arguments":{"limit":1}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, limited);
    try testing.expectEqual(1, std.mem.count(u8, out.written(), "href"));
    try testing.expect(std.mem.find(u8, out.written(), "/first") != null);
}

test "MCP - waitForScript: truthy returns, falsy times out" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const ok =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"waitForScript","arguments":{"script":"document.readyState === 'complete'","timeout":2000}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, ok);
    try testing.expect(std.mem.find(u8, out.written(), "Script returned truthy") != null);

    out.clearRetainingCapacity();
    const timeout =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"waitForScript","arguments":{"script":"false","timeout":50}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, timeout);
    try testing.expect(std.mem.find(u8, out.written(), "Timeout") != null);
}

test "MCP - detectForms explains a rejected field without triggering validation" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_form_validation.html", &out.writer);
    defer server.deinit();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"detectForms","arguments":{}}}
    );
    const ordinary = try testToolText(aa, out.written());
    try testing.expect(std.mem.find(u8, ordinary, "validationMessage") == null);

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"detectForms","arguments":{"includeValidation":true}}}
    );
    const Field = struct { backendNodeId: u32, validationMessage: ?[]const u8 = null };
    const Form = struct { fields: []Field };
    const forms = try std.json.parseFromSliceLeaky([]Form, aa, try testToolText(aa, out.written()), .{ .ignore_unknown_fields = true });
    try testing.expectEqual(1, forms.len);
    const fields = forms[0].fields;
    try testing.expectEqual(6, fields.len);
    try testing.expectEqual("Outside delivery area", fields[0].validationMessage.?);
    try testing.expectEqual("Please enter a valid value.", fields[1].validationMessage.?);
    try testing.expectEqual("Please enter a value that matches the step.", fields[2].validationMessage.?);
    try testing.expectEqual(null, fields[3].validationMessage);
    try testing.expectEqual("Please select an item in the list.", fields[4].validationMessage.?);
    try testing.expectEqual("Please fill out this field.", fields[5].validationMessage.?);
    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"evaluate","arguments":{"script":"window.invalidEvents"}}}
    );
    try testing.expectEqual("0", try testToolText(aa, out.written()));
}

test "MCP - detectForms maxBytes keeps valid JSON, sets truncated meta, and preserves structuredContent" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_form_validation.html", &out.writer);
    defer server.deinit();

    out.clearRetainingCapacity();
    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"detectForms","arguments":{"maxBytes":150}}}
    );
    const Response = struct {
        result: struct {
            content: []const struct { text: []const u8 },
            _meta: struct { @"io.lightpanda/truncated": bool },
        },
    };
    const parsed = try std.json.parseFromSliceLeaky(Response, aa, testLastLine(out.written()), .{ .ignore_unknown_fields = true });
    try testing.expectEqual(2, parsed.result.content.len);
    try testing.expect(parsed.result._meta.@"io.lightpanda/truncated");
    try testing.expect(parsed.result.content[0].text.len <= 150);
    _ = try std.json.parseFromSliceLeaky(std.json.Value, aa, parsed.result.content[0].text, .{});
    try testing.expect(std.mem.find(u8, parsed.result.content[1].text, "[truncated:") != null);

    // sendToolResult preserves structuredContent alongside a truncation notice.
    out.clearRetainingCapacity();
    try sendToolResult(server, .{ .integer = 2 }, .{
        .text = "[]",
        .truncated_note = "[truncated: test]",
        .page_state = .{ .url = "https://example.com/", .httpStatus = 200, .title = "Example" },
    });
    const StructuredResponse = struct {
        result: struct {
            content: []const struct { text: []const u8 },
            structuredContent: browser_tools.PageState,
            _meta: struct { @"io.lightpanda/truncated": bool },
        },
    };
    const structured = try std.json.parseFromSliceLeaky(StructuredResponse, aa, testLastLine(out.written()), .{ .ignore_unknown_fields = true });
    try testing.expectEqual(2, structured.result.content.len);
    try testing.expect(structured.result._meta.@"io.lightpanda/truncated");
    try testing.expectEqual("https://example.com/", structured.result.structuredContent.url);
    try testing.expectEqual(200, structured.result.structuredContent.httpStatus);
    try testing.expectEqual("Example", structured.result.structuredContent.title);
}

test "MCP - press Enter on form input triggers submit (lowercase alias)" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_press_form.html", &out.writer);
    defer server.deinit();

    // Fill the input then press "enter" (lowercase alias) on it. The form's
    // submit handler sets window.submitted and snapshots the input value.
    const fill = try aa.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"fill\",\"arguments\":{\"selector\":\"#q\",\"value\":\"hello\"}}}");
    try router.handleMessage(server, aa, fill);
    out.clearRetainingCapacity();

    const press_msg = try aa.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"press\",\"arguments\":{\"selector\":\"#q\",\"key\":\"enter\"}}}");
    try router.handleMessage(server, aa, press_msg);
    out.clearRetainingCapacity();

    const evaluate_msg = try aa.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"evaluate\",\"arguments\":{\"script\":\"window.submitted === true && window.submittedValue === 'hello'\"}}}");
    try router.handleMessage(server, aa, evaluate_msg);
    try testing.expect(std.mem.find(u8, out.written(), "true") != null);
}

test "MCP - getCookies: defaults to current page, url filter, all flag" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("http://localhost:9582/src/browser/tests/mcp_press_form.htm", &out.writer);
    defer server.deinit();

    try server.active_session.session.cookie_jar.populateFromResponse("http://localhost:9582", "session=abc; Path=/");
    try server.active_session.session.cookie_jar.populateFromResponse("http://other.test/", "tracking=xyz; Path=/");

    const default_msg =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"getCookies"}}
    ;
    try router.handleMessage(server, testing.arena_allocator, default_msg);
    try testing.expect(std.mem.find(u8, out.written(), "abc") != null);
    try testing.expect(std.mem.find(u8, out.written(), "xyz") == null);

    out.clearRetainingCapacity();
    const url_msg =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"getCookies","arguments":{"url":"http://other.test/"}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, url_msg);
    try testing.expect(std.mem.find(u8, out.written(), "xyz") != null);
    try testing.expect(std.mem.find(u8, out.written(), "abc") == null);

    out.clearRetainingCapacity();
    const all_msg =
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"getCookies","arguments":{"all":true}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, all_msg);
    try testing.expect(std.mem.find(u8, out.written(), "abc") != null);
    try testing.expect(std.mem.find(u8, out.written(), "xyz") != null);

    out.clearRetainingCapacity();
    const empty_msg =
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"getCookies","arguments":{"url":"http://nope.test/"}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, empty_msg);
    try testing.expect(std.mem.find(u8, out.written(), "\"text\":\"[]\"") != null);
}

test "MCP - setCookies takes what getCookies returns, with no page loaded" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    var server = try Server.init(testing.allocator, testing.test_app, &out.writer);
    defer server.deinit();

    const var_name = "LP_SET_COOKIES_TEST";
    _ = testing.setenv(@constCast(var_name), @constCast("s3cret"), 1);
    defer _ = testing.unsetenv(@constCast(var_name));

    const set_msg =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"setCookies","arguments":{"cookies":[
        \\{"name":"session","value":"$LP_SET_COOKIES_TEST","domain":"example.com","path":"/","secure":true,"httpOnly":true},
        \\{"name":"pref","value":"dark","domain":".example.com","sameSite":"Strict","size":9},
        \\{"name":"nowhere","value":"x","domain":""},
        \\{"name":"bad;name","value":"nope","domain":"example.com"}]}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, set_msg);
    try testing.expect(std.mem.find(u8, out.written(), "Set 2 of 4 cookies.") != null);
    try testing.expect(std.mem.find(u8, out.written(), "Refused nowhere for : InvalidDomain") != null);
    try testing.expect(std.mem.find(u8, out.written(), "Refused bad;name for example.com: InvalidCookie") != null);
    try testing.expect(std.mem.find(u8, out.written(), "s3cret") == null);
    try testing.expect(std.mem.find(u8, out.written(), "nope") == null);

    const jar = &server.active_session.session.cookie_jar;
    try testing.expectEqual(2, jar.len);
    var it = jar.iterator();
    while (it.next()) |c| {
        if (std.mem.eql(u8, c.name, "session")) {
            try testing.expectString("s3cret", c.value);
            try testing.expectString("example.com", c.domain);
            try testing.expect(c.http_only and c.secure);
        } else {
            try testing.expectString(".example.com", c.domain);
            try testing.expectEqual(.strict, c.same_site);
        }
    }

    out.clearRetainingCapacity();
    const expire_msg =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"setCookies","arguments":{"cookies":[
        \\{"name":"pref","value":"","domain":".example.com","expires":1}]}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, expire_msg);
    try testing.expectEqual(1, jar.len);
}

test "MCP - getCookies without a loaded page refuses instead of dumping the jar" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    var server = try Server.init(testing.allocator, testing.test_app, &out.writer);
    defer server.deinit();

    try server.active_session.session.cookie_jar.populateFromResponse("http://example.com/", "session=abc; Path=/");

    const msg =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"getCookies"}}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);
    const written = out.written();
    try testing.expect(std.mem.find(u8, written, "session=abc") == null);
    try testing.expect(std.mem.find(u8, written, "No current page") != null);
}

test "MCP - waitForState with bad state surfaces rich error" {
    var out: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const server = try testLoadPage("about:blank", &out.writer);
    defer server.deinit();

    const msg =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"waitForState","arguments":{"state":"x"}}}
    ;
    try router.handleMessage(server, testing.arena_allocator, msg);
    const written = out.written();
    try testing.expect(std.mem.find(u8, written, "invalid state 'x'") != null);
    try testing.expect(std.mem.find(u8, written, "load") != null);
    try testing.expect(std.mem.find(u8, written, "isError\":true") != null);
}

test "MCP - sessions: refused without a directory (stdio)" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    var server = try Server.init(testing.allocator, testing.test_app, &out.writer);
    defer server.deinit();

    try router.handleMessage(server, aa,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"session_new","arguments":{"name":"a"}}}
    );
    try testing.expect(std.mem.find(u8, out.written(), "require the HTTP transport") != null);
}

test "MCP - getClipboard reads clipboard with no page loaded, navigator.clipboard, and execCommand copy" {
    const aa = testing.arena_allocator;
    var out: std.Io.Writer.Allocating = .init(aa);
    var server = try Server.init(testing.allocator, testing.test_app, &out.writer);
    defer server.deinit();

    // Works before any page is loaded.
    try testing.expectEqual("", try testCallTool(server, aa, &out, "getClipboard", null));
    _ = try testCallTool(server, aa, &out, "goto", .{ .url = "http://localhost:9582/src/browser/tests/mcp_actions.html" });
    _ = try testCallTool(server, aa, &out, "evaluate", .{ .script = "navigator.clipboard.writeText('copied-token')" });
    try testing.expectEqual("copied-token", try testCallTool(server, aa, &out, "getClipboard", null));
    try testing.expectEqual("true", try testCallTool(server, aa, &out, "evaluate", .{
        .script = "(() => { const el = document.getElementById('inp'); el.value = 'exec-copied'; el.focus(); el.select(); return document.execCommand('copy'); })()",
    }));
    try testing.expectEqual("exec-copied", try testCallTool(server, aa, &out, "getClipboard", null));
}

/// The text of the tools/call result ending `output`, after any
/// notifications; tools like findElement fill it with JSON.
fn expectToolError(written: []const u8, id: i64, err: browser_tools.ToolError) !void {
    try testing.expectJson(.{ .id = id, .result = .{
        .content = &.{.{ .type = "text", .text = browser_tools.errorMessage(err) }},
        .isError = true,
        ._meta = .{ .@"io.lightpanda/errorCode" = @tagName(browser_tools.errorCode(err)) },
    } }, written);
}

fn testCallTool(server: *Server, arena: std.mem.Allocator, out: *std.Io.Writer.Allocating, name: []const u8, args: anytype) ![]const u8 {
    out.clearRetainingCapacity();
    const msg = if (@TypeOf(args) == @TypeOf(null))
        try std.json.Stringify.valueAlloc(arena, .{
            .jsonrpc = "2.0",
            .id = 1,
            .method = "tools/call",
            .params = .{ .name = name },
        }, .{})
    else
        try std.json.Stringify.valueAlloc(arena, .{
            .jsonrpc = "2.0",
            .id = 1,
            .method = "tools/call",
            .params = .{ .name = name, .arguments = args },
        }, .{});
    try router.handleMessage(server, arena, msg);
    try testing.expect(std.mem.find(u8, out.written(), "\"isError\":true") == null);
    return testToolText(arena, out.written());
}

fn testToolText(arena: std.mem.Allocator, output: []const u8) ![]const u8 {
    const response = testLastLine(output);
    const Response = struct { result: struct { content: []const struct { text: []const u8 } } };
    const parsed = try std.json.parseFromSliceLeaky(Response, arena, response, .{ .ignore_unknown_fields = true });
    try testing.expectEqual(1, parsed.result.content.len);
    return parsed.result.content[0].text;
}

fn testLastLine(output: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, output, "\n");
    const start = if (std.mem.findScalarLast(u8, trimmed, '\n')) |i| i + 1 else 0;
    return trimmed[start..];
}

fn testLoadPage(url: [:0]const u8, writer: *std.Io.Writer) !*Server {
    var server = try Server.init(testing.allocator, testing.test_app, writer);
    errdefer server.deinit();

    const session = server.active_session;
    session.enterIsolate();
    defer session.exitIsolate();

    const page = try session.session.createPage();
    try page.navigate(url, .{});

    var runner = session.session.runner(.{});
    try runner.waitForFrame(page.frame_id, 2000, .{ .until = .done });
    return server;
}
