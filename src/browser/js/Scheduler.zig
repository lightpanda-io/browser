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
const Attribution = @import("Attribution.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;

// low bits of a Task.key hold the FIFO sequence; the high 40 hold run_at
// (~34 years of process uptime).
const SEQ_BITS = 24;
const SEQ_MASK = (@as(u64, 1) << SEQ_BITS) - 1;

const Scheduler = @This();

_sequence: u64,
allocator: Allocator,

// Tasks queued to be run at a specific time
timed: Queue,

// Tasks queued to be run at the next (optimization for when .run_at = 0)
immediate: Immediate,

// Tasks queued to run before anything else (i.e. scheduler.yield)
front: Immediate,

// Some things (e.g. IndexedDB) can have operations that are only valid for a
// specific task boundary. So every time we start a task, we increment the
// scheduler's generation. Code can snapshot this version and then compare it
// later to see if we're still in the same task.
generation: u64,

// Number of pending tasks with blocks_done=true. While > 0, the page isn't
// considered done.
blocking: u32,

resets: u32,

// The Env's attribution and the Page's settle.
attribution: *Attribution,
settle: *Attribution.Settle,

pub fn init(allocator: Allocator, attribution: *Attribution, settle: *Attribution.Settle) Scheduler {
    return .{
        ._sequence = 0,
        .allocator = allocator,
        .attribution = attribution,
        .settle = settle,
        .generation = 0,
        .blocking = 0,
        .resets = 0,
        .timed = Queue.initContext({}),
        .immediate = .{},
        .front = .{},
    };
}

pub fn deinit(self: *Scheduler) void {
    self.finalizeTasks();
}

pub fn reset(self: *Scheduler) void {
    self.resets +%= 1;
    self.finalizeTasks();
    self.blocking = 0;
    self.front.clear();
    self.immediate.clear();
    self.timed.clearRetainingCapacity();
}

const AddOpts = struct {
    name: []const u8 = "",
    front: bool = false, // run before any other tasks, multi-fronts are FIFO amongst themselves
    blocks_done: bool = true,
    finalizer: ?Finalizer = null,
    // Attribution of the task (see Attribution.begin); `name` is its label.
    kind: Attribution.Kind = .callback,
    cut: bool = false,
    // The task this one continues. Defaulting to the current one.
    parent: ??Attribution.Tag = null,
};
pub fn add(self: *Scheduler, ctx: *anyopaque, cb: Callback, run_in_ms: u32, opts: AddOpts) !void {
    if (comptime lp.IS_DEBUG) {
        log.debug(.scheduler, "scheduler.add", .{ .name = opts.name, .run_in_ms = run_in_ms, .blocks_done = opts.blocks_done });
    }
    if (comptime lp.IS_DEBUG) {
        // run_in_ms is ignored when opts.front == true, but let's enforce this
        // so that a caller isn't expecting something we don't support
        std.debug.assert(opts.front == false or run_in_ms == 0);
    }

    const run_at = lp.datetime.milliTimestamp(.boot) + run_in_ms;
    const tag, const hold = self.attribute(run_in_ms, opts);
    const task: Task = .{
        .ctx = ctx,
        .callback = cb,
        .name = opts.name,
        .key = self.nextKey(run_at),
        .finalizer = opts.finalizer,
        .blocks_done = opts.blocks_done,
        .tag = tag,
        .hold = hold,
    };

    if (opts.front) {
        try self.front.push(self.allocator, task);
    } else if (run_in_ms == 0) {
        try self.immediate.push(self.allocator, task);
    } else {
        try self.timed.push(self.allocator, task);
    }

    if (opts.blocks_done) {
        self.blocking += 1;
    }
}

// The task's tag, and a settle hold when it's tracked.
fn attribute(self: *Scheduler, run_in_ms: u32, opts: AddOpts) struct { Attribution.Tag, Attribution.Hold } {
    const tag = self.attribution.begin(opts.kind, .{
        .label = opts.name,
        .delay_ms = run_in_ms,
        .cut = opts.cut,
        .parent = opts.parent,
    });
    return .{ tag, self.settle.hold(tag) };
}

fn runTask(self: *Scheduler, task: *Task) !?u32 {
    const scope = self.attribution.enter(task.tag);
    defer scope.exit();
    return task.callback(task.ctx);
}

pub fn run(self: *Scheduler) !void {
    const start = lp.datetime.milliTimestamp(.boot);
    var now = start;

    // Only run what was queued before this run started.
    self.immediate.pseudoSnapshot();

    while (self.popReady(start)) |task_| {
        var task = task_;
        if (comptime lp.IS_DEBUG) {
            log.debug(.scheduler, "scheduler.runTask", .{ .name = task.name });
        }

        self.generation +%= 1;

        const resets = self.resets;
        // Settled is only checked between tasks, and work this task starts
        // takes its own holds.
        task.hold.release();
        const repeat_in_ms = self.runTask(&task) catch |err| {
            log.debug(.scheduler, "task.callback", .{ .name = task.name, .err = err });
            continue;
        };

        if (repeat_in_ms) |ms| {
            if (resets != self.resets) {
                // The task reset its own scheduler. Since it was running,
                // finalizeTasks skipped over it. (would also be true for a non-
                // repeating task, but in that case we aren't responsible
                // for finalizing it.)
                if (task.finalizer) |func| {
                    func(task.ctx);
                }
            } else {
                // Task cannot be repeated immediately, and they should know that
                if (comptime lp.IS_DEBUG) {
                    std.debug.assert(ms != 0);
                }
                // A task that endlessly reschedules itself would keep the page
                // alive forever, so repeats never block completion.
                task.blocks_done = false;
                task.key = self.nextKey(now + ms);
                try self.timed.push(self.allocator, task);
            }
        }

        now = lp.datetime.milliTimestamp(.boot);
        if (now - start > 500) {
            return;
        }
    }
}

pub fn hasReadyTasks(self: *Scheduler) bool {
    const ms = self.msToNext() orelse return false;
    return ms == 0;
}

pub fn blocksCompletion(self: *const Scheduler) bool {
    return self.blocking > 0;
}

pub fn msToNext(self: *Scheduler) ?u64 {
    if (self.immediate.isEmpty() == false or self.front.isEmpty() == false) {
        return 0;
    }
    const task = self.timed.peek() orelse return null;
    const run_at = task.runAt();
    const now = lp.datetime.milliTimestamp(.boot);
    return if (run_at <= now) 0 else run_at - now;
}

/// Boot timestamp (ms) of the earliest scheduled timed task, if any.
pub fn nextTimedRunAt(self: *const Scheduler) ?u64 {
    const task = self.timed.peek() orelse return null;
    return task.runAt();
}

/// `msToNext`, counting only tasks that hold the page open (`blocks_done`).
pub fn msToNextBlocking(self: *Scheduler) ?u64 {
    if (self.blocking == 0) {
        return null;
    }
    if (self.immediate.isEmpty() == false or self.front.isEmpty() == false) {
        return 0;
    }
    var run_at: u64 = std.math.maxInt(u64);
    var it = self.timed.iterator();
    while (it.next()) |task| {
        if (task.blocks_done) {
            run_at = @min(run_at, task.runAt());
        }
    }
    if (run_at == std.math.maxInt(u64)) {
        return null;
    }
    const now = lp.datetime.milliTimestamp(.boot);
    return if (run_at <= now) 0 else run_at - now;
}

fn nextKey(self: *Scheduler, run_at: u64) u64 {
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(run_at >> (64 - SEQ_BITS) == 0);
    }
    self._sequence +%= 1;
    return (run_at << SEQ_BITS) | (self._sequence & SEQ_MASK);
}

