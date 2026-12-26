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

const Schema = @import("Schema.zig");
const NodeRegistry = @import("../NodeRegistry.zig");
const TelemetryOutcome = @import("../telemetry/telemetry.zig").Event.Tool.Outcome;

const v8 = lp.js.v8;
const browser_tools = lp.tools;
const BrowserTool = browser_tools.Tool;

const Runtime = @This();

allocator: std.mem.Allocator,
app: *lp.App,
session: *lp.Session,
registry: *NodeRegistry,
env: lp.js.Env,
context: v8.Global,
has_context: bool,
page_ctor: v8.Global,
has_page_ctor: bool,
call_arena: std.heap.ArenaAllocator,
primitive_data: [scriptable_tool_count]PrimitiveData,
console_data: [std.enums.values(ConsoleMethod).len]ConsoleData,
/// Notified before each `console.*` line is written. The REPL uses it to
/// clear the live spinner so script output starts on a clean line instead
/// of colliding with the indicator; MCP streams the line to the caller.
console_observer: ?ConsoleObserver = null,
/// When set, every console line writes here — stderr-bound methods included.
console_sink: ?*std.Io.Writer = null,
/// When set, the script's return value writes here instead of as a console
/// line, so a caller can cap console output without losing it.
result_sink: ?*std.Io.Writer = null,
/// In-flight async `goto`s; emptied before each `runSource` returns.
pending_gotos: std.ArrayList(PendingGoto),
/// In-flight `evaluate`s whose page promise hasn't settled; emptied before each
/// `runSource` returns.
pending_evaluates: std.ArrayList(PendingEvaluate),
/// Restarted per `runSource`; backs the pending entries' `deadline_ms`.
run_timer: std.Io.Timestamp,
/// Cancels a run that outlives it. Null runs without a deadline.
timeout_ms: ?u32 = null,
timed_out: bool = false,
/// Refuses every tool `BrowserTool.replaySafe` rules out, throwing at the call,
/// so a check replay can't repeat an act on the world.
read_only: bool = false,
/// The first tool `read_only` refused in the last run.
refused: ?BrowserTool = null,
cancelled: std.atomic.Value(bool) = .init(false),
/// The `$LP_*` names this run's tool calls had substituted, in `call_arena`.
/// What a run reports to a model or MCP client has their values put back as
/// placeholders, since the client may have written the script.
substituted_env: std.ArrayList([]const u8) = .empty,

/// The runtime installs the scriptable browser tools as script primitives — a
/// superset of what the recorder writes — so every recorded call replays. `buildArgs` adapts each tool's JS calling convention to the JSON
/// `browser_tools.call` expects.
const scriptable_tool_count = blk: {
    var n: usize = 0;
    for (std.enums.values(BrowserTool)) |t| {
        if (t.isScriptable()) n += 1;
    }
    break :blk n;
};

const PrimitiveData = struct {
    runtime: *Runtime,
    tool: BrowserTool,
};

const PendingSelector = struct {
    arena: std.heap.ArenaAllocator,
    parsed: lp.Session.Runner.WaitSelector,

    fn deinit(self: *PendingSelector) void {
        self.arena.deinit();
    }
};

/// An async `goto` not yet settled. The resolver and receiver (`this`) are
/// Globals so they survive the microtask drains between driver iterations.
const PendingGoto = struct {
    frame_id: u32,
    resolver: v8.Global,
    receiver: v8.Global,
    /// `run_timer` reading (ms) past which the navigation is abandoned.
    deadline_ms: u64,
    until: lp.Config.WaitUntil,
    /// `datetime.milliTimestamp(.awake)` at start, for telemetry.
    started_ms: u64,
    selector: ?PendingSelector = null,

    fn reset(self: *PendingGoto) void {
        if (self.selector) |*ps| ps.deinit();
        self.selector = null;
        v8.v8__Global__Reset(&self.resolver);
        v8.v8__Global__Reset(&self.receiver);
    }
};

/// An `evaluate` waiting on its page promise.
const PendingEvaluate = struct {
    handle: browser_tools.EvaluateHandle,
    resolver: v8.Global,
    /// Owns the call's arguments and, later, its result text.
    arena: std.heap.ArenaAllocator,
    call: EvaluateCall,
    /// `run_timer` reading (ms) past which the promise is given up on.
    deadline_ms: u64,

    fn deinit(self: *PendingEvaluate) void {
        v8.v8__Global__Reset(&self.resolver);
        self.arena.deinit();
    }
};

/// What reporting an evaluate needs once it settles.
const EvaluateCall = struct {
    frame_id: ?u32,
    args: ?std.json.Value,
    /// `datetime.milliTimestamp(.awake)` at start, for telemetry.
    started_ms: u64,
};

/// Why `failAllPending` gives up on what is still in flight, as the message
/// each kind of call rejects with.
const Abandon = struct {
    goto: []const u8,
    evaluate: []const u8,

    const cancelled: Abandon = .{ .goto = "navigation cancelled", .evaluate = "promise: cancelled" };
    const abandoned: Abandon = .{ .goto = "navigation abandoned", .evaluate = "promise: the script ended before it settled" };
    const failed: Abandon = .{ .goto = "navigation failed", .evaluate = "promise: tick failed" };
    const out_of_memory: Abandon = .{ .goto = "out of memory", .evaluate = "out of memory" };
};

pub const ConsoleMethod = enum {
    debug,
    @"error",
    info,
    log,
    warn,

    pub fn writesStderr(self: ConsoleMethod) bool {
        return switch (self) {
            .@"error", .warn => true,
            .debug, .info, .log => false,
        };
    }
};

const ConsoleData = struct {
    runtime: *Runtime,
    method: ConsoleMethod,
};

const ConsoleObserver = struct {
    context: *anyopaque,
    notify: *const fn (context: *anyopaque, method: ConsoleMethod, line: []const u8) void,
};

const InitError = error{
    OutOfMemory,
    RuntimeInitFailed,
    TooManyContexts,
};

const RunError = error{
    OutOfMemory,
};

pub fn init(
    allocator: std.mem.Allocator,
    app: *lp.App,
    session: *lp.Session,
    registry: *NodeRegistry,
) InitError!*Runtime {
    const self = try allocator.create(Runtime);
    errdefer allocator.destroy(self);

    self.* = .{
        .allocator = allocator,
        .app = app,
        .session = session,
        .registry = registry,
        .env = undefined,
        .context = undefined,
        .has_context = false,
        .page_ctor = undefined,
        .has_page_ctor = false,
        .call_arena = .init(allocator),
        .primitive_data = undefined,
        .console_data = undefined,
        .pending_gotos = .empty,
        .pending_evaluates = .empty,
        .run_timer = undefined,
    };
    errdefer self.call_arena.deinit();

    // Separate isolate from the page. The full `Env` is used only as an isolate
    // + terminate/microtask carrier; the agent context is bare (no WebAPIs).
    self.env = lp.js.Env.init(app, .{}) catch return error.RuntimeInitFailed;
    errdefer self.env.deinit();
    self.env.protectHeapLimit();

    try self.createContext();
    errdefer self.resetContext();

    return self;
}

pub fn deinit(self: *Runtime) void {
    // A cancel that lands after the run returned leaves the isolate terminating.
    self.env.cancelTerminate();
    // Free leftover Globals while the isolate is still alive (a run terminated
    // mid-flight can leave some).
    for (self.pending_gotos.items) |*pending| pending.reset();
    self.pending_gotos.deinit(self.allocator);
    self.dropPendingEvaluates();
    self.pending_evaluates.deinit(self.allocator);
    self.resetContext();
    self.env.deinit();
    self.call_arena.deinit();
    const allocator = self.allocator;
    allocator.destroy(self);
}

/// Stops the run in flight, from any thread: script JS, page JS it is waiting
/// on, and session waits (`goto`, `waitForSelector`, …).
pub fn cancel(self: *Runtime) void {
    self.cancelled.store(true, .release);
    self.session.browser.env.requestTerminate();
    self.env.requestTerminate();
}

fn checkCancel(context: *anyopaque) bool {
    const self: *Runtime = @ptrCast(@alignCast(context));
    return self.cancelled.load(.acquire);
}

fn createContext(self: *Runtime) InitError!void {
    var hs: lp.js.HandleScope = undefined;
    hs.init(self.env.isolate);
    defer hs.deinit();

    const context = v8.v8__Context__New(self.env.isolate.handle, null, null) orelse
        return error.RuntimeInitFailed;
    v8.v8__Global__New(self.env.isolate.handle, context, &self.context);
    self.has_context = true;

    v8.v8__Context__Enter(context);
    defer v8.v8__Context__Exit(context);

    // The promise-reject callback every `Env` installs reads a browser `Context`
    // from embedder slot 1; this bare context has none. Pin the slot to null so
    // the callback no-ops instead of aligncasting garbage — the script body runs
    // inside an async wrapper, so unhandled rejections happen routinely.
    v8.v8__Context__SetAlignedPointerInEmbedderData(context, 1, null);

    const global = v8.v8__Context__Global(context) orelse return error.RuntimeInitFailed;

    // `Page` is the only global verb; `new Page()` attaches a method for each
    // scriptable tool, reusing these `primitive_data` entries — so fill them here.
    var i: usize = 0;
    for (std.enums.values(BrowserTool)) |t| {
        if (!t.isScriptable()) continue;
        self.primitive_data[i] = .{ .runtime = self, .tool = t };
        i += 1;
    }
    try self.installPage(context, global);
    try self.installConsole(context, global);
}

fn resetContext(self: *Runtime) void {
    if (self.has_page_ctor) {
        v8.v8__Global__Reset(&self.page_ctor);
        self.has_page_ctor = false;
    }
    if (!self.has_context) return;
    v8.v8__Global__Reset(&self.context);
    self.env.isolate.notifyContextDisposed();
    self.has_context = false;
}

const Callback = *const fn (?*const v8.FunctionCallbackInfo) callconv(.c) void;

/// Install `callback` (carrying `data` as its `External`) under `name` on `object`.
fn installFunction(
    self: *Runtime,
    context: *const v8.Context,
    object: *const v8.Object,
    name: []const u8,
    callback: Callback,
    data: *anyopaque,
) InitError!void {
    const external = self.env.isolate.createExternal(data);
    const func = v8.v8__Function__New__DEFAULT2(context, callback, external) orelse
        return error.RuntimeInitFailed;
    try self.setObjectProperty(context, object, name, @ptrCast(func));
}

/// `Page` is a template so `status` can be an accessor: a page can navigate
/// without a `goto` (a click, a form submit), which would leave a value stale.
fn installPage(self: *Runtime, context: *const v8.Context, global: *const v8.Object) InitError!void {
    const isolate = self.env.isolate;
    const external: *const v8.Value = @ptrCast(isolate.createExternal(self));
    const template = v8.v8__FunctionTemplate__New__DEFAULT3(isolate.handle, pageConstructor, external) orelse
        return error.RuntimeInitFailed;
    const getter = v8.v8__FunctionTemplate__New__DEFAULT3(isolate.handle, statusCallback, external) orelse
        return error.RuntimeInitFailed;
    const key = isolate.initStringHandle("status") catch return error.RuntimeInitFailed;
    const prototype = v8.v8__FunctionTemplate__PrototypeTemplate(template);
    v8.v8__Template__SetAccessorProperty(@ptrCast(prototype), @ptrCast(key), getter, null, v8.ReadOnly);

    const func = v8.v8__FunctionTemplate__GetFunction(template, context) orelse
        return error.RuntimeInitFailed;
    v8.v8__Global__New(isolate.handle, func, &self.page_ctor);
    self.has_page_ctor = true;
    try self.setObjectProperty(context, global, "Page", @ptrCast(func));
}

fn installConsole(
    self: *Runtime,
    context: *const v8.Context,
    global: *const v8.Object,
) InitError!void {
    const console = v8.v8__Object__New(self.env.isolate.handle) orelse
        return error.RuntimeInitFailed;

    for (std.enums.values(ConsoleMethod), 0..) |method, i| {
        self.console_data[i] = .{ .runtime = self, .method = method };
        try self.installFunction(context, console, @tagName(method), consoleCallback, &self.console_data[i]);
    }

    try setObjectProperty(self, context, global, "console", @ptrCast(console));
}

fn setObjectProperty(
    self: *Runtime,
    context: *const v8.Context,
    object: *const v8.Object,
    name: []const u8,
    value: *const v8.Value,
) InitError!void {
    var out: v8.MaybeBool = undefined;
    v8.v8__Object__Set(
        object,
        context,
        @ptrCast(self.env.isolate.initStringHandle(name) catch return error.RuntimeInitFailed),
        value,
        &out,
    );
    if (!out.has_value or !out.value) return error.RuntimeInitFailed;
}

/// What a captured run printed and returned, in the caller's arena.
pub const Captured = struct {
    /// Every console line, capped, ending in a note when the cap dropped some.
    console: []const u8,
    /// Kept apart from the console, so the cap can't drop it.
    returned: []const u8,
    /// The thrown error, formatted; null when the run completed.
    message: ?[]const u8,
    timed_out: bool,
};

/// `runSource` with the console capped at `console_cap` bytes and the return
/// value captured, as the MCP `run` tool and the `--save` check replay report it.
pub fn runCaptured(self: *Runtime, arena: std.mem.Allocator, source: []const u8, name: []const u8, console_cap: u32) RunError!Captured {
    var console: std.Io.Writer.Allocating = .init(arena);
    var capped: lp.LimitedWriter = .init(&console.writer, console_cap);
    var returned: std.Io.Writer.Allocating = .init(arena);
    const sinks = .{ self.console_sink, self.result_sink };
    self.console_sink = &capped.writer;
    self.result_sink = &returned.writer;
    defer self.console_sink, self.result_sink = sinks;

    const message = try self.runSource(source, name);
    var printed = console.toArrayList();
    if (capped.truncated) {
        if (!std.mem.endsWith(u8, printed.items, "\n")) try printed.append(arena, '\n');
        try printed.print(arena, "[console output truncated at {d} bytes]\n", .{console_cap});
    }
    const names = self.substituted_env.items;
    return .{
        .console = printed.items,
        .returned = try browser_tools.restorePlaceholders(arena, returned.written(), names),
        .message = if (message) |m| try browser_tools.restorePlaceholders(arena, try arena.dupe(u8, m), names) else null,
        .timed_out = self.timed_out,
    };
}

/// Run script source in the agent context. Returns null on success; on a JS
/// compile/runtime exception returns a formatted error allocated in this
/// runtime's call arena and valid until deinit or the next run.
pub fn runSource(self: *Runtime, source: []const u8, name: []const u8) RunError!?[]const u8 {
    _ = self.call_arena.reset(.retain_capacity);
    self.substituted_env = .empty;
    self.timed_out = false;
    self.refused = null;

    const previous_hook = self.session.cancel_hook;
    self.session.cancel_hook = .{ .context = @ptrCast(self), .check = checkCancel };
    defer self.session.cancel_hook = previous_hook;

    var done: std.Io.Event = .unset;
    const deadline = if (self.timeout_ms) |ms|
        std.Thread.spawn(.{}, cancelAtDeadline, .{ self, &done, ms }) catch
            return try self.dupeError("could not start the script timer")
    else
        null;
    const result = self.evaluate(source, name);
    if (deadline) |thread| {
        done.set(lp.io);
        thread.join();
    }
    if (self.cancelled.swap(false, .acq_rel)) {
        self.env.cancelTerminate();
        self.session.browser.env.cancelTerminate();
    }
    return result;
}

