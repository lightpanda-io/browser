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

//! Which cells of a grid its items take (CSS Grid 1 §8.5), and the rows and
//! columns they add to the ones it declares. Only numbers: layout.zig reads the
//! styles and sizes the tracks.

const std = @import("std");

const Allocator = std.mem.Allocator;

const GridPlacement = @This();

// The columns and rows, implicit ones included
columns: u32,
rows: u32,
// How many of them come before the first declared one
columns_before: u32,
rows_before: u32,

/// Where an item is along one axis: `start` is a track, 0 being the first one
/// declared, null to go where there's room
pub const Range = struct {
    start: ?i32 = null,
    len: u32 = 1,

    fn end(self: Range) ?i32 {
        return (self.start orelse return null) + @as(i32, @intCast(self.len));
    }
};

pub const Item = struct {
    column: Range = .{},
    row: Range = .{},
};

pub const Cell = struct {
    column: u32 = 0,
    row: u32 = 0,
    columns: u32 = 1,
    rows: u32 = 1,
};

pub const Options = struct {
    // How many the grid declares
    columns: u32,
    rows: u32,
    // grid-auto-flow
    by_column: bool = false,
    dense: bool = false,
};

// No grid is wider than this, whatever repeat(auto-fill) fits in it: the cells
// taken are a bit each
const max_tracks = 10_000;

/// The cell of each item, in the order they're placed in.
pub fn place(arena: Allocator, items: []const Item, cells: []Cell, options: Options) !GridPlacement {
    std.debug.assert(items.len == cells.len);
    // The items go along lines, rows or with grid-auto-flow: column columns,
    // and then on to the next one
    const axes = if (options.by_column) [2]u32{ options.columns, options.rows } else [2]u32{ options.rows, options.columns };
    const ranges = try arena.alloc([2]Range, items.len);
    for (items, ranges) |item, *range| {
        range.* = if (options.by_column) .{ item.column, item.row } else .{ item.row, item.column };
    }
    const placed = try arena.alloc([2]u32, items.len);

    // What's before the first declared track counts from there
    var before: [2]u32 = .{ 0, 0 };
    for (ranges) |range| {
        for (range, &before) |r, *b| {
            b.* = @max(b.*, @as(u32, @intCast(@max(0, -(r.start orelse 0)))));
        }
    }
    var counts: [2]u32 = undefined;
    for (&counts, axes, before) |*count, axis, b| {
        // Without a declared one, those before only go as far as the items do
        count.* = if (axis == 0) 0 else @min(axis, max_tracks) + b;
    }

    // First the items whose both are known, which can share cells
    var widest = counts[1];
    for (ranges, placed) |range, *at| {
        for (range, before, at) |r, b, *a| {
            a.* = @intCast((r.start orelse continue) + @as(i32, @intCast(b)));
        }
        if (range[1].start != null) {
            counts[1] = @max(counts[1], at[1] + range[1].len);
        } else if (range[0].start != null) {
            widest += range[1].len;
        } else {
            counts[1] = @max(counts[1], range[1].len);
        }
        if (range[0].start != null) {
            counts[0] = @max(counts[0], at[0] + range[0].len);
        }
    }
    counts[1] = @max(counts[1], 1);

    // Then the ones on a known line, which can go past its end
    {
        var taken: Taken = .{ .arena = arena, .stride = widest + counts[1] };
        for (ranges, placed) |range, at| {
            if (range[0].start != null and range[1].start != null) {
                try taken.take(at, range);
            }
        }
        const reached = try arena.alloc(u32, counts[0]);
        @memset(reached, 0);
        for (ranges, placed) |range, *at| {
            if (range[0].start == null or range[1].start != null) {
                continue;
            }
            at[1] = if (options.dense) 0 else reached[at[0]];
            while (taken.blockedAt(at.*, range)) |cell| {
                at[1] = cell + 1;
            }
            try taken.take(at.*, range);
            reached[at[0]] = at[1] + range[1].len;
            counts[1] = @max(counts[1], at[1] + range[1].len);
        }
    }

    // The others go around those, from where the last one went, or dense, in
    // the first hole
    var taken: Taken = .{ .arena = arena, .stride = counts[1] };
    for (ranges, placed) |range, at| {
        if (range[0].start != null) {
            try taken.take(at, range);
        }
    }
    var next: [2]u32 = .{ 0, 0 };
    for (ranges, placed) |range, *at| {
        if (range[0].start != null) {
            continue;
        }
        if (options.dense) {
            // Past the full lines
            while (taken.isFull(next[0])) {
                next[0] += 1;
            }
            next[1] = 0;
        }
        var line = next[0];
        if (range[1].start != null) {
            if (at[1] < next[1]) {
                line += 1;
            }
            while (taken.blockedAt(.{ line, at[1] }, range) != null) {
                line += 1;
            }
        } else {
            at[1] = next[1];
            while (true) {
                if (at[1] + range[1].len > counts[1]) {
                    line += 1;
                    at[1] = 0;
                }
                at[1] = 1 + (taken.blockedAt(.{ line, at[1] }, range) orelse break);
            }
        }
        at[0] = line;
        try taken.take(at.*, range);
        counts[0] = @max(counts[0], line + range[0].len);
        if (options.dense == false) {
            next = .{ line, at[1] + range[1].len };
        }
    }

    for (ranges, placed, cells) |range, at, *cell| {
        cell.* = if (options.by_column)
            .{ .column = at[0], .row = at[1], .columns = range[0].len, .rows = range[1].len }
        else
            .{ .row = at[0], .column = at[1], .rows = range[0].len, .columns = range[1].len };
    }
    const column: usize = if (options.by_column) 0 else 1;
    return .{
        .columns = @max(1, counts[column]),
        .rows = counts[1 - column],
        .columns_before = before[column],
        .rows_before = before[1 - column],
    };
}

