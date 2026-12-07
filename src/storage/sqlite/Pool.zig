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
const Sqlite = @import("Sqlite.zig");

const Thread = std.Thread;
const Allocator = std.mem.Allocator;

// `queries` is a comptime struct literal mapping names to SQL text, e.g.
// `.{ .purge = "delete from ...", .get = "select ... where url = $1" }`.
// Each pooled connection gets its own slot per name, so a prepared
// statement is reused across calls without a hash lookup or an allocator:
// the name is resolved to an array index at comptime.
pub fn Pool(comptime queries: anytype) type {
    const N = @typeInfo(@TypeOf(queries)).@"struct".field_names.len;

    return struct {
        const Self = @This();

        pub const Query = std.meta.FieldEnum(@TypeOf(queries));

        const Slot = struct {
            conn: Sqlite.Conn,
            cache: [N]?Sqlite.Statement = @splat(null),
        };

        available: usize,
        mutex: std.Io.Mutex,
        cond: std.Io.Condition,
        // Fixed, index-stable backing storage: a Slot never moves once
        // created, so a pointer into it stays valid for as long as the pool
        // does. `order[0..available)` lists the indices currently free; the
        // top of that stack is handed out by acquire() and pushed back by
        // release().
        slots: []Slot,
        order: []usize,
        starve_timeout: std.Io.Duration = .fromSeconds(2),

        pub fn init(allocator: Allocator, path: [:0]const u8) !Self {
            // can't have a pool of connections to in-memory database, so, to keep the
            // API simple, we create a pool of 1.
            const count: usize = if (std.mem.eql(u8, path, ":memory:")) 1 else 5;

            var slots = try allocator.alloc(Slot, count);
            errdefer allocator.free(slots);

            const order = try allocator.alloc(usize, count);
            errdefer allocator.free(order);

            var initialized: usize = 0;
            errdefer {
                for (0..initialized) |i| {
                    slots[i].conn.close();
                }
            }

            for (0..count) |i| {
                slots[i] = .{ .conn = try Sqlite.Conn.open(path) };
                initialized += 1;
                try slots[i].conn.busyTimeout(1000);
                order[i] = i;
            }

            return .{
                .cond = .init,
                .mutex = .init,
                .slots = slots,
                .order = order,
                .available = count,
            };
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            for (self.slots) |*slot| {
                finalizeAll(slot);
                slot.conn.close();
            }
            allocator.free(self.slots);
            allocator.free(self.order);
        }

        fn finalizeAll(slot: *Slot) void {
            for (&slot.cache) |*cached| {
                if (cached.*) |stmt| {
                    stmt.deinit();
                    cached.* = null;
                }
            }
        }

        pub fn acquire(self: *Self) !Conn {
            const zone = lp.tracy.traceNamed(@src(), "Conn.acquire");
            defer zone.end();

            const order = self.order;

            self.mutex.lockUncancelable(lp.io);
            // Set on the first wait, so the fast path doesn't read the clock.
            var deadline: ?std.Io.Timeout = null;
            while (true) {
                const available = self.available;
                if (available == 0) {
                    const timeout = deadline orelse blk: {
                        const d = (std.Io.Timeout{ .duration = .{
                            .raw = self.starve_timeout,
                            .clock = .awake,
                        } }).toDeadline(lp.io);
                        deadline = d;
                        break :blk d;
                    };
                    self.cond.waitTimeout(lp.io, &self.mutex, timeout) catch |err| {
                        self.mutex.unlock(lp.io);
                        return err;
                    };
                    continue;
                }
                const index = available - 1;
                const slot_index = order[index];
                self.available = index;
                self.mutex.unlock(lp.io);
                return .{ .slot = &self.slots[slot_index], .index = slot_index };
            }
        }

        pub fn release(self: *Self, conn: Conn) void {
            const zone = lp.tracy.traceNamed(@src(), "Conn.release");
            defer zone.end();

            const order = self.order;

            self.mutex.lockUncancelable(lp.io);
            const available = self.available;
            order[available] = conn.index;
            self.available = available + 1;
            self.mutex.unlock(lp.io);
            self.cond.signal(lp.io);
        }

        pub const Row = struct {
            stmt: Sqlite.Statement,

            pub fn get(self: Row, comptime T: type, index: usize) T {
                return self.stmt.get(T, index);
            }

            // Resets the (still cached) statement rather than finalizing it.
            pub fn deinit(self: Row) void {
                self.stmt.reset() catch {};
            }
        };

        pub const Conn = struct {
            // Points into the pool's index-stable `slots` array, so a Conn
            // can be freely copied/passed by value: every copy still
            // mutates (and later releases) the same underlying slot.
            slot: *Slot,
            index: usize,

            // Escape hatch for one-off SQL that doesn't belong in `queries`
            // (schema setup, migrations, pragmas, tests).
            pub fn raw(self: Conn) Sqlite.Conn {
                return self.slot.conn;
            }

            pub fn changes(self: Conn) i64 {
                return self.slot.conn.changes();
            }

            pub fn exec(self: Conn, comptime name: Query, values: anytype) !void {
                const zone = lp.tracy.traceNamed(@src(), "Conn." ++ @tagName(name));
                defer zone.end();

                const stmt = try self.prepared(name);
                defer stmt.reset() catch {};

                try stmt.clearBindings();
                try stmt.bind(values);
                try stmt.stepToCompletion();
            }

            pub fn row(self: Conn, comptime name: Query, values: anytype) !?Row {
                const zone = lp.tracy.traceNamed(@src(), "Conn." ++ @tagName(name));
                defer zone.end();

                const stmt = try self.prepared(name);
                errdefer stmt.reset() catch {};

                try stmt.clearBindings();
                try stmt.bind(values);
                if (try stmt.step() == false) {
                    try stmt.reset();
                    return null;
                }
                return .{ .stmt = stmt };
            }

            fn prepared(self: Conn, comptime name: Query) !Sqlite.Statement {
                const idx = @backingInt(name);
                if (self.slot.cache[idx]) |stmt| {
                    return stmt;
                }
                const sql = @field(queries, @tagName(name));
                const stmt = try self.slot.conn.prepare(sql);
                self.slot.cache[idx] = stmt;
                return stmt;
            }
        };
    };
}