fn cancelAtDeadline(self: *Runtime, done: *std.Io.Event, timeout_ms: u32) void {
    const deadline: std.Io.Clock.Timestamp = .fromNow(lp.io, .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake });
    // Spurious wakeups also report Timeout; only the deadline counts.
    while (true) {
        if (done.waitTimeout(lp.io, .{ .deadline = deadline })) |_| return else |_| {}
        if (deadline.compare(.lte, .now(lp.io, .awake))) break;
    }
    self.timed_out = true;
    self.cancel();
}

fn evaluate(self: *Runtime, source: []const u8, name: []const u8) RunError!?[]const u8 {
    self.run_timer = .now(lp.io, .boot);

    var hs: lp.js.HandleScope = undefined;
    hs.init(self.env.isolate);
    defer hs.deinit();

    const context: *const v8.Context = @ptrCast(v8.v8__Global__Get(&self.context, self.env.isolate.handle) orelse
        return try self.dupeError("agent script context is not available"));
    v8.v8__Context__Enter(context);
    defer v8.v8__Context__Exit(context);

    var try_catch: v8.TryCatch = undefined;
    v8.v8__TryCatch__CONSTRUCT(&try_catch, self.env.isolate.handle);
    defer v8.v8__TryCatch__DESTRUCT(&try_catch);

    const script_name = self.env.isolate.initStringHandle(name) catch
        return try self.dupeError("RangeError: Invalid string length");
    // Wrap in an async IIFE so the source can use top-level `await` (e.g.
    // `await page.goto(...)`). The wrapper evaluates to a Promise; a top-level
    // `return <expr>` becomes that Promise's value, which we echo. (A bare
    // trailing expression no longer auto-prints — `await` and a script
    // completion value are mutually exclusive in JS.)
    const wrapped = self.call_arena.allocator().print("(async () => {{\n{s}\n}})()", .{source}) catch
        return try self.dupeError("out of memory");
    const script_source = self.env.isolate.initStringHandle(wrapped) catch
        return try self.dupeError("RangeError: Invalid string length");

    var origin: v8.ScriptOrigin = undefined;
    v8.v8__ScriptOrigin__CONSTRUCT(&origin, script_name);

    var compiler_source: v8.ScriptCompilerSource = undefined;
    v8.v8__ScriptCompiler__Source__CONSTRUCT2(script_source, &origin, null, &compiler_source);
    defer v8.v8__ScriptCompiler__Source__DESTRUCT(&compiler_source);

    const script = v8.v8__ScriptCompiler__Compile(
        context,
        &compiler_source,
        v8.kNoCompileOptions,
        v8.kNoCacheNoReason,
    ) orelse return try self.formatCaught(context, &try_catch, "compile failed");

    const completion = v8.v8__Script__Run(script, context) orelse
        return try self.formatCaught(context, &try_catch, "script failed");

    // `goto` only *starts* a navigation, so the root Promise is usually still
    // pending; drive the in-flight ones to completion.
    const root: *const v8.Promise = @ptrCast(completion);
    self.driveAsync(context, &try_catch, root);
    if (v8.v8__TryCatch__HasCaught(&try_catch)) {
        return try self.formatCaught(context, &try_catch, "script failed");
    }

    // A still-pending root means the script awaited something we can't settle
    // (no async navigation is in flight) — stay silent.
    const state = promiseState(root);
    if (state != v8.kFulfilled and state != v8.kRejected) return null;
    const completion_value = v8.v8__Promise__Result(root) orelse return null;
    if (state == v8.kRejected) return try self.formatRejection(context, completion_value);
    self.printCompletion(context, completion_value);
    return null;
}

/// `v8__Promise__State` returns the `c_uint` `PromiseState`, but the `k*`
/// constants are `c_int`; normalize so comparisons and switches type-check.
fn promiseState(promise: *const v8.Promise) c_int {
    return @intCast(v8.v8__Promise__State(promise));
}

/// Format a script's rejection reason into a run-arena message. Prefers a thrown
/// Error's `.message` so the caller's own "Error:" label isn't doubled
/// (`Value.toString` on an Error yields "Error: <message>").
fn formatRejection(self: *Runtime, context: *const v8.Context, reason: *const v8.Value) RunError![]const u8 {
    const value = self.errorMessage(context, reason) orelse reason;
    const text = self.valueToString(self.call_arena.allocator(), context, value) catch
        return try self.dupeError("script failed");
    return try self.dupeError(text);
}

/// The `.message` of a thrown Error (a string), or null when `reason` is not an
/// Error-like object — in which case the caller stringifies the value itself.
fn errorMessage(self: *Runtime, context: *const v8.Context, reason: *const v8.Value) ?*const v8.Value {
    if (!v8.v8__Value__IsObject(reason)) return null;
    const key: *const v8.Value = @ptrCast(self.env.isolate.initStringHandle("message") catch return null);
    const message = v8.v8__Object__Get(@ptrCast(reason), context, key) orelse return null;
    return if (v8.v8__Value__IsString(message)) message else null;
}

/// Echo a script's output — the value it `return`s from the async wrapper, so a
/// script ending in `return page.extract(...)` prints without `console.log`.
/// `undefined` — no `return`, or a bare trailing expression — stays silent.
fn printCompletion(self: *Runtime, context: *const v8.Context, value: *const v8.Value) void {
    if (v8.v8__Value__IsUndefined(value)) return;

    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const text = self.displayString(arena_state.allocator(), context, value) catch return;
    if (self.result_sink) |sink| {
        sink.print("{s}\n", .{text}) catch {};
        return;
    }
    self.writeConsoleLine(.log, text);
}

/// Unwrap a callback's info handle and its `External` payload (the `*T` passed
/// to `installFunction`). Returns null — so the callback no-ops — if either is
/// missing.
fn callbackData(comptime T: type, info_handle: ?*const v8.FunctionCallbackInfo) ?struct { *const v8.FunctionCallbackInfo, *T } {
    const info = info_handle orelse return null;
    const raw_data = v8.v8__FunctionCallbackInfo__Data(info) orelse return null;
    const data: *T = @ptrCast(@alignCast(v8.v8__External__Value(@ptrCast(raw_data)) orelse return null));
    return .{ info, data };
}

fn primitiveCallback(info_handle: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info, const data = callbackData(PrimitiveData, info_handle) orelse return;
    data.runtime.invoke(data.tool, info);
}

fn consoleCallback(info_handle: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info, const data = callbackData(ConsoleData, info_handle) orelse return;
    data.runtime.invokeConsole(data.method, info);
}

fn pageConstructor(info_handle: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info, const self = callbackData(Runtime, info_handle) orelse return;
    self.construct(info);
}

fn closeCallback(info_handle: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info, const self = callbackData(Runtime, info_handle) orelse return;
    self.invokeClose(info);
}

fn popupsCallback(info_handle: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info, const self = callbackData(Runtime, info_handle) orelse return;
    self.invokePopups(info);
}

/// `new Page()`: attach a method for every scriptable tool (including `goto`) plus
/// `page_methods`. `__lpFrameId` is left unset until the first `goto` navigates the page.
fn construct(self: *Runtime, info: *const v8.FunctionCallbackInfo) void {
    if (!v8.v8__FunctionCallbackInfo__IsConstructCall(info)) {
        return self.throwTypeError("Page must be called with new");
    }
    const context = v8.v8__Isolate__GetCurrentContext(self.env.isolate.handle) orelse
        return self.throwError("internal: missing callback context");
    const this = v8.v8__FunctionCallbackInfo__This(info) orelse
        return self.throwError("internal: missing receiver");

    for (&self.primitive_data) |*data| {
        self.installFunction(context, this, @tagName(data.tool), primitiveCallback, data) catch
            return self.throwError("failed to construct page");
    }
    for (page_methods) |m| {
        self.installFunction(context, this, m.name, m.callback, self) catch
            return self.throwError("failed to construct page");
    }
}

const PageMethod = struct {
    name: []const u8,
    callback: Callback,
    /// Rendered by `zig build docs`.
    summary: []const u8,
    returns: []const u8,
};

/// The page methods besides the scriptable tools.
pub const page_methods = [_]PageMethod{
    .{ .name = "close", .callback = closeCallback, .summary = "Stales the handle, so later calls on it fail. The page itself is reclaimed on the next `goto` or at script end.", .returns = "Nothing" },
    .{ .name = "popups", .callback = popupsCallback, .summary = "Returns `Page` handles for other live popups in this page's tab group (excluding the receiver and opener). This handle stays on its own tab. Closing a returned handle with `close()` only stales the handle; the tab stays open.", .returns = "Array of `Page`" },
};

pub fn isPageMethod(name: []const u8) bool {
    for (page_methods) |m| {
        if (std.mem.eql(u8, m.name, name)) return true;
    }
    return false;
}

/// Property carrying a page handle's claim on a live frame. Numeric while the
/// page is navigated; absent/undefined once never-navigated or closed.
const frame_id_key = "__lpFrameId";

/// `page.close()`: stale the wrapper so later method calls error. A single
/// synchronous page has no popups to free; the active page is reclaimed on the
/// next `goto` or at script end.
fn invokeClose(self: *Runtime, info: *const v8.FunctionCallbackInfo) void {
    const context = v8.v8__Isolate__GetCurrentContext(self.env.isolate.handle) orelse return;
    const this = v8.v8__FunctionCallbackInfo__This(info) orelse return;
    self.setObjectProperty(context, this, frame_id_key, self.env.isolate.initUndefined()) catch {};
}

/// `page.popups()`: return live `Page` handles for other popups in this page's
/// tab group (excluding the receiver and opener). The opener handle stays bound
/// to its own tab.
fn invokePopups(self: *Runtime, info: *const v8.FunctionCallbackInfo) void {
    const context = v8.v8__Isolate__GetCurrentContext(self.env.isolate.handle) orelse {
        self.throwError("internal: missing callback context");
        return;
    };
    const frame_id = self.checkedReceiverFrame(context, info) catch return;

    var popup_ids: std.ArrayList(u32) = .empty;
    defer popup_ids.deinit(self.allocator);

    if (self.session.findFrameByFrameId(frame_id)) |frame| {
        const owner = self.session.popupOwner(frame.page);
        for (owner.popups.items) |popup_id| {
            if (popup_id == frame_id) continue;
            if (self.session.findFrameByFrameId(popup_id) == null) continue;
            popup_ids.append(self.allocator, popup_id) catch return self.throwError("out of memory");
        }
    }

    const arr = v8.v8__Array__New(self.env.isolate.handle, @intCast(popup_ids.items.len)) orelse
        return self.throwError("internal: array alloc failed");
    const ctor: *const v8.Function = @ptrCast(v8.v8__Global__Get(&self.page_ctor, self.env.isolate.handle) orelse
        return self.throwError("internal: missing Page constructor"));
    for (popup_ids.items, 0..) |popup_id, i| {
        const page_obj = v8.v8__Function__NewInstance(ctor, context, 0, null) orelse
            return self.throwError("failed to construct popup page");
        self.bindFrameId(context, page_obj, popup_id) catch
            return self.throwError("internal: page bind failed");
        var out: v8.MaybeBool = undefined;
        v8.v8__Object__SetAtIndex(@ptrCast(arr), context, @intCast(i), @ptrCast(page_obj), &out);
        if (!out.has_value or !out.value) return self.throwError("internal: array set failed");
    }
    self.setReturnValue(info, @ptrCast(arr));
}

fn statusCallback(info_handle: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info, const self = callbackData(Runtime, info_handle) orelse return;
    self.getStatus(info);
}

/// `page.status`: the HTTP status of the document the page holds now, null when
/// it has none (`about:blank`), undefined without a page: never navigated,
/// closed, or lost to a failed `goto`.
fn getStatus(self: *Runtime, info: *const v8.FunctionCallbackInfo) void {
    const context = v8.v8__Isolate__GetCurrentContext(self.env.isolate.handle) orelse return;
    const frame_id = self.receiverFrameId(context, info) orelse return;
    const frame = self.session.findFrameByFrameId(frame_id) orelse return;
    const status = frame._http_status orelse return self.setReturnValue(info, self.env.isolate.initNull());
    const value = v8.v8__Integer__NewFromUnsigned(self.env.isolate.handle, status) orelse return;
    self.setReturnValue(info, @ptrCast(value));
}

fn invoke(self: *Runtime, tool: BrowserTool, info: *const v8.FunctionCallbackInfo) void {
    // Owned, not shared: marshalling runs JS (`toJSON`) that can re-enter a
    // primitive; a shared arena would let the nested call reset ours mid-flight.
    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const context = v8.v8__Isolate__GetCurrentContext(self.env.isolate.handle) orelse {
        self.throwError("internal: missing callback context");
        return;
    };

    if (self.read_only and !tool.replaySafe()) {
        if (self.refused == null) self.refused = tool;
        return self.throwError("this run only reads pages; it doesn't click, type keys, run page JavaScript, log in or write files");
    }

    // Its arguments go in an arena that can outlive this call.
    if (tool == .evaluate) return self.invokeEvaluate(context, info);

    const args = self.checkedArgs(arena, context, tool, info) catch return;

    if (tool == .goto) return self.invokeGoto(arena, context, info, args);
    std.debug.assert(!tool.isAsync());

    const frame_id = self.checkedReceiverFrame(context, info) catch return;

    self.session.setToolFrameOverride(frame_id);
    defer self.session.setToolFrameOverride(null);

    const result = self.callTool(arena, tool, args) catch |err| switch (err) {
        error.OutOfMemory => return self.throwError("out of memory"),
    };

    switch (result) {
        .ok => |ok| {
            if (ok.warning) |warning| {
                const msg = if (std.mem.startsWith(u8, warning, "extract: "))
                    arena.print("warning: page.{s}", .{warning}) catch return self.throwError("out of memory")
                else
                    warning;
                self.writeConsoleLine(.warn, msg);
            }
            if (!tool.returnsJson()) return self.setReturnString(info, ok.text);
            const json = if (tool == .extract) self.normalizeExtractReturnJson(arena, ok.text) catch |err| switch (err) {
                error.OutOfMemory => return self.throwError("out of memory"),
            } else ok.text;
            self.setReturnJson(context, info, json);
        },
        .fail => |message| self.throwError(message),
    }
}

fn parsePendingSelector(self: *Runtime, args: ?std.json.Value) browser_tools.ToolError!?PendingSelector {
    const obj = args orelse return null;
    if (obj != .object) return null;
    const ws = obj.object.get("waitSelector") orelse return null;
    if (ws != .string) return null;

    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    errdefer arena.deinit();
    const aa = arena.allocator();
    // parseWaitSelector borrows slices from its input; dupe into the selector's
    // arena so it outlives `invoke`'s per-call arena.
    const owned = aa.dupe(u8, ws.string) catch return error.OutOfMemory;
    const parsed = try browser_tools.parseGotoSelector(aa, owned);
    return .{ .arena = arena, .parsed = parsed };
}

