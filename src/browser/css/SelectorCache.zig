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

const Selector = @import("../webapi/selector/Selector.zig");
const SelectorParser = @import("../webapi/selector/Parser.zig");

/// The rules' parsed selectors, by their text. A StyleManager rebuild reads
/// every rule again, most of them unchanged: this outlives it, so only new
/// selectors are parsed.
const SelectorCache = @This();

const Allocator = std.mem.Allocator;

arena: *lp.Arena,
lists: std.StringHashMapUnmanaged(List) = .empty,
// Moves with every rebuild
generation: u32 = 0,
// How many of `lists` this generation used
live: u32 = 0,

const List = struct {
    selectors: []const Selector.Selector,
    generation: u32,
};

pub fn init(arena: *lp.Arena) SelectorCache {
    return .{ .arena = arena };
}

pub fn deinit(self: *SelectorCache) void {
    self.arena.release();
}

/// A rebuild starts: nothing points into the lists. Drops them all once most
/// are of rules that are gone.
pub fn startRebuild(self: *SelectorCache) void {
    const dead = self.lists.count() - self.live;
    if (dead > self.live + 64) {
        self.lists = .empty;
        self.arena.resetRetain();
    }
    self.live = 0;
    self.generation +%= 1;
}

/// What SelectorParser.parseList gives, empty for an invalid list. Good until
/// the next rebuild.
pub fn parse(self: *SelectorCache, text: []const u8) Allocator.Error![]const Selector.Selector {
    const arena = self.arena.allocator();
    const gop = try self.lists.getOrPut(arena, text);
    if (gop.found_existing) {
        const list = gop.value_ptr;
        if (list.generation != self.generation) {
            list.generation = self.generation;
            self.live += 1;
        }
        return list.selectors;
    }
    errdefer self.lists.removeByPtr(gop.key_ptr);

    // The selectors point into the text, which goes with its rule
    const owned = try arena.dupe(u8, text);
    const selectors = SelectorParser.parseList(arena, owned) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => &.{},
    };
    gop.key_ptr.* = owned;
    gop.value_ptr.* = .{ .selectors = selectors, .generation = self.generation };
    self.live += 1;
    return selectors;
}

const testing = @import("../../testing.zig");
test "SelectorCache: keeps lists across rebuilds" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var cache: SelectorCache = .init(try frame.getArena("SelectorCache.test"));
    defer cache.deinit();

    var text = ".a, #b > c".*;
    const first = try cache.parse(&text);
    try testing.expectEqual(2, first.len);
    try testing.expectEqual(0, (try cache.parse("..")).len);

    // It doesn't borrow the caller's text
    @memset(&text, 'x');
    cache.startRebuild();
    const second = try cache.parse(".a, #b > c");
    try testing.expectEqual(first.ptr, second.ptr);
    try testing.expectEqual("a", second[0].first().parts[0].class);
    try testing.expectEqual(1, cache.live);
    try testing.expectEqual(2, cache.lists.count());
}

test "SelectorCache: drops lists nothing uses" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var cache: SelectorCache = .init(try frame.getArena("SelectorCache.test"));
    defer cache.deinit();

    var buf: [16]u8 = undefined;
    for (0..66) |i| {
        _ = try cache.parse(try std.fmt.bufPrint(&buf, ".c{d}", .{i}));
    }
    // All of them were used since the last rebuild
    cache.startRebuild();
    try testing.expectEqual(66, cache.lists.count());

    _ = try cache.parse(".c0");
    cache.startRebuild();
    try testing.expectEqual(66, cache.lists.count());

    cache.startRebuild();
    try testing.expectEqual(0, cache.lists.count());
    try testing.expectEqual(1, (try cache.parse(".c0")).len);
}
