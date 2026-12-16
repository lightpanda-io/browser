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

const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

// The cache writes waiting for the writer, in the order they were made, with
// the ones a later write makes pointless already dropped. Not thread-safe:
// the owner holds its lock around every call.
const WriteQueue = @This();

allocator: Allocator,
max_bytes: usize,
// A dropped write leaves a null, so that indices in `by_url` stay valid.
entries: std.ArrayList(?*Entry) = .empty,
// Indices of the live entries of each URL. Keys are owned.
by_url: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,
live: usize = 0,
bytes: usize = 0,
// Delete every entry before the writes (a clear drops the writes queued
// before it, so it always comes first).
clear: bool = false,
// Run maintenance at this timestamp after the writes.
maintenance: ?u64 = null,
// When the queue went from empty to not (milliTimestamp(.awake)).
since: u64 = 0,

pub const Entry = struct {
    arena: ArenaAllocator,
    url: [:0]const u8,
    op: Op,
    // What it holds, against the queue's budget.
    bytes: usize = 0,

    pub const Op = union(enum) {
        put: Put,
        script_cache: ScriptCache,
        renew: Renew,
        evict,
    };

    pub const Put = struct {
        private: bool,
        status: u16,
        stored_at: u64,
        age_at_store: u64,
        max_age: u64,
        must_revalidate: bool,
        content_type: []const u8,
        etag: ?[]const u8,
        last_modified: ?[]const u8,
        vary_digest: [Sha256.digest_length]u8,
        // Encoded with SqliteCache's HeaderEncoder.
        headers: []const u8,
        body: []const u8,
    };

    pub const ScriptCache = struct {
        // The body the bytes were compiled from.
        body: []const u8,
        bytes: []const u8,
        muted: bool,
    };

    pub const Renew = struct {
        timestamp: u64,
        age_at_store: u64,
        max_age: ?u64,
        must_revalidate: ?bool,
        content_type: ?[]const u8,
        etag: ?[]const u8,
        last_modified: ?[]const u8,
        // Both encoded with SqliteCache's HeaderEncoder.
        headers: []const u8,
        request_headers: []const u8,
    };

    // `op` is left for the caller to set, with memory from `arena`.
    pub fn create(allocator: Allocator, url: []const u8) !*Entry {
        var arena: ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const entry = try a.create(Entry);
        const owned_url = try a.dupeSentinel(u8, url, 0);
        entry.* = .{ .arena = arena, .url = owned_url, .op = .evict };
        return entry;
    }

    pub fn destroy(self: *Entry) void {
        // The entry lives in its own arena.
        const arena = self.arena;
        arena.deinit();
    }

    // Counts what the entry holds against the queue's budget. Call once
    // `op` is set.
    pub fn seal(self: *Entry) void {
        self.bytes = self.arena.queryCapacity();
    }
};

pub fn init(allocator: Allocator, max_bytes: usize) WriteQueue {
    return .{ .allocator = allocator, .max_bytes = max_bytes };
}

pub fn deinit(self: *WriteQueue) void {
    self.dropAll();
    self.entries.deinit(self.allocator);
    self.by_url.deinit(self.allocator);
}

pub fn isEmpty(self: *const WriteQueue) bool {
    return self.live == 0 and self.clear == false and self.maintenance == null;
}

// Takes ownership of `entry`. Returns false if it was dropped, because it
// doesn't fit in the budget or memory ran out.
pub fn push(self: *WriteQueue, entry: *Entry, now: u64) bool {
    if (self.bytes + entry.bytes > self.max_bytes) {
        entry.destroy();
        return false;
    }

    // Everything that can fail comes first, so that a failure drops only
    // the new entry.
    const index = std.math.cast(u32, self.entries.items.len) orelse {
        entry.destroy();
        return false;
    };
    self.entries.ensureUnusedCapacity(self.allocator, 1) catch {
        entry.destroy();
        return false;
    };
    const gop = self.by_url.getOrPut(self.allocator, entry.url) catch {
        entry.destroy();
        return false;
    };
    if (gop.found_existing == false) {
        gop.key_ptr.* = self.allocator.dupe(u8, entry.url) catch {
            self.by_url.removeByPtr(gop.key_ptr);
            entry.destroy();
            return false;
        };
        gop.value_ptr.* = .empty;
    }
    const indices = gop.value_ptr;
    indices.ensureUnusedCapacity(self.allocator, 1) catch {
        entry.destroy();
        return false;
    };

    switch (entry.op) {
        // Replaces the whole row (or removes it): nothing queued before for
        // this URL matters anymore.
        .put, .evict => {
            for (indices.items) |i| {
                self.drop(i);
            }
            indices.clearRetainingCapacity();
        },
        // Replaces an earlier script cache compiled from the same body. One
        // from another body is kept: it applies to whatever body is stored
        // when it runs, which this one doesn't change.
        .script_cache => |sc| {
            var kept: usize = 0;
            for (indices.items) |i| {
                const queued = self.entries.items[i].?;
                const same = switch (queued.op) {
                    .script_cache => |q| std.mem.eql(u8, q.body, sc.body),
                    else => false,
                };
                if (same) {
                    self.drop(i);
                } else {
                    indices.items[kept] = i;
                    kept += 1;
                }
            }
            indices.shrinkRetainingCapacity(kept);
        },
        // Merges the 304's headers into the stored ones: an earlier renew's
        // headers are part of what it merges into.
        .renew => {},
    }

    self.markBusy(now);
    self.entries.appendAssumeCapacity(entry);
    indices.appendAssumeCapacity(index);
    self.live += 1;
    self.bytes += entry.bytes;
    return true;
}