/// Start the receiver Page's navigation and return a *pending* Promise of the
/// page object; `driveAsync` settles it once the frame loads. This is what lets
/// `Promise.all([a.goto(x), b.goto(y)])` fetch both in parallel.
fn invokeGoto(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    info: *const v8.FunctionCallbackInfo,
    args: ?std.json.Value,
) void {
    const resolver = v8.v8__Promise__Resolver__New(context) orelse
        return self.throwError("internal: resolver alloc failed");
    const promise = v8.v8__Promise__Resolver__GetPromise(resolver) orelse
        return self.throwError("internal: promise alloc failed");
    self.setReturnValue(info, @ptrCast(promise));

    const this = v8.v8__FunctionCallbackInfo__This(info) orelse
        return self.rejectResolver(context, resolver, "navigation failed");

    const started_ms = lp.datetime.milliTimestamp(.awake);
    // Pre-parse waitSelector before startGoto closes the current page or opens
    // a new one, so an OOM or invalid selector never leaves an orphan page.
    var pending_selector = self.parsePendingSelector(args) catch |err| {
        const message = if (err == error.OutOfMemory) "out of memory" else browser_tools.errorMessage(error.InvalidSelector);
        self.recordGoto(browser_tools.errorOutcome(err), started_ms);
        return self.rejectResolver(context, resolver, message);
    };
    defer if (pending_selector) |*ps| ps.deinit();

    // Non-null on a re-goto: startGoto replaces only that page, not its siblings.
    const receiver_frame_id = self.receiverFrameId(context, info);
    // startGoto is browser-side work; run it under the browser's isolate.
    // Settle the resolver only after the block: a `return` inside it runs
    // script-isolate work before the deferred exit.
    const maybe_started: browser_tools.ToolError!browser_tools.StartedGoto = blk: {
        self.session.browser.env.isolate.enter();
        defer self.session.browser.env.isolate.exit();
        break :blk browser_tools.startGoto(arena, self.session, self.registry, args, receiver_frame_id, pending_selector != null);
    };
    const started = switch (maybe_started catch |err| {
        self.recordGoto(browser_tools.errorOutcome(err), started_ms);
        return self.rejectResolver(context, resolver, "navigation failed");
    }) {
        .started => |started| started,
        .invalid => |message| {
            self.recordGoto(browser_tools.errorOutcome(error.InvalidParams), started_ms);
            return self.rejectResolver(context, resolver, message);
        },
    };

    var pending: PendingGoto = .{
        .frame_id = started.frame_id,
        .resolver = undefined,
        .receiver = undefined,
        .deadline_ms = self.elapsedMs() + started.timeout_ms,
        .until = started.until,
        .started_ms = started_ms,
        .selector = pending_selector,
    };
    pending_selector = null;
    v8.v8__Global__New(self.env.isolate.handle, resolver, &pending.resolver);
    v8.v8__Global__New(self.env.isolate.handle, this, &pending.receiver);
    self.pending_gotos.append(self.allocator, pending) catch {
        pending.reset();
        return self.rejectResolver(context, resolver, "out of memory");
    };
}

/// Run the receiver Page's `evaluate` and return a Promise of its result. Page
/// code that returns a still-pending promise leaves it to `driveAsync`, which
/// is what lets `Promise.all([page.evaluate(a), page.evaluate(b)])` overlap
/// their fetches.
fn invokeEvaluate(self: *Runtime, context: *const v8.Context, info: *const v8.FunctionCallbackInfo) void {
    // Moves into `pending_evaluates` when the page promise is still pending.
    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    var keep_arena = false;
    defer if (!keep_arena) arena_state.deinit();
    const arena = arena_state.allocator();

    const args = self.checkedArgs(arena, context, .evaluate, info) catch return;
    const frame_id = self.receiverFrameId(context, info);

    const resolver = v8.v8__Promise__Resolver__New(context) orelse
        return self.throwError("internal: resolver alloc failed");
    const promise = v8.v8__Promise__Resolver__GetPromise(resolver) orelse
        return self.throwError("internal: promise alloc failed");
    self.setReturnValue(info, @ptrCast(promise));

    var call: EvaluateCall = .{ .frame_id = frame_id, .args = args, .started_ms = lp.datetime.milliTimestamp(.awake) };
    // Settle the resolver only after the block, as in `invokeGoto`.
    const maybe_started: browser_tools.ToolError!browser_tools.StartedEvaluate = blk: {
        self.session.browser.env.isolate.enter();
        defer self.session.browser.env.isolate.exit();
        break :blk browser_tools.startEvaluate(arena, self.session, self.registry, args, frame_id);
    };
    const started = maybe_started catch |err|
        return self.settleEvaluate(context, resolver, arena, call, err);

    call.frame_id = started.frame_id;
    const frame_changed = started.frame_id != null and started.frame_id != frame_id;
    if (frame_changed) {
        const new_frame_id = started.frame_id.?;
        const bound = if (v8.v8__FunctionCallbackInfo__This(info)) |this|
            if (self.bindFrameId(context, this, new_frame_id)) |_| true else |_| false
        else
            false;
        if (!bound) {
            if (started.state == .pending) self.abandonEvaluate(&started.state.pending);
            self.closeUnboundGotoPage(new_frame_id);
            return self.settleEvaluate(context, resolver, arena, call, error.InternalError);
        }
    }

    switch (started.state) {
        .done => |result| self.settleEvaluate(context, resolver, arena, call, result),
        .pending => |handle| {
            var pending: PendingEvaluate = .{
                .handle = handle,
                .resolver = undefined,
                .arena = arena_state,
                .call = call,
                .deadline_ms = self.elapsedMs() + handle.timeout_ms,
            };
            v8.v8__Global__New(self.env.isolate.handle, resolver, &pending.resolver);
            self.pending_evaluates.append(self.allocator, pending) catch {
                v8.v8__Global__Reset(&pending.resolver);
                self.abandonEvaluate(&handle);
                return self.settleEvaluate(context, resolver, arena, call, error.OutOfMemory);
            };
            keep_arena = true;
        },
    }
}

/// Resolve or reject one evaluate's Promise with its result, and report the
/// call: it settles here, outside `browser_tools.call`.
fn settleEvaluate(
    self: *Runtime,
    context: *const v8.Context,
    resolver: *const v8.PromiseResolver,
    arena: std.mem.Allocator,
    call: EvaluateCall,
    result: browser_tools.ToolError!browser_tools.ToolResult,
) void {
    {
        self.session.setToolFrameOverride(call.frame_id);
        defer self.session.setToolFrameOverride(null);
        browser_tools.reportCall(self.session, .evaluate, "evaluate", call.args, .script, result, call.started_ms);
    }
    const r = result catch |err| return self.rejectResolver(context, resolver, toolErrorMessage(arena, .evaluate, err));
    if (r.is_error) return self.rejectResolver(context, resolver, r.text);
    const text = self.env.isolate.initStringHandle(r.text) catch
        return self.rejectResolver(context, resolver, "RangeError: Invalid string length");
    self.resolveResolver(context, resolver, @ptrCast(text));
}

fn settlePendingEvaluate(self: *Runtime, context: *const v8.Context, pending: *PendingEvaluate, result: browser_tools.ToolError!browser_tools.ToolResult) void {
    const resolver: *const v8.PromiseResolver = @ptrCast(v8.v8__Global__Get(&pending.resolver, self.env.isolate.handle));
    self.settleEvaluate(context, resolver, pending.arena.allocator(), pending.call, result);
}

/// The result of a pending evaluate that settled, lost its document or ran past
/// its deadline, null while it is still waiting.
fn pollPending(self: *Runtime, pending: *PendingEvaluate, now_ms: u64) browser_tools.ToolError!?browser_tools.ToolResult {
    // Browser-side work, under the browser's isolate and aimed at the
    // evaluate's own page: finishing reads `session.currentFrame()`.
    self.session.setToolFrameOverride(pending.handle.frame_id);
    defer self.session.setToolFrameOverride(null);
    self.session.browser.env.isolate.enter();
    defer self.session.browser.env.isolate.exit();

    if (try browser_tools.pollEvaluate(pending.arena.allocator(), self.session, self.registry, &pending.handle)) |result| return result;
    if (now_ms < pending.deadline_ms) return null;
    browser_tools.abandonEvaluate(self.session, &pending.handle);
    return .{ .text = "promise: timed out waiting for resolution", .is_error = true };
}

/// Settle each pending evaluate whose page promise settled, whose document went
/// away or whose deadline passed, compacting survivors back in place. Returns
/// whether any settled.
fn settleEvaluates(self: *Runtime, context: *const v8.Context) bool {
    if (self.pending_evaluates.items.len == 0) return false;
    const now_ms = self.elapsedMs();
    var write: usize = 0;
    for (self.pending_evaluates.items) |*pending| {
        const settled: browser_tools.ToolError!browser_tools.ToolResult = if (self.pollPending(pending, now_ms)) |polled|
            polled orelse {
                self.pending_evaluates.items[write] = pending.*;
                write += 1;
                continue;
            }
        else |err|
            err;
        self.settlePendingEvaluate(context, pending, settled);
        pending.deinit();
    }
    const settled_any = write != self.pending_evaluates.items.len;
    self.pending_evaluates.shrinkRetainingCapacity(write);
    return settled_any;
}

fn abandonEvaluate(self: *Runtime, handle: *const browser_tools.EvaluateHandle) void {
    self.session.browser.env.isolate.enter();
    defer self.session.browser.env.isolate.exit();
    browser_tools.abandonEvaluate(self.session, handle);
}

/// Free every still-pending evaluate without settling its Promise.
fn dropPendingEvaluates(self: *Runtime) void {
    for (self.pending_evaluates.items) |*pending| {
        self.abandonEvaluate(&pending.handle);
        pending.deinit();
    }
    self.pending_evaluates.clearRetainingCapacity();
}

fn toolErrorMessage(arena: std.mem.Allocator, tool: BrowserTool, err: browser_tools.ToolError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.FrameNotLoaded => "no page loaded - run page.goto(url) first",
        else => arena.print("{s} failed: {s}", .{ @tagName(tool), browser_tools.errorMessage(err) }) catch "out of memory",
    };
}

/// Drive every in-flight `goto` and `evaluate` to completion: each pass ticks
/// the browser over their frames, settles those that finished, then drains
/// microtasks so awaiting continuations run (and may start more). Ends when the
/// root Promise settles, nothing is in flight, or the script is cancelled.
fn driveAsync(self: *Runtime, context: *const v8.Context, try_catch: *const v8.TryCatch, root: *const v8.Promise) void {
    const tick_ms = 50;
    var runner = self.session.runner(.{});

    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();

    // Settle anything resolved synchronously, so a goto-free run still drains.
    self.env.performIsolateMicrotasks();

    while (true) {
        const state = promiseState(root);
        if (state == v8.kFulfilled or state == v8.kRejected) break;
        if (v8.v8__TryCatch__HasCaught(try_catch)) break;
        if (self.pending_gotos.items.len == 0 and self.pending_evaluates.items.len == 0) break;
        if (self.session.isCancelled()) {
            self.failAllPending(context, .cancelled);
            break;
        }

        // The gotos' conditions come first, lined up with `pending_gotos`. An
        // evaluate's only keeps its page ticking: without a condition the tick
        // doesn't pump HTTP, and its fetches would never land.
        const goto_count = self.pending_gotos.items.len;
        _ = arena_state.reset(.retain_capacity);
        const conditions = arena_state.allocator().alloc(lp.Session.Runner.WaitCondition, goto_count + self.pending_evaluates.items.len) catch {
            self.failAllPending(context, .out_of_memory);
            break;
        };
        var soonest: u64 = std.math.maxInt(u64);
        for (self.pending_gotos.items, conditions[0..goto_count]) |pending, *condition| {
            condition.* = .{
                .frame_id = pending.frame_id,
                .until = pending.until,
                .selector = if (pending.selector) |ps| ps.parsed else null,
            };
            soonest = @min(soonest, pending.deadline_ms);
        }
        for (self.pending_evaluates.items, conditions[goto_count..]) |pending, *condition| {
            condition.* = .{ .frame_id = pending.handle.frame_id };
            soonest = @min(soonest, pending.deadline_ms);
        }
        const until_soonest_ms = soonest -| self.elapsedMs();

        // Browser-side tick: run under the browser's isolate, exit before the
        // agent-side settling below (the Runtime owns a separate isolate).
        var tick_failed = false;
        // How long the page has nothing due for, when the tick didn't wait.
        var idle_ms: u64 = 0;
        {
            // Publish the soonest pending deadline as the http client's sync
            // deadline: a parser-blocking subresource fetched during this tick
            // spins inside `submitSync` on the same stack and would otherwise
            // hold the tick past every deadline (see HttpClient.wait_deadline_ms).
            const http_client = &self.session.browser.http_client;
            http_client.setWaitDeadline(lp.datetime.milliTimestamp(.boot) + until_soonest_ms);
            defer http_client.setWaitDeadline(null);

            self.session.browser.env.isolate.enter();
            defer self.session.browser.env.isolate.exit();
            if (runner.tick(tick_ms, conditions)) |ticked| {
                idle_ms = switch (ticked) {
                    .done => tick_ms,
                    .ok => |next_ms| next_ms,
                };
            } else |_| {
                tick_failed = true;
            }
        }
        if (tick_failed) {
            self.failAllPending(context, .failed);
            break;
        }

        const settled_goto = self.settleCompleted(context, conditions[0..goto_count]);
        const settled_evaluate = self.settleEvaluates(context);
        self.env.performIsolateMicrotasks();

        // When nothing settled and the tick returned a wait hint (for example
        // an idle page waiting on a `waitSelector` timer or page promise),
        // sleep here rather than spinning CPU.
        if (!settled_goto and !settled_evaluate and self.pending_gotos.items.len == goto_count and (goto_count > 0 or self.pending_evaluates.items.len > 0)) {
            const sleep_ms: u32 = @intCast(@min(until_soonest_ms, idle_ms));
            if (sleep_ms > 0) lp.io.sleep(.fromMilliseconds(sleep_ms), .awake) catch {};
        }
    }

    // Reject anything still in flight (fire-and-forget call, or a broken-out loop).
    self.failAllPending(context, .abandoned);
}

/// Settle each pending goto that finished or timed out, compacting survivors back
/// in place. `conditions[i]` lines up with `pending_gotos.items[i]` (same pass).
fn settleCompleted(self: *Runtime, context: *const v8.Context, conditions: []const lp.Session.Runner.WaitCondition) bool {
    const now_ms = self.elapsedMs();
    var write: usize = 0;
    for (conditions, 0..) |condition, i| {
        const pending = &self.pending_gotos.items[i];
        // Deadline first for pending and complete conditions: a complete set
        // during the deadline tick itself (e.g. the sync deadline aborted the
        // parser-blocking subresource and let the document finish) must still
        // settle as a timeout — the caller's bound already elapsed. A genuine
        // error keeps reporting .failed regardless.
        const outcome: ?Outcome = blk: {
            if (condition.status == .err) break :blk .failed;
            if (now_ms >= pending.deadline_ms) break :blk .timed_out;
            break :blk switch (condition.status) {
                .complete => .loaded,
                .pending => null,
                .err => unreachable,
            };
        };
        if (outcome) |o| {
            self.settlePending(context, pending, o);
        } else {
            self.pending_gotos.items[write] = pending.*;
            write += 1;
        }
    }
    const settled_any = write != self.pending_gotos.items.len;
    self.pending_gotos.shrinkRetainingCapacity(write);
    return settled_any;
}

