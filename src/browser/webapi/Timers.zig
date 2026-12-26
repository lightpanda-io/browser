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

// Shared bookkeeping for setTimeout / setInterval (and Window-only
// requestAnimationFrame / requestIdleCallback). Both Window
// and WorkerGlobalScope embed a Timers and forward their JS-bridged
// methods through `schedule` / `clear`.

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../js/js.zig");

const log = lp.log;

const CLAMP_MS = 4;
const CLAMP_NESTING = 5;

// rAF loops slow down in two steps. Past BLOCKING_NESTING they run at 60 Hz,
// which is still quick enough for Puppeteer and Playwright, whose
// waitForFunction polls with nested rAF, and for animations that count frames.
const RAF_THROTTLE_MS = 16;

// A loop that's still going after this many frames is most likely a
// render loop that never ends, it drops to 4 Hz.
const RAF_IDLE_NESTING = 160;
const RAF_IDLE_THROTTLE_MS = 250;

// Once we hit this depth, tasks are scheduled with blocks_done = false. This
// prevents, for example, a setTimeout that sets itself, from blocking the Runner
// from considering the page "done" forever (more commonly seen with requestAnimationFrame)
// It's also where a timer chain stops being tracked for `settled`: polling loops
// re-arm with short delays forever.
const BLOCKING_NESTING = 10;

// Every pending timeout, interval, animation frame and idle callback. Past
// the cap setTimeout throws, which no browser does; keep it a backstop for
// runaway pages, not a budget (a paginated storefront listing holds ~2.7k, an
// event bus that relays through setTimeout(fn, 0) ~8.4k from one task).
const MAX_CALLBACKS = 65536;

// lower limit for repeating timers since they never clean up
// (unless clearInterval is called)
const MAX_REPEATING = 2048;

const Timers = @This();

_timer_id: u30 = 0,
_repeating: u32 = 0, // # of repeating timers we have
_callbacks: CallbackHashMap = .{},

// We keep the depth of the timers (a setTimeout calling a setTimeout). When
// the timer depth reaches CLAMP_NESTING, the minimum timeout is 4ms. This is
// per-spec and it's necessary to prevent some sites from virtually breaking
// because they repeatedly do heavy work in endlessly looping setTimeout with
// a short timeout (often of 0ms).
_nesting_level: u8 = 0,

// Consecutive requestAnimationFrame depth (spans runMicrotasks; separate from
// _in_animation_frame so microtasks don't cut settled attribution).
_raf_depth: u16 = 0,

_in_animation_frame: bool = false,

// The global's close() ran: what it schedules from there on never runs.
_closed: bool = false,

const Key = u32;
const CallbackHashMap = std.HashMapUnmanaged(
    Key,
    *ScheduleCallback,
    struct {
        pub fn hash(_: @This(), key: Key) Key {
            return std.hash.int(key);
        }

        pub fn eql(_: @This(), a: Key, b: Key) bool {
            return std.meta.eql(a, b);
        }
    },
    std.hash_map.default_max_load_percentage,
);

pub const Mode = enum {
    idle,
    normal,
    animation_frame,
};

const ScheduleOpts = struct {
    repeat: bool,
    params: []const js.Value.Global,
    name: []const u8,
    blocks_done: bool = true,
    mode: Mode = .normal,
};

// setTimeout/setInterval take the delay as a WebIDL long: wrapped to 32 bits, negatives clamped to 0.
pub fn delayFromJs(delay_ms: ?i32) u32 {
    return @intCast(@max(delay_ms orelse 0, 0));
}