// The cells items are on, a line after the other
const Taken = struct {
    arena: Allocator,
    stride: usize,
    bits: std.DynamicBitSetUnmanaged = .{},

    // The last cell taken on the first line an item can't be on, which the next
    // place to try is past. Null when it's free.
    fn blockedAt(self: *const Taken, at: [2]u32, range: [2]Range) ?u32 {
        for (at[0]..at[0] + range[0].len) |line| {
            const start = line * self.stride + at[1];
            if (start >= self.bits.bit_length) {
                return null;
            }
            var cell = range[1].len;
            while (cell > 0) {
                cell -= 1;
                if (start + cell < self.bits.bit_length and self.bits.isSet(start + cell)) {
                    return at[1] + cell;
                }
            }
        }
        return null;
    }

    fn isFull(self: *const Taken, line: u32) bool {
        for (0..self.stride) |cell| {
            const i = line * self.stride + cell;
            if (i >= self.bits.bit_length or self.bits.isSet(i) == false) {
                return false;
            }
        }
        return true;
    }

    fn take(self: *Taken, at: [2]u32, range: [2]Range) !void {
        const end = (at[0] + range[0].len) * self.stride;
        if (end > self.bits.bit_length) {
            try self.bits.resize(self.arena, @max(end, self.bits.bit_length * 2), false);
        }
        for (at[0]..at[0] + range[0].len) |line| {
            const from = line * self.stride + at[1];
            self.bits.setRangeValue(.{ .start = from, .end = from + range[1].len }, true);
        }
    }
};

const testing = @import("../testing.zig");

fn expectCells(expected: []const [2]u32, items: []const Item, options: Options) !GridPlacement {
    const cells = try testing.arena_allocator.alloc(Cell, items.len);
    const placement = try place(testing.arena_allocator, items, cells, options);
    for (expected, cells) |e, cell| {
        try testing.expectEqual(e[0], cell.row);
        try testing.expectEqual(e[1], cell.column);
    }
    return placement;
}

test "GridPlacement: around the items with a place" {
    defer testing.reset();
    const at: Item = .{ .row = .{ .start = 0 }, .column = .{ .start = 1 } };
    const wide: Item = .{ .column = .{ .len = 2 } };
    // Two can share a cell
    const shared = try expectCells(&.{ .{ 0, 1 }, .{ 0, 1 }, .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 } }, &.{ at, at, .{}, .{}, wide }, .{ .columns = 2, .rows = 0 });
    try testing.expectEqual(3, shared.rows);
    // Only dense goes back to a hole
    const items = [_]Item{ .{}, .{ .column = .{ .len = 3 } }, .{} };
    _ = try expectCells(&.{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 } }, &items, .{ .columns = 3, .rows = 0 });
    _ = try expectCells(&.{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 } }, &items, .{ .columns = 3, .rows = 0, .dense = true });
}

test "GridPlacement: implicit tracks" {
    defer testing.reset();
    // On a known row, past its last column
    const row: Item = .{ .row = .{ .start = 0 } };
    const wider = try expectCells(&.{ .{ 0, 0 }, .{ 0, 1 }, .{ 0, 2 }, .{ 1, 0 } }, &.{ row, row, row, .{} }, .{ .columns = 2, .rows = 0 });
    try testing.expectEqual(3, wider.columns);
    // Before the first one
    const earlier = try expectCells(&.{ .{ 0, 0 }, .{ 0, 1 } }, &.{ .{ .column = .{ .start = -2 } }, .{} }, .{ .columns = 2, .rows = 0 });
    try testing.expectEqual(4, earlier.columns);
    try testing.expectEqual(2, earlier.columns_before);
}

test "GridPlacement: by column" {
    defer testing.reset();
    const placement = try expectCells(&.{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 } }, &.{ .{}, .{}, .{} }, .{ .columns = 0, .rows = 2, .by_column = true });
    try testing.expectEqual(2, placement.columns);
    try testing.expectEqual(2, placement.rows);
}