const Outcome = enum { loaded, failed, timed_out };

/// Resolve or reject one pending goto's Promise and free its Globals.
fn settlePending(self: *Runtime, context: *const v8.Context, pending: *PendingGoto, outcome: Outcome) void {
    const resolver: *const v8.PromiseResolver = @ptrCast(v8.v8__Global__Get(&pending.resolver, self.env.isolate.handle));
    var result: TelemetryOutcome = switch (outcome) {
        .loaded => .ok,
        .failed => .navigation_failed,
        .timed_out => .navigation_timeout,
    };
    switch (outcome) {
        .loaded, .timed_out => done: {
            const frame = self.session.findFrameByFrameId(pending.frame_id);
            // Match MCP goto and Playwright: keep the handle bound when the
            // document started parsing before the deadline; still reject so the
            // caller knows the load did not finish.
            const has_document = frame != null and frame.?._last_navigate_error == null and
                (outcome == .loaded or frame.?._parse_state != .pre);
            if (!has_document) {
                self.closeUnboundGotoPage(pending.frame_id);
                if (outcome == .loaded) {
                    self.rejectResolver(context, resolver, "navigation failed");
                    result = .navigation_failed;
                } else {
                    self.rejectResolver(context, resolver, "navigation timed out");
                }
                break :done;
            }
            const this: *const v8.Object = @ptrCast(v8.v8__Global__Get(&pending.receiver, self.env.isolate.handle));
            self.bindFrameId(context, this, pending.frame_id) catch {
                self.closeUnboundGotoPage(pending.frame_id);
                self.rejectResolver(context, resolver, "internal: page bind failed");
                result = .internal;
                break :done;
            };
            if (outcome == .loaded) {
                self.resolveResolver(context, resolver, @ptrCast(this));
            } else {
                const timeout_msg = if (pending.selector != null) "navigation timed out waiting for selector" else "navigation timed out";
                self.rejectResolver(context, resolver, timeout_msg);
            }
        },
        .failed => {
            self.closeUnboundGotoPage(pending.frame_id);
            self.rejectResolver(context, resolver, "navigation failed");
        },
    }
    self.recordGoto(result, pending.started_ms);
    // Async gotos settle here, outside `browser_tools.call`.
    if (self.session.tool_observer) |observer| {
        const reported: browser_tools.ToolResult = .{ .text = @tagName(outcome), .is_error = outcome != .loaded, .navigated = true };
        observer.onCall(observer.context, "goto", null, &reported, lp.datetime.milliTimestamp(.awake) -| pending.started_ms, self.session.findFrameByFrameId(pending.frame_id));
    }
    pending.reset();
}

fn closeUnboundGotoPage(self: *Runtime, frame_id: u32) void {
    self.session.browser.env.isolate.enter();
    defer self.session.browser.env.isolate.exit();
    if (self.session.livePage(frame_id) != null) {
        browser_tools.closePage(self.session, self.registry, frame_id);
    }
}

fn recordGoto(self: *Runtime, outcome: TelemetryOutcome, started_ms: u64) void {
    self.app.telemetry.recordTool(BrowserTool.goto.telemetryId(), .script, outcome, started_ms);
}

/// Reject every still-pending goto and evaluate and clear both lists, freeing
/// all Globals.
fn failAllPending(self: *Runtime, context: *const v8.Context, why: Abandon) void {
    for (self.pending_gotos.items) |*pending| {
        const resolver: *const v8.PromiseResolver = @ptrCast(v8.v8__Global__Get(&pending.resolver, self.env.isolate.handle));
        self.rejectResolver(context, resolver, why.goto);
        self.recordGoto(.cancelled, pending.started_ms);
        pending.reset();
    }
    self.pending_gotos.clearRetainingCapacity();

    for (self.pending_evaluates.items) |*pending| {
        self.settlePendingEvaluate(context, pending, .{ .text = why.evaluate, .is_error = true });
    }
    self.dropPendingEvaluates();
}

/// Milliseconds since the Runtime started, the clock deadlines are kept on.
fn elapsedMs(self: *const Runtime) u64 {
    return @intCast(self.run_timer.untilNow(lp.io, .boot).toMilliseconds());
}

fn resolveResolver(_: *Runtime, context: *const v8.Context, resolver: *const v8.PromiseResolver, value: *const v8.Value) void {
    var out: v8.MaybeBool = undefined;
    v8.v8__Promise__Resolver__Resolve(resolver, context, value, &out);
}

fn rejectResolver(self: *Runtime, context: *const v8.Context, resolver: *const v8.PromiseResolver, message: []const u8) void {
    var out: v8.MaybeBool = undefined;
    v8.v8__Promise__Resolver__Reject(resolver, context, self.env.isolate.createError(message), &out);
}

/// Bind `__lpFrameId` on a page object to `frame_id` — the handle's claim on the
/// live frame, checked by `invoke` on every later method call.
fn bindFrameId(self: *Runtime, context: *const v8.Context, this: *const v8.Object, frame_id: u32) InitError!void {
    const value = v8.v8__Integer__NewFromUnsigned(self.env.isolate.handle, frame_id) orelse
        return error.RuntimeInitFailed;
    return self.setObjectProperty(context, this, frame_id_key, @ptrCast(value));
}

/// The receiver's own frame, or a thrown error when it has none: sibling pages
/// may coexist, so `pages[0]` is not necessarily this handle's page.
fn checkedReceiverFrame(self: *Runtime, context: *const v8.Context, info: *const v8.FunctionCallbackInfo) error{Thrown}!u32 {
    const frame_id = self.receiverFrameId(context, info) orelse {
        self.throwError("page is not navigated or has been closed; call page.goto(url) first");
        return error.Thrown;
    };
    if (self.session.findFrameByFrameId(frame_id) == null) {
        self.throwError("page handle is no longer valid; the page was closed");
        return error.Thrown;
    }
    return frame_id;
}

/// Frame id a method's receiver was bound to (`this.__lpFrameId`), or null when
/// the page was never navigated or has been closed.
fn receiverFrameId(self: *Runtime, context: *const v8.Context, info: *const v8.FunctionCallbackInfo) ?u32 {
    const this = v8.v8__FunctionCallbackInfo__This(info) orelse return null;
    const key: *const v8.Value = @ptrCast(self.env.isolate.initStringHandle(frame_id_key) catch return null);
    const prop = v8.v8__Object__Get(this, context, key) orelse return null;
    if (!v8.v8__Value__IsNumber(prop)) return null;
    var out: v8.MaybeU32 = undefined;
    v8.v8__Value__Uint32Value(prop, context, &out);
    return if (out.has_value) out.value else null;
}

fn invokeConsole(self: *Runtime, method: ConsoleMethod, info: *const v8.FunctionCallbackInfo) void {
    // Owned arena (see `invoke`): an argument's `toString` can re-enter a
    // primitive mid-loop and must not reset the buffer we're accumulating.
    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const context = v8.v8__Isolate__GetCurrentContext(self.env.isolate.handle) orelse return;
    const argc: usize = @intCast(v8.v8__FunctionCallbackInfo__Length(info));

    var aw: std.Io.Writer.Allocating = .init(arena);
    for (0..argc) |i| {
        if (i > 0) aw.writer.writeByte(' ') catch return;
        const value = v8.v8__FunctionCallbackInfo__INDEX(info, @intCast(i)) orelse continue;
        const text = self.valueToString(arena, context, value) catch "<unprintable>";
        aw.writer.writeAll(text) catch return;
    }

    self.writeConsoleLine(method, aw.written());
}

fn writeConsoleLine(self: *Runtime, method: ConsoleMethod, line: []const u8) void {
    // The observer and the sink reach a model or an MCP client; stdout is the
    // user's own terminal.
    const reported = if (self.console_observer != null or self.console_sink != null)
        browser_tools.restorePlaceholders(self.call_arena.allocator(), line, self.substituted_env.items) catch "out of memory"
    else
        line;
    if (self.console_observer) |obs| obs.notify(obs.context, method, reported);
    if (self.console_sink) |sink| {
        sink.print("{s}\n", .{reported}) catch {};
        return;
    }
    var buf: [4096]u8 = undefined;
    const file = if (method.writesStderr()) std.Io.File.stderr() else std.Io.File.stdout();
    var writer = file.writerStreaming(lp.io, &buf);
    writer.interface.print("{s}\n", .{line}) catch return;
    writer.interface.flush() catch return;
}

const PrimitiveResult = union(enum) {
    ok: struct {
        text: []const u8,
        warning: ?[]const u8 = null,
    },
    fail: []const u8,
};

fn callTool(
    self: *Runtime,
    arena: std.mem.Allocator,
    tool: BrowserTool,
    args: ?std.json.Value,
) error{OutOfMemory}!PrimitiveResult {
    self.session.browser.env.isolate.enter();
    defer self.session.browser.env.isolate.exit();

    const result = browser_tools.call(arena, self.session, self.registry, @tagName(tool), args, .{ .source = .script, .structured = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .fail = toolErrorMessage(arena, tool, err) },
    };

    if (result.is_error) return .{ .fail = result.text };
    return .{ .ok = .{ .text = result.text, .warning = result.warning } };
}

/// `buildArgs`, with its failures already thrown into the script.
fn checkedArgs(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    tool: BrowserTool,
    info: *const v8.FunctionCallbackInfo,
) error{Thrown}!?std.json.Value {
    const args = self.buildArgs(arena, context, tool, info) catch |err| {
        switch (err) {
            error.OutOfMemory => self.throwError("out of memory"),
            error.JsException => {},
            error.InvalidArguments => self.throwTypeError("invalid arguments"),
        }
        return error.Thrown;
    };
    browser_tools.collectSubstitutedNames(self.call_arena.allocator(), tool, args, &self.substituted_env) catch {
        self.throwError("out of memory");
        return error.Thrown;
    };
    return args;
}

const BuildArgsError = error{
    OutOfMemory,
    JsException,
    InvalidArguments,
};

fn buildArgs(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    tool: BrowserTool,
    info: *const v8.FunctionCallbackInfo,
) BuildArgsError!?std.json.Value {
    const argc: usize = @intCast(v8.v8__FunctionCallbackInfo__Length(info));
    return switch (tool) {
        .extract => try self.extractArgs(arena, context, info, argc),
        .classify => try self.classifyArgs(arena, context, info, argc),
        else => try self.marshalArgs(arena, context, info, argc, Schema.positionalFor(tool)),
    };
}

/// Marshals `tool(positionals…, options?)` into the args object `browser_tools.call`
/// expects: leading primitives bind to `positional` by index (a `null` omits its
/// field), a trailing object merges as options (conflict on a repeated field), and a
/// lone object passes through. Positionals stay opaque; the tool's parser types them.
fn marshalArgs(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    info: *const v8.FunctionCallbackInfo,
    argc: usize,
    positional: []const []const u8,
) BuildArgsError!std.json.Value {
    const values = try arena.alloc(std.json.Value, argc);
    for (values, 0..) |*v, i| v.* = try self.argJson(arena, context, info, @intCast(i));

    if (argc == 1 and values[0] == .object) return values[0];

    // A trailing object is the options bag; everything before it is positional.
    var positional_count = argc;
    var options: ?std.json.ObjectMap = null;
    if (argc > 0 and values[argc - 1] == .object) {
        options = values[argc - 1].object;
        positional_count = argc - 1;
    }
    if (positional_count > positional.len) return error.InvalidArguments;

    var obj: std.json.ObjectMap = .empty;
    for (values[0..positional_count], positional[0..positional_count]) |v, field| {
        switch (v) {
            .null => {}, // omit the field — e.g. page/focused-level selector
            .object, .array => return error.InvalidArguments,
            else => try obj.put(arena, field, v),
        }
    }
    if (options) |opts| {
        var it = opts.iterator();
        while (it.next()) |entry| {
            if (obj.contains(entry.key_ptr.*)) return error.InvalidArguments;
            try obj.put(arena, entry.key_ptr.*, entry.value_ptr.*);
        }
    }
    return .{ .object = obj };
}

fn extractArgs(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    info: *const v8.FunctionCallbackInfo,
    argc: usize,
) BuildArgsError!std.json.Value {
    if (argc != 1) return error.InvalidArguments;
    const value = try self.argJson(arena, context, info, 0);
    const schema = switch (value) {
        .string, .array => try extractSchemaString(arena, value),
        .object => |obj| if (obj.get("schema")) |inner| blk: {
            if (obj.count() != 1) return error.InvalidArguments;
            break :blk try extractSchemaString(arena, inner);
        } else try extractSchemaString(arena, value),
        else => return error.InvalidArguments,
    };
    return try objectWith(arena, "schema", .{ .string = schema });
}

fn classifyArgs(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    info: *const v8.FunctionCallbackInfo,
    argc: usize,
) BuildArgsError!std.json.Value {
    if (argc < 1 or argc > 2) return error.InvalidArguments;
    var questions = try self.argJson(arena, context, info, 0);
    var options: ?std.json.Value = if (argc == 2) try self.argJson(arena, context, info, 1) else null;
    if (argc == 1 and questions == .object and isClassifyWrapper(questions.object)) {
        options = questions;
        questions = questions.object.get("questions").?;
    }

    var args = try objectWith(arena, "questions", switch (questions) {
        .string, .array, .object => questions,
        else => return error.InvalidArguments,
    });
    switch (options orelse return args) {
        .string => |selector| try args.object.put(arena, "selector", .{ .string = selector }),
        .object => |opts| {
            if (opts.get("selector")) |s| if (s == .string) try args.object.put(arena, "selector", s);
            if (opts.get("presets")) |p| if (p == .bool) try args.object.put(arena, "presets", p);
        },
        else => return error.InvalidArguments,
    }
    return args;
}

/// `{ questions, selector?, presets? }` rather than a question set that has
/// a question keyed `questions`: alone, a `questions` key whose value reads
/// as one question is the question.
fn isClassifyWrapper(obj: std.json.ObjectMap) bool {
    const inner = obj.get("questions") orelse return false;
    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!std.mem.eql(u8, key, "questions") and !std.mem.eql(u8, key, "selector") and !std.mem.eql(u8, key, "presets")) return false;
    }
    if (obj.count() > 1) return true;
    return switch (inner) {
        .string => false,
        .object => |o| o.get("question") == null,
        else => true,
    };
}

fn extractSchemaString(arena: std.mem.Allocator, value: std.json.Value) error{OutOfMemory}![]const u8 {
    return switch (value) {
        .string => |str| normalizeExtractSchemaString(arena, str),
        .array => |arr| normalizeExtractSchemaString(
            arena,
            try std.json.Stringify.valueAlloc(arena, std.json.Value{ .array = arr }, .{}),
        ),
        else => try std.json.Stringify.valueAlloc(arena, value, .{}),
    };
}

