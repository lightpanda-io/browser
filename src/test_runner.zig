// Copyright (C) 2023-2025  Lightpanda (Selecy SAS)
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
const builtin = @import("builtin");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const BORDER: [80]u8 = @splat('=');

// zenai logs every non-2xx response, and some tests make the mocked APIs fail
// on purpose; they assert on the result instead.
pub const std_options: std.Options = .{
    .logFn = testLog,
};

fn testLog(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    if (scope == .zenai) return;
    std.log.defaultLog(level, scope, format, args);
}

// use in custom panic handler
var current_test: ?[]const u8 = null;
pub var v8_peak_memory: usize = 0;
pub var tracking_allocator: Allocator = undefined;
pub var have_unix_socket: bool = true;

var RUNNER: *Runner = undefined;

pub fn main(init: std.process.Init) !void {
    var mem: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&mem);

    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    var arena = std.heap.ArenaAllocator.init(gpa.allocator());
    defer arena.deinit();

    var ta = TrackingAllocator.init(gpa.allocator());
    tracking_allocator = ta.allocator();

    const allocator = fba.allocator();

    std.testing.io_instance = .init(init.gpa, .{
        .argv0 = .init(init.minimal.args),
        .environ = init.minimal.environ,
    });
    defer std.testing.io_instance.deinit();

    const env = Env.init(init.environ_map);
    have_unix_socket = env.have_unix_socket;
    if (env.claim == null and env.jobs > 1) {
        try runShards(std.testing.io_instance.io(), arena.allocator(), init.environ_map, env.jobs);
    }

    var runner = Runner.init(allocator, arena.allocator(), &ta, env);
    RUNNER = &runner;
    try runner.run(std.testing.io_instance.io());
}

