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

//! The heights of a grid's rows, from what they declare and what their items
//! need (CSS Grid 1 §12). Only numbers, as GridPlacement: layout.zig measures
//! the items.

const std = @import("std");
const StyleManager = @import("StyleManager.zig");

const Allocator = std.mem.Allocator;
const Track = StyleManager.GridTrack;

const GridRows = @This();

pub const Item = struct {
    row: u32,
    rows: u32,
    height: f64,
    // What it asks at least of an auto row: less than its height when it
    // scrolls or its min-height says so (CSS Grid 1 §6.6)
    least: f64,
    // Whether that's no more than its rows' largest heights: not a declared one
    capped: bool = true,

    fn needs(self: Item, track: Track) f64 {
        return if (track.min == .auto) self.least else self.height;
    }
};

const inf = std.math.inf(f64);

arena: Allocator,
tracks: []const Track,
items: []const Item,
gap: f64,
// What each row has at least, and what it grows to: inf until an item says
bases: []f64,
limits: []f64,

/// The rows `tracks` declares, holding `items`
pub fn init(arena: Allocator, tracks: []const Track, items: []const Item, gap: f64) !GridRows {
    var self: GridRows = .{
        .arena = arena,
        .tracks = tracks,
        .items = items,
        .gap = gap,
        .bases = try arena.alloc(f64, tracks.len),
        .limits = try arena.alloc(f64, tracks.len),
    };
    for (tracks, self.bases, self.limits) |track, *base, *limit| {
        base.* = if (track.min == .px) track.min.px else 0;
        limit.* = switch (track.max) {
            .px => |px| @max(base.*, px),
            else => inf,
        };
    }
    try self.fitItems();
    for (self.bases, self.limits) |base, *limit| {
        if (limit.* == inf) {
            limit.* = base;
        }
    }
    return self;
}

/// The rows' heights in `space`, the grid's content height: null when that
/// follows them. `stretch`: whether the auto ones take what's left of it.
pub fn sizes(self: *const GridRows, space: ?f64, stretch: bool) ![]f64 {
    const result = try self.arena.dupe(f64, self.bases);
    const room = (space orelse {
        // All grow to their limits, and the fr ones to hold their items
        @memcpy(result, self.limits);
        const fraction = self.fractionForItems(result);
        for (self.tracks, result, self.bases) |track, *size, base| {
            if (track.max == .fr) {
                size.* = @max(base, fraction * track.max.fr);
            }
        }
        return result;
    }) - self.gaps(result.len);

    _ = share(result, self.limits, null, room - sum(result));
    const fraction = self.fractionIn(0, result, self.bases, room);
    for (self.tracks, result, self.bases) |track, *size, base| {
        if (track.max == .fr) {
            size.* = @max(base, fraction * track.max.fr);
        }
    }
    const free = room - sum(result);
    if (stretch and free > 0) {
        var autos: f64 = 0;
        for (self.tracks) |track| {
            if (track.max == .auto) autos += 1;
        }
        for (self.tracks, result) |track, *size| {
            if (track.max == .auto) size.* += free / autos;
        }
    }
    return result;
}

pub fn total(self: *const GridRows, heights: []const f64) f64 {
    return sum(heights) + self.gaps(heights.len);
}

pub fn hasFractions(self: *const GridRows) bool {
    for (self.tracks) |track| {
        if (track.max == .fr) return true;
    }
    return false;
}

fn gaps(self: *const GridRows, count: usize) f64 {
    return self.gap * @as(f64, @floatFromInt(count -| 1));
}

fn sum(values: []const f64) f64 {
    var result: f64 = 0;
    for (values) |value| result += value;
    return result;
}

// Those of one row first, then of two, and so on: what a larger one needs past
// its rows. The ones on an fr row come last, together.
fn fitItems(self: *GridRows) !void {
    var widest: u32 = 0;
    for (self.items) |item| {
        const track = self.tracks[item.row];
        if (item.rows > 1 or track.max == .fr) {
            widest = @max(widest, item.rows);
            continue;
        }
        const base = &self.bases[item.row];
        const limit = &self.limits[item.row];
        if (track.min != .px) {
            const needs = item.needs(track);
            base.* = @max(base.*, if (track.max == .px and item.capped) @min(needs, track.max.px) else needs);
        }
        switch (track.max) {
            .px => {},
            .fr => unreachable,
            .fit_content => |px| limit.* = @max(if (limit.* == inf) 0 else limit.*, @min(item.height, px)),
            else => limit.* = @max(if (limit.* == inf) 0 else limit.*, item.height),
        }
        limit.* = @max(limit.*, base.*);
    }
    if (widest == 0) {
        return;
    }

    const more = try self.arena.alloc(f64, self.tracks.len);
    const takes = try self.arena.alloc(bool, self.tracks.len);
    var span: u32 = 1;
    while (self.nextSpan(span)) |next| : (span = next) {
        try self.fitSpan(next, more, takes);
    }
    try self.fitSpan(null, more, takes);
}

