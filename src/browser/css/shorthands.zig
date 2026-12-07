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

//! The shorthands a declaration block keeps as written (unlike the box and
//! axis ones, which it stores as their longhands), and the value each gives a
//! longhand, for getComputedStyle (css/Cascade.zig). Values are as written:
//! `bold` stays `bold`, as a sheet's own `font-weight: bold` does.

const std = @import("std");

const color = @import("../color.zig");
const grammar = @import("grammar.zig");
const properties = @import("properties.zig");

const Id = properties.Id;
const Component = grammar.Component;

const Shorthand = struct {
    name: Id,
    longhands: []const Id,
};

const font_longhands = [_]Id{
    .@"font-style",            .@"font-variant-caps",       .@"font-weight",             .@"font-stretch",
    .@"font-size",             .@"line-height",             .@"font-family",             .@"font-variant-ligatures",
    .@"font-variant-numeric",  .@"font-variant-east-asian", .@"font-variant-alternates", .@"font-variant-position",
    .@"font-variant-emoji",    .@"font-optical-sizing",     .@"font-size-adjust",        .@"font-kerning",
    .@"font-feature-settings", .@"font-variation-settings",
};

const border_longhands = [_]Id{
    .@"border-top-width",    .@"border-right-width", .@"border-bottom-width", .@"border-left-width",
    .@"border-top-style",    .@"border-right-style", .@"border-bottom-style", .@"border-left-style",
    .@"border-top-color",    .@"border-right-color", .@"border-bottom-color", .@"border-left-color",
    .@"border-image-source", .@"border-image-slice", .@"border-image-width",  .@"border-image-outset",
    .@"border-image-repeat",
};

const table = [_]Shorthand{
    .{ .name = .font, .longhands = &font_longhands },
    .{ .name = .flex, .longhands = &.{ .@"flex-grow", .@"flex-shrink", .@"flex-basis" } },
    .{ .name = .@"flex-flow", .longhands = &.{ .@"flex-direction", .@"flex-wrap" } },
    .{ .name = .gap, .longhands = &.{ .@"row-gap", .@"column-gap" } },
    .{ .name = .border, .longhands = &border_longhands },
    .{ .name = .@"border-top", .longhands = &.{ .@"border-top-width", .@"border-top-style", .@"border-top-color" } },
    .{ .name = .@"border-right", .longhands = &.{ .@"border-right-width", .@"border-right-style", .@"border-right-color" } },
    .{ .name = .@"border-bottom", .longhands = &.{ .@"border-bottom-width", .@"border-bottom-style", .@"border-bottom-color" } },
    .{ .name = .@"border-left", .longhands = &.{ .@"border-left-width", .@"border-left-style", .@"border-left-color" } },
};

pub const max_covering = 2;

const Covering = struct {
    ids: [max_covering]Id = undefined,
    len: u8 = 0,
};

const coverings: [properties.known_count]Covering = blk: {
    @setEvalBranchQuota(100_000);
    var all: [properties.known_count]Covering = @splat(.{});
    for (table) |shorthand| {
        for (shorthand.longhands) |id| {
            const c = &all[@backingInt(id)];
            c.ids[c.len] = shorthand.name;
            c.len += 1;
        }
    }
    break :blk all;
};

/// The shorthands in `table` that set `id`.
pub fn covering(id: Id) []const Id {
    const index = @backingInt(id);
    if (index >= properties.known_count) {
        return &.{};
    }
    const c = &coverings[index];
    return c.ids[0..c.len];
}

/// Whether `id` is a shorthand of the table.
pub fn isShorthand(id: Id) bool {
    return find(id) != null;
}

fn find(id: Id) ?*const Shorthand {
    for (&table) |*shorthand| {
        if (shorthand.name == id) {
            return shorthand;
        }
    }
    return null;
}