fn normalizeExtractSchemaString(arena: std.mem.Allocator, schema: []const u8) error{OutOfMemory}![]const u8 {
    const trimmed = std.mem.trim(u8, schema, &std.ascii.whitespace);
    if (trimmed.len == 0 or trimmed[0] != '[') return schema;
    return try arena.print("{{\"__root\":{s}}}", .{schema});
}

fn argJson(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    info: *const v8.FunctionCallbackInfo,
    index: u32,
) BuildArgsError!std.json.Value {
    const value = v8.v8__FunctionCallbackInfo__INDEX(info, @intCast(index)) orelse return error.InvalidArguments;
    return self.valueToJson(arena, context, value);
}

fn valueToJson(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    value: *const v8.Value,
) BuildArgsError!std.json.Value {
    const json_string = v8.v8__JSON__Stringify(context, value, null) orelse return error.JsException;
    const json = try self.stringToOwned(arena, json_string);
    if (std.mem.eql(u8, json, "undefined")) return error.InvalidArguments;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch error.InvalidArguments;
}

fn objectWith(arena: std.mem.Allocator, key: []const u8, value: std.json.Value) error{OutOfMemory}!std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(arena, key, value);
    return .{ .object = obj };
}

/// Unwraps only the `__root` sentinel that `normalizeExtractSchemaString` injects
/// for array schemas; a real single-field object schema keeps its shape.
fn normalizeExtractReturnJson(_: *Runtime, arena: std.mem.Allocator, value: []const u8) error{OutOfMemory}![]const u8 {
    if (value.len == 0) return value;

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, value, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return value,
    };
    if (parsed != .object or parsed.object.count() != 1) return value;

    var it = parsed.object.iterator();
    const entry = it.next() orelse return value;
    if (!std.mem.eql(u8, entry.key_ptr.*, "__root")) return value;
    return try std.json.Stringify.valueAlloc(arena, entry.value_ptr.*, .{});
}

fn setReturnString(self: *Runtime, info: *const v8.FunctionCallbackInfo, value: []const u8) void {
    const str = self.env.isolate.initStringHandle(value) catch {
        self.throwRangeError("Invalid string length");
        return;
    };
    self.setReturnValue(info, @ptrCast(str));
}

fn setReturnJson(self: *Runtime, context: *const v8.Context, info: *const v8.FunctionCallbackInfo, value: []const u8) void {
    if (value.len == 0) {
        self.setReturnValue(info, self.env.isolate.initUndefined());
        return;
    }
    const json = self.env.isolate.initStringHandle(value) catch {
        self.throwRangeError("Invalid string length");
        return;
    };
    const parsed = v8.v8__JSON__Parse(context, json) orelse {
        self.throwError("extract returned invalid JSON");
        return;
    };
    self.setReturnValue(info, parsed);
}

fn setReturnValue(_: *Runtime, info: *const v8.FunctionCallbackInfo, value: *const v8.Value) void {
    var rv: v8.ReturnValue = undefined;
    v8.v8__FunctionCallbackInfo__GetReturnValue(info, &rv);
    v8.v8__ReturnValue__Set(rv, value);
}

fn throwError(self: *Runtime, message: []const u8) void {
    _ = v8.v8__Isolate__ThrowException(self.env.isolate.handle, self.env.isolate.createError(message));
}

fn throwRangeError(self: *Runtime, message: []const u8) void {
    _ = v8.v8__Isolate__ThrowException(self.env.isolate.handle, self.env.isolate.createRangeError(message));
}

fn throwTypeError(self: *Runtime, message: []const u8) void {
    _ = v8.v8__Isolate__ThrowException(self.env.isolate.handle, self.env.isolate.createTypeError(message));
}

fn formatCaught(
    self: *Runtime,
    context: *const v8.Context,
    try_catch: *const v8.TryCatch,
    fallback: []const u8,
) RunError![]const u8 {
    const arena = self.call_arena.allocator();
    if (v8.v8__TryCatch__StackTrace(try_catch, context)) |stack_value| {
        const stack = self.valueToString(arena, context, stack_value) catch "";
        if (stack.len > 0) return stack;
    }

    const exception = if (v8.v8__TryCatch__Exception(try_catch)) |exception_value|
        self.valueToString(arena, context, exception_value) catch fallback
    else
        fallback;

    const line: ?u32 = blk: {
        const msg = v8.v8__TryCatch__Message(try_catch) orelse break :blk null;
        const n = v8.v8__Message__GetLineNumber(msg, context);
        break :blk if (n < 0) null else @as(u32, @intCast(n));
    };
    if (line) |n| {
        return arena.print("line {d}: {s}", .{ n, exception }) catch return error.OutOfMemory;
    }
    return try self.dupeError(exception);
}

fn valueToString(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    value: *const v8.Value,
) error{ OutOfMemory, JsException }![]const u8 {
    const string = v8.v8__Value__ToString(value, context) orelse return error.JsException;
    return self.stringToOwned(arena, string);
}

/// Display form for the script's completion value: objects and arrays as JSON
/// (plain coercion gives a useless `[object Object]`), every other value via that
/// coercion. Falls back to coercion when JSON.stringify yields no string — a
/// thrown circular reference, or a value (e.g. a function) that stringifies to
/// `undefined`; the nested TryCatch keeps such a throw from leaking into the
/// caller's scope.
fn displayString(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    value: *const v8.Value,
) error{ OutOfMemory, JsException }![]const u8 {
    if (v8.v8__Value__IsObject(value)) {
        var try_catch: v8.TryCatch = undefined;
        v8.v8__TryCatch__CONSTRUCT(&try_catch, self.env.isolate.handle);
        defer v8.v8__TryCatch__DESTRUCT(&try_catch);
        if (v8.v8__JSON__Stringify(context, value, null)) |json| {
            return self.stringToOwned(arena, json);
        }
    }
    return self.valueToString(arena, context, value);
}

fn stringToOwned(
    self: *Runtime,
    arena: std.mem.Allocator,
    string: *const v8.String,
) error{OutOfMemory}![]const u8 {
    const len: usize = @intCast(v8.v8__String__Utf8Length(string, self.env.isolate.handle));
    const buf = try arena.alloc(u8, len);
    const written = v8.v8__String__WriteUtf8(
        string,
        self.env.isolate.handle,
        buf.ptr,
        buf.len,
        v8.WRITE_REPLACE_INVALID_UTF8,
        null,
    );
    return buf[0..written];
}

fn dupeError(self: *Runtime, message: []const u8) RunError![]const u8 {
    return self.call_arena.allocator().dupe(u8, message) catch error.OutOfMemory;
}

const testing = @import("../testing.zig");

fn runTestScript(runtime: *Runtime, source: []const u8) !void {
    if (try runtime.runSource(source, "agent-runtime-test.js")) |message| {
        std.debug.print("agent script failed:\n{s}\n", .{message});
        return error.AgentScriptFailed;
    }
}

fn cancelRuntimeSoon(runtime: *Runtime) void {
    lp.io.sleep(.fromMilliseconds(10), .awake) catch {};
    runtime.cancel();
}

test "agent script runtime: goto and evaluate dispatch through browser tools" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const page = new Page();
        \\const same = await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\if (same !== page) throw new Error("page.goto should resolve the same page object");
        \\const text = await page.evaluate("document.getElementById('btn').textContent");
        \\if (text !== "Click Me") throw new Error("evaluate ran in the wrong context: " + text);
    );

    const frame = testing.test_session.currentFrame().?;
    try testing.expect(std.mem.find(u8, frame.url, "/src/browser/tests/mcp_actions.html") != null);
}

test "agent script runtime: page.getCookies returns cookie objects, also in a read-only run" {
    defer testing.test_session.closeAllPages();
    defer testing.test_session.cookie_jar.clearRetainingCapacity();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();
    runtime.read_only = true;

    try testing.test_session.cookie_jar.populateFromResponse("http://localhost:9582", "session=abc; Path=/; HttpOnly");
    try testing.test_session.cookie_jar.populateFromResponse("http://other.test/", "tracking=xyz; Path=/");
    // Expired after it was stored, on a host the script never requests, so only
    // `getCookies` itself can purge it.
    try testing.test_session.cookie_jar.populateFromResponse("http://other.test/", "stale=old; Path=/");
    var it = testing.test_session.cookie_jar.iterator();
    while (it.next()) |c| {
        if (std.mem.eql(u8, c.name, "stale")) c.expires = 1;
    }

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\const own = page.getCookies();
        \\if (!Array.isArray(own) || own.length !== 1) throw new Error("own: " + JSON.stringify(own));
        \\const c = own[0];
        \\if (c.name !== "session" || c.value !== "abc" || c.domain !== "localhost" || c.path !== "/" || c.httpOnly !== true)
        \\  throw new Error("cookie: " + JSON.stringify(c));
        \\const other = page.getCookies({ url: "http://other.test/" });
        \\if (other.length !== 1 || other[0].name !== "tracking") throw new Error("other: " + JSON.stringify(other));
        \\if (page.getCookies({ all: true }).length !== 2) throw new Error("all");
        \\const none = page.getCookies({ url: "http://nope.test/" });
        \\if (!Array.isArray(none) || none.length !== 0) throw new Error("none: " + JSON.stringify(none));
    );
}

test "agent script runtime: page.setCookies restores what page.getCookies saved" {
    defer testing.test_session.closeAllPages();
    defer testing.test_session.cookie_jar.clearRetainingCapacity();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try testing.test_session.cookie_jar.populateFromResponse("http://localhost:9582", "session=abc; Path=/; HttpOnly; SameSite=Strict");
    try testing.test_session.cookie_jar.populateFromResponse("http://other.test/", "tracking=xyz; Domain=other.test; Path=/; Max-Age=3600");

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\const saved = page.getCookies({ all: true });
        \\if (saved.length !== 2) throw new Error("saved: " + JSON.stringify(saved));
        \\page.setCookies({ cookies: saved.map((c) => ({ ...c, expires: 1 })) });
        \\const gone = page.getCookies({ all: true });
        \\if (gone.length !== 0) throw new Error("gone: " + JSON.stringify(gone));
        \\page.setCookies({ cookies: saved });
        \\const back = page.getCookies({ all: true });
        \\if (JSON.stringify(back) !== JSON.stringify(saved)) throw new Error("back: " + JSON.stringify(back));
    );
}

test "agent script runtime: page.classify executes presets, categories and structured questions" {
    defer testing.test_session.closeAllPages();

    const mock = try testing.MockDecisions.start(testing.arena_allocator);
    defer mock.stop();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\
        \\const presets = await page.classify({ isBlocked: true, isCaptcha: true });
        \\if (typeof presets !== "object" || presets === null) throw new Error("expected presets to return an object");
        \\if (presets.isBlocked !== 0.95) throw new Error("expected isBlocked === 0.95, got " + presets.isBlocked);
        \\if (presets.isCaptcha !== 0.05) throw new Error("expected isCaptcha === 0.05, got " + presets.isCaptcha);
        \\
        \\// An empty object asks every preset; the mock answers isBlocked and isCaptcha only.
        \\const all = await page.classify({});
        \\if (all.isBlocked !== 0.95) throw new Error("expected all.isBlocked === 0.95, got " + all.isBlocked);
        \\if (all.isConsentWall !== null) throw new Error("expected all.isConsentWall === null, got " + all.isConsentWall);
        \\if (!("isEmptyCatalog" in all)) throw new Error("expected every preset key in the answer");
        \\
        \\const category = await page.classify(["product", "catalog"]);
        \\if (category !== "product") throw new Error("expected category === 'product', got " + category);
        \\
        \\const checks = await page.classify({ is_blocked: "Is it blocked?" });
        \\if (checks.is_blocked !== 0.95) throw new Error("expected is_blocked === 0.95, got " + checks.is_blocked);
        \\const named = await page.classify({ questions: "Is it blocked?" });
        \\if (!("questions" in named)) throw new Error("expected a question keyed questions, got " + JSON.stringify(named));
        \\
        \\const details = await page.classify({ page_type: { question: "What is it?", options: ["product", "catalog"] } });
        \\if (details.page_type.choice !== "product") throw new Error("expected details.page_type.choice === 'product'");
        \\if (details.page_type.confidence !== 0.9) throw new Error("expected details.page_type.confidence === 0.9");
        \\
        \\const both = await page.classify({ page_type: { question: "What is it?", options: ["product", "catalog"] } }, { presets: true });
        \\if (both.page_type.choice !== "product") throw new Error("expected page_type beside the presets");
        \\if (both.isBlocked !== 0.95) throw new Error("expected isBlocked among the presets, got " + both.isBlocked);
        \\
        \\const scored = await page.classify({ completeness: { question: "How complete?", levels: ["empty", "partial", "full"] } });
        \\if (scored.completeness.level !== "full") throw new Error("expected level === 'full', got " + scored.completeness.level);
        \\if (scored.completeness.probabilities.full !== 0.85) throw new Error("expected probabilities keyed by level label");
    );
}

test "agent script runtime: page.classify missing API key throws" {
    defer testing.test_session.closeAllPages();

    const mock = testing.MockDecisions.startWithoutKey();
    defer mock.stop();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\let caught = false;
        \\try {
        \\  await page.classify({ isBlocked: true });
        \\} catch (err) {
        \\  caught = true;
        \\  if (!err.message.includes("TYPESAFE_API_KEY")) throw new Error("unexpected error: " + err.message);
        \\}
        \\if (!caught) throw new Error("expected classify without API key to throw");
    );
}

test "agent script runtime: Page must be called with new" {
    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    const message = (try runtime.runSource("Page();", "agent-runtime-page-no-new.js")).?;
    try testing.expect(std.mem.find(u8, message, "must be called with new") != null);
}

test "agent script runtime: a method on an un-navigated page errors" {
    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    const message = (try runtime.runSource(
        \\const page = new Page();
        \\page.extract({ btn: "#btn" });
    , "agent-runtime-not-navigated.js")).?;
    try testing.expect(std.mem.find(u8, message, "not navigated") != null);
}

test "agent script runtime: page.close stales the handle" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    // After close() the wrapper is stale; a later method call must error rather
    // than silently hit whatever page happens to be current.
    const message = (try runtime.runSource(
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\page.close();
        \\page.extract({ btn: "#btn" });
    , "agent-runtime-close.js")).?;
    try testing.expect(std.mem.find(u8, message, "closed") != null);
}

test "agent script runtime: parallel gotos coexist and route per page" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    // Sibling pages stay live; each handle's tools must read its own page.
    try runTestScript(runtime,
        \\const a = new Page();
        \\const b = new Page();
        \\await Promise.all([
        \\  a.goto("http://localhost:9582/src/browser/tests/mcp_actions.html"),
        \\  b.goto("http://localhost:9582/src/browser/tests/runner/runner1.html"),
        \\]);
        \\const da = a.extract({ btn: "#btn" });
        \\const db = b.extract({ s0: "#sel0" });
        \\if (da.btn !== "Click Me") throw new Error("page a read wrong page: " + JSON.stringify(da));
        \\if (db.s0 !== "selector-0-content") throw new Error("page b read wrong page: " + JSON.stringify(db));
    );
}