fn nextSpan(self: *const GridRows, span: u32) ?u32 {
    var next: ?u32 = null;
    for (self.items) |item| {
        if (item.rows > span and self.isFlexible(item) == false) {
            next = @min(next orelse item.rows, item.rows);
        }
    }
    return next;
}

// Whether the item is one of those fitSpan sizes: null for the ones on an fr
// row
fn isOf(self: *const GridRows, item: Item, span: ?u32) bool {
    return self.isFlexible(item) == (span == null) and item.rows == span orelse item.rows;
}

fn isFlexible(self: *const GridRows, item: Item) bool {
    for (self.tracks[item.row..][0..item.rows]) |track| {
        if (track.max == .fr) return true;
    }
    return false;
}

fn fitSpan(self: *GridRows, of: ?u32, more: []f64, takes: []bool) !void {
    const flexible = of == null;
    // The least heights, then what they grow to
    for ([_]bool{ false, true }) |is_limit| {
        if (flexible and is_limit) {
            break;
        }
        @memset(more, 0);
        for (self.items) |item| {
            if (self.isOf(item, of) == false) {
                continue;
            }
            const span = item.rows;
            const tracks = self.tracks[item.row..][0..span];
            const bases = self.bases[item.row..][0..span];
            const limits = self.limits[item.row..][0..span];
            const grown = try self.arena.alloc(f64, span);
            var needed = item.height;
            if (is_limit == false) {
                // An auto row only asks for the least
                var most: f64 = self.gaps(span);
                for (tracks) |track| {
                    if (track.min == .auto) needed = item.least;
                    most += if (track.max == .px) track.max.px else inf;
                }
                if (item.capped) {
                    needed = @min(needed, most);
                }
            }
            var missing = needed - self.gaps(span);
            for (tracks, bases, limits, grown, takes[0..span]) |track, base, limit, *size, *taker| {
                size.* = if (is_limit and limit != inf) limit else base;
                missing -= size.*;
                taker.* = if (flexible)
                    track.max == .fr and track.min != .px
                else if (is_limit)
                    track.max != .px
                else
                    track.min != .px;
            }
            if (missing <= 0 or std.mem.findScalar(bool, takes[0..span], true) == null) {
                continue;
            }
            const before = try self.arena.dupe(f64, grown);
            if (flexible) {
                shareByFactor(tracks, grown, takes[0..span], missing);
            } else if (is_limit) {
                // Those no item has sized yet take it all
                var unsized = false;
                for (limits, takes[0..span]) |limit, taker| {
                    unsized = unsized or (taker and limit == inf);
                }
                if (unsized) {
                    for (limits, takes[0..span]) |limit, *taker| {
                        taker.* = taker.* and limit == inf;
                    }
                }
                // What a fit-content() one can't take goes to the others
                const most = try self.arena.alloc(f64, span);
                for (tracks, most) |track, *m| {
                    m.* = if (track.max == .fit_content) track.max.fit_content else inf;
                }
                _ = share(grown, most, takes[0..span], missing);
            } else {
                const left = share(grown, limits, takes[0..span], missing);
                if (left > 1e-6) {
                    // Past their limits: those whose largest height is their
                    // content's, if there are
                    var by_content = false;
                    for (tracks, takes[0..span]) |track, taker| {
                        by_content = by_content or (taker and track.max != .px);
                    }
                    for (tracks, takes[0..span]) |track, *taker| {
                        taker.* = taker.* and (by_content == false or track.max != .px);
                    }
                    shareEvenly(grown, takes[0..span], left);
                }
            }
            for (more[item.row..][0..span], grown, before) |*m, size, was| {
                m.* = @max(m.*, size - was);
            }
        }
        for (self.tracks, self.bases, self.limits, more, 0..) |track, *base, *limit, m, i| {
            if (is_limit == false) {
                base.* += m;
                if (limit.* < base.*) {
                    limit.* = base.*;
                }
            } else if (track.max != .px and track.max != .fr and self.isSpanned(of, i)) {
                limit.* = @max(base.*, if (limit.* == inf) base.* + m else limit.* + m);
                if (track.max == .fit_content) {
                    limit.* = @max(base.*, @min(limit.*, track.max.fit_content));
                }
            }
        }
    }
}

fn isSpanned(self: *const GridRows, of: ?u32, row: usize) bool {
    for (self.items) |item| {
        if (row >= item.row and row < item.row + item.rows and self.isOf(item, of)) {
            return true;
        }
    }
    return false;
}