/// Whether `shorthand` sets everything `other` does: one of its longhands, or
/// a shorthand of the table whose longhands are all its own (`border` over
/// `border-top`).
pub fn overrides(shorthand: Id, other: Id) bool {
    const own = (find(shorthand) orelse return false).longhands;
    if (std.mem.findScalar(Id, own, other) != null) {
        return true;
    }
    const covered = find(other) orelse return false;
    if (covered.name == shorthand) {
        return false;
    }
    for (covered.longhands) |id| {
        if (std.mem.findScalar(Id, own, id) == null) {
            return false;
        }
    }
    return true;
}

/// Whether `value`, with no var() in it, is valid for shorthand `shorthand`.
pub fn accepts(shorthand: Id, value: []const u8) bool {
    const first = (find(shorthand) orelse return true).longhands[0];
    return longhand(shorthand, first, value) != null;
}

/// The value shorthand `shorthand`, declared as `value` with no var() left in
/// it, gives its longhand `id`; null when `value` is invalid.
pub fn longhand(shorthand: Id, id: Id, value: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
    if (grammar.isCssWideKeyword(trimmed)) {
        return trimmed;
    }
    return switch (shorthand) {
        .font => font(id, trimmed),
        .flex => flex(id, trimmed),
        .@"flex-flow" => flexFlow(id, trimmed),
        .gap => gap(id, trimmed),
        .border, .@"border-top", .@"border-right", .@"border-bottom", .@"border-left" => border(id, trimmed),
        else => null,
    };
}

fn initial(id: Id) []const u8 {
    return properties.propertyOf(id).?.initial.?;
}

const font_styles = [_][]const u8{ "italic", "oblique" };
const font_weights = [_][]const u8{ "bold", "bolder", "lighter" };
const font_stretches = [_][]const u8{ "ultra-condensed", "extra-condensed", "condensed", "semi-condensed", "semi-expanded", "expanded", "extra-expanded", "ultra-expanded" };
const font_sizes = [_][]const u8{ "xx-small", "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large", "larger", "smaller", "math" };
const system_fonts = [_][]const u8{ "caption", "icon", "menu", "message-box", "small-caption", "status-bar" };

// `[<font-style> || <font-variant-css2> || <font-weight> || <font-stretch-css3>]?
// <font-size> [/ <line-height>]? <font-family>`, or a system font.
fn font(id: Id, value: []const u8) ?[]const u8 {
    var style: ?[]const u8 = null;
    var variant: ?[]const u8 = null;
    var weight: ?[]const u8 = null;
    var stretch: ?[]const u8 = null;

    var it: grammar.Components = .init(value);
    var c = it.next() orelse return null;
    if (c.isKeyword(&system_fonts)) {
        // What a system font sets isn't known: as if it set nothing
        return if (it.next() == null) initial(id) else null;
    }

    var prefixes: u8 = 0;
    const size = while (true) : (c = it.next() orelse return null) {
        prefixes += 1;
        if (prefixes > 5) {
            return null;
        }
        if (c.isKeyword(&.{"normal"})) {
            continue;
        }
        if (c.isKeyword(&font_styles)) {
            if (style != null) return null;
            style = c.text;
            if (c.isKeyword(&.{"oblique"})) {
                // an optional angle
                var peek = it;
                if (peek.next()) |angle| {
                    if (angle.isAngle()) {
                        it = peek;
                        style = value[c.start .. angle.start + angle.text.len];
                    }
                }
            }
            continue;
        }
        if (c.isKeyword(&.{"small-caps"})) {
            if (variant != null) return null;
            variant = c.text;
            continue;
        }
        if (c.isKeyword(&font_weights) or isFontWeightNumber(c) or isFontWeightMath(c, it)) {
            if (weight != null) return null;
            weight = c.text;
            continue;
        }
        if (c.isKeyword(&font_stretches)) {
            if (stretch != null) return null;
            stretch = c.text;
            continue;
        }
        if (c.isKeyword(&font_sizes) or c.isLengthPercentage(.non_negative)) {
            break c.text;
        }
        return null;
    };

    var family_start = it.next() orelse return null;
    var line_height: ?[]const u8 = null;
    if (family_start.isDelim('/')) {
        const lh = it.next() orelse return null;
        if (lh.isKeyword(&.{"normal"}) == false and lh.isLengthPercentage(.non_negative) == false and (lh.number() orelse -1) < 0) {
            return null;
        }
        line_height = lh.text;
        family_start = it.next() orelse return null;
    }
    if (family_start.token == .comma or family_start.isDelim('/')) {
        return null;
    }
    const family = std.mem.trimEnd(u8, value[family_start.start..], &std.ascii.whitespace);

    return switch (id) {
        .@"font-style" => style,
        .@"font-variant-caps" => variant,
        .@"font-weight" => weight,
        .@"font-stretch" => stretch,
        .@"font-size" => size,
        .@"line-height" => line_height,
        .@"font-family" => family,
        else => null,
    } orelse initial(id);
}