const Runner = struct {
    env: Env,
    allocator: Allocator,
    ta: *TrackingAllocator,

    // per-test arena, used for collecting subtests, then for the final Report
    arena: Allocator,
    subtests: std.ArrayList([]const u8),

    fn init(allocator: Allocator, arena: Allocator, ta: *TrackingAllocator, env: Env) Runner {
        return .{
            .ta = ta,
            .env = env,
            .arena = arena,
            .subtests = .empty,
            .allocator = allocator,
        };
    }

    pub fn run(self: *Runner, io: Io) !void {
        var slowest = SlowTracker.init(io, self.allocator, 5);
        defer slowest.deinit();

        var fail_list: std.ArrayList([]const u8) = .empty;

        var pass: usize = 0;
        var fail: usize = 0;
        var skip: usize = 0;
        var leak: usize = 0;
        // track all tests duration, excluding setup and teardown.
        var ns_duration: u64 = 0;

        Printer.fmt("\r\x1b[0K", .{}); // beginning of line and clear to end of line

        var after_each: ?std.lang.TestFn = null;
        for (builtin.test_functions) |t| {
            if (isAfterEach(t)) {
                after_each = t;
            }
            if (isSetup(t)) {
                t.func() catch |err| {
                    Printer.status(.fail, "\nsetup \"{s}\" failed: {}\n", .{ t.name, err });
                    return err;
                };
            }
        }

        // If we have a subfilter, Document#query_selector_all
        // Then we have a special check to make sure _some_ test was run. This
        const webapi_html_test_mode = self.env.filter == null and self.env.subfilter != null;

        var claim: ?Claim = if (self.env.claim) |path| try .open(io, path) else null;
        // counts only the tests below, so the indices claimed have no gaps
        var index: u64 = 0;
        for (builtin.test_functions) |t| {
            if (isSetup(t) or isTeardown(t) or isAfterEach(t)) {
                continue;
            }

            if (claim) |*c| {
                defer index += 1;
                if (!c.owns(index)) {
                    continue;
                }
            }

            var status = Status.pass;
            slowest.startTiming(io);

            const is_unnamed_test = isUnnamed(t);
            if (!is_unnamed_test) {
                if (self.env.filter) |f| {
                    if (std.mem.find(u8, t.name, f) == null) {
                        continue;
                    }
                } else if (webapi_html_test_mode) {
                    // allow filtering by subfilter only, assumes subfilters
                    // only exists for "WebApi: " tests (which is true for now).
                    if (std.mem.find(u8, t.name, "WebApi: ") == null) {
                        continue;
                    }
                }
            }

            const friendly_name = blk: {
                const name = t.name;
                var it = std.mem.splitScalar(u8, name, '.');
                while (it.next()) |value| {
                    if (std.mem.eql(u8, value, "test")) {
                        const rest = it.rest();
                        break :blk if (rest.len > 0) rest else name;
                    }
                }
                break :blk name;
            };
            defer {
                self.subtests = .empty;
                const arena: *std.heap.ArenaAllocator = @ptrCast(@alignCast(self.arena.ptr));
                _ = arena.reset(.{ .retain_with_limit = 2048 });
            }

            current_test = friendly_name;
            std.testing.allocator_instance = .init(std.heap.page_allocator, .{
                .canary = 0xc3a701ba,
                .check_write_after_free = true,
            });
            var result = t.func();
            if (after_each) |ae| {
                // always runs, so that it can reset state, but it can only
                // turn a passing test into a failing one.
                ae.func() catch |err| {
                    if (result) |_| {
                        result = err;
                    } else |_| {}
                };
            }
            current_test = null;

            if (webapi_html_test_mode and self.subtests.items.len == 0) {
                continue;
            }

            const ns_taken = slowest.endTiming(io, friendly_name, is_unnamed_test);
            ns_duration += ns_taken;

            if (std.testing.allocator_instance.deinit() != 0) {
                leak += 1;
                Printer.status(.fail, "\n{s}\n\"{s}\" - Memory Leak\n{s}\n", .{ BORDER, friendly_name, BORDER });
            }

            if (result) |_| {
                if (!is_unnamed_test) {
                    pass += 1;
                }
            } else |err| switch (err) {
                error.SkipZigTest => {
                    skip += 1;
                    status = .skip;
                },
                else => {
                    status = .fail;
                    fail += 1;
                    Printer.status(.fail, "\n{s}\n\"{s}\" - {s}\n", .{ BORDER, friendly_name, @errorName(err) });
                    if (self.subtests.last()) |st| {
                        Printer.status(.fail, " {s}\n", .{st});
                    }
                    Printer.status(.fail, BORDER ++ "\n", .{});
                    if (@errorReturnTrace()) |trace| {
                        std.debug.dumpErrorReturnTrace(trace);
                    }
                    try fail_list.append(self.allocator, try self.allocator.dupe(u8, friendly_name));
                    if (self.env.fail_first) {
                        if (claim) |*c| c.stop();
                        break;
                    }
                },
            }

            if (!is_unnamed_test) {
                if (self.env.verbose) {
                    const ms = @as(f64, @floatFromInt(ns_taken)) / 1_000_000.0;
                    Printer.status(status, "{s} ({d:.2}ms)\n", .{ friendly_name, ms });
                    for (self.subtests.items) |st| {
                        Printer.status(status, "  - {s} \n", .{st});
                    }
                } else {
                    Printer.status(status, ".", .{});
                }
            }
        }

        for (builtin.test_functions) |t| {
            if (isTeardown(t)) {
                t.func() catch |err| {
                    Printer.status(.fail, "\nteardown \"{s}\" failed: {}\n", .{ t.name, err });
                    return err;
                };
            }
        }

        const report: Report = .{
            .pass = pass,
            .fail = fail,
            .skip = skip,
            .leak = leak,
            .failed = fail_list.items,
            .slowest = slowest.drain(self.arena),
        };

        if (self.env.report) |path| {
            const json = try std.json.Stringify.valueAlloc(self.arena, report, .{});
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json });
        } else {
            report.print();
            if (self.env.metrics) {
                try self.printMetrics(io, ns_duration);
            }
        }

        std.process.exit(if (fail == 0) 0 else 1);
    }

    fn printMetrics(self: *Runner, io: Io, ns_duration: u64) !void {
        Printer.fmt("\n", .{});
        const stdout = std.Io.File.stdout();
        var writer = stdout.writerStreaming(io, &.{});
        const stats = self.ta.stats();
        try std.json.Stringify.value(&.{
            .{ .name = "browser", .bench = .{
                .duration = ns_duration,
                .alloc_nb = stats.allocation_count,
                .realloc_nb = stats.reallocation_count,
                .alloc_size = stats.allocated_bytes,
            } },
            .{ .name = "v8", .bench = .{
                .duration = ns_duration,
                .alloc_nb = 0,
                .realloc_nb = 0,
                .alloc_size = v8_peak_memory,
            } },
        }, .{ .whitespace = .indent_2 }, &writer.interface);
        Printer.fmt("\n", .{});
    }
};

