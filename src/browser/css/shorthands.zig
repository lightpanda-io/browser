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
const Allocator = std.mem.Allocator;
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

// background-position is itself a shorthand of its two axes
const background_longhands = [_]Id{
    .@"background-color",    .@"background-image", .@"background-position-x", .@"background-position-y",
    .@"background-position", .@"background-size",  .@"background-repeat",     .@"background-attachment",
    .@"background-origin",   .@"background-clip",
};

const table = [_]Shorthand{
    .{ .name = .font, .longhands = &font_longhands },
    .{ .name = .flex, .longhands = &.{ .@"flex-grow", .@"flex-shrink", .@"flex-basis" } },
    .{ .name = .@"flex-flow", .longhands = &.{ .@"flex-direction", .@"flex-wrap" } },
    .{ .name = .gap, .longhands = &.{ .@"row-gap", .@"column-gap" } },
    .{ .name = .@"padding-inline", .longhands = &.{ .@"padding-inline-start", .@"padding-inline-end" } },
    .{ .name = .@"padding-block", .longhands = &.{ .@"padding-block-start", .@"padding-block-end" } },
    .{ .name = .@"margin-inline", .longhands = &.{ .@"margin-inline-start", .@"margin-inline-end" } },
    .{ .name = .@"margin-block", .longhands = &.{ .@"margin-block-start", .@"margin-block-end" } },
    .{ .name = .border, .longhands = &border_longhands },
    .{ .name = .@"border-top", .longhands = &.{ .@"border-top-width", .@"border-top-style", .@"border-top-color" } },
    .{ .name = .@"border-right", .longhands = &.{ .@"border-right-width", .@"border-right-style", .@"border-right-color" } },
    .{ .name = .@"border-bottom", .longhands = &.{ .@"border-bottom-width", .@"border-bottom-style", .@"border-bottom-color" } },
    .{ .name = .@"border-left", .longhands = &.{ .@"border-left-width", .@"border-left-style", .@"border-left-color" } },
    .{ .name = .outline, .longhands = &.{ .@"outline-width", .@"outline-style", .@"outline-color" } },
    .{ .name = .background, .longhands = &background_longhands },
    .{ .name = .@"background-position", .longhands = &.{ .@"background-position-x", .@"background-position-y" } },
    .{ .name = .@"list-style", .longhands = &.{ .@"list-style-position", .@"list-style-image", .@"list-style-type" } },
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
    if (isLayered(shorthand)) {
        return validLayers(shorthand, value);
    }
    const first = (find(shorthand) orelse return true).longhands[0];
    return longhand(shorthand, first, value) != null;
}

/// Whether shorthand takes comma-separated layers: the value of
/// each longhand is one per layer, from layeredLonghand.
pub fn isLayered(shorthand: Id) bool {
    return shorthand == .background or shorthand == .@"background-position";
}

/// The value shorthand `shorthand`, declared as `value` with no var() left in
/// it, gives its longhand `id`; null when `value` is invalid. Not for a
/// layered one.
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
        .@"padding-inline", .@"padding-block", .@"margin-inline", .@"margin-block" => sidePair(shorthand, id, trimmed),
        .@"list-style" => listStyle(id, trimmed),
        .border, .@"border-top", .@"border-right", .@"border-bottom", .@"border-left" => border(id, trimmed, &border_styles),
        .outline => border(id, trimmed, &outline_styles),
        .background, .@"background-position" => unreachable,
        else => null,
    };
}