// Shares `free` evenly between the sizes, each no further than its limit:
// what's left. `takes`: which ones, null for all.
fn share(values: []f64, limits: []const f64, takes: ?[]const bool, free: f64) f64 {
    var left = free;
    while (left > 1e-6) {
        var growing: f64 = 0;
        for (values, limits, 0..) |value, limit, i| {
            if (value < limit and (takes == null or takes.?[i])) growing += 1;
        }
        if (growing == 0) {
            break;
        }
        const part = left / growing;
        for (values, limits, 0..) |*value, limit, i| {
            if (value.* < limit and (takes == null or takes.?[i])) {
                const more = @min(part, limit - value.*);
                // Not by adding: a rounding error would leave it growing
                value.* = if (more < part) limit else value.* + more;
                left -= more;
            }
        }
    }
    return left;
}

fn shareEvenly(values: []f64, takes: []const bool, free: f64) void {
    var count: f64 = 0;
    for (takes) |taker| {
        if (taker) count += 1;
    }
    for (values, takes) |*value, taker| {
        if (taker) value.* += free / count;
    }
}

fn shareByFactor(tracks: []const Track, values: []f64, takes: []const bool, free: f64) void {
    var factors: f64 = 0;
    for (tracks, takes) |track, taker| {
        if (taker) factors += track.max.fr;
    }
    if (factors == 0) {
        return shareEvenly(values, takes, free);
    }
    for (tracks, values, takes) |track, *value, taker| {
        if (taker) value.* += free * track.max.fr / factors;
    }
}

// What 1fr is for each fr row to hold its items
fn fractionForItems(self: *const GridRows, result: []const f64) f64 {
    var fraction: f64 = 0;
    for (self.tracks, self.bases) |track, base| {
        if (track.max == .fr) {
            fraction = @max(fraction, base / @max(1, track.max.fr));
        }
    }
    for (self.items) |item| {
        if (self.isFlexible(item)) {
            const end = item.row + item.rows;
            fraction = @max(fraction, self.fractionIn(item.row, result[item.row..end], self.bases[item.row..end], item.height - self.gaps(item.rows)));
        }
    }
    return fraction;
}

// What 1fr is when the rows from `first` on fill `room`: one whose least
// height is more than its share keeps that
fn fractionIn(self: *const GridRows, first: usize, heights: []const f64, bases: []const f64, room: f64) f64 {
    const tracks = self.tracks[first..][0..heights.len];
    var fraction: f64 = 0;
    while (true) {
        // Only grows from one turn to the next, so it ends
        var left = room;
        var factors: f64 = 0;
        for (tracks, heights, bases) |track, height, base| {
            if (track.max != .fr) {
                left -= height;
            } else if (base > fraction * track.max.fr and fraction != 0 or track.max.fr == 0) {
                left -= base;
            } else {
                factors += track.max.fr;
            }
        }
        const next = @max(0, left) / @max(1, factors);
        if (fraction != 0 and next >= fraction) {
            return fraction;
        }
        if (next == 0) {
            return 0;
        }
        fraction = next;
    }
}

const testing = @import("../testing.zig");

fn expectRows(expected: []const f64, tracks: []const Track, items: []const Item, space: ?f64) !void {
    const rows: GridRows = try .init(testing.arena_allocator, tracks, items, 0);
    const got = try rows.sizes(space, false);
    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |e, g| {
        try testing.expectEqual(true, @abs(e - g) < 1e-6);
    }
}

test "GridRows: content, lengths and fractions" {
    defer testing.reset();
    const auto: Track = .{};
    const fr: Track = .{ .max = .{ .fr = 1 } };
    const px: Track = .{ .min = .{ .px = 30 }, .max = .{ .px = 30 } };
    const items = [_]Item{ .{ .row = 0, .rows = 1, .height = 20, .least = 20 }, .{ .row = 1, .rows = 1, .height = 50, .least = 50 } };
    try expectRows(&.{ 20, 50 }, &.{ auto, auto }, &items, 300);
    try expectRows(&.{ 30, 50 }, &.{ px, auto }, &items, null);
    try expectRows(&.{ 20, 250, 30 }, &.{ auto, fr, px }, &items, 300);
    // Without a height they're as tall as their items need
    try expectRows(&.{ 50, 50 }, &.{ fr, fr }, &items, null);
    // One taller than its share keeps its height
    try expectRows(&.{ 20, 50 }, &.{ fr, fr }, &items, 70);
}

test "GridRows: an item of several rows" {
    defer testing.reset();
    const auto: Track = .{};
    const px: Track = .{ .min = .{ .px = 30 }, .max = .{ .px = 30 } };
    const items = [_]Item{ .{ .row = 0, .rows = 1, .height = 20, .least = 20 }, .{ .row = 0, .rows = 2, .height = 90, .least = 90 } };
    // All to the row without an item of its own, none to a length
    try expectRows(&.{ 20, 70 }, &.{ auto, auto }, &items, null);
    try expectRows(&.{ 30, 60 }, &.{ px, auto }, &items, null);
    try expectRows(&.{ 30, 30 }, &.{ px, px }, &items, null);
}