/// A counter shared by every shard through a mapped file, so each test goes to
/// whichever shard is free first instead of a fixed share of them.
const Claim = struct {
    counter: *std.atomic.Value(u64),
    held: u64,

    fn open(io: Io, path: []const u8) !Claim {
        const file = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
        defer file.close(io);
        const mem = try std.posix.mmap(null, @sizeOf(u64), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, file.handle, 0);
        const counter: *std.atomic.Value(u64) = @ptrCast(mem.ptr);
        return .{ .counter = counter, .held = counter.fetchAdd(1, .monotonic) };
    }

    /// Whether this shard runs the test at `index`. Indices must come in order
    /// and without gaps: a new one is only claimed once the held one is behind
    /// us, and a skipped index would hand out one already walked past.
    fn owns(self: *Claim, index: u64) bool {
        if (index > self.held) {
            self.held = self.counter.fetchAdd(1, .monotonic);
        }
        return index == self.held;
    }

    /// Hands every shard an index past the last test, so they all stop.
    fn stop(self: *Claim) void {
        // far from maxInt, so the fetchAdds still to come can't wrap
        self.counter.store(std.math.maxInt(u64) / 2, .monotonic);
    }
};

const Report = struct {
    pass: usize = 0,
    fail: usize = 0,
    skip: usize = 0,
    leak: usize = 0,
    failed: []const []const u8 = &.{},
    slowest: []const SlowTracker.TestInfo = &.{},

    fn print(self: *const Report) void {
        const total_tests = self.pass + self.fail;
        const status = if (total_tests > 0 and self.fail == 0) Status.pass else Status.fail;
        Printer.status(status, "\n{d} of {d} test{s} passed\n", .{ self.pass, total_tests, if (total_tests != 1) "s" else "" });
        if (self.skip > 0) {
            Printer.status(.skip, "{d} test{s} skipped\n", .{ self.skip, if (self.skip != 1) "s" else "" });
        }
        if (self.leak > 0) {
            Printer.status(.fail, "{d} test{s} leaked\n", .{ self.leak, if (self.leak != 1) "s" else "" });
        }
        if (self.slowest.len > 0) {
            Printer.fmt("\nSlowest {d} test{s}: \n", .{ self.slowest.len, if (self.slowest.len != 1) "s" else "" });
            for (self.slowest) |info| {
                const ms = @as(f64, @floatFromInt(info.ns)) / 1_000_000.0;
                Printer.fmt("  {d:.2}ms\t{s}\n", .{ ms, info.name });
            }
        }
        if (self.failed.len > 0) {
            Printer.status(.fail, "\nFailed Test Summary: \n", .{});
            for (self.failed) |name| {
                Printer.status(.fail, "- {s}\n", .{name});
            }
        }
    }
};