fn isFontWeightNumber(c: Component) bool {
    const n = c.number() orelse return false;
    return n >= 1 and n <= 1000;
}

// A calc() before the size is the weight: it's the size when a family follows
fn isFontWeightMath(c: Component, rest: grammar.Components) bool {
    if (c.isMath() == false) {
        return false;
    }
    var peek = rest;
    const next = peek.next() orelse return false;
    return next.isKeyword(&font_sizes) or next.isLengthPercentage(.non_negative);
}

// `none | auto | <flex-grow> <flex-shrink>? || <flex-basis>`
fn flex(id: Id, value: []const u8) ?[]const u8 {
    var grow: ?[]const u8 = null;
    var shrink: ?[]const u8 = null;
    var basis: ?[]const u8 = null;

    if (grammar.single(value)) |c| {
        if (c.isKeyword(&.{"none"})) {
            return switch (id) {
                .@"flex-grow", .@"flex-shrink" => "0",
                else => "auto",
            };
        }
        if (c.isKeyword(&.{"auto"})) {
            return switch (id) {
                .@"flex-grow", .@"flex-shrink" => "1",
                else => "auto",
            };
        }
    }

    var it: grammar.Components = .init(value);
    var previous_was_grow = false;
    while (it.next()) |c| {
        const was_grow = previous_was_grow;
        previous_was_grow = false;
        // A calc() with no unit is a factor, its sign unknown
        if (c.number() orelse if (c.isNumberMath()) @as(f32, 1) else null) |n| {
            if (n < 0) {
                return null;
            }
            if (grow == null) {
                grow = c.text;
                previous_was_grow = true;
                continue;
            }
            if (shrink == null and was_grow) {
                shrink = c.text;
                continue;
            }
            // `flex: 1 1 0`: only a zero is a length without its unit
            if (basis == null and n == 0) {
                basis = "0px";
                continue;
            }
            return null;
        }
        if (basis != null or c.isKeyword(&.{"none"}) or grammar.isFlexBasis(c) == false) {
            return null;
        }
        basis = c.text;
    }
    if (grow == null and basis == null) {
        return null;
    }

    return switch (id) {
        .@"flex-grow" => grow orelse "1",
        .@"flex-shrink" => shrink orelse "1",
        .@"flex-basis" => basis orelse "0%",
        else => null,
    };
}

// `<flex-direction> || <flex-wrap>`
fn flexFlow(id: Id, value: []const u8) ?[]const u8 {
    var direction: ?[]const u8 = null;
    var wrap: ?[]const u8 = null;
    var it: grammar.Components = .init(value);
    while (it.next()) |c| {
        if (direction == null and c.isKeyword(&grammar.flex_directions)) {
            direction = c.text;
        } else if (wrap == null and c.isKeyword(&grammar.flex_wraps)) {
            wrap = c.text;
        } else {
            return null;
        }
    }
    if (direction == null and wrap == null) {
        return null;
    }
    return switch (id) {
        .@"flex-direction" => direction,
        .@"flex-wrap" => wrap,
        else => null,
    } orelse initial(id);
}