pub fn pushClear(self: *WriteQueue, now: u64) void {
    self.markBusy(now);
    self.dropAll();
    self.clear = true;
}

pub fn pushMaintenance(self: *WriteQueue, timestamp: u64, now: u64) void {
    self.markBusy(now);
    self.maintenance = @max(self.maintenance orelse 0, timestamp);
}

// What the writer applies, in one transaction.
pub const Batch = struct {
    entries: std.ArrayList(?*Entry),
    clear: bool,
    maintenance: ?u64,

    pub fn deinit(self: *Batch, allocator: Allocator) void {
        for (self.entries.items) |maybe| {
            if (maybe) |entry| {
                entry.destroy();
            }
        }
        self.entries.deinit(allocator);
    }
};

// Hands everything queued to the caller, leaving the queue empty.
pub fn take(self: *WriteQueue) Batch {
    const batch: Batch = .{
        .entries = self.entries,
        .clear = self.clear,
        .maintenance = self.maintenance,
    };
    self.entries = .empty;
    self.resetIndex();
    self.live = 0;
    self.bytes = 0;
    self.clear = false;
    self.maintenance = null;
    return batch;
}

fn markBusy(self: *WriteQueue, now: u64) void {
    if (self.isEmpty()) {
        self.since = now;
    }
}

fn drop(self: *WriteQueue, index: u32) void {
    const entry = self.entries.items[index].?;
    self.entries.items[index] = null;
    self.live -= 1;
    self.bytes -= entry.bytes;
    entry.destroy();
}

fn dropAll(self: *WriteQueue) void {
    for (self.entries.items) |*maybe| {
        if (maybe.*) |entry| {
            entry.destroy();
            maybe.* = null;
        }
    }
    self.entries.clearRetainingCapacity();
    self.resetIndex();
    self.live = 0;
    self.bytes = 0;
}

fn resetIndex(self: *WriteQueue) void {
    var it = self.by_url.iterator();
    while (it.next()) |kv| {
        self.allocator.free(kv.key_ptr.*);
        kv.value_ptr.deinit(self.allocator);
    }
    self.by_url.clearRetainingCapacity();
}

const testing = std.testing;

fn testEntry(url: []const u8, op: Entry.Op) !*Entry {
    const entry = try Entry.create(testing.allocator, url);
    entry.op = op;
    entry.seal();
    return entry;
}

fn testScriptCache(url: []const u8, body: []const u8, bytes: []const u8) !*Entry {
    return testEntry(url, .{ .script_cache = .{ .body = body, .bytes = bytes, .muted = false } });
}

fn testPut(url: []const u8) !*Entry {
    return testEntry(url, .{ .put = .{
        .private = false,
        .status = 200,
        .stored_at = 0,
        .age_at_store = 0,
        .max_age = 0,
        .must_revalidate = false,
        .content_type = "",
        .etag = null,
        .last_modified = null,
        .vary_digest = @splat(0),
        .headers = "",
        .body = "",
    } });
}

const LiveOp = struct { url: []const u8, tag: std.meta.Tag(Entry.Op) };

fn expectLive(batch: *const Batch, expected: []const LiveOp) !void {
    var i: usize = 0;
    for (batch.entries.items) |maybe| {
        const entry = maybe orelse continue;
        if (i >= expected.len) return error.TooManyEntries;
        try testing.expectEqualStrings(expected[i].url, entry.url);
        try testing.expectEqual(expected[i].tag, std.meta.activeTag(entry.op));
        i += 1;
    }
    try testing.expectEqual(expected.len, i);
}