pub fn schedule(
    self: *Timers,
    exec: *js.Execution,
    cb: js.Function.Global,
    delay_ms: u32,
    opts: ScheduleOpts,
) !u32 {
    if (self._closed) {
        cb.release();
        for (opts.params) |param| {
            param.release();
        }
        self._timer_id +%= 1;
        return self._timer_id;
    }
    if (self._callbacks.count() >= MAX_CALLBACKS) {
        return error.TooManyTimeout;
    }
    if (opts.repeat and self._repeating >= MAX_REPEATING) {
        return error.TooManyTimeout;
    }

    const arena = try exec.getArena("Timers.schedule");
    errdefer arena.release();

    const timer_id = self._timer_id +% 1;
    self._timer_id = timer_id;

    const nesting = @min(self._nesting_level + 1, BLOCKING_NESTING + 1);
    const raf_depth: u16 = if (opts.mode == .animation_frame)
        @min(self._raf_depth + 1, RAF_IDLE_NESTING + 1)
    else
        0;
    const delay = if (raf_depth > RAF_IDLE_NESTING)
        @max(delay_ms, RAF_IDLE_THROTTLE_MS)
    else if (raf_depth > BLOCKING_NESTING)
        @max(delay_ms, RAF_THROTTLE_MS)
    else if (nesting > CLAMP_NESTING and delay_ms < CLAMP_MS)
        CLAMP_MS
    else
        delay_ms;

    var persisted_params: []js.Value.Global = &.{};
    if (opts.params.len > 0) {
        persisted_params = try arena.dupe(js.Value.Global, opts.params);
    }

    const gop = try self._callbacks.getOrPut(exec.page_arena, timer_id);
    if (gop.found_existing) {
        // 2^31 would have to wrap for this to happen.
        return error.TooManyTimeout;
    }
    errdefer _ = self._callbacks.remove(timer_id);

    const callback = try arena.create(ScheduleCallback);
    callback.* = .{
        .cb = cb,
        .exec = exec,
        .timers = self,
        .arena = arena,
        .mode = opts.mode,
        .name = opts.name,
        .nesting = nesting,
        .raf_depth = raf_depth,
        .timer_id = timer_id,
        .params = persisted_params,
        .repeat_ms = if (opts.repeat) if (delay == 0) 1 else delay else null,
    };
    gop.value_ptr.* = callback;

    const kind: js.Attribution.Kind = switch (opts.mode) {
        .idle => .idle,
        .animation_frame => .animation_frame,
        .normal => if (opts.repeat) .interval else .timeout,
    };

    try exec.js.scheduler.add(callback, ScheduleCallback.run, delay, .{
        .name = opts.name,
        .kind = kind,
        // We cut on a deep nested, or a RAF calling a RAF (which we assume is a
        // render loop, not a polling loop)
        .cut = (nesting > BLOCKING_NESTING) or (opts.mode == .animation_frame and self._in_animation_frame),
        .blocks_done = opts.blocks_done and nesting <= BLOCKING_NESTING,
        .finalizer = ScheduleCallback.cancelled,
    });

    if (opts.repeat) {
        self._repeating += 1;
    }
    return timer_id;
}

// The scheduler was reset, which finalized every pending callback.
pub fn reset(self: *Timers) void {
    self._callbacks.clearRetainingCapacity();
    self._repeating = 0;
}

// A worker's close(), once its scheduler was reset.
pub fn close(self: *Timers) void {
    self.reset();
    self._closed = true;
}

pub fn clear(self: *Timers, id: u32) void {
    var sc = self._callbacks.fetchRemove(id) orelse return;
    if (sc.value.repeat_ms != null) {
        self._repeating -= 1;
    }
    sc.value.removed = true;
}

// https://html.spec.whatwg.org/multipage/timers-and-user-prompts.html#dom-settimeout
// https://html.spec.whatwg.org/multipage/timers-and-user-prompts.html#timerhandler
// TimerHandler = Function or DOMString. Anything that isn't callable is
// converted to a string (WebIDL union conversion), so `setTimeout(undefined)`
// compiles the script "undefined". The string is compiled into an anonymous
// function body, e.g. `setTimeout("foo()", 100)`.
pub const LegacyHandler = union(enum) {
    function: js.Function.Global,
    string: js.Value,

    pub fn resolve(handler: LegacyHandler, exec: *js.Execution) !js.Function.Global {
        switch (handler) {
            .function => |fun| return fun,
            .string => |value| {
                // Value.toString() uses a Symbol's description; ToString throws.
                if (value.isSymbol()) {
                    return error.InvalidArgument;
                }
                const source = try value.toString();
                // In the timer's realm, which could be different than the caller's
                // when the method came from another window.
                var ls: js.Local.Scope = undefined;
                exec.js.localScope(&ls);
                defer ls.deinit();
                const fun = try ls.local.compileFunction(source, &.{}, &.{});
                return fun.persist();
            },
        }
    }
};