// `<row-gap> <column-gap>?`
fn gap(id: Id, value: []const u8) ?[]const u8 {
    var it: grammar.Components = .init(value);
    const row = it.next() orelse return null;
    const column = it.next() orelse row;
    if (it.next() != null) {
        return null;
    }
    if (grammar.accepts(.@"row-gap", row.text) == false or grammar.accepts(.@"column-gap", column.text) == false) {
        return null;
    }
    return switch (id) {
        .@"row-gap" => row.text,
        .@"column-gap" => column.text,
        else => null,
    };
}

const line_styles = [_][]const u8{ "none", "hidden", "dotted", "dashed", "solid", "double", "groove", "ridge", "inset", "outset" };

// `<line-width> || <line-style> || <color>`, for one side or all four
fn border(id: Id, value: []const u8) ?[]const u8 {
    var width: ?[]const u8 = null;
    var style: ?[]const u8 = null;
    var line_color: ?[]const u8 = null;
    var it: grammar.Components = .init(value);
    while (it.next()) |c| {
        if (width == null and (c.isKeyword(&.{ "thin", "medium", "thick" }) or c.isLength(.non_negative))) {
            // `border: 0`, common: a length as Chrome serializes it
            width = if (c.number() != null) "0px" else c.text;
        } else if (style == null and c.isKeyword(&line_styles)) {
            style = c.text;
        } else if (line_color == null and isColor(c.text)) {
            line_color = c.text;
        } else {
            return null;
        }
    }
    if (width == null and style == null and line_color == null) {
        return null;
    }
    return switch (id) {
        .@"border-top-width", .@"border-right-width", .@"border-bottom-width", .@"border-left-width" => width orelse "medium",
        .@"border-top-style", .@"border-right-style", .@"border-bottom-style", .@"border-left-style" => style orelse "none",
        .@"border-top-color", .@"border-right-color", .@"border-bottom-color", .@"border-left-color" => line_color orelse "currentcolor",
        // `border` resets border-image
        else => initial(id),
    };
}