fn runShards(io: Io, arena: Allocator, environ_map: *const std.process.Environ.Map, jobs: usize) !noreturn {
    const exe = try std.process.executablePathAlloc(io, arena);
    // exit() below skips defers, so this one only covers the error returns
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // children resolve paths against the same cwd, which tmpDir is under
    const dir = try Io.Dir.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    try tmp.dir.writeFile(io, .{ .sub_path = "claim", .data = &std.mem.toBytes(@as(u64, 0)) });
    const claim_path = try arena.print("{s}/claim", .{dir});

    const children = try arena.alloc(std.process.Child, jobs);
    var spawned: usize = 0;
    // a no-op on the ones already waited for
    errdefer for (children[0..spawned]) |*child| child.kill(io);
    for (children, 0..) |*child, i| {
        var child_env = try environ_map.clone(arena);
        try child_env.put("TEST_CLAIM", claim_path);
        try child_env.put("TEST_REPORT", try arena.print("{s}/{d}.json", .{ dir, i }));
        child.* = try std.process.spawn(io, .{ .argv = &.{exe}, .environ_map = &child_env });
        spawned += 1;
    }

    var total: Report = .{};
    var failed: std.ArrayList([]const u8) = .empty;
    var slowest: SlowTracker = .init(io, arena, 5);
    var crashed = false;
    for (children, 0..) |*child, i| {
        const term = try child.wait(io);
        const data = tmp.dir.readFileAlloc(io, try arena.print("{d}.json", .{i}), arena, .limited(1024 * 1024)) catch {
            Printer.status(.fail, "\nshard {d}/{d} exited without a report: {any}\n", .{ i, jobs, term });
            crashed = true;
            continue;
        };
        const report = try std.json.parseFromSliceLeaky(Report, arena, data, .{});
        // the report is written before exit, so a crash on the way out only shows here
        if (term.success() != (report.fail == 0)) {
            Printer.status(.fail, "\nshard {d}/{d} reported {d} failures but ended with {any}\n", .{ i, jobs, report.fail, term });
            crashed = true;
        }
        total.pass += report.pass;
        total.fail += report.fail;
        total.skip += report.skip;
        total.leak += report.leak;
        try failed.appendSlice(arena, report.failed);
        for (report.slowest) |info| {
            slowest.track(info.name, info.ns);
        }
    }
    total.failed = failed.items;
    total.slowest = slowest.drain(arena);

    total.print();
    tmp.cleanup();
    std.process.exit(if (total.fail == 0 and !crashed) 0 else 1);
}

// When only part of a test runs, expectations about what the whole test logs
// can't be enforced.
pub fn hasSubfilter() bool {
    return RUNNER.env.subfilter != null;
}

pub fn shouldRun(name: []const u8) bool {
    const sf = RUNNER.env.subfilter orelse return true;
    return std.mem.find(u8, name, sf) != null;
}

pub fn subtest(name: []const u8) !void {
    try RUNNER.subtests.append(RUNNER.arena, try RUNNER.arena.dupe(u8, name));
}

const Printer = struct {
    fn fmt(comptime format: []const u8, args: anytype) void {
        std.debug.print(format, args);
    }

    fn status(s: Status, comptime format: []const u8, args: anytype) void {
        // Reset before a trailing newline so the escape never starts the next line.
        const reset = "\x1b[0m";
        const body = comptime if (std.mem.endsWith(u8, format, "\n"))
            format[0 .. format.len - 1] ++ reset ++ "\n"
        else
            format ++ reset;
        // Buffered so it goes out in one write: shards share the terminal, and
        // a color sent apart from its text can land after another shard's reset.
        var buffer: [4096]u8 = undefined;
        const stderr = std.debug.lockStderr(&buffer);
        defer std.debug.unlockStderr();
        switch (s) {
            inline else => |c| stderr.file_writer.interface.print(comptime color(c) ++ body, args) catch {},
        }
    }

    fn color(s: Status) []const u8 {
        return switch (s) {
            .pass => "\x1b[32m",
            .fail => "\x1b[31m",
            .skip => "\x1b[33m",
        };
    }
};

const Status = enum {
    pass,
    fail,
    skip,
};