test "agent script runtime: evaluates awaited together overlap their fetches" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    // Each counts how many are in flight at once: one after the other, the
    // most would be 1.
    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\const one = () => page.evaluate(`
        \\  window.inFlight = (window.inFlight || 0) + 1;
        \\  window.most = Math.max(window.most || 0, window.inFlight);
        \\  const response = await fetch(location.href);
        \\  window.inFlight--;
        \\  return response.status + ":" + window.most;
        \\`);
        \\const got = await Promise.all([one(), one(), one(), one()]);
        \\if (got.join() !== "200:4,200:4,200:4,200:4") throw new Error("evaluates did not overlap: " + got.join());
    );
}

test "agent script runtime: concurrent evaluates keep each other's lp keys" {
    defer testing.test_session.closeAllPages();
    defer {
        const store = &testing.test_session.bridge_store;
        var it = store.iterator();
        while (it.next()) |kv| {
            testing.test_app.allocator.free(kv.key_ptr.*);
            testing.test_app.allocator.free(kv.value_ptr.*);
        }
        store.clearRetainingCapacity();
    }

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const a = new Page();
        \\const b = new Page();
        \\await Promise.all([
        \\  a.goto("http://localhost:9582/src/browser/tests/mcp_actions.html"),
        \\  b.goto("http://localhost:9582/src/browser/tests/runner/runner1.html"),
        \\]);
        \\await a.evaluate("lp.kept = 1; lp.dropped = 1");
        \\const wait = (ms) => `await new Promise((resolve) => setTimeout(resolve, ${ms}));`;
        \\
        \\// Both start from the same store; b finishes last, without a's keys.
        \\await Promise.all([
        \\  a.evaluate(`lp.from_a = "a"; delete lp.dropped; ${wait(5)}`),
        \\  b.evaluate(`lp.from_b = "b"; ${wait(20)}`),
        \\]);
        \\const across = JSON.parse(await a.evaluate("JSON.stringify(lp)"));
        \\if (across.kept !== 1 || across.from_a !== "a" || across.from_b !== "b" || "dropped" in across) throw new Error("across pages: " + JSON.stringify(across));
        \\
        \\// On one page, the second evaluate must not reset what the first wrote.
        \\await Promise.all([
        \\  a.evaluate(`lp.first = 1; ${wait(10)} lp.late = 1;`),
        \\  a.evaluate(`lp.second = 2;`),
        \\]);
        \\const lp = JSON.parse(await b.evaluate("JSON.stringify(lp)"));
        \\if (lp.first !== 1 || lp.late !== 1 || lp.second !== 2 || lp.kept !== 1 || "dropped" in lp) throw new Error("one page: " + JSON.stringify(lp));
    );
}

test "agent script runtime: goto and evaluate name the argument they reject" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const location = "http://localhost:9582/src/browser/tests/mcp_actions.html";
        \\const page = new Page();
        \\await page.goto(location);
        \\const message = (call) => call().then(() => "resolved", (e) => e.message);
        \\const missing = await message(() => page.evaluate({}));
        \\if (missing !== "missing required argument 'script'") throw new Error(missing);
        \\const mistyped = await message(() => page.evaluate({ script: 5 }));
        \\if (mistyped !== "argument 'script' must be a string, got integer 5") throw new Error(mistyped);
        \\if (await page.evaluate({ Script: "1 + 1" }) !== "2") throw new Error("PascalCase key");
        \\const no_url = await message(() => new Page().goto({}));
        \\if (no_url !== "missing required argument 'url'") throw new Error(no_url);
        \\const bad_timeout = await message(() => page.goto(location, { timeout: "soon" }));
        \\if (!bad_timeout.startsWith("argument 'timeout' must be")) throw new Error(bad_timeout);
        \\if (!(await page.evaluate("location.pathname")).endsWith("/mcp_actions.html")) throw new Error("a rejected goto replaced the page");
    );
}

test "agent script runtime: pending evaluates settle on their own page" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const a = new Page();
        \\const b = new Page();
        \\await Promise.all([
        \\  a.goto("http://localhost:9582/src/browser/tests/mcp_actions.html"),
        \\  b.goto("http://localhost:9582/src/browser/tests/runner/runner1.html"),
        \\]);
        \\const later = "new Promise((resolve) => setTimeout(() => resolve(location.pathname), 20))";
        \\const [pa, pb] = await Promise.all([a.evaluate(later), b.evaluate(later)]);
        \\if (!pa.endsWith("/mcp_actions.html")) throw new Error("page a: " + pa);
        \\if (!pb.endsWith("/runner1.html")) throw new Error("page b: " + pb);
        \\// An object comes back as JSON text, as it does from a value that isn't a promise.
        \\const obj = await a.evaluate("new Promise((resolve) => setTimeout(() => resolve({ n: 1 }), 5))");
        \\if (obj !== '{"n":1}') throw new Error("object: " + obj);
    );
}

test "agent script runtime: a pending evaluate rejects with the page's reason, or when its page goes away" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\const rejected = await page.evaluate("new Promise((_, reject) => setTimeout(() => reject(new Error('page said no')), 5))").then(() => null, (e) => e.message);
        \\if (rejected === null || !rejected.includes("page said no")) throw new Error("rejection: " + rejected);
        \\
        \\const never = page.evaluate("new Promise(() => {})");
        \\await page.goto("http://localhost:9582/src/browser/tests/runner/runner1.html");
        \\const gone = await never.then(() => null, (e) => e.message);
        \\if (gone === null || !gone.includes("navigated or closed")) throw new Error("navigation: " + gone);
        \\if (await page.evaluate("location.pathname.split('/').pop()") !== "runner1.html") throw new Error("page unusable after the rejection");
        \\
        \\const timedOut = await page.evaluate("new Promise(() => {})", { timeout: 50 }).then(() => null, (e) => e.message);
        \\if (timedOut === null || !timedOut.includes("timed out")) throw new Error("timeout: " + timedOut);
    );
}

test "agent script runtime: a script can end with an evaluate still pending" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    var returned: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    runtime.result_sink = &returned.writer;

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\page.evaluate("new Promise(() => {})");
        \\return "done";
    );
    try testing.expectString("done\n", returned.written());
    try testing.expectEqual(0, runtime.pending_evaluates.items.len);

    // And the next run starts clean.
    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\if (await page.evaluate("Promise.resolve(2)") !== "2") throw new Error("second run");
    );
}

test "agent script runtime: goto resolves $LP_* placeholders" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    _ = setenv(@constCast("LP_RUNTIME_GOTO_BASE"), @constCast("http://localhost:9582"), 1);
    defer _ = unsetenv(@constCast("LP_RUNTIME_GOTO_BASE"));

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("$LP_RUNTIME_GOTO_BASE/src/browser/tests/mcp_actions.html");
        \\const { btn } = page.extract({ btn: "#btn" });
        \\if (btn !== "Click Me") throw new Error("wrong page: " + btn);
    );
}

extern fn setenv(name: [*:0]u8, value: [*:0]u8, override: c_int) c_int;
extern fn unsetenv(name: [*:0]u8) c_int;

test "agent script runtime: goto with invalid arguments rejects instead of crashing" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    // A goto that fails to start (vs. mid-flight) settles on the startGoto
    // path, with the argument diagnostic a blocking call would give.
    try runTestScript(runtime,
        \\const page = new Page();
        \\let caught = "";
        \\try { await page.goto(null); } catch (e) { caught = String(e); }
        \\if (caught !== "Error: missing required argument 'url'") throw new Error("expected the missing url, got: " + caught);
    );
}

test "agent script runtime: a tool-triggered navigation keeps the handle routable" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    // click commits a replacement Page mid-call; the frame override and the
    // handle's frame id must both survive the swap.
    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_nav.html");
        \\page.click("#navlink");
        \\const href = await page.evaluate("location.href");
        \\if (href !== "about:blank") throw new Error("expected about:blank, got: " + href);
    );
}

test "agent script runtime: re-goto on the same page object replaces its page" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\await page.goto("http://localhost:9582/src/browser/tests/runner/runner1.html");
        \\const data = page.extract({ s1: "#sel1" });
        \\if (data.s1 !== "selector-1-content") throw new Error("re-goto did not replace the page: " + JSON.stringify(data));
    );
}

test "agent script runtime: a relative goto resolves only against its own page" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const a = new Page();
        \\await a.goto("http://localhost:9582/src/browser/tests/mcp_nav.html");
        \\await a.evaluate("window.marker = 'kept'");
        \\await a.goto("#top");
        \\const kept = await a.evaluate("window.marker + ' ' + location.hash");
        \\if (kept !== "kept #top") throw new Error("a fragment goto reloaded the page: " + kept);
        \\await a.goto("/src/browser/tests/mcp_actions.html");
        \\const path = await a.evaluate("location.pathname");
        \\if (path !== "/src/browser/tests/mcp_actions.html") throw new Error("re-goto resolved wrong: " + path);
        \\let caught = "";
        \\try {
        \\  await new Page().goto("/src/browser/tests/mcp_nav.html");
        \\} catch (e) {
        \\  caught = String(e);
        \\}
        \\if (caught === "") throw new Error("a fresh page resolved a relative url against another page");
    );
}

test "agent script runtime: a failed navigation rejects the goto promise" {
    testing.silenceLog(&.{.frame});

    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    // An unreachable URL must reject (not hang); the short timeout bounds it.
    try runTestScript(runtime,
        \\let caught = "";
        \\try {
        \\  await new Page().goto("http://localhost:65534/", { timeout: 2000 });
        \\} catch (e) {
        \\  caught = String(e);
        \\}
        \\if (!caught.toLowerCase().includes("navigation")) throw new Error("expected a navigation rejection, got: " + caught);
    );
}

test "agent script runtime: goto timeout bounds a navigation blocked on a slow parser-blocking script" {
    testing.silenceLog(&.{ .frame, .http });

    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    // The page's <script src> answers after 3s and the goto deadline is 300ms:
    // the fetch is in flight inside the tick, so without the sync deadline the
    // wait only ends at the script's response.
    try runTestScript(runtime,
        \\const t0 = Date.now();
        \\let caught = "";
        \\const page = new Page();
        \\try {
        \\  await page.goto("http://localhost:9582/goto_timeout/page.html?delay_ms=3000", { timeout: 300 });
        \\} catch (e) {
        \\  caught = String(e);
        \\}
        \\const elapsed = Date.now() - t0;
        \\if (!caught.toLowerCase().includes("timed out")) throw new Error("expected a timeout rejection, got: " + caught);
        \\if (elapsed < 250) throw new Error("goto rejected too early: " + elapsed + "ms");
        \\if (elapsed > 2000) throw new Error("goto deadline not honored, rejected at " + elapsed + "ms");
        \\// The document started parsing before the timeout, so it stays readable.
        \\const first = page.extract({ status: "#status" });
        \\if (first.status !== "pending") throw new Error("expected partial page status 'pending', got: " + JSON.stringify(first));
    );
}

test "agent script runtime: re-goto timeout keeps the new partial page" {
    testing.silenceLog(&.{ .frame, .http });

    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\let caught = "";
        \\try {
        \\  await page.goto("http://localhost:9582/goto_timeout/page.html?delay_ms=3000", { timeout: 300 });
        \\} catch (e) {
        \\  caught = String(e);
        \\}
        \\if (!caught.toLowerCase().includes("timed out")) throw new Error("expected timeout, got: " + caught);
        \\const data = page.extract({ status: "#status" });
        \\if (data.status !== "pending") throw new Error("expected new partial page after re-goto timeout, got: " + JSON.stringify(data));
    );
}

test "agent script runtime: failed goto leaves handle unbound and no orphan page" {
    testing.silenceLog(&.{ .frame, .http });

    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:65534/", { timeout: 1000 }).then(
        \\  () => { throw new Error("expected goto to fail"); },
        \\  () => {},
        \\);
        \\let err = "";
        \\try {
        \\  page.extract({ body: "body" });
        \\} catch (e) {
        \\  err = String(e);
        \\}
        \\if (!err.includes("page is not navigated")) throw new Error("expected unbound handle after failed goto, got: " + err);
    );
    try testing.expectEqual(@as(usize, 0), testing.test_session.pages.items.len);
}

test "agent script runtime: goto resolves when the load completes within the timeout" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    // The same blocking-script page, but the script answers well inside the
    // deadline: the navigation must resolve and the blocking script must have
    // run before the promise settled.
    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/goto_timeout/page.html?delay_ms=100", { timeout: 15000 });
        \\const status = await page.evaluate("document.getElementById('status').textContent");
        \\if (status !== "script ran") throw new Error("blocking script did not run before load: '" + status + "'");
    );
}

test "agent script runtime: extract returns a JavaScript object" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\const data = page.extract({
        \\  button: "#btn",
        \\  options: [{
        \\    selector: "#sel option",
        \\    limit: 2,
        \\    fields: {
        \\      text: "",
        \\      value: { attr: "value" }
        \\    }
        \\  }]
        \\});
        \\if (typeof data !== "object" || data === null || Array.isArray(data)) throw new Error("extract did not return an object");
        \\if (data.button !== "Click Me") throw new Error("unexpected button text: " + data.button);
        \\if (data.options.length !== 2) throw new Error("unexpected option count: " + data.options.length);
        \\if (data.options[1].value !== "opt2") throw new Error("unexpected option value: " + data.options[1].value);
        \\const options = page.extract({
        \\  options: [{
        \\    selector: "#sel option",
        \\    limit: 2,
        \\    fields: {
        \\      text: "",
        \\      value: { attr: "value" }
        \\    }
        \\  }]
        \\});
        \\if (typeof options !== "object" || options === null || Array.isArray(options)) throw new Error("single object field should stay an object");
        \\if (options.options[0].text !== "Option 1") throw new Error("unexpected option text: " + options.options[0].text);
        \\const direct = page.extract([{ selector: "#sel option", limit: 1 }]);
        \\if (!Array.isArray(direct)) throw new Error("array schema should return an array");
        \\if (direct[0] !== "Option 1") throw new Error("unexpected direct array extract: " + direct[0]);
        \\const saveField = page.extract({ save: "#btn" });
        \\if (saveField.save !== "Click Me") throw new Error("top-level save field should be schema data");
        \\let rejectedSaveOption = false;
        \\try {
        \\  page.extract({ schema: { button: "#btn" }, save: "snap" });
        \\} catch (err) {
        \\  rejectedSaveOption = true;
        \\}
        \\if (!rejectedSaveOption) throw new Error("extract save option should be rejected");
    );
}

test "agent script runtime: extract tolerates list selectors that match nothing" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\const empty = page.extract({ comments: [{ selector: ".no-such-element", fields: { text: "" } }] });
        \\if (!Array.isArray(empty.comments) || empty.comments.length !== 0) throw new Error("empty list selector should yield an empty array, not throw");
        \\const bare = page.extract([".no-such-element"]);
        \\if (!Array.isArray(bare) || bare.length !== 0) throw new Error("bare empty array schema should yield an empty array");
        \\const mixed = page.extract({ button: "#btn", comments: [".no-such-element"] });
        \\if (mixed.button !== "Click Me" || mixed.comments.length !== 0) throw new Error("a matched scalar beside an empty list should still resolve");
        \\let threwOnAllNull = false;
        \\try {
        \\  page.extract({ missing: "#does-not-exist" });
        \\} catch (err) {
        \\  threwOnAllNull = true;
        \\}
        \\if (!threwOnAllNull) throw new Error("an all-null scalar schema should still throw");
    );
}