fn popReady(self: *Scheduler, cutoff: u64) ?Task {
    const task = task: {
        // front isn't snapshotted: a scheduler.yield() continuation queued
        // during this run still jumps ahead of the already-queued tasks.
        self.front.pseudoSnapshot();
        if (self.front.peek() != null) {
            break :task self.front.pop();
        }

        const immediate = self.immediate.peek();
        const timed = self.timed.peek();

        const pick_immediate = if (immediate == null)
            false
        else if (timed == null)
            true
        else
            immediate.?.key < timed.?.key;

        if (pick_immediate) {
            break :task self.immediate.pop();
        }

        const candidate = timed orelse return null;
        if (candidate.runAt() > cutoff) {
            return null;
        }

        break :task self.timed.pop().?;
    };

    if (task.blocks_done) {
        self.blocking -= 1;
    }
    return task;
}

fn finalizeTasks(self: *Scheduler) void {
    for (self.front.pending()) |*task| {
        finalize(task);
    }
    for (self.immediate.pending()) |*task| {
        finalize(task);
    }
    var it = self.timed.iterator();
    while (it.next()) |t| {
        var task = t;
        finalize(&task);
    }
}

fn finalize(task: *Task) void {
    task.hold.release();
    if (task.finalizer) |func| {
        func(task.ctx);
    }
}

