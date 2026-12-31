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

const Engine = @import("Engine.zig");
const repeat = @import("../../../../string.zig").repeat;

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

const Manager = @This();

location: Location,
allocator: Allocator,
engines: std.StringHashMapUnmanaged(*Engine) = .empty,

pub const Location = union(enum) {
    memory,
    dir: []const u8, // Directory holding 1 file per origin, created JIT.
};

pub fn init(allocator: Allocator, location: Location) Manager {
    return .{ .allocator = allocator, .location = location };
}

pub fn deinit(self: *Manager) void {
    var it = self.engines.iterator();
    while (it.next()) |kv| {
        kv.value_ptr.*.close();
        self.allocator.destroy(kv.value_ptr.*);
        self.allocator.free(kv.key_ptr.*);
    }
    self.engines.deinit(self.allocator);
}

// A js Context is being torn down (navigation, popup close, worker close):
// every engine must drop any gate participant whose callbacks would run in it.
// Must be called before that context's scheduler is reset or deinit'd.
pub fn detachContext(self: *Manager, ctx: *anyopaque) void {
    var it = self.engines.valueIterator();
    while (it.next()) |engine| {
        engine.*.detach(ctx);
    }
}

// Deletes the origin's databases, if it has any.
pub fn clearOrigin(self: *Manager, origin: []const u8) !void {
    if (self.engines.get(origin)) |engine| {
        return engine.deleteAllDatabases();
    }
    switch (self.location) {
        .memory => {},
        .dir => |dir| {
            const path = try originPath(self.allocator, dir, origin);
            defer self.allocator.free(path);
            return Engine.deleteFiles(path);
        },
    }
}

// In theory, an origin can be longer than what the filesystem will allow
fn originPath(allocator: Allocator, dir: []const u8, origin: []const u8) ![:0]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(origin, &digest, .{});
    const name = std.fmt.bytesToHex(digest, .lower);
    return allocator.printSentinel("{s}/{s}.db", .{ std.mem.trimEnd(u8, dir, "/"), &name }, 0);
}

// Gets or creates the engine for the given origin.
pub fn engineForOrigin(self: *Manager, origin: []const u8) !*Engine {
    const gop = try self.engines.getOrPut(self.allocator, origin);
    if (gop.found_existing) {
        return gop.value_ptr.*;
    }
    errdefer _ = self.engines.remove(origin);

    const engine = try self.allocator.create(Engine);
    errdefer self.allocator.destroy(engine);

    engine.* = switch (self.location) {
        .memory => try Engine.open(":memory:"),
        .dir => |dir| blk: {
            try std.Io.Dir.cwd().createDirPath(lp.io, dir);
            const path = try originPath(self.allocator, dir, origin);
            defer self.allocator.free(path);
            break :blk try Engine.open(path);
        },
    };
    errdefer engine.close();

    gop.key_ptr.* = try self.allocator.dupe(u8, origin);
    gop.value_ptr.* = engine;
    return engine;
}

const testing = @import("../../../../testing.zig");
test "IDB - Manager: same origin returns same engine, distinct origins differ" {
    var mgr = Manager.init(testing.allocator, .memory);
    defer mgr.deinit();

    const a1 = try mgr.engineForOrigin("https://a.com");
    const a2 = try mgr.engineForOrigin("https://a.com");
    const b1 = try mgr.engineForOrigin("https://b.com");

    try testing.expect(a1 == a2);
    try testing.expect(a1 != b1);
}

test "IDB - Manager: in-memory engines are origin-isolated" {
    var mgr = Manager.init(testing.allocator, .memory);
    defer mgr.deinit();

    const a = try mgr.engineForOrigin("https://a.com");
    const b = try mgr.engineForOrigin("https://b.com");

    _ = try a.upsertDatabase("db", 1);
    try testing.expectEqual(null, try b.databaseVersion("db"));
}

test "IDB - Manager: on-disk engines persist, in one file per origin" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Doesn't exist yet
    const dir = try testing.tmpPath(&tmp, "profile/idb");

    // Longer than a file name can be, once transcribed.
    const long_host = "https://" ++ (repeat("a", 250)) ++ ".com";
    {
        var mgr = Manager.init(testing.allocator, .{ .dir = dir });
        defer mgr.deinit();
        const a = try mgr.engineForOrigin(long_host);
        _ = try a.upsertDatabase("db", 7);

        const b = try mgr.engineForOrigin("https://b.com");
        try testing.expectEqual(null, try b.databaseVersion("db"));
    }

    var mgr = Manager.init(testing.allocator, .{ .dir = dir });
    defer mgr.deinit();
    const a = try mgr.engineForOrigin(long_host);
    try testing.expectEqual(7, (try a.databaseVersion("db")).?);
}

test "IDB - Manager: clearOrigin clears an origin that isn't open" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try testing.tmpPath(&tmp, "idb");

    {
        var mgr = Manager.init(testing.allocator, .{ .dir = dir });
        defer mgr.deinit();
        _ = try (try mgr.engineForOrigin("https://a.com")).upsertDatabase("db", 1);
        _ = try (try mgr.engineForOrigin("https://b.com")).upsertDatabase("db", 1);
    }

    var mgr = Manager.init(testing.allocator, .{ .dir = dir });
    defer mgr.deinit();
    try mgr.clearOrigin("https://a.com");
    try mgr.clearOrigin("https://never-seen.com");

    try testing.expectEqual(null, try (try mgr.engineForOrigin("https://a.com")).databaseVersion("db"));
    try testing.expectEqual(1, (try (try mgr.engineForOrigin("https://b.com")).databaseVersion("db")).?);
}