test "agent script runtime: extract warns on partial selector misses" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    var sink: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    runtime.console_sink = &sink.writer;

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\await page.evaluate("const d = document.createElement('div'); d.id = 'empty'; document.body.append(d);");
        \\// All matching, empty nested selector, empty textContent, empty list, and missing attr on a matched node emit no warning.
        \\const clean = page.extract({
        \\  button: "#btn",
        \\  missingAttr: { selector: "#btn", attr: "data-nonexistent" },
        \\  emptyList: [".no-such-element"],
        \\  emptyText: "#empty",
        \\  nestedEmpty: { selector: "#btn", fields: { text: "" } },
        \\});
        \\if (clean.button !== "Click Me" || clean.missingAttr !== null || clean.emptyText !== "" || clean.nestedEmpty.text !== "Click Me") {
        \\  throw new Error("unexpected clean extract: " + JSON.stringify(clean));
        \\}
    );
    try testing.expectString("", sink.written());

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\const partial = page.extract({
        \\  button: "#btn",
        \\  availability: ".availability",
        \\  missingObj: { selector: ".missing-obj", attr: "href" },
        \\});
        \\if (partial.button !== "Click Me" || partial.availability !== null || partial.missingObj !== null) {
        \\  throw new Error("unexpected partial extract: " + JSON.stringify(partial));
        \\}
    );
    try testing.expectString(
        "warning: page.extract: selector matched no element for fields: availability, missingObj\n",
        sink.written(),
    );
    sink.clearRetainingCapacity();

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\const single = page.extract({ button: "#btn", price: ".price" });
        \\if (single.button !== "Click Me" || single.price !== null) {
        \\  throw new Error("unexpected single miss extract: " + JSON.stringify(single));
        \\}
    );
    try testing.expectString(
        "warning: page.extract: selector matched no element for field: price\n",
        sink.written(),
    );
    sink.clearRetainingCapacity();

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\let threw = false;
        \\try {
        \\  page.extract({ onlyMissing: ".does-not-exist" });
        \\} catch (err) {
        \\  threw = true;
        \\}
        \\if (!threw) throw new Error("all-miss extract should still throw");
    );
    try testing.expectString("", sink.written());
}

test "agent script runtime: strict-mode scripts can call primitives" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\"use strict";
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\const text = await page.evaluate("document.getElementById('btn').textContent");
        \\if (text !== "Click Me") throw new Error("strict-mode evaluate failed: " + text);
    );
}

test "agent script runtime: promise microtasks run to completion" {
    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\globalThis.microtaskRan = false;
        \\Promise.resolve().then(() => { globalThis.microtaskRan = true; });
        \\if (globalThis.microtaskRan) throw new Error("microtask ran before the checkpoint");
    );

    try runTestScript(runtime,
        \\if (!globalThis.microtaskRan) throw new Error("microtask did not run after the script");
    );
}

test "agent script runtime: primitives re-entered from argument callbacks stay isolated" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    var sink: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    runtime.console_sink = &sink.writer;

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\// toJSON re-enters a primitive mid-marshal; the outer extract must still see "#btn".
        \\const data = page.extract({ button: { toJSON() { page.waitForSelector("#btn"); return "#btn"; } } });
        \\if (data.button !== "Click Me") throw new Error("re-entrant extract corrupted: " + JSON.stringify(data));
        \\// toString re-enters a primitive mid-loop; the console buffer must survive.
        \\let probed = 0;
        \\console.log("value", { toString() { probed += 1; page.waitForSelector("#btn"); return "ok"; } }, "tail");
        \\if (probed !== 1) throw new Error("console toString re-entry not exercised");
    );
    try testing.expectString("value ok tail\n", sink.written());
}

test "agent script runtime: cancel interrupts local JavaScript" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    // After an `await` the loop runs inside a microtask checkpoint.
    for ([_][]const u8{ "while (true) {}", "await null;\nwhile (true) {}" }) |source| {
        const thread = try std.Thread.spawn(.{}, cancelRuntimeSoon, .{runtime});
        defer thread.join();
        try testing.expect(try runtime.runSource(source, "agent-runtime-cancel-test.js") != null);
    }

    var returned: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    runtime.result_sink = &returned.writer;
    try testing.expectEqual(null, try runtime.runSource("return 'ok';", "agent-runtime-cancel-test.js"));
    try testing.expectString("ok\n", returned.written());
}

test "agent script runtime: read_only refuses tools that act, and names the first" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();
    runtime.read_only = true;

    // Reads run; the click throws before it reaches the page, however it is spelled.
    const message = try runtime.runSource(
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\if (page.extract({ btn: "#btn" }).btn !== "Click Me") throw new Error("read failed");
        \\try { page["click"]("#btn"); } catch {}
        \\page.press("Enter");
    , "read-only-test.js");
    try testing.expect(message != null);
    try testing.expectEqual(BrowserTool.click, runtime.refused.?);

    var returned: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    runtime.result_sink = &returned.writer;
    runtime.read_only = false;
    try testing.expectEqual(null, try runtime.runSource("return 1;", "read-only-test.js"));
    try testing.expectString("1\n", returned.written());
    try testing.expectEqual(null, runtime.refused);
}

test "agent script runtime: runCaptured puts back the $LP_* values its calls substituted" {
    defer testing.test_session.closeAllPages();
    _ = testing.setenv(@constCast("LP_RUN_SCRUB"), @constCast("hunter22"), 1);
    defer _ = testing.unsetenv(@constCast("LP_RUN_SCRUB"));
    _ = testing.setenv(@constCast("LP_RUN_UNUSED"), @constCast("Page tools"), 1);
    defer _ = testing.unsetenv(@constCast("LP_RUN_UNUSED"));

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    var stream: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const Observer = struct {
        fn notify(context: *anyopaque, _: ConsoleMethod, line: []const u8) void {
            const w: *std.Io.Writer.Allocating = @ptrCast(@alignCast(context));
            w.writer.print("{s}\n", .{line}) catch {};
        }
    };
    runtime.console_observer = .{ .context = &stream, .notify = Observer.notify };

    // The script itself sees the value; what it reports doesn't.
    const ok = try runtime.runCaptured(testing.arena_allocator,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/webmcp/page_tools.html?k=$LP_RUN_SCRUB");
        \\const url = await page.evaluate("location.href");
        \\if (!url.endsWith("hunter22")) throw new Error("not substituted");
        \\console.log(url, "Page tools");
        \\return url;
    , "scrub-test.js", 4096);
    try testing.expectEqual(null, ok.message);
    try testing.expectString("http://localhost:9582/src/browser/tests/webmcp/page_tools.html?k=$LP_RUN_SCRUB Page tools\n", ok.console);
    try testing.expectString(ok.console, stream.written());
    try testing.expectString("http://localhost:9582/src/browser/tests/webmcp/page_tools.html?k=$LP_RUN_SCRUB\n", ok.returned);

    const failed = try runtime.runCaptured(testing.arena_allocator,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/webmcp/page_tools.html?k=$LP_RUN_SCRUB");
        \\throw new Error(await page.evaluate("location.href"));
    , "scrub-test.js", 4096);
    try testing.expect(std.mem.find(u8, failed.message.?, "?k=$LP_RUN_SCRUB") != null);
    try testing.expect(std.mem.find(u8, failed.message.?, "hunter22") == null);
}

test "agent script runtime: timeout_ms cancels a run that outlives it" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    runtime.timeout_ms = 50;
    try testing.expect(try runtime.runSource("while (true) {}", "agent-runtime-timeout-test.js") != null);
    try testing.expect(runtime.timed_out);

    try testing.expectEqual(null, try runtime.runSource("void 0;", "agent-runtime-timeout-test.js"));
    try testing.expect(!runtime.timed_out);
}

test "agent script runtime: agent variables persist and page globals are isolated" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\globalThis.counter = 1;
        \\if (typeof window !== "undefined") throw new Error("window leaked into agent runtime");
        \\if (typeof document !== "undefined") throw new Error("document leaked into agent runtime");
        \\await new Page().goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\globalThis.counter += 1;
        \\if (globalThis.counter !== 2) throw new Error("agent global state did not persist");
    );

    try runTestScript(runtime,
        \\globalThis.counter += 1;
        \\if (globalThis.counter !== 3) throw new Error("agent global state was reset between scripts");
    );
}

test "agent script runtime: page evaluate cannot see agent primitives or bindings" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const agentOnly = "secret";
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\if (await page.evaluate("typeof Page") !== "undefined") throw new Error("agent primitive leaked to page evaluate");
        \\if (await page.evaluate("typeof agentOnly") !== "undefined") throw new Error("agent binding leaked to page evaluate");
        \\if (await page.evaluate("typeof document") !== "object") throw new Error("page evaluate did not run in the page context");
    );
}

test "agent script runtime: console is available in agent context" {
    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    var sink: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    runtime.console_sink = &sink.writer;

    try runTestScript(runtime,
        \\if (typeof console !== "object") throw new Error("missing console");
        \\if (typeof console.log !== "function") throw new Error("missing console.log");
        \\console.log("agent console ready");
    );
    try testing.expectString("agent console ready\n", sink.written());
}

test "agent script runtime: tool errors throw and stop execution" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    const message = (try runtime.runSource(
        \\globalThis.marker = "before";
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\page.click({ selector: "#does-not-exist" });
        \\globalThis.marker = "after";
    , "agent-runtime-failure.js")).?;

    try testing.expect(std.mem.find(u8, message, "click") != null or
        std.mem.find(u8, message, "NodeNotFound") != null or
        std.mem.find(u8, message, "#does-not-exist") != null);

    try runTestScript(runtime,
        \\if (globalThis.marker !== "before") throw new Error("script continued after tool failure");
    );
}

// Complements the fixture-driven MCP test in tools.zig with nodes created at
// runtime.
test "agent script runtime: mousedown focus follows mouse-focusability rules" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\const active = () => page.evaluate("document.activeElement === document.body ? 'body' : document.activeElement.id");
        \\const expectActive = async (id, what) => { const got = await active(); if (got !== id) throw new Error(what + " (active: " + got + ")"); };
        \\await page.evaluate(`
        \\  const add = (tag, id, attrs = {}, parent = document.body, ns = null) => {
        \\    const e = ns ? document.createElementNS(ns, tag) : document.createElement(tag);
        \\    e.id = id;
        \\    for (const [k, v] of Object.entries(attrs)) e.setAttribute(k, v);
        \\    parent.appendChild(e);
        \\    return e;
        \\  };
        \\  add('span', 'dynChild', {}, add('div', 'dynFocus', { tabindex: '0' })).textContent = 'x';
        \\  add('div', 'dynNeg', { tabindex: '-1' }).textContent = 'neg';
        \\  add('div', 'dynBad', { tabindex: 'abc' }).textContent = 'bad';
        \\  add('button', 'dynBadBtn', { tabindex: 'abc' });
        \\  add('button', 'toolbarBtn').addEventListener('mousedown', (e) => e.preventDefault());
        \\  add('input', 'dynLabInp');
        \\  add('label', 'dynLabel', { for: 'dynLabInp' }).textContent = 'lab';
        \\  add('span', 'dynHostSpan', {}, add('div', 'dynHost', { contenteditable: 'true' })).textContent = 'hs';
        \\  add('span', 'dynInnerSpan', {}, add('div', 'dynInner', { contenteditable: 'true' }, add('div', 'dynOuter', { contenteditable: 'true' }))).textContent = 'is';
        \\  add('span', 'dynGapSpan', {}, add('p', 'dynGapInner', { contenteditable: 'true' }, add('section', 'dynGapMid', {}, add('div', 'dynGapOuter', { contenteditable: 'true' })))).textContent = 'gs';
        \\  add('span', 'dynIslandSpan', {}, add('p', 'dynIsland', { contenteditable: 'false', tabindex: '0' }, add('div', 'dynIslandHost', { contenteditable: 'true' }))).textContent = 'ls';
        \\  add('span', 'dynReentrySpan', {}, add('b', 'dynReentry', { contenteditable: 'true' }, add('p', 'dynReentryOff', { contenteditable: 'false' }, add('div', 'dynReentryHost', { contenteditable: 'true' })))).textContent = 'rs';
        \\  const SVG = 'http://www.w3.org/2000/svg';
        \\  add('rect', 'dynSvgRect', { tabindex: '0', width: '100', height: '40' }, add('svg', 'dynSvg', {}, document.body, SVG), SVG);
        \\`);
        \\page.click("#dynChild");
        \\await expectActive("dynFocus", "child click did not focus tabindex ancestor");
        \\page.click("#dynNeg");
        \\await expectActive("dynNeg", "tabindex=-1 was not mouse-focusable");
        \\page.click("#dynBad");
        \\await expectActive("body", "unparsable tabindex was mouse-focusable");
        \\page.click("#dynBadBtn");
        \\await expectActive("dynBadBtn", "unparsable tabindex on a native button lost native mousedown focusability");
        \\// Toolbar idiom: preventDefault() on mousedown preserves existing focus.
        \\page.click("#inp");
        \\await expectActive("inp", "setup failed");
        \\page.click("#toolbarBtn");
        \\await expectActive("inp", "preventDefault on mousedown did not protect focus");
        \\// Label click focuses its labeled control.
        \\page.click("#dynLabel");
        \\await expectActive("dynLabInp", "clicking label did not focus its control");
        \\// Verified against Chrome.
        \\page.click("#dynHostSpan");
        \\await expectActive("dynHost", "span inside contenteditable did not focus host");
        \\page.click("#dynInnerSpan");
        \\await expectActive("dynOuter", "nested contenteditable did not focus the outer host");
        \\page.click("#dynGapSpan");
        \\await expectActive("dynGapOuter", "an ancestor without contenteditable split the editable region");
        \\page.click("#dynIslandSpan");
        \\await expectActive("dynIsland", "contenteditable=false island did not take its own focus");
        \\page.click("#dynReentrySpan");
        \\await expectActive("dynReentry", "contenteditable inside a false island did not focus its own host");
        \\// An explicit tabindex is focusable on a non-HTML element too.
        \\page.click("#inp");
        \\page.click("#dynSvgRect");
        \\await expectActive("dynSvgRect", "svg [tabindex] click did not focus the svg element");
    );
}