const testing = @import("../../testing.zig");

const TestPool = Pool(.{
    .insert = "insert into pool_test (cnt) values (0)",
    .incr = "update pool_test set cnt = cnt + 1",
    .select = "select cnt from pool_test",
});

test "Sqlite: Pool" {
    // :memory: _has_ to run with a single connection in the pool, which isn't
    // that useful for testing. So we create a temp file.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testing.tmpPath(&tmp, "pool.sqlite");

    var pool = try TestPool.init(testing.allocator, path);
    defer pool.deinit(testing.allocator);

    {
        var conn = try pool.acquire();
        defer pool.release(conn);

        try conn.raw().exec("create table pool_test (cnt int not null)", .{});
        try conn.exec(.insert, .{});
    }

    for (pool.slots) |slot| {
        // This is not safe and can result in corruption. This is only set
        // because the tests might be run on really slow hardware and we
        // want to avoid having a busy timeout.
        try slot.conn.exec("pragma synchronous=off", .{});

        // Also not safe, but we're trying to avoid busy timeouts without using
        // WAL mode, which can trigger false positives in thread-sanitizer
        try slot.conn.exec("pragma journal_mode=memory", .{});
    }

    const t1 = try Thread.spawn(.{}, testPool, .{&pool});
    const t2 = try Thread.spawn(.{}, testPool, .{&pool});
    const t3 = try Thread.spawn(.{}, testPool, .{&pool});
    const t4 = try Thread.spawn(.{}, testPool, .{&pool});
    const t5 = try Thread.spawn(.{}, testPool, .{&pool});
    const t6 = try Thread.spawn(.{}, testPool, .{&pool});

    t1.join();
    t2.join();
    t3.join();
    t4.join();
    t5.join();
    t6.join();

    var c1 = try pool.acquire();
    defer pool.release(c1);

    const row = (try c1.row(.select, .{})).?;
    try testing.expectEqual(600, row.get(i64, 0));
    row.deinit();

    try c1.raw().exec("drop table pool_test", .{});
}

fn testPool(p: *TestPool) !void {
    for (0..100) |_| {
        var conn = try p.acquire();
        conn.raw().exec("begin immediate", .{}) catch unreachable;
        conn.exec(.incr, .{}) catch |err| {
            std.debug.print("update err: {any}\n", .{err});
            unreachable;
        };
        conn.raw().exec("commit", .{}) catch unreachable;
        p.release(conn);
        lp.io.sleep(.fromMicroseconds(100), .awake) catch {};
    }
}

test "Sqlite: Pool starved acquire times out" {
    const TestPool2 = Pool(.{});
    var pool = try TestPool2.init(testing.allocator, ":memory:");
    defer pool.deinit(testing.allocator);
    pool.starve_timeout = .fromMilliseconds(10);

    const conn = try pool.acquire();
    defer pool.release(conn);
    try testing.expectError(error.Timeout, pool.acquire());
}