fn isColor(text: []const u8) bool {
    var buf: [1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    // Out of room: a color too long to check, taken as one
    const parsed = color.parse(fba.allocator(), text) catch return true;
    return parsed != .invalid;
}

const testing = std.testing;

fn expectLonghand(expected: ?[]const u8, shorthand: Id, id: Id, value: []const u8) !void {
    const actual = longhand(shorthand, id, value);
    if (expected) |e| {
        try testing.expectEqualStrings(e, actual orelse return error.TestExpectedValue);
    } else {
        try testing.expect(actual == null);
    }
}

test "shorthands: overrides" {
    try testing.expect(overrides(.font, .@"font-style"));
    try testing.expect(overrides(.border, .@"border-top"));
    try testing.expect(overrides(.border, .@"border-top-color"));
    try testing.expect(overrides(.@"border-top", .border) == false);
    try testing.expect(overrides(.@"border-top", .@"border-left-color") == false);
    try testing.expect(overrides(.font, .font) == false);
    try testing.expect(overrides(.cursor, .@"font-style") == false);
}

test "shorthands: covering" {
    try testing.expectEqualSlices(Id, &.{.font}, covering(.@"font-family"));
    try testing.expectEqualSlices(Id, &.{ .border, .@"border-top" }, covering(.@"border-top-color"));
    try testing.expectEqualSlices(Id, &.{}, covering(.cursor));
}

test "shorthands: font" {
    const v = "italic small-caps 700 condensed 12px/30px Georgia, \"Times New Roman\", serif";
    try expectLonghand("italic", .font, .@"font-style", v);
    try expectLonghand("small-caps", .font, .@"font-variant-caps", v);
    try expectLonghand("700", .font, .@"font-weight", v);
    try expectLonghand("condensed", .font, .@"font-stretch", v);
    try expectLonghand("12px", .font, .@"font-size", v);
    try expectLonghand("30px", .font, .@"line-height", v);
    try expectLonghand("Georgia, \"Times New Roman\", serif", .font, .@"font-family", v);

    try expectLonghand("normal", .font, .@"font-style", "12px serif");
    try expectLonghand("400", .font, .@"font-weight", "normal 12px serif");
    try expectLonghand("auto", .font, .@"font-kerning", "12px serif");
    try expectLonghand("oblique 10deg", .font, .@"font-style", "oblique 10deg small x");
    try expectLonghand("small", .font, .@"font-size", "small serif");
    try expectLonghand("inherit", .font, .@"font-family", "inherit");

    try expectLonghand(null, .font, .@"font-family", "12px");
    try expectLonghand(null, .font, .@"font-family", "serif");
    try expectLonghand(null, .font, .@"font-family", "bold bold 12px serif");
    try expectLonghand(null, .font, .@"font-family", "12px/ serif");
    try expectLonghand("calc(700)", .font, .@"font-weight", "calc(700) 12px serif");
    try expectLonghand("serif", .font, .@"font-family", "calc(700) 12px serif");
    try expectLonghand("calc(12px)", .font, .@"font-size", "calc(12px) serif");
}

test "shorthands: flex" {
    try expectLonghand("1", .flex, .@"flex-grow", "1");
    try expectLonghand("1", .flex, .@"flex-shrink", "1");
    try expectLonghand("0%", .flex, .@"flex-basis", "1");
    try expectLonghand("3", .flex, .@"flex-shrink", "2 3");
    try expectLonghand("10px", .flex, .@"flex-basis", "10px 2");
    try expectLonghand("2", .flex, .@"flex-grow", "10px 2");
    try expectLonghand("0px", .flex, .@"flex-basis", "1 1 0");
    try expectLonghand("0", .flex, .@"flex-grow", "none");
    try expectLonghand("auto", .flex, .@"flex-basis", "auto");
    try expectLonghand(null, .flex, .@"flex-grow", "-1");
    try expectLonghand(null, .flex, .@"flex-grow", "1 10px 2");
    try expectLonghand(null, .flex, .@"flex-grow", "1 2 3");
    try expectLonghand("calc(2)", .flex, .@"flex-grow", "calc(2) calc(3)");
    try expectLonghand("calc(3)", .flex, .@"flex-shrink", "calc(2) calc(3)");
    try expectLonghand("0%", .flex, .@"flex-basis", "calc(2) calc(3)");
    try expectLonghand("calc(10px + 1px)", .flex, .@"flex-basis", "calc(10px + 1px)");
}

test "shorthands: flex-flow, gap, border" {
    try expectLonghand("wrap", .@"flex-flow", .@"flex-wrap", "column wrap");
    try expectLonghand("row", .@"flex-flow", .@"flex-direction", "wrap");
    try expectLonghand(null, .@"flex-flow", .@"flex-direction", "row column");

    try expectLonghand("5px", .gap, .@"column-gap", "5px");
    try expectLonghand("2%", .gap, .@"column-gap", "5px 2%");
    try expectLonghand(null, .gap, .@"row-gap", "-5px");

    try expectLonghand("2px", .border, .@"border-left-width", "solid 2px rgb(1, 2, 3)");
    try expectLonghand("rgb(1, 2, 3)", .@"border-top", .@"border-top-color", "solid 2px rgb(1, 2, 3)");
    try expectLonghand("none", .border, .@"border-top-style", "red");
    try expectLonghand("medium", .border, .@"border-top-width", "red");
    try expectLonghand("none", .border, .@"border-image-source", "red");
    try expectLonghand(null, .border, .@"border-top-style", "solid solid");
    try expectLonghand("0px", .border, .@"border-top-width", "0");
    try expectLonghand("env(safe-area-inset-top)", .gap, .@"row-gap", "env(safe-area-inset-top)");
    try expectLonghand(null, .border, .@"border-top-style", "nope");
}