const Task = struct {
    key: u64, // (run_at << SEQ_BITS) | sequence — tasks execute in key order
    ctx: *anyopaque,
    name: []const u8,
    blocks_done: bool,
    callback: Callback,
    finalizer: ?Finalizer,
    tag: Attribution.Tag,
    hold: Attribution.Hold,

    fn runAt(self: Task) u64 {
        return self.key >> SEQ_BITS;
    }
};

const Queue = std.PriorityQueue(Task, void, struct {
    fn compare(_: void, a: Task, b: Task) std.math.Order {
        return std.math.order(a.key, b.key);
    }
}.compare);

// FIFO for 0-delay and front tasks. They dominate real pages and this avoids
// the PriorityQueue sorting.
const Immediate = struct {
    head: usize = 0,
    tasks: std.ArrayList(Task) = .empty,
    snapshot_index: usize = 0, // the queue wait until the next run

    fn pseudoSnapshot(self: *Immediate) void {
        self.snapshot_index = self.tasks.items.len;
    }

    fn push(self: *Immediate, allocator: Allocator, task: Task) !void {
        // pop can only reset tasks when its fully drained (which might not
        // be possible to do per-run in our 500ms budget). To prevent timer loop
        // from preventing the cleanup from ever happening, we compact on push
        // once we have enough entries to justify it (16 is arbitrarily chosen).
        const head = self.head;
        const live = self.tasks.items.len - head;
        if (head > 16 and head >= live) {
            std.mem.copyForwards(Task, self.tasks.items[0..live], self.tasks.items[head..]);
            self.tasks.shrinkRetainingCapacity(live);
            self.snapshot_index -= head;
            self.head = 0;
        }
        return self.tasks.append(allocator, task);
    }

    fn peek(self: *const Immediate) ?Task {
        if (self.head == self.snapshot_index) {
            return null;
        }
        return self.tasks.items[self.head];
    }

    fn isEmpty(self: *const Immediate) bool {
        return self.head == self.tasks.items.len;
    }

    fn pop(self: *Immediate) Task {
        const task = self.tasks.items[self.head];
        self.head += 1;
        if (self.head == self.tasks.items.len) {
            self.clear();
        }
        return task;
    }

    fn pending(self: *const Immediate) []Task {
        return self.tasks.items[self.head..];
    }

    fn clear(self: *Immediate) void {
        self.head = 0;
        self.snapshot_index = 0;
        self.tasks.clearRetainingCapacity();
    }
};

const Callback = *const fn (ctx: *anyopaque) anyerror!?u32;
const Finalizer = *const fn (ctx: *anyopaque) void;

const testing = @import("../../testing.zig");
test "Scheduler: immediates are FIFO, front runs first" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    var s = Scheduler.init(testing.arena_allocator, frame.js.attribution, &frame.page.settle);
    var ran: std.ArrayList(u8) = .empty;
    var t1: TestTask = .{ .id = 1, .ran = &ran };
    var t2: TestTask = .{ .id = 2, .ran = &ran };
    var t3: TestTask = .{ .id = 3, .ran = &ran };
    var t4: TestTask = .{ .id = 4, .ran = &ran };

    try s.add(&t1, TestTask.run, 0, .{});
    try s.add(&t2, TestTask.run, 0, .{});
    try s.add(&t3, TestTask.run, 0, .{ .front = true });
    try s.add(&t4, TestTask.run, 0, .{ .front = true });
    try s.run();
    try testing.expectEqualSlices(u8, &.{ 3, 4, 1, 2 }, ran.items);
}