const SlowTracker = struct {
    max: usize,
    slowest: SlowestQueue,
    start: Io.Timestamp,
    allocator: Allocator,

    const SlowestQueue = std.PriorityDequeue(TestInfo, void, compareTiming);

    fn init(io: Io, allocator: Allocator, count: u32) SlowTracker {
        const start = Io.Clock.awake.now(io);
        var slowest = SlowestQueue.initContext({});
        slowest.ensureTotalCapacity(allocator, count) catch @panic("OOM");
        return .{
            .max = count,
            .start = start,
            .slowest = slowest,
            .allocator = allocator,
        };
    }

    const TestInfo = struct {
        ns: u64,
        name: []const u8,
    };

    fn deinit(self: *SlowTracker) void {
        self.slowest.deinit(self.allocator);
    }

    fn startTiming(self: *SlowTracker, io: Io) void {
        self.start = Io.Clock.awake.now(io);
    }

    fn endTiming(self: *SlowTracker, io: Io, test_name: []const u8, is_unnamed_test: bool) u64 {
        const timestamp = Io.Clock.awake.now(io);
        const start = self.start;
        self.start = timestamp;
        const ns: u64 = @intCast(start.durationTo(timestamp).toNanoseconds());
        if (!is_unnamed_test) {
            self.track(test_name, ns);
        }
        return ns;
    }

    fn track(self: *SlowTracker, test_name: []const u8, ns: u64) void {
        var slowest = &self.slowest;

        if (slowest.count() < self.max) {
            // Capacity is fixed to the # of slow tests we want to track
            // If we've tracked fewer tests than this capacity, than always add
            slowest.push(self.allocator, .{ .ns = ns, .name = test_name }) catch @panic("failed to track test timing");
            return;
        }

        {
            // Optimization to avoid shifting the dequeue for the common case
            // where the test isn't one of our slowest.
            const fastest_of_the_slow = slowest.peekMin() orelse unreachable;
            if (fastest_of_the_slow.ns > ns) {
                // the test was faster than our fastest slow test, don't add
                return;
            }
        }

        // the previous fastest of our slow tests, has been pushed off.
        _ = slowest.popMin();
        slowest.push(self.allocator, .{ .ns = ns, .name = test_name }) catch @panic("failed to track test timing");
    }

    /// Empties the tracker into a slice, slowest first.
    fn drain(self: *SlowTracker, allocator: Allocator) []const TestInfo {
        const out = allocator.alloc(TestInfo, self.slowest.count()) catch @panic("OOM");
        var i = out.len;
        while (i > 0) {
            i -= 1;
            out[i] = self.slowest.popMin().?;
        }
        return out;
    }

    fn compareTiming(context: void, a: TestInfo, b: TestInfo) std.math.Order {
        _ = context;
        return std.math.order(a.ns, b.ns);
    }
};

const Env = struct {
    verbose: bool,
    fail_first: bool,
    filter: ?[]const u8,
    subfilter: ?[]const u8,
    metrics: bool,
    jobs: usize,
    // set in a process spawned to run one share of the suite: its Claim file
    claim: ?[]const u8,
    report: ?[]const u8,
    have_unix_socket: bool,

    fn init(map: *const std.process.Environ.Map) Env {
        const full_filter = readEnv(map, "TEST_FILTER");
        const filter, const subfilter = parseFilter(full_filter);
        const metrics = readEnvBool(map, "METRICS", false);

        return .{
            .filter = filter,
            .subfilter = subfilter,
            .metrics = metrics,
            .verbose = readEnvBool(map, "TEST_VERBOSE", false),
            .fail_first = readEnvBool(map, "TEST_FAIL_FIRST", false),
            .have_unix_socket = readEnvBool(map, "TEST_HAVE_UNIX_SOCKET", true),
            // metrics are compared across runs, so keep them to one process
            .jobs = if (metrics) 1 else readEnvInt(map, "TEST_JOBS") orelse defaultJobs(filter, subfilter),
            .claim = readEnv(map, "TEST_CLAIM"),
            .report = readEnv(map, "TEST_REPORT"),
        };
    }

    /// A filtered run is usually someone debugging one case, who wants as
    /// little variability as possible, so it stays in one process unless asked.
    fn defaultJobs(filter: ?[]const u8, subfilter: ?[]const u8) usize {
        if (filter != null or subfilter != null) {
            return 1;
        }
        const cpus = std.Thread.getCpuCount() catch 1;
        // Past 16 the floor is shard startup plus the slowest test, while
        // each shard still costs ~250MB.
        return @min(cpus, 16);
    }

    fn readEnvInt(map: *const std.process.Environ.Map, key: []const u8) ?usize {
        const value = readEnv(map, key) orelse return null;
        return std.fmt.parseInt(usize, value, 10) catch null;
    }

    fn readEnv(map: *const std.process.Environ.Map, key: []const u8) ?[]const u8 {
        return map.get(key);
    }

    fn readEnvBool(map: *const std.process.Environ.Map, key: []const u8, deflt: bool) bool {
        const value = readEnv(map, key) orelse return deflt;
        return std.ascii.eqlIgnoreCase(value, "true");
    }

    fn parseFilter(full_filter: ?[]const u8) struct { ?[]const u8, ?[]const u8 } {
        const ff = full_filter orelse return .{ null, null };
        if (ff.len == 0) return .{ null, null };

        const split = std.mem.findScalarPos(u8, ff, 0, '#') orelse {
            return .{ ff, null };
        };

        const filter = std.mem.trim(u8, ff[0..split], " ");

        return .{
            if (filter.len == 0) null else filter,
            std.mem.trim(u8, ff[split + 1 ..], " "),
        };
    }
};