/// longhand for a layered shorthand: its layers' values, joined by commas,
/// in `allocator` (never a slice of `value`).
pub fn layeredLonghand(allocator: Allocator, shorthand: Id, id: Id, value: []const u8) Allocator.Error!?[]const u8 {
    const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
    if (grammar.isCssWideKeyword(trimmed)) {
        return try allocator.dupe(u8, trimmed);
    }
    // A color before the last layer voids them all: check every one first
    if (validLayers(shorthand, trimmed) == false) {
        return null;
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    var it: grammar.Components = .init(trimmed);
    var first = true;
    while (nextLayer(shorthand, &it)) |parsed| {
        if (id == .@"background-color") {
            // Only the last layer has one
            if (parsed.final) {
                return try allocator.dupe(u8, parsed.layer.color orelse initial(id));
            }
            continue;
        }
        if (first == false) {
            out.writer.writeAll(", ") catch return error.OutOfMemory;
        }
        first = false;
        parsed.layer.write(id, &out.writer) catch return error.OutOfMemory;
        if (parsed.final) {
            break;
        }
    }
    return out.written();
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

const image_functions = [_][]const u8{ "url", "image", "image-set", "cross-fade", "element", "linear-gradient", "radial-gradient", "conic-gradient", "repeating-linear-gradient", "repeating-radial-gradient", "repeating-conic-gradient" };

// `<list-style-position> || <list-style-image> || <list-style-type>`, in any
// order. A none is whichever of the image and the type nothing else sets:
// `list-style: none` is both.
fn listStyle(id: Id, value: []const u8) ?[]const u8 {
    var position: ?[]const u8 = null;
    var image: ?[]const u8 = null;
    var kind: ?[]const u8 = null;
    var nones: u8 = 0;
    var it: grammar.Components = .init(value);
    while (it.next()) |c| {
        if (c.isKeyword(&.{"none"})) {
            nones += 1;
        } else if (position == null and c.isKeyword(&.{ "inside", "outside" })) {
            position = c.text;
        } else if (image == null and (c.token == .url or c.isFunction(&image_functions))) {
            image = c.text;
        } else if (kind == null and (c.token == .string or c.isFunction(&.{"symbols"}) or (c.token == .ident and c.token.ident.len == c.text.len and grammar.isCssWideKeyword(c.text) == false and c.isKeyword(&.{ "inside", "outside" }) == false))) {
            kind = c.text;
        } else {
            return null;
        }
    }
    if (position == null and image == null and kind == null and nones == 0) {
        return null;
    }
    if (nones > 0) {
        // Each none is one the image or the type left unset; one fills both
        const unset = @as(u8, @intFromBool(image == null)) + @intFromBool(kind == null);
        if (nones > unset) {
            return null;
        }
        image = image orelse "none";
        kind = kind orelse "none";
    }
    return switch (id) {
        .@"list-style-position" => position,
        .@"list-style-image" => image,
        .@"list-style-type" => kind,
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
    if (grammar.accepts(.@"row-gap", row.text, .standards) == false or grammar.accepts(.@"column-gap", column.text, .standards) == false) {
        return null;
    }
    return switch (id) {
        .@"row-gap" => row.text,
        .@"column-gap" => column.text,
        else => null,
    };
}

// `<start> <end>?`, the end the start when it's left out
fn sidePair(shorthand: Id, id: Id, value: []const u8) ?[]const u8 {
    const longhands = find(shorthand).?.longhands;
    var it: grammar.Components = .init(value);
    const start = it.next() orelse return null;
    const end = it.next() orelse start;
    if (it.next() != null) {
        return null;
    }
    if (grammar.accepts(longhands[0], start.text, .standards) == false or grammar.accepts(longhands[1], end.text, .standards) == false) {
        return null;
    }
    if (id == longhands[0]) return start.text;
    if (id == longhands[1]) return end.text;
    return null;
}

const line_styles = [_][]const u8{ "none", "dotted", "dashed", "solid", "double", "groove", "ridge", "inset", "outset" };
const border_styles = line_styles ++ [_][]const u8{"hidden"};
const outline_styles = line_styles ++ [_][]const u8{"auto"};

// Width, style and color in any order. Outlines allow auto instead of hidden.
fn border(id: Id, value: []const u8, styles: []const []const u8) ?[]const u8 {
    var width: ?[]const u8 = null;
    var style: ?[]const u8 = null;
    var line_color: ?[]const u8 = null;
    var it: grammar.Components = .init(value);
    while (it.next()) |c| {
        if (width == null and (c.isKeyword(&.{ "thin", "medium", "thick" }) or c.isLength(.non_negative))) {
            // `border: 0`, common: a length as Chrome serializes it
            width = if (c.number() != null) "0px" else c.text;
        } else if (style == null and c.isKeyword(styles)) {
            style = c.text;
        } else if (line_color == null and !grammar.isCssWideKeyword(c.text) and isColor(c.text)) {
            line_color = c.text;
        } else {
            return null;
        }
    }
    if (width == null and style == null and line_color == null) {
        return null;
    }
    return switch (id) {
        .@"border-top-width", .@"border-right-width", .@"border-bottom-width", .@"border-left-width", .@"outline-width" => width orelse "medium",
        .@"border-top-style", .@"border-right-style", .@"border-bottom-style", .@"border-left-style", .@"outline-style" => style orelse "none",
        .@"border-top-color", .@"border-right-color", .@"border-bottom-color", .@"border-left-color", .@"outline-color" => line_color orelse "currentcolor",
        // `border` resets border-image
        else => initial(id),
    };
}

// `<bg-layer>#, <final-bg-layer>`
fn validLayers(shorthand: Id, value: []const u8) bool {
    var it: grammar.Components = .init(value);
    while (nextLayer(shorthand, &it)) |parsed| {
        if (parsed.final) {
            return true;
        }
    }
    return false;
}

const Parsed = struct {
    layer: Layer,
    // no comma after it
    final: bool,
};

// The layer `it` is at, up to the comma after it; null when it's invalid or
// there's none.
fn nextLayer(shorthand: Id, it: *grammar.Components) ?Parsed {
    var layer: Layer = .{};
    var boxes: [2]Component = undefined;
    var box_count: usize = 0;
    var empty = true;
    const final = while (it.next()) |c| {
        if (c.token == .comma) {
            break false;
        }
        empty = false;
        if (isPositionPart(c)) {
            if (layer.position != null) {
                return null;
            }
            var parts: [4]Component = undefined;
            parts[0] = c;
            var len: usize = 1;
            while (true) {
                var peek = it.*;
                const part = peek.next() orelse break;
                if (isPositionPart(part) == false) {
                    break;
                }
                if (len == parts.len) {
                    return null;
                }
                parts[len] = part;
                len += 1;
                it.* = peek;
            }
            layer.position = Position.init(parts[0..len]) orelse return null;
            if (shorthand == .background) {
                var peek = it.*;
                if (peek.next()) |slash| {
                    if (slash.isDelim('/')) {
                        it.* = peek;
                        layer.size = Size.init(it) orelse return null;
                    }
                }
            }
            continue;
        }
        if (shorthand == .@"background-position") {
            return null;
        }
        if (c.isKeyword(&.{ "repeat-x", "repeat-y" }) or c.isKeyword(&repeat_styles)) {
            if (layer.repeat != null) {
                return null;
            }
            layer.repeat = .{ .first = c };
            if (c.isKeyword(&repeat_styles)) {
                var peek = it.*;
                if (peek.next()) |second| {
                    if (second.isKeyword(&repeat_styles)) {
                        layer.repeat.?.second = second;
                        it.* = peek;
                    }
                }
            }
            continue;
        }
        if (c.isKeyword(&.{ "scroll", "fixed", "local" })) {
            if (layer.attachment != null) return null;
            layer.attachment = c.text;
            continue;
        }
        if (c.isKeyword(&visual_boxes) or c.isKeyword(&clip_only_boxes)) {
            if (box_count == boxes.len) return null;
            boxes[box_count] = c;
            box_count += 1;
            continue;
        }
        if (c.token == .url or c.isKeyword(&.{"none"}) or (c.token == .function and isColor(c.text) == false)) {
            if (layer.image != null) return null;
            layer.image = c.text;
            continue;
        }
        if (layer.color == null and isColor(c.text)) {
            layer.color = c.text;
            continue;
        }
        return null;
    } else true;

    if (empty or (layer.color != null and final == false)) {
        return null;
    }
    switch (box_count) {
        0 => {},
        1 => {
            const box = boxes[0];
            if (box.isKeyword(&visual_boxes)) {
                layer.origin = box.text;
                layer.clip = box.text;
            } else {
                // `text` clips only; `border-area` draws from the border box
                if (box.isKeyword(&.{"border-area"})) {
                    layer.origin = "border-box";
                }
                layer.clip = box.text;
            }
        },
        else => {
            // A box only clip takes is the clip, in either order
            const swap = boxes[0].isKeyword(&clip_only_boxes);
            const origin = if (swap) boxes[1] else boxes[0];
            if (origin.isKeyword(&visual_boxes) == false) {
                return null;
            }
            layer.origin = origin.text;
            layer.clip = if (swap) boxes[0].text else boxes[1].text;
        },
    }
    return .{ .layer = layer, .final = final };
}

const repeat_styles = [_][]const u8{ "repeat", "space", "round", "no-repeat" };
const visual_boxes = [_][]const u8{ "border-box", "padding-box", "content-box" };
const clip_only_boxes = [_][]const u8{ "text", "border-area" };

const Layer = struct {
    image: ?[]const u8 = null,
    position: ?Position = null,
    size: ?Size = null,
    repeat: ?Repeat = null,
    attachment: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    clip: ?[]const u8 = null,
    color: ?[]const u8 = null,

    // Its value for `id`, as Chrome computes it where that's the same text
    fn write(self: *const Layer, id: Id, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const position = self.position orelse Position.initial;
        switch (id) {
            .@"background-image" => try w.writeAll(self.image orelse "none"),
            .@"background-position-x" => try position.x.write(w),
            .@"background-position-y" => try position.y.write(w),
            .@"background-position" => {
                try position.x.write(w);
                try w.writeByte(' ');
                try position.y.write(w);
            },
            .@"background-size" => if (self.size) |size| try size.write(w) else try w.writeAll("auto"),
            .@"background-repeat" => if (self.repeat) |repeat| try repeat.write(w) else try w.writeAll("repeat"),
            .@"background-attachment" => try w.writeAll(self.attachment orelse "scroll"),
            .@"background-origin" => try w.writeAll(self.origin orelse "padding-box"),
            .@"background-clip" => try w.writeAll(self.clip orelse "border-box"),
            else => unreachable,
        }
    }
};

fn isPositionPart(c: Component) bool {
    return Side.of(c) != null or c.isLengthPercentage(.any);
}

const Side = enum {
    left,
    right,
    top,
    bottom,
    center,

    fn of(c: Component) ?Side {
        inline for (.{ Side.left, Side.right, Side.top, Side.bottom, Side.center }) |side| {
            if (c.isKeyword(&.{@tagName(side)})) {
                return side;
            }
        }
        return null;
    }

    fn edge(self: Side, offset: ?Component) Edge {
        return .{
            .from = switch (self) {
                .left, .top => .start,
                .right, .bottom => .end,
                .center => .center,
            },
            .offset = offset,
        };
    }
};

// Where an axis's position is, from one of its edges
const Edge = struct {
    from: enum { start, center, end },
    offset: ?Component = null,

    fn write(self: Edge, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const offset = self.offset orelse return w.writeAll(switch (self.from) {
            .start => "0%",
            .center => "50%",
            .end => "100%",
        });
        if (self.from == .start) {
            return writeLength(offset, w);
        }
        if (isZero(offset)) {
            return w.writeAll("100%");
        }
        if (offset.token == .percentage) {
            const percent = std.fmt.parseFloat(f64, offset.text[0 .. offset.text.len - 1]) catch 0;
            return w.print("{d}%", .{100 - percent});
        }
        try w.writeAll("calc(100% - ");
        try writeLength(offset, w);
        try w.writeByte(')');
    }
};

// `<bg-position>`: 1 to 4 components
const Position = struct {
    x: Edge,
    y: Edge,

    const initial: Position = .{ .x = .{ .from = .start }, .y = .{ .from = .start } };

    fn init(parts: []const Component) ?Position {
        return switch (parts.len) {
            1 => one(parts[0]),
            2 => two(parts[0], parts[1]),
            else => withOffsets(parts),
        };
    }

    fn one(c: Component) Position {
        const center: Edge = .{ .from = .center };
        const side = Side.of(c) orelse return .{ .x = .{ .from = .start, .offset = c }, .y = center };
        return switch (side) {
            .top, .bottom => .{ .x = center, .y = side.edge(null) },
            else => .{ .x = side.edge(null), .y = center },
        };
    }

    // `[left | center | right | <lp>] [top | center | bottom | <lp>]`, or two
    // keywords the other way round
    fn two(a: Component, b: Component) ?Position {
        var first = a;
        var second = b;
        const side_a = Side.of(a);
        const side_b = Side.of(b);
        if (side_a == .top or side_a == .bottom or side_b == .left or side_b == .right) {
            if (side_a == null or side_b == null) {
                return null;
            }
            first = b;
            second = a;
        }
        const x = Side.of(first);
        const y = Side.of(second);
        if (x == .top or x == .bottom or y == .left or y == .right) {
            return null;
        }
        return .{
            .x = if (x) |side| side.edge(null) else .{ .from = .start, .offset = first },
            .y = if (y) |side| side.edge(null) else .{ .from = .start, .offset = second },
        };
    }

    // Two keywords, at least one with an offset: `right 5px top`
    fn withOffsets(parts: []const Component) ?Position {
        var x: ?Edge = null;
        var y: ?Edge = null;
        var centered = false;
        var i: usize = 0;
        for (0..2) |_| {
            if (i == parts.len) {
                return null;
            }
            const side = Side.of(parts[i]) orelse return null;
            i += 1;
            var offset: ?Component = null;
            if (i < parts.len and Side.of(parts[i]) == null) {
                if (side == .center) {
                    return null;
                }
                offset = parts[i];
                i += 1;
            }
            const edge = side.edge(offset);
            switch (side) {
                .left, .right => {
                    if (x != null) return null;
                    x = edge;
                },
                .top, .bottom => {
                    if (y != null) return null;
                    y = edge;
                },
                .center => {
                    if (centered) return null;
                    centered = true;
                },
            }
        }
        if (i != parts.len) {
            return null;
        }
        return .{ .x = x orelse .{ .from = .center }, .y = y orelse .{ .from = .center } };
    }
};

/// Writes a `<bg-position>` (1 to 4 components)
pub fn writePosition(parts: []const Component, w: *std.Io.Writer) std.Io.Writer.Error!bool {
    if (parts.len == 0 or parts.len > 4) {
        return false;
    }
    for (parts) |part| {
        if (isPositionPart(part) == false) {
            return false;
        }
    }
    const position = Position.init(parts) orelse return false;
    try position.x.write(w);
    try w.writeByte(' ');
    try position.y.write(w);
    return true;
}

// `<bg-size>`: after the position's `/`
const Size = struct {
    first: Component,
    second: ?Component = null,

    fn init(it: *grammar.Components) ?Size {
        const first = it.next() orelse return null;
        if (first.isKeyword(&.{ "cover", "contain" })) {
            return .{ .first = first };
        }
        if (isSizeLength(first) == false) {
            return null;
        }
        var peek = it.*;
        if (peek.next()) |second| {
            if (isSizeLength(second)) {
                it.* = peek;
                return .{ .first = first, .second = second };
            }
        }
        return .{ .first = first };
    }

    fn isSizeLength(c: Component) bool {
        return c.isKeyword(&.{"auto"}) or c.isLengthPercentage(.non_negative);
    }

    // `auto auto` is `auto`, and `10px` is `10px auto`
    fn write(self: Size, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.first.isKeyword(&.{ "cover", "contain" })) {
            return w.writeAll(self.first.text);
        }
        const first_auto = self.first.isKeyword(&.{"auto"});
        const second_auto = if (self.second) |second| second.isKeyword(&.{"auto"}) else true;
        if (first_auto and second_auto) {
            return w.writeAll("auto");
        }
        try writeLength(self.first, w);
        try w.writeByte(' ');
        if (self.second) |second| {
            try writeLength(second, w);
        } else {
            try w.writeAll("auto");
        }
    }
};

// `repeat-x | repeat-y | <repeat-style>{1,2}`
const Repeat = struct {
    first: Component,
    second: ?Component = null,

    // As Chrome serializes it: `repeat no-repeat` is `repeat-x`
    fn write(self: Repeat, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const second = self.second orelse return w.writeAll(self.first.text);
        if (std.ascii.eqlIgnoreCase(self.first.text, second.text)) {
            return w.writeAll(self.first.text);
        }
        if (self.first.isKeyword(&.{"repeat"}) and second.isKeyword(&.{"no-repeat"})) {
            return w.writeAll("repeat-x");
        }
        if (self.first.isKeyword(&.{"no-repeat"}) and second.isKeyword(&.{"repeat"})) {
            return w.writeAll("repeat-y");
        }
        try w.print("{s} {s}", .{ self.first.text, second.text });
    }
};

fn isZero(c: Component) bool {
    return switch (c.token) {
        .number => |n| n.value == 0,
        .dimension => |d| d.value == 0,
        .percentage => |p| p.unit_value == 0,
        else => false,
    };
}

// A unitless 0 (the only number a length takes) as the length it is
fn writeLength(c: Component, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (c.token == .number) {
        return w.writeAll("0px");
    }
    try w.writeAll(c.text);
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

test "shorthands: outline sets the ring without changing its offset" {
    try testing.expectEqualSlices(Id, &.{.outline}, covering(.@"outline-style"));
    try testing.expect(!overrides(.outline, .@"outline-offset"));
    try expectLonghand("solid", .outline, .@"outline-style", "red 5px solid");
    try expectLonghand("0px", .outline, .@"outline-width", "0 auto");
    try expectLonghand("auto", .outline, .@"outline-style", "auto");
    try expectLonghand("currentcolor", .outline, .@"outline-color", "dashed");
    try expectLonghand(null, .outline, .@"outline-style", "hidden");
    try expectLonghand(null, .outline, .@"outline-style", "solid auto");
    try expectLonghand("inherit", .outline, .@"outline-color", "inherit");
    try expectLonghand(null, .outline, .@"outline-style", "5px solid inherit");
    try expectLonghand(null, .border, .@"border-top-style", "initial solid");
    try expectLonghand(null, .outline, .@"outline-width", "-1px solid");
    try expectLonghand("hidden", .border, .@"border-top-style", "hidden");
    try expectLonghand(null, .border, .@"border-top-style", "auto");
}

fn expectLayered(expected: ?[]const u8, shorthand: Id, id: Id, value: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const actual = try layeredLonghand(arena.allocator(), shorthand, id, value);
    if (expected) |e| {
        try testing.expectEqualStrings(e, actual orelse return error.TestExpectedValue);
    } else {
        try testing.expect(actual == null);
    }
    try testing.expectEqual(expected != null, accepts(shorthand, value));
}

// Each value as Chrome 157 computes it
test "shorthands: background" {
    try expectLayered("#00ff00", .background, .@"background-color", "#00ff00");
    try expectLayered("none", .background, .@"background-image", "#00ff00");
    try expectLayered("linear-gradient(red, blue)", .background, .@"background-image", "linear-gradient(red, blue)");
    try expectLayered("rgba(0, 0, 0, 0)", .background, .@"background-color", "linear-gradient(red, blue)");

    const v = "url(x.png) no-repeat center / cover red";
    try expectLayered("red", .background, .@"background-color", v);
    try expectLayered("url(x.png)", .background, .@"background-image", v);
    try expectLayered("50%", .background, .@"background-position-x", v);
    try expectLayered("50% 50%", .background, .@"background-position", v);
    try expectLayered("cover", .background, .@"background-size", v);
    try expectLayered("no-repeat", .background, .@"background-repeat", v);
    try expectLayered("scroll", .background, .@"background-attachment", v);
    try expectLayered("padding-box", .background, .@"background-origin", v);
    try expectLayered("border-box", .background, .@"background-clip", v);

    const layers = "url(a.png) 10px 20px repeat-x fixed padding-box content-box, linear-gradient(red, blue) blue";
    try expectLayered("blue", .background, .@"background-color", layers);
    try expectLayered("url(a.png), linear-gradient(red, blue)", .background, .@"background-image", layers);
    try expectLayered("10px, 0%", .background, .@"background-position-x", layers);
    try expectLayered("20px, 0%", .background, .@"background-position-y", layers);
    try expectLayered("repeat-x, repeat", .background, .@"background-repeat", layers);
    try expectLayered("fixed, scroll", .background, .@"background-attachment", layers);
    try expectLayered("content-box, border-box", .background, .@"background-clip", layers);
    try expectLayered("inherit", .background, .@"background-image", "inherit");
    try expectLayered("rgb(1 2 3 / 50%)", .background, .@"background-color", "rgb(1 2 3 / 50%) no-repeat");
    try expectLayered("paint(foo)", .background, .@"background-image", "paint(foo)");
    try expectLayered("light-dark(red, blue)", .background, .@"background-color", "light-dark(red, blue)");
}

test "shorthands: background boxes, size, repeat" {
    try expectLayered("border-box", .background, .@"background-origin", "border-box");
    try expectLayered("padding-box", .background, .@"background-origin", "text");
    try expectLayered("text", .background, .@"background-clip", "text");
    try expectLayered("content-box", .background, .@"background-origin", "text content-box");
    try expectLayered("text", .background, .@"background-clip", "text content-box");
    try expectLayered("border-box", .background, .@"background-origin", "border-area");

    try expectLayered("10px 20px", .background, .@"background-size", "left top / 10px 20px");
    try expectLayered("10px auto", .background, .@"background-size", "center / 10px");
    try expectLayered("auto", .background, .@"background-size", "center / auto auto");
    try expectLayered("0px auto", .background, .@"background-size", "center / 0");
    try expectLayered("auto 10px", .background, .@"background-size", "center / auto 10px");

    try expectLayered("space round", .background, .@"background-repeat", "space round");
    try expectLayered("repeat-x", .background, .@"background-repeat", "repeat no-repeat");
    try expectLayered("repeat-y", .background, .@"background-repeat", "no-repeat repeat");
    try expectLayered("space", .background, .@"background-repeat", "space space");
}

test "shorthands: background positions" {
    try expectLayered("50%", .background, .@"background-position-x", "top");
    try expectLayered("0%", .background, .@"background-position-y", "top");
    try expectLayered("10px 50%", .background, .@"background-position", "10px");
    try expectLayered("0px 0px", .background, .@"background-position", "0 0");
    try expectLayered("10px 0%", .background, .@"background-position", "10px top");
    try expectLayered("100% 10%", .background, .@"background-position", "right 10%");
    try expectLayered("100% 100%", .background, .@"background-position", "bottom right");
    try expectLayered("calc(100% - 5px) 3px", .background, .@"background-position", "right 5px top 3px");
    try expectLayered("10px 50%", .background, .@"background-position", "center left 10px");
    try expectLayered("10px 50%", .background, .@"background-position", "left 10px center");
    try expectLayered("87.5% 0%", .background, .@"background-position", "right 12.5% top");
    try expectLayered("100% 100%", .background, .@"background-position", "right 0 bottom 0");

    try expectLayered("calc(100% - 5px), 50%", .@"background-position", .@"background-position-x", "right 5px bottom, center");
    try expectLayered("100%, 50%", .@"background-position", .@"background-position-y", "right 5px bottom, center");
    try expectLayered(null, .@"background-position", .@"background-position-x", "red");
}

test "shorthands: background invalid" {
    const invalid = [_][]const u8{
        "top 10px",    "red blue",               "url(a.png) url(b.png)", "red, url(a.png)",                  "/ 10px",
        "nope",        "10px 20px 30px",         "left top left",         "none none",                        "url(a.png) / 10px",
        "10px / -5px", "center / cover contain", "repeat-x repeat",       "rgb(1,2,3) url(a.png) rgb(1,2,3)", "",
        "url(a.png),", "text border-area",
    };
    for (invalid) |value| {
        expectLayered(null, .background, .@"background-image", value) catch |err| {
            std.debug.print("valid: {s}\n", .{value});
            return err;
        };
    }
}

test "shorthands: background covering" {
    try testing.expectEqualSlices(Id, &.{.background}, covering(.@"background-color"));
    try testing.expectEqualSlices(Id, &.{ .background, .@"background-position" }, covering(.@"background-position-x"));
    try testing.expectEqualSlices(Id, &.{.background}, covering(.@"background-position"));
    try testing.expect(overrides(.background, .@"background-position"));
    try testing.expect(overrides(.@"background-position", .background) == false);
}