test "WriteQueue: a put or an evict drops what was queued for its URL" {
    var q: WriteQueue = .init(testing.allocator, 1 << 20);
    defer q.deinit();

    try testing.expect(q.push(try testPut("a"), 0));
    try testing.expect(q.push(try testScriptCache("a", "body", "x"), 0));
    try testing.expect(q.push(try testPut("b"), 0));
    try testing.expect(q.push(try testPut("a"), 0));
    try testing.expect(q.push(try testEntry("b", .evict), 0));

    var batch = q.take();
    defer batch.deinit(testing.allocator);
    try expectLive(&batch, &.{ .{ .url = "a", .tag = .put }, .{ .url = "b", .tag = .evict } });
    try testing.expect(q.isEmpty());
    try testing.expectEqual(0, q.bytes);
}

test "WriteQueue: a script cache replaces one from the same body only" {
    var q: WriteQueue = .init(testing.allocator, 1 << 20);
    defer q.deinit();

    try testing.expect(q.push(try testPut("a"), 0));
    try testing.expect(q.push(try testScriptCache("a", "one", "x"), 0));
    try testing.expect(q.push(try testScriptCache("a", "two", "y"), 0));
    try testing.expect(q.push(try testScriptCache("a", "one", "z"), 0));

    var batch = q.take();
    defer batch.deinit(testing.allocator);
    try expectLive(&batch, &.{
        .{ .url = "a", .tag = .put },
        .{ .url = "a", .tag = .script_cache },
        .{ .url = "a", .tag = .script_cache },
    });
    var bodies: [2][]const u8 = undefined;
    var n: usize = 0;
    for (batch.entries.items) |maybe| {
        const entry = maybe orelse continue;
        if (entry.op == .script_cache) {
            bodies[n] = entry.op.script_cache.bytes;
            n += 1;
        }
    }
    try testing.expectEqualStrings("y", bodies[0]);
    try testing.expectEqualStrings("z", bodies[1]);
}

test "WriteQueue: renews are all kept" {
    var q: WriteQueue = .init(testing.allocator, 1 << 20);
    defer q.deinit();

    const renew: Entry.Op = .{ .renew = .{
        .timestamp = 0,
        .age_at_store = 0,
        .max_age = null,
        .must_revalidate = null,
        .content_type = null,
        .etag = null,
        .last_modified = null,
        .headers = "",
        .request_headers = "",
    } };
    try testing.expect(q.push(try testEntry("a", renew), 0));
    try testing.expect(q.push(try testEntry("a", renew), 0));

    var batch = q.take();
    defer batch.deinit(testing.allocator);
    try expectLive(&batch, &.{ .{ .url = "a", .tag = .renew }, .{ .url = "a", .tag = .renew } });
}

test "WriteQueue: drops what doesn't fit the budget" {
    const one = try testPut("a");
    const size = one.bytes;
    var q: WriteQueue = .init(testing.allocator, size * 2);
    defer q.deinit();

    try testing.expect(q.push(one, 0));
    try testing.expect(q.push(try testPut("b"), 0));
    try testing.expect(q.push(try testPut("c"), 0) == false);
    // Replacing a queued write still has to fit before the old one goes.
    try testing.expect(q.push(try testPut("a"), 0) == false);

    var batch = q.take();
    defer batch.deinit(testing.allocator);
    try expectLive(&batch, &.{ .{ .url = "a", .tag = .put }, .{ .url = "b", .tag = .put } });
}

test "WriteQueue: clear drops what came before it, and maintenance keeps the latest" {
    var q: WriteQueue = .init(testing.allocator, 1 << 20);
    defer q.deinit();

    try testing.expect(q.push(try testPut("a"), 10));
    q.pushMaintenance(5, 11);
    q.pushClear(12);
    try testing.expect(q.push(try testPut("b"), 13));
    q.pushMaintenance(3, 14);
    try testing.expectEqual(10, q.since);

    var batch = q.take();
    defer batch.deinit(testing.allocator);
    try testing.expect(batch.clear);
    try testing.expectEqual(5, batch.maintenance.?);
    try expectLive(&batch, &.{.{ .url = "b", .tag = .put }});

    q.pushMaintenance(1, 20);
    try testing.expectEqual(20, q.since);
}