pub const panic = std.debug.FullPanic(struct {
    fn panicFn(msg: []const u8, first_trace_addr: ?usize) noreturn {
        if (current_test) |ct| {
            std.debug.print("\x1b[31m{s}\npanic running \"{s}\"\n", .{ BORDER, ct });
            if (RUNNER.subtests.last()) |st| {
                std.debug.print(" {s}\n", .{st});
            }
            std.debug.print("\x1b[0m{s}\n", .{BORDER});
        }
        std.debug.defaultPanic(msg, first_trace_addr);
    }
}.panicFn);

fn isUnnamed(t: std.lang.TestFn) bool {
    const marker = ".test_";
    const test_name = t.name;
    const index = std.mem.find(u8, test_name, marker) orelse return false;
    _ = std.fmt.parseInt(u32, test_name[index + marker.len ..], 10) catch return false;
    return true;
}

fn isSetup(t: std.lang.TestFn) bool {
    return std.mem.endsWith(u8, t.name, "tests:beforeAll");
}

fn isTeardown(t: std.lang.TestFn) bool {
    return std.mem.endsWith(u8, t.name, "tests:afterAll");
}

fn isAfterEach(t: std.lang.TestFn) bool {
    return std.mem.endsWith(u8, t.name, "tests:afterEach");
}

const TrackingAllocator = struct {
    parent_allocator: Allocator,
    free_count: usize = 0,
    allocated_bytes: usize = 0,
    allocation_count: usize = 0,
    reallocation_count: usize = 0,
    mutex: std.Io.Mutex = .init,

    const Stats = struct {
        allocated_bytes: usize,
        allocation_count: usize,
        reallocation_count: usize,
    };

    fn init(parent_allocator: Allocator) TrackingAllocator {
        return .{
            .parent_allocator = parent_allocator,
        };
    }

    pub fn stats(self: *const TrackingAllocator) Stats {
        return .{
            .allocated_bytes = self.allocated_bytes,
            .allocation_count = self.allocation_count,
            .reallocation_count = self.reallocation_count,
        };
    }

    pub fn allocator(self: *TrackingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .free = free,
            .remap = remap,
        } };
    }

    fn alloc(
        ctx: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);

        const result = self.parent_allocator.rawAlloc(len, alignment, return_address);
        self.allocation_count += 1;
        self.allocated_bytes += len;
        return result;
    }

    fn resize(
        ctx: *anyopaque,
        old_mem: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ra: usize,
    ) bool {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);

        const result = self.parent_allocator.rawResize(old_mem, alignment, new_len, ra);
        if (result) self.reallocation_count += 1;
        return result;
    }

    fn free(
        ctx: *anyopaque,
        old_mem: []u8,
        alignment: std.mem.Alignment,
        ra: usize,
    ) void {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);

        self.parent_allocator.rawFree(old_mem, alignment, ra);
        self.free_count += 1;
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);

        const result = self.parent_allocator.rawRemap(memory, alignment, new_len, ret_addr);
        if (result != null) self.reallocation_count += 1;
        return result;
    }
};