test "agent script runtime: builtin argument marshalling (positional + options)" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\// The reported bug: Playwright-style goto(url, options) must merge, not throw.
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html", { timeout: 5000 });
        \\// waitForState: single required param, positional like waitForSelector.
        \\if (!page.waitForState("load").includes("reached")) throw new Error("waitForState positional failed");
        \\// Object form still works; re-navigation rebinds the same page object.
        \\await page.goto({ url: "http://localhost:9582/src/browser/tests/mcp_actions.html", timeout: 5000 });
        \\// Single selector positional.
        \\page.click("#btn");
        \\if (await page.evaluate("String(window.clicked)") !== "true") throw new Error("click positional failed");
        \\// Two positionals: selector, value.
        \\page.fill("#inp", "hello");
        \\if (await page.evaluate("window.inputVal") !== "hello") throw new Error("fill two-positional failed");
        \\page.selectOption("#sel", "opt2");
        \\if (await page.evaluate("window.selChanged") !== "opt2") throw new Error("selectOption two-positional failed");
        \\// Bool positional, and the default-true shorthand when omitted.
        \\if (!page.setChecked("#chk").includes("to checked")) throw new Error("setChecked default-true failed");
        \\if (await page.evaluate("String(document.getElementById('chk').checked)") !== "true") throw new Error("setChecked(true) did not check the box");
        \\if (!page.setChecked("#chk", false).includes("to unchecked")) throw new Error("setChecked bool positional failed");
        \\if (await page.evaluate("String(document.getElementById('chk').checked)") !== "false") throw new Error("setChecked(false) did not uncheck the box");
        \\// Repeat call to the same state is an idempotent no-op, not a toggle.
        \\page.setChecked("#chk", false);
        \\if (await page.evaluate("String(document.getElementById('chk').checked)") !== "false") throw new Error("setChecked no-op toggled the box");
        \\// Selector-first press, and a null selector for a page/focused key press.
        \\page.press("#keyTarget", "Enter");
        \\if (await page.evaluate("window.keyPressed") !== "Enter") throw new Error("selector-first press failed");
        \\page.press(null, "a");
    );

    // A field set by both a positional and the options object is a conflict.
    {
        const message = (try runtime.runSource(
            \\await new Page().goto("http://localhost:9582/src/browser/tests/mcp_actions.html", { url: "http://other" });
        , "agent-runtime-conflict.js")).?;
        try testing.expect(std.mem.find(u8, message, "invalid arguments") != null);
    }

    // More positionals than the tool has fields throws.
    {
        const message = (try runtime.runSource(
            \\const page = new Page();
            \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
            \\page.click("#btn", "#extra");
        , "agent-runtime-arity.js")).?;
        try testing.expect(std.mem.find(u8, message, "invalid arguments") != null);
    }
}

test "agent script runtime: top-level await runs in an async wrapper" {
    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    var sink: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    runtime.console_sink = &sink.writer;

    // `await` on a non-goto promise resolves without touching the browser, and
    // a top-level `return` surfaces as the (otherwise un-echoed) result.
    try runTestScript(runtime,
        \\const x = await Promise.resolve(40);
        \\if (x + 2 !== 42) throw new Error("top-level await did not resolve: " + x);
        \\return x + 2;
    );
    try testing.expectString("42\n", sink.written());
}

test "agent script runtime: page.goto exposes the HTTP status" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const page = new Page();
        \\const ok = await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\if (ok !== page) throw new Error("expected goto to resolve the page handle");
        \\if (ok.status !== 200) throw new Error("expected status 200, got " + ok.status);
        \\
        \\const { status } = await page.goto("http://localhost:9582/download_tool/missing");
        \\if (status !== 404) throw new Error("expected status 404, got " + status);
        \\
        \\const { status: blankStatus } = await page.goto("about:blank");
        \\if (blankStatus !== null) throw new Error("expected null status for about:blank, got " + blankStatus);
    );
}

test "agent script runtime: page.status follows the page, not the last goto" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const expect = (what, actual, expected) => {
        \\  if (actual !== expected) throw new Error(`${what}: expected ${expected}, got ${actual}`);
        \\};
        \\const page = new Page();
        \\expect("before goto", page.status, undefined);
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\await page.evaluate(`
        \\  const a = document.createElement('a');
        \\  a.id = 'gone';
        \\  a.href = '/download_tool/missing';
        \\  a.textContent = 'gone';
        \\  document.body.append(a);
        \\`);
        \\page.click("#gone");
        \\expect("after click", page.status, 404);
        \\
        \\const other = new Page();
        \\await other.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\expect("sibling", other.status, 200);
        \\expect("first page", page.status, 404);
        \\
        \\await other.goto("http://localhost:65534/").then(
        \\  () => { throw new Error("expected goto to fail"); },
        \\  () => {},
        \\);
        \\expect("after a failed goto", other.status, undefined);
        \\
        \\page.close();
        \\expect("after close", page.status, undefined);
    );
}

test "agent script runtime: page.getClipboard reads clipboard under read_only" {
    defer testing.test_session.browser.clearClipboard();
    defer testing.test_session.closeAllPages();
    testing.test_session.browser.clearClipboard();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    // Empty clipboard is readable under read_only.
    runtime.read_only = true;
    try runTestScript(runtime,
        \\globalThis.clipPage = new Page();
        \\await clipPage.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\if (clipPage.getClipboard() !== "") throw new Error("expected empty clipboard");
    );
    try testing.expectEqual(null, runtime.refused);

    // Populate clipboard from the page, then read it back under read_only.
    runtime.read_only = false;
    try runTestScript(runtime,
        \\await clipPage.evaluate("navigator.clipboard.writeText('copied-from-page')");
    );

    runtime.read_only = true;
    try runTestScript(runtime,
        \\const text = clipPage.getClipboard();
        \\if (text !== "copied-from-page") throw new Error("unexpected clipboard: " + text);
    );
    try testing.expectEqual(null, runtime.refused);

    // Passing a positional argument is rejected.
    const message = (try runtime.runSource(
        \\clipPage.getClipboard("extra");
    , "agent-runtime-clipboard-arity.js")).?;
    try testing.expect(std.mem.find(u8, message, "invalid arguments") != null);
}

test "agent script runtime: page.popups returns live popup Page handles while opener stays pinned" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const page = new Page();
        \\await page.goto("http://localhost:9582/src/browser/tests/mcp_target_blank.html");
        \\if (page.popups().length !== 0) throw new Error("expected no popups before click");
        \\
        \\page.click("#nt");
        \\// Opener handle stays on its own tab.
        \\if (await page.evaluate("location.pathname") !== "/src/browser/tests/mcp_target_blank.html") throw new Error("opener moved");
        \\
        \\const popups = page.popups();
        \\if (popups.length !== 1) throw new Error("expected 1 popup after target=_blank click, got " + popups.length);
        \\const popup = popups[0];
        \\if (!(popup instanceof Page)) throw new Error("popup is not a Page instance");
        \\if (popup.status !== 200) throw new Error("expected popup status 200, got " + popup.status);
        \\const data = popup.extract({ btn: "#btn" });
        \\if (data.btn !== "Click Me") throw new Error("unexpected popup extract: " + JSON.stringify(data));
        \\if (await popup.evaluate("location.pathname") !== "/src/browser/tests/mcp_actions.html") throw new Error("unexpected popup evaluate");
        \\// Calling popups() on the popup itself excludes the receiver.
        \\if (popup.popups().length !== 0) throw new Error("popup.popups() should exclude itself");
        \\
        \\// A window.open click also appears in popups().
        \\const page2 = new Page();
        \\await page2.goto("http://localhost:9582/src/browser/tests/mcp_async_popup.html");
        \\page2.click("#sync");
        \\const p2 = page2.popups();
        \\if (p2.length !== 1) throw new Error("expected 1 window.open popup, got " + p2.length);
        \\if (p2[0].extract({ btn: "#btn" }).btn !== "Click Me") throw new Error("window.open popup extract failed");
        \\
        \\// Closing the popup handle stales only that handle.
        \\popup.close();
        \\let closedErr = "";
        \\try {
        \\  popup.extract({ btn: "#btn" });
        \\} catch (e) {
        \\  closedErr = String(e);
        \\}
        \\if (!closedErr.includes("page is not navigated")) throw new Error("expected closed popup handle to throw, got: " + closedErr);
        \\if (await page.evaluate("location.pathname") !== "/src/browser/tests/mcp_target_blank.html") throw new Error("closing popup handle affected opener");
        \\
        \\// Sibling popup stays visible from popup1.popups() after popup1 navigates (inheritPopups keeps popup_owner).
        \\const opener = new Page();
        \\await opener.goto("http://localhost:9582/src/browser/tests/mcp_actions.html");
        \\await opener.evaluate("window.open('/src/browser/tests/mcp_actions.html?p=1'); window.open('/src/browser/tests/mcp_actions.html?p=2'); true;");
        \\const siblings = opener.popups();
        \\if (siblings.length !== 2) throw new Error("expected 2 sibling popups, got " + siblings.length);
        \\const [sib1, sib2] = siblings;
        \\await sib1.evaluate("location.href = '/src/browser/tests/mcp_nav.html'");
        \\const afterNav = sib1.popups();
        \\if (afterNav.length !== 1) throw new Error("expected sib1 to still see sib2 after navigation, got " + afterNav.length);
        \\if (await afterNav[0].evaluate("location.search") !== "?p=2") throw new Error("unexpected sibling search: " + await afterNav[0].evaluate("location.search"));
    );
}

test "agent script runtime: page.evaluate with url navigates and rebinds the handle" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const page = new Page();
        \\// Fresh page with url navigates without a prior goto.
        \\const first = await page.evaluate({ script: "location.pathname", url: "http://localhost:9582/src/browser/tests/mcp_actions.html" });
        \\if (first !== "/src/browser/tests/mcp_actions.html") throw new Error("fresh evaluate url: " + first);
        \\
        \\// A sibling page stays alive when another page navigates via evaluate({ url }).
        \\const other = new Page();
        \\const second = await other.evaluate({ script: "location.pathname", url: "http://localhost:9582/src/browser/tests/mcp_nav.html" });
        \\if (second !== "/src/browser/tests/mcp_nav.html") throw new Error("sibling evaluate url: " + second);
        \\if (await page.evaluate("location.pathname") !== "/src/browser/tests/mcp_actions.html") throw new Error("sibling was closed");
        \\
        \\// Navigating an already-loaded page via evaluate({ url }) rebinds the handle (the /save repro).
        \\const third = await page.evaluate({ script: "location.pathname", url: "http://localhost:9582/src/browser/tests/mcp_nav.html" });
        \\if (third !== "/src/browser/tests/mcp_nav.html") throw new Error("re-nav evaluate url: " + third);
        \\if (await page.evaluate("location.pathname") !== "/src/browser/tests/mcp_nav.html") throw new Error("handle not rebound after evaluate url");
        \\
        \\// Returning a pending promise still works with url navigation.
        \\const asyncPath = await page.evaluate({ script: "Promise.resolve(location.pathname)", url: "http://localhost:9582/src/browser/tests/mcp_actions.html" });
        \\if (asyncPath !== "/src/browser/tests/mcp_actions.html") throw new Error("async evaluate url: " + asyncPath);
        \\
        \\// Invalid args with url on a fresh Page leave it unbound (never poisoned with frame id 0).
        \\const fresh = new Page();
        \\await fresh.evaluate({ script: 123, url: "http://localhost:9582/src/browser/tests/mcp_actions.html" }).then(
        \\  () => { throw new Error("expected invalid evaluate to reject"); },
        \\  () => {},
        \\);
        \\let freshErr = "";
        \\try {
        \\  await fresh.evaluate("location.pathname");
        \\} catch (e) {
        \\  freshErr = String(e);
        \\}
        \\if (!freshErr.includes("page is not navigated")) throw new Error("fresh page was poisoned: " + freshErr);
        \\
        \\// Whitespace-only url does not bypass receiver validation.
        \\let wsErr = "";
        \\try {
        \\  await fresh.evaluate({ script: "location.pathname", url: "   " });
        \\} catch (e) {
        \\  wsErr = String(e);
        \\}
        \\if (!wsErr.includes("page is not navigated")) throw new Error("whitespace url bypassed check: " + wsErr);
        \\
        \\// Non-string url is validated as invalid arguments (never skipped by a raw pre-check).
        \\const numErr = await fresh.evaluate({ script: "1", url: 123 }).then(
        \\  () => "",
        \\  (e) => String(e),
        \\);
        \\if (!numErr.toLowerCase().includes("url") && !numErr.toLowerCase().includes("invalid")) {
        \\  throw new Error("expected invalid url error, got: " + numErr);
        \\}
        \\
        \\// Case-insensitive Url key is normalized by parsePreparedArgs and navigates.
        \\const normPage = new Page();
        \\const normPath = await normPage.evaluate({ script: "location.pathname", Url: "http://localhost:9582/src/browser/tests/mcp_actions.html" });
        \\if (normPath !== "/src/browser/tests/mcp_actions.html") throw new Error("Url normalization failed: " + normPath);
    );

    _ = testing.setenv(@constCast("LP_EVAL_EMPTY"), @constCast(""), 1);
    defer _ = testing.unsetenv(@constCast("LP_EVAL_EMPTY"));
    try runTestScript(runtime,
        \\const envPage = new Page();
        \\let envErr = "";
        \\try {
        \\  await envPage.evaluate({ script: "1", url: "$LP_EVAL_EMPTY" });
        \\} catch (e) {
        \\  envErr = String(e);
        \\}
        \\if (!envErr.includes("page is not navigated")) throw new Error("empty env url bypassed check: " + envErr);
    );
}

test "agent script runtime: page.goto waitSelector returns before hanging load and rejects on timeout or invalid selector" {
    defer testing.test_session.closeAllPages();

    var registry = NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const runtime = try Runtime.init(testing.allocator, testing.test_app, testing.test_session, &registry);
    defer runtime.deinit();

    try runTestScript(runtime,
        \\const page = new Page();
        \\const url = "http://localhost:9582/src/browser/tests/mcp_wait_selector.html";
        \\
        \\// /xhr/hang takes 2000 ms; completing under timeout 1200 proves waitSelector skips `load` and overrides waitUntil.
        \\await page.goto({ url, waitUntil: "done", waitSelector: "#ready", timeout: 1200 });
        \\if (page.extract({ ready: "#ready" }).ready !== "Ready") throw new Error("missing #ready");
        \\
        \\// Delayed element added by a timer matches before the hanging script finishes.
        \\await page.goto({ url, waitSelector: "#late", timeout: 1200 });
        \\if (page.extract({ late: "#late" }).late !== "Late") throw new Error("missing #late");
        \\
        \\// Unmatched selector rejects with a timeout message, while keeping the partial page readable (#5418).
        \\const timeoutErr = await page.goto({ url, waitSelector: "#missing", timeout: 150 }).then(
        \\  () => "",
        \\  (e) => String(e),
        \\);
        \\if (!timeoutErr.includes("waiting for selector")) throw new Error("unexpected timeout error: " + timeoutErr);
        \\if (page.extract({ ready: "#ready" }).ready !== "Ready") throw new Error("partial page should stay readable after waitSelector timeout");
        \\
        \\// Invalid selectors reject immediately without disturbing the current page.
        \\for (const bad of [":::", "::before", "", "   "]) {
        \\  const badErr = await page.goto({ url, waitSelector: bad, timeout: 1200 }).then(
        \\    () => "",
        \\    (e) => String(e),
        \\  );
        \\  if (!badErr.includes("InvalidSelector")) throw new Error("unexpected error for " + JSON.stringify(bad) + ": " + badErr);
        \\  if (page.extract({ ready: "#ready" }).ready !== "Ready") throw new Error("prior page lost after invalid waitSelector " + JSON.stringify(bad));
        \\}
    );
}