const ScheduleCallback = struct {
    // for debugging
    name: []const u8,

    // Timers._callbacks key
    timer_id: u31,

    // delay, in ms, to repeat. When null, removed after first invocation.
    repeat_ms: ?u32,

    // The nesting of this task. When it executes, this nesting will become
    // the Timer's _nesting_level so that any new timers will become nesting + 1
    nesting: u8,
    raf_depth: u16,

    cb: js.Function.Global,

    mode: Mode,
    exec: *js.Execution,
    timers: *Timers,
    arena: *lp.Arena,
    removed: bool = false,
    params: []const js.Value.Global,

    fn cancelled(ptr: *anyopaque) void {
        var self: *ScheduleCallback = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    fn deinit(self: *ScheduleCallback) void {
        self.cb.release();
        for (self.params) |param| {
            param.release();
        }
        self.arena.release();
    }

    // An exception the callback doesn't catch is reported to the global, so
    // window's "error" event and onerror see it — the "report an exception"
    // step of the timer initialization steps and of running animation frame
    // and idle callbacks.
    fn invoke(self: *ScheduleCallback, local: *const js.Local, args: anytype, comptime context: []const u8) void {
        var try_catch: js.TryCatch = undefined;
        try_catch.init(local);
        defer try_catch.deinit();

        local.toLocal(self.cb).callRethrow(void, args) catch |err| {
            if (err == error.JsException or err == error.TryCatchRethrow) {
                if (try_catch.thrown()) |thrown| {
                    // reportException also counts the error on the page.
                    self.exec.reportException(thrown) catch |report_err| {
                        log.debug(.js, context ++ " report error", .{ .name = self.name, .err = report_err });
                    };
                    return;
                }
            }
            self.exec.page.recordJsError(err);
            log.debug(.js, context, .{ .name = self.name, .err = err });
        };
    }

    fn run(ptr: *anyopaque) !?u32 {
        const self: *ScheduleCallback = @ptrCast(@alignCast(ptr));
        if (self.removed) {
            self.deinit();
            return null;
        }

        var ls: js.Local.Scope = undefined;
        self.exec.js.localScope(&ls);
        defer ls.deinit();

        const timers = self.timers;
        const prev_nesting = timers._nesting_level;
        timers._nesting_level = self.nesting;
        defer timers._nesting_level = prev_nesting;

        const prev_raf_depth = timers._raf_depth;
        timers._raf_depth = self.raf_depth;
        defer timers._raf_depth = prev_raf_depth;

        switch (self.mode) {
            .idle => {
                const IdleDeadline = @import("IdleDeadline.zig");
                self.invoke(&ls.local, .{js.NoIdentity(IdleDeadline).fresh}, "idleCallback");
            },
            .animation_frame => {
                const now = switch (self.exec.js.global) {
                    .frame => |frame| frame.window._performance.now(),
                    .worker => |worker| worker._performance.now(),
                };
                const was_in_animation_frame = timers._in_animation_frame;
                timers._in_animation_frame = true;
                defer timers._in_animation_frame = was_in_animation_frame;
                self.invoke(&ls.local, .{now}, "RAF");
            },
            .normal => self.invoke(&ls.local, self.params, "timer"),
        }
        ls.local.runMicrotasks();

        if (self.repeat_ms) |ms| {
            if (self.removed or timers._closed) {
                self.deinit();
                return null;
            }
            // each repeat re-enters the timer initialization steps, so the
            // nesting level keeps growing and sub-4ms intervals get clamped.
            self.nesting = @min(self.nesting + 1, BLOCKING_NESTING + 1);
            if (self.nesting > CLAMP_NESTING and ms < CLAMP_MS) {
                return CLAMP_MS;
            }
            return ms;
        }
        defer self.deinit();
        _ = self.timers._callbacks.remove(self.timer_id);
        return null;
    }
};

const testing = @import("../../testing.zig");

fn evalTest(frame: anytype, comptime T: type, src: []const u8) !T {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    if (T == void) {
        return ls.local.eval(src, null);
    }
    const val = try ls.local.exec(src, null);
    return switch (T) {
        bool => val.toBool(),
        else => @compileError("unsupported eval type"),
    };
}

fn pendingRafDepth(timers: *const Timers) ?u16 {
    var it = timers._callbacks.valueIterator();
    while (it.next()) |callback| {
        if (callback.*.mode == .animation_frame) {
            return callback.*.raf_depth;
        }
    }
    return null;
}

fn expectThrottledRaf(src: []const u8, done: [:0]const u8) !void {
    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var runner = page.session.runner(.{});

    try evalTest(frame, void, src);
    try runner.waitForScript(page.frame_id, done, 2000);
    const depth = pendingRafDepth(&frame.window._timers) orelse return error.MissingRaf;
    try testing.expect(depth > BLOCKING_NESTING);
}

test "Timers: deeply nested requestAnimationFrame loops are throttled" {
    try expectThrottledRaf(
        \\window._frames = 0;
        \\requestAnimationFrame(function step() {
        \\  window._frames++;
        \\  requestAnimationFrame(step);
        \\});
    , "window._frames >= 10");

    try expectThrottledRaf(
        \\window._micro_frames = 0;
        \\requestAnimationFrame(function step() {
        \\  window._micro_frames++;
        \\  Promise.resolve().then(() => requestAnimationFrame(step));
        \\});
    , "window._micro_frames >= 10");

    try expectThrottledRaf(
        \\window._await_frames = 0;
        \\requestAnimationFrame(async function step() {
        \\  window._await_frames++;
        \\  await Promise.resolve();
        \\  requestAnimationFrame(step);
        \\});
    , "window._await_frames >= 10");
}

test "Timers: requestAnimationFrame delay steps" {
    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();
    const frame = page.frame().?;
    const timers = &frame.window._timers;
    defer timers._raf_depth = 0;

    const cases = [_]struct { depth: u16, delay: u64 }{
        .{ .depth = 0, .delay = 5 },
        .{ .depth = BLOCKING_NESTING - 1, .delay = 5 },
        .{ .depth = BLOCKING_NESTING, .delay = RAF_THROTTLE_MS },
        .{ .depth = RAF_IDLE_NESTING - 1, .delay = RAF_THROTTLE_MS },
        .{ .depth = RAF_IDLE_NESTING, .delay = RAF_IDLE_THROTTLE_MS },
        .{ .depth = RAF_IDLE_NESTING + 1, .delay = RAF_IDLE_THROTTLE_MS },
    };
    for (cases) |case| {
        frame.js.scheduler.reset();
        timers.reset();
        timers._raf_depth = case.depth;

        const before = lp.datetime.milliTimestamp(.boot);
        try evalTest(frame, void, "requestAnimationFrame(() => {});");
        const after = lp.datetime.milliTimestamp(.boot);

        const run_at = frame.js.scheduler.nextTimedRunAt() orelse return error.MissingRaf;
        try testing.expect(run_at >= before + case.delay);
        try testing.expect(run_at <= after + case.delay);
    }
}

test "Timers: awaited requestAnimationFrame chain stays tracked for settled" {
    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var runner = page.session.runner(.{});

    {
        const scope = frame.js.env.attribution.enterNew(.script, .{ .root = true });
        defer scope.exit();
        try evalTest(frame, void,
            \\window._rendered = false;
            \\(async () => {
            \\  await new Promise(r => requestAnimationFrame(r));
            \\  await new Promise(r => requestAnimationFrame(r));
            \\  window._rendered = true;
            \\})();
        );
    }

    try runner.waitForFrame(page.frame_id, 500, .{ .until = .settled });
    try testing.expectEqual(true, try evalTest(frame, bool, "window._rendered"));
}

test "Timers: deeply nested worker requestAnimationFrame loop is throttled" {
    var page = try testing.pageTest("mcp_actions.html", .{});
    defer testing.test_session.closeAllPages();
    const frame = page.frame().?;
    var runner = page.session.runner(.{});

    try evalTest(frame, void,
        \\window._worker_done = false;
        \\const blob = new Blob([`
        \\  let frames = 0;
        \\  requestAnimationFrame(function step() {
        \\    frames++;
        \\    if (frames === 10) postMessage(true);
        \\    requestAnimationFrame(step);
        \\  });
        \\`], { type: 'application/javascript' });
        \\window._worker = new Worker(URL.createObjectURL(blob));
        \\window._worker.onmessage = (e) => { window._worker_done = e.data; };
    );
    try runner.waitForScript(frame._frame_id, "window._worker_done === true", 1000);
    try testing.expectEqual(@as(usize, 1), frame.workers.items.len);
    const wgs = frame.workers.items[0]._worker_scope.?._proto;
    const depth = pendingRafDepth(&wgs._timers) orelse return error.MissingWorkerRaf;
    try testing.expect(depth > BLOCKING_NESTING);
}

test "Timers: setTimeout resets consecutive requestAnimationFrame throttle depth" {
    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var runner = page.session.runner(.{});

    try evalTest(frame, void,
        \\window._raf_scheduled = false;
        \\function tick(n) {
        \\  if (n === 0) {
        \\    requestAnimationFrame(() => {});
        \\    window._raf_scheduled = true;
        \\    return;
        \\  }
        \\  setTimeout(() => tick(n - 1), 0);
        \\}
        \\tick(12);
    );
    try runner.waitForScript(frame._frame_id, "window._raf_scheduled === true", 2000);
    const depth = pendingRafDepth(&frame.window._timers) orelse return error.MissingRaf;
    try testing.expectEqual(1, depth);
}