test "Scheduler: due timed tasks run before newer immediates" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    var s = Scheduler.init(testing.arena_allocator, frame.js.attribution, &frame.page.settle);
    var ran: std.ArrayList(u8) = .empty;
    var t1: TestTask = .{ .id = 1, .ran = &ran };
    var t2: TestTask = .{ .id = 2, .ran = &ran };

    try s.add(&t1, TestTask.run, 1, .{});
    lp.io.sleep(.fromMilliseconds(5), .awake) catch {};
    try s.add(&t2, TestTask.run, 0, .{});
    try s.run();
    try testing.expectEqualSlices(u8, &.{ 1, 2 }, ran.items);
}

test "Scheduler: blocksCompletion" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    var s = Scheduler.init(testing.arena_allocator, frame.js.attribution, &frame.page.settle);
    var ran: std.ArrayList(u8) = .empty;
    var t1: TestTask = .{ .id = 1, .ran = &ran, .repeat = 20 };
    var t2: TestTask = .{ .id = 2, .ran = &ran };

    try testing.expectEqual(false, s.blocksCompletion());
    try s.add(&t1, TestTask.run, 0, .{});
    try s.add(&t2, TestTask.run, 0, .{ .blocks_done = false });
    try testing.expectEqual(true, s.blocksCompletion());

    try s.run();
    try testing.expectEqualSlices(u8, &.{ 1, 2 }, ran.items);
    // t1 was re-queued 20ms out, but repeats don't block completion
    try testing.expectEqual(1, s.timed.count());
    try testing.expectEqual(false, s.blocksCompletion());
}

test "Scheduler: immediate queue reclaims consumed prefix" {
    var im: Immediate = .{};
    const dummy: Task = .{
        .key = 0,
        .name = "",
        .ctx = undefined,
        .finalizer = null,
        .blocks_done = false,
        .callback = undefined,
        .tag = .{ .id = 0, .tracked = false },
        .hold = .{},
    };

    // keep 2 tasks live at all times so pop never fully drains
    try im.push(testing.arena_allocator, dummy);
    try im.push(testing.arena_allocator, dummy);
    for (0..10_000) |_| {
        im.pseudoSnapshot();
        _ = im.pop();
        try im.push(testing.arena_allocator, dummy);
    }
    try testing.expect(im.tasks.items.len <= 64);
}

test "Scheduler: tasks added during a run wait for the next run" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    var s = Scheduler.init(testing.arena_allocator, frame.js.attribution, &frame.page.settle);
    var ran: std.ArrayList(u8) = .empty;
    var t2: TestTask = .{ .id = 2, .ran = &ran };
    var t3: TestTask = .{ .id = 3, .ran = &ran };
    var t1: TestTask = .{ .id = 1, .ran = &ran, .spawn = .{ .scheduler = &s, .immediate = &t2, .front = &t3 } };

    // the front task still runs in the same run, the immediate one doesn't
    try s.add(&t1, TestTask.run, 0, .{});
    try s.run();
    try testing.expectEqualSlices(u8, &.{ 1, 3 }, ran.items);
    try testing.expectEqual(true, s.hasReadyTasks());

    try s.run();
    try testing.expectEqualSlices(u8, &.{ 1, 3, 2 }, ran.items);
}

const TestTask = struct {
    id: u8,
    ran: *std.ArrayList(u8),
    repeat: ?u32 = null,
    spawn: ?Spawn = null,

    const Spawn = struct {
        scheduler: *Scheduler,
        immediate: *TestTask,
        front: *TestTask,
    };

    fn run(ptr: *anyopaque) anyerror!?u32 {
        const self: *TestTask = @ptrCast(@alignCast(ptr));
        try self.ran.append(testing.arena_allocator, self.id);
        if (self.spawn) |spawn| {
            try spawn.scheduler.add(spawn.immediate, TestTask.run, 0, .{});
            try spawn.scheduler.add(spawn.front, TestTask.run, 0, .{ .front = true });
        }
        defer self.repeat = null;
        return self.repeat;
    }
};
