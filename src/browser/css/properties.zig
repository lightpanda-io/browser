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

//! Every CSS property `CSS.supports()` and `el.style` recognize, with whether it
//! inherits and the computed value of `initial` as Chrome serializes it.
//!
//! The table is generated from Chrome, with no script in this repo. To update
//! it, query Chrome again for each field:
//!
//! - names and `initial`: Chrome 151. The names are what CSS.supports()
//!   accepts. `initial` is getComputedStyle() under a display:none ancestor,
//!   so values are computed rather than resolved against layout. Shorthands
//!   have no initial value; an empty one is a longhand Chrome reports as "".
//! - `inherited`: Blink's css_properties.json5.
//! - `computed`: Chrome 156. It is false for the longhands that
//!   CSS.getComputedStyleForNode leaves out (aliases, -epub-*, ...).
//!
//! Aliases (word-wrap, -webkit-transform, ...) carry their target's
//! `inherited` and `initial`.

const std = @import("std");
const lp = @import("lightpanda");

const Allocator = std.mem.Allocator;

pub const Property = struct {
    inherited: bool = false,
    initial: ?[]const u8 = null,
    computed: bool = true,
};

pub fn isKnown(name: []const u8) bool {
    return properties.has(name);
}

/// A property as a declaration stores it: a known property's index in the
/// table, then the custom properties (`--name`) of a page, numbered by its
/// `CustomNames`.
pub const Id = blk: {
    @setEvalBranchQuota(1_000_000);
    const keys = properties.keys();
    var names: [keys.len][:0]const u8 = undefined;
    for (keys, &names) |key, *name| {
        name.* = key[0..key.len :0];
    }
    break :blk @Enum(u16, .nonexhaustive, &names, &std.simd.iota(u16, keys.len));
};

pub const known_count = properties.keys().len;

/// The names a style object lists, sorted: marginTop for margin-top.
pub const attribute_names: []const []const u8 = blk: {
    @setEvalBranchQuota(1_000_000);
    const keys = properties.keys();
    var names: [keys.len][]const u8 = undefined;
    for (keys, &names) |key, *name| {
        name.* = camelCase(key);
    }
    std.mem.sort([]const u8, &names, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    const final = names;
    break :blk &final;
};

fn camelCase(comptime name: []const u8) []const u8 {
    comptime {
        var result: []const u8 = "";
        var parts = std.mem.tokenizeScalar(u8, name, '-');
        while (parts.next()) |part| {
            const first = if (result.len == 0) part[0] else std.ascii.toUpper(part[0]);
            result = result ++ .{first} ++ part[1..];
        }
        return result;
    }
}

/// The id of a known property, null for any other name.
pub fn idOf(name: []const u8) ?Id {
    const index = properties.getIndex(name) orelse return null;
    return @fromBackingInt(@intCast(index));
}

/// The name of a known property, null for a custom one.
pub fn knownName(id: Id) ?[]const u8 {
    const index = @backingInt(id);
    if (index >= known_count) {
        return null;
    }
    return properties.keys()[index];
}

/// The table entry of a known property, null for a custom one.
pub fn propertyOf(id: Id) ?Property {
    const index = @backingInt(id);
    if (index >= known_count) {
        return null;
    }
    return properties.values()[index];
}

pub const AxisShorthand = struct {
    name: Id,
    x: Id,
    y: Id,
};

// The `<x> [<y>]` shorthands whose longhands the style cascade tracks. Both the
// CSSOM object and the cascade store these expanded: setting one sets both
// longhands, reading or serializing it recombines them.
pub const axis_shorthands = [_]AxisShorthand{
    .{ .name = .overflow, .x = .@"overflow-x", .y = .@"overflow-y" },
    .{ .name = .@"overscroll-behavior", .x = .@"overscroll-behavior-x", .y = .@"overscroll-behavior-y" },
    .{ .name = .@"place-items", .x = .@"align-items", .y = .@"justify-items" },
    .{ .name = .@"place-self", .x = .@"align-self", .y = .@"justify-self" },
};

/// The axis shorthand `id` is, if it is one.
pub fn axisShorthand(id: Id) ?AxisShorthand {
    for (axis_shorthands) |shorthand| {
        if (shorthand.name == id) {
            return shorthand;
        }
    }
    return null;
}

/// The margin and padding properties, which name the same four sides two ways:
/// by where they are, and by the text's direction.
pub const SideGroup = struct {
    kind: enum { margin, padding },
    logical: bool,

    /// Whether the two can set the same side under different names.
    pub fn aliases(self: SideGroup, other: SideGroup) bool {
        return self.kind == other.kind and self.logical != other.logical;
    }
};

pub fn sideGroup(id: Id) ?SideGroup {
    return switch (id) {
        .margin, .@"margin-top", .@"margin-right", .@"margin-bottom", .@"margin-left" => .{ .kind = .margin, .logical = false },
        .padding, .@"padding-top", .@"padding-right", .@"padding-bottom", .@"padding-left" => .{ .kind = .padding, .logical = false },
        .@"margin-inline", .@"margin-inline-start", .@"margin-inline-end" => .{ .kind = .margin, .logical = true },
        .@"margin-block", .@"margin-block-start", .@"margin-block-end" => .{ .kind = .margin, .logical = true },
        .@"padding-inline", .@"padding-inline-start", .@"padding-inline-end" => .{ .kind = .padding, .logical = true },
        .@"padding-block", .@"padding-block-start", .@"padding-block-end" => .{ .kind = .padding, .logical = true },
        else => null,
    };
}

/// What a border property sets, a bit per side and kind (width, style,
/// color); null for any other property but `all`. border-image isn't in it.
pub fn borderParts(id: Id) ?u12 {
    const top: u12 = 0b0001_0001_0001;
    const right = top << 1;
    const bottom = top << 2;
    const left = top << 3;
    const width: u12 = 0b0000_0000_1111;
    const style = width << 4;
    const color = width << 8;
    return switch (id) {
        .border, .all => width | style | color,
        .@"border-width" => width,
        .@"border-style" => style,
        .@"border-color" => color,
        .@"border-block" => top | bottom,
        .@"border-block-width" => (top | bottom) & width,
        .@"border-block-style" => (top | bottom) & style,
        .@"border-block-color" => (top | bottom) & color,
        .@"border-inline" => left | right,
        .@"border-inline-width" => (left | right) & width,
        .@"border-inline-style" => (left | right) & style,
        .@"border-inline-color" => (left | right) & color,
        .@"border-top", .@"border-block-start" => top,
        .@"border-top-width", .@"border-block-start-width" => top & width,
        .@"border-top-style", .@"border-block-start-style" => top & style,
        .@"border-top-color", .@"border-block-start-color" => top & color,
        .@"border-right", .@"border-inline-end" => right,
        .@"border-right-width", .@"border-inline-end-width" => right & width,
        .@"border-right-style", .@"border-inline-end-style" => right & style,
        .@"border-right-color", .@"border-inline-end-color" => right & color,
        .@"border-bottom", .@"border-block-end" => bottom,
        .@"border-bottom-width", .@"border-block-end-width" => bottom & width,
        .@"border-bottom-style", .@"border-block-end-style" => bottom & style,
        .@"border-bottom-color", .@"border-block-end-color" => bottom & color,
        .@"border-left", .@"border-inline-start" => left,
        .@"border-left-width", .@"border-inline-start-width" => left & width,
        .@"border-left-style", .@"border-inline-start-style" => left & style,
        .@"border-left-color", .@"border-inline-start-color" => left & color,
        else => null,
    };
}

/// The other name of a size: in a horizontal writing mode, inline-size is
/// width and block-size height.
pub fn sizeAlias(id: Id) ?Id {
    return switch (id) {
        .width => .@"inline-size",
        .@"inline-size" => .width,
        .height => .@"block-size",
        .@"block-size" => .height,
        .@"min-width" => .@"min-inline-size",
        .@"min-inline-size" => .@"min-width",
        .@"max-width" => .@"max-inline-size",
        .@"max-inline-size" => .@"max-width",
        .@"min-height" => .@"min-block-size",
        .@"min-block-size" => .@"min-height",
        .@"max-height" => .@"max-block-size",
        .@"max-block-size" => .@"max-height",
        else => null,
    };
}

/// Whether `all` resets it here: those the UA gives controls. The others
/// don't see it.
pub fn resetByAll(id: Id) bool {
    if (id == .@"box-sizing" or (id != .all and borderParts(id) != null)) {
        return true;
    }
    const group = sideGroup(id) orelse return false;
    return group.kind == .padding;
}

pub const AxisLonghand = struct {
    shorthand: AxisShorthand,
    is_x: bool,

    /// The longhand on the other axis.
    pub fn partner(self: AxisLonghand) Id {
        return if (self.is_x) self.shorthand.y else self.shorthand.x;
    }
};

/// The axis shorthand `id` is a longhand of, if it is one.
pub fn axisLonghand(id: Id) ?AxisLonghand {
    for (axis_shorthands) |shorthand| {
        if (shorthand.x == id) {
            return .{ .shorthand = shorthand, .is_x = true };
        }
        if (shorthand.y == id) {
            return .{ .shorthand = shorthand, .is_x = false };
        }
    }
    return null;
}

/// A four-side shorthand such as `margin`: its longhands in top, right,
/// bottom, left order.
pub const BoxShorthand = struct {
    name: Id,
    sides: [4]Id,
};

pub const box_shorthands = [_]BoxShorthand{
    .{ .name = .margin, .sides = .{ .@"margin-top", .@"margin-right", .@"margin-bottom", .@"margin-left" } },
    .{ .name = .padding, .sides = .{ .@"padding-top", .@"padding-right", .@"padding-bottom", .@"padding-left" } },
    .{ .name = .inset, .sides = .{ .top, .right, .bottom, .left } },
    .{ .name = .@"border-width", .sides = .{ .@"border-top-width", .@"border-right-width", .@"border-bottom-width", .@"border-left-width" } },
    .{ .name = .@"border-style", .sides = .{ .@"border-top-style", .@"border-right-style", .@"border-bottom-style", .@"border-left-style" } },
    .{ .name = .@"border-color", .sides = .{ .@"border-top-color", .@"border-right-color", .@"border-bottom-color", .@"border-left-color" } },
};

/// The four-side shorthand `id` is, if it is one.
pub fn boxShorthand(id: Id) ?BoxShorthand {
    for (box_shorthands) |shorthand| {
        if (shorthand.name == id) {
            return shorthand;
        }
    }
    return null;
}

/// The index in `box_shorthands` of the shorthand `id` is a side of.
pub fn boxLonghandIndex(id: Id) ?usize {
    for (box_shorthands, 0..) |shorthand, i| {
        if (std.mem.findScalar(Id, &shorthand.sides, id) != null) {
            return i;
        }
    }
    return null;
}

/// The custom property names (`--name`) declared on a page.
pub const CustomNames = struct {
    _full_logged: bool = false,
    _names: std.StringArrayHashMapUnmanaged(void) = .empty,

    const capacity = std.math.maxInt(u16) + 1 - known_count;

    pub fn intern(self: *CustomNames, allocator: Allocator, name: []const u8) !?Id {
        if (self.lookup(name)) |id| {
            return id;
        }

        const count = self._names.count();
        if (count == capacity) {
            if (self._full_logged == false) {
                self._full_logged = true;
                lp.log.warn(.browser, "too many custom properties", .{ .name = name, .count = count });
            }
            return null;
        }

        try self._names.putNoClobber(allocator, try allocator.dupe(u8, name), {});
        return @fromBackingInt(@intCast(known_count + count));
    }

    /// The id of `name`, null when the page never declared it.
    pub fn lookup(self: *const CustomNames, name: []const u8) ?Id {
        const index = self._names.getIndex(name) orelse return null;
        return @fromBackingInt(@intCast(known_count + index));
    }

    pub fn nameOf(self: *const CustomNames, id: Id) []const u8 {
        return self._names.keys()[@backingInt(id) - known_count];
    }
};

pub fn internValue(value: []const u8) ?[]const u8 {
    const index = common_values.getIndex(value) orelse return null;
    return common_values.keys()[index];
}

// 100 most frequent declaration values, as our CSSOM stores them, across 13
// populate stylesheets/sites (Bootstrap, Bulma, Materialize, Semantic UI,
// Tailwind 2, a TinyMCE skin, GitHub, Wikipedia, BBC, Amazon, Le Monde,
// tailwindcss.com, Shopify).
const common_values = std.StaticStringMap(void).initComptime(.{
    .{ "#fff", {} },
    .{ "''", {} },
    .{ "-1px", {} },
    .{ "-2px", {} },
    .{ "0 0", {} },
    .{ "0", {} },
    .{ "0.125rem", {} },
    .{ "0.25rem", {} },
    .{ "0.2em", {} },
    .{ "0.375rem", {} },
    .{ "0.4rem", {} },
    .{ "0.5", {} },
    .{ "0.5em", {} },
    .{ "0.5rem", {} },
    .{ "0.75em", {} },
    .{ "0.75rem", {} },
    .{ "0px", {} },
    .{ "1", {} },
    .{ "1.25rem", {} },
    .{ "1.2rem", {} },
    .{ "1.5em", {} },
    .{ "1.5rem", {} },
    .{ "100%", {} },
    .{ "10px", {} },
    .{ "11px", {} },
    .{ "12px", {} },
    .{ "13px", {} },
    .{ "14px", {} },
    .{ "15px", {} },
    .{ "16px", {} },
    .{ "18px", {} },
    .{ "1em", {} },
    .{ "1px", {} },
    .{ "1rem", {} },
    .{ "2", {} },
    .{ "2.5rem", {} },
    .{ "20px", {} },
    .{ "24px", {} },
    .{ "2em", {} },
    .{ "2px", {} },
    .{ "2rem", {} },
    .{ "3", {} },
    .{ "30px", {} },
    .{ "32px", {} },
    .{ "3px", {} },
    .{ "3rem", {} },
    .{ "4", {} },
    .{ "400", {} },
    .{ "4px", {} },
    .{ "4rem", {} },
    .{ "50%", {} },
    .{ "500", {} },
    .{ "5px", {} },
    .{ "6px", {} },
    .{ "700", {} },
    .{ "8px", {} },
    .{ "9px", {} },
    .{ "\"\"", {} },
    .{ "absolute", {} },
    .{ "auto", {} },
    .{ "baseline", {} },
    .{ "block", {} },
    .{ "bold", {} },
    .{ "border-box", {} },
    .{ "both", {} },
    .{ "center", {} },
    .{ "column", {} },
    .{ "currentcolor", {} },
    .{ "default", {} },
    .{ "fixed", {} },
    .{ "flex", {} },
    .{ "flex-end", {} },
    .{ "flex-start", {} },
    .{ "grid", {} },
    .{ "hidden", {} },
    .{ "inherit", {} },
    .{ "inline-block", {} },
    .{ "inline-flex", {} },
    .{ "left", {} },
    .{ "middle", {} },
    .{ "none", {} },
    .{ "normal", {} },
    .{ "nowrap", {} },
    .{ "pointer", {} },
    .{ "relative", {} },
    .{ "rgb(0, 0, 0)", {} },
    .{ "rgb(245, 245, 245)", {} },
    .{ "rgb(255, 255, 255)", {} },
    .{ "rgba(0, 0, 0, 0)", {} },
    .{ "right", {} },
    .{ "row", {} },
    .{ "solid", {} },
    .{ "space-between", {} },
    .{ "stretch", {} },
    .{ "table", {} },
    .{ "top", {} },
    .{ "transparent", {} },
    .{ "underline", {} },
    .{ "uppercase", {} },
    .{ "visible", {} },
});

/// The longhands a computed style lists, as CSS.getComputedStyleForNode
/// returns them, sorted by name.
pub const computed_ids: []const Id = blk: {
    @setEvalBranchQuota(1_000_000);
    const values = properties.values();

    var count: usize = 0;
    for (values) |v| {
        if (v.initial != null and v.computed) count += 1;
    }

    var ids: [count]Id = undefined;
    var i: usize = 0;
    for (values, 0..) |v, index| {
        if (v.initial != null and v.computed) {
            ids[i] = @fromBackingInt(index);
            i += 1;
        }
    }
    std.mem.sort(Id, &ids, {}, struct {
        fn lessThan(_: void, a: Id, b: Id) bool {
            return std.mem.lessThan(u8, knownName(a).?, knownName(b).?);
        }
    }.lessThan);
    const final = ids;
    break :blk &final;
};

const P = Property;

const properties = std.StaticStringMap(Property).initComptime(.{
    .{ "-epub-caption-side", P{ .inherited = true, .initial = "top", .computed = false } },
    .{ "-epub-text-combine", P{ .inherited = true, .initial = "none", .computed = false } },
    .{ "-epub-text-emphasis", P{} },
    .{ "-epub-text-emphasis-color", P{ .inherited = true, .initial = "rgb(0, 0, 0)", .computed = false } },
    .{ "-epub-text-emphasis-style", P{ .inherited = true, .initial = "none", .computed = false } },
    .{ "-epub-text-orientation", P{ .inherited = true, .initial = "vertical-right", .computed = false } },
    .{ "-epub-text-transform", P{ .inherited = true, .initial = "none", .computed = false } },
    .{ "-epub-word-break", P{ .inherited = true, .initial = "normal", .computed = false } },
    .{ "-epub-writing-mode", P{ .inherited = true, .initial = "horizontal-tb", .computed = false } },
    .{ "-webkit-align-content", P{ .initial = "normal", .computed = false } },
    .{ "-webkit-align-items", P{ .initial = "normal", .computed = false } },
    .{ "-webkit-align-self", P{ .initial = "auto", .computed = false } },
    .{ "-webkit-animation", P{} },
    .{ "-webkit-animation-delay", P{ .initial = "0s", .computed = false } },
    .{ "-webkit-animation-direction", P{ .initial = "normal", .computed = false } },
    .{ "-webkit-animation-duration", P{ .initial = "0s", .computed = false } },
    .{ "-webkit-animation-fill-mode", P{ .initial = "none", .computed = false } },
    .{ "-webkit-animation-iteration-count", P{ .initial = "1", .computed = false } },
    .{ "-webkit-animation-name", P{ .initial = "none", .computed = false } },
    .{ "-webkit-animation-play-state", P{ .initial = "running", .computed = false } },
    .{ "-webkit-animation-timing-function", P{ .initial = "ease", .computed = false } },
    .{ "-webkit-app-region", P{ .initial = "none", .computed = false } },
    .{ "-webkit-appearance", P{ .initial = "none", .computed = false } },
    .{ "-webkit-backface-visibility", P{ .initial = "visible", .computed = false } },
    .{ "-webkit-background-clip", P{ .initial = "border-box", .computed = false } },
    .{ "-webkit-background-origin", P{ .initial = "padding-box", .computed = false } },
    .{ "-webkit-background-size", P{ .initial = "auto", .computed = false } },
    .{ "-webkit-border-after", P{} },
    .{ "-webkit-border-after-color", P{ .initial = "rgb(0, 0, 0)", .computed = false } },
    .{ "-webkit-border-after-style", P{ .initial = "none", .computed = false } },
    .{ "-webkit-border-after-width", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-border-before", P{} },
    .{ "-webkit-border-before-color", P{ .initial = "rgb(0, 0, 0)", .computed = false } },
    .{ "-webkit-border-before-style", P{ .initial = "none", .computed = false } },
    .{ "-webkit-border-before-width", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-border-bottom-left-radius", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-border-bottom-right-radius", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-border-end", P{} },
    .{ "-webkit-border-end-color", P{ .initial = "rgb(0, 0, 0)", .computed = false } },
    .{ "-webkit-border-end-style", P{ .initial = "none", .computed = false } },
    .{ "-webkit-border-end-width", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-border-horizontal-spacing", P{ .inherited = true, .initial = "0px" } },
    .{ "-webkit-border-image", P{ .initial = "none" } },
    .{ "-webkit-border-radius", P{} },
    .{ "-webkit-border-start", P{} },
    .{ "-webkit-border-start-color", P{ .initial = "rgb(0, 0, 0)", .computed = false } },
    .{ "-webkit-border-start-style", P{ .initial = "none", .computed = false } },
    .{ "-webkit-border-start-width", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-border-top-left-radius", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-border-top-right-radius", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-border-vertical-spacing", P{ .inherited = true, .initial = "0px" } },
    .{ "-webkit-box-align", P{ .initial = "stretch" } },
    .{ "-webkit-box-decoration-break", P{ .initial = "slice" } },
    .{ "-webkit-box-direction", P{ .initial = "normal" } },
    .{ "-webkit-box-flex", P{ .initial = "0" } },
    .{ "-webkit-box-ordinal-group", P{ .initial = "1" } },
    .{ "-webkit-box-orient", P{ .initial = "horizontal" } },
    .{ "-webkit-box-pack", P{ .initial = "start" } },
    .{ "-webkit-box-reflect", P{ .initial = "none" } },
    .{ "-webkit-box-shadow", P{ .initial = "none", .computed = false } },
    .{ "-webkit-box-sizing", P{ .initial = "content-box", .computed = false } },
    .{ "-webkit-clip-path", P{ .initial = "none", .computed = false } },
    .{ "-webkit-column-break-after", P{} },
    .{ "-webkit-column-break-before", P{} },
    .{ "-webkit-column-break-inside", P{} },
    .{ "-webkit-column-count", P{ .initial = "auto", .computed = false } },
    .{ "-webkit-column-gap", P{ .initial = "normal", .computed = false } },
    .{ "-webkit-column-rule", P{} },
    .{ "-webkit-column-rule-color", P{ .initial = "rgb(0, 0, 0)", .computed = false } },
    .{ "-webkit-column-rule-style", P{ .initial = "none", .computed = false } },
    .{ "-webkit-column-rule-width", P{ .initial = "3px", .computed = false } },
    .{ "-webkit-column-span", P{ .initial = "none", .computed = false } },
    .{ "-webkit-column-width", P{ .initial = "auto", .computed = false } },
    .{ "-webkit-columns", P{} },
    .{ "-webkit-filter", P{ .initial = "none", .computed = false } },
    .{ "-webkit-flex", P{} },
    .{ "-webkit-flex-basis", P{ .initial = "auto", .computed = false } },
    .{ "-webkit-flex-direction", P{ .initial = "row", .computed = false } },
    .{ "-webkit-flex-flow", P{} },
    .{ "-webkit-flex-grow", P{ .initial = "0", .computed = false } },
    .{ "-webkit-flex-shrink", P{ .initial = "1", .computed = false } },
    .{ "-webkit-flex-wrap", P{ .initial = "nowrap", .computed = false } },
    .{ "-webkit-font-feature-settings", P{ .inherited = true, .initial = "normal", .computed = false } },
    .{ "-webkit-font-smoothing", P{ .inherited = true, .initial = "auto" } },
    .{ "-webkit-hyphenate-character", P{ .inherited = true, .initial = "auto", .computed = false } },
    .{ "-webkit-justify-content", P{ .initial = "normal", .computed = false } },
    .{ "-webkit-line-break", P{ .initial = "auto" } },
    .{ "-webkit-line-clamp", P{ .initial = "none" } },
    .{ "-webkit-locale", P{ .inherited = true, .initial = "auto" } },
    .{ "-webkit-logical-height", P{ .initial = "auto", .computed = false } },
    .{ "-webkit-logical-width", P{ .initial = "auto", .computed = false } },
    .{ "-webkit-margin-after", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-margin-before", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-margin-end", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-margin-start", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-mask", P{} },
    .{ "-webkit-mask-box-image", P{ .initial = "none", .computed = false } },
    .{ "-webkit-mask-box-image-outset", P{ .initial = "0" } },
    .{ "-webkit-mask-box-image-repeat", P{ .initial = "stretch" } },
    .{ "-webkit-mask-box-image-slice", P{ .initial = "0 fill" } },
    .{ "-webkit-mask-box-image-source", P{ .initial = "none" } },
    .{ "-webkit-mask-box-image-width", P{ .initial = "auto" } },
    .{ "-webkit-mask-clip", P{ .initial = "border-box", .computed = false } },
    .{ "-webkit-mask-composite", P{ .initial = "add", .computed = false } },
    .{ "-webkit-mask-image", P{ .initial = "none", .computed = false } },
    .{ "-webkit-mask-origin", P{ .initial = "border-box", .computed = false } },
    .{ "-webkit-mask-position", P{ .initial = "0% 0%", .computed = false } },
    .{ "-webkit-mask-position-x", P{ .initial = "0%" } },
    .{ "-webkit-mask-position-y", P{ .initial = "0%" } },
    .{ "-webkit-mask-repeat", P{ .initial = "repeat", .computed = false } },
    .{ "-webkit-mask-size", P{ .initial = "auto", .computed = false } },
    .{ "-webkit-max-logical-height", P{ .initial = "none", .computed = false } },
    .{ "-webkit-max-logical-width", P{ .initial = "none", .computed = false } },
    .{ "-webkit-min-logical-height", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-min-logical-width", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-opacity", P{ .initial = "1", .computed = false } },
    .{ "-webkit-order", P{ .initial = "0", .computed = false } },
    .{ "-webkit-padding-after", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-padding-before", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-padding-end", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-padding-start", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-perspective", P{ .initial = "none", .computed = false } },
    .{ "-webkit-perspective-origin", P{ .initial = "50% 50%", .computed = false } },
    .{ "-webkit-perspective-origin-x", P{ .initial = "" } },
    .{ "-webkit-perspective-origin-y", P{ .initial = "" } },
    .{ "-webkit-print-color-adjust", P{ .inherited = true, .initial = "economy", .computed = false } },
    .{ "-webkit-rtl-ordering", P{ .inherited = true, .initial = "logical" } },
    .{ "-webkit-ruby-position", P{ .inherited = true, .initial = "before" } },
    .{ "-webkit-shape-image-threshold", P{ .initial = "0", .computed = false } },
    .{ "-webkit-shape-margin", P{ .initial = "0px", .computed = false } },
    .{ "-webkit-shape-outside", P{ .initial = "none", .computed = false } },
    .{ "-webkit-tap-highlight-color", P{ .inherited = true, .initial = "rgba(0, 0, 0, 0.18)" } },
    .{ "-webkit-text-combine", P{ .inherited = true, .initial = "none" } },
    .{ "-webkit-text-decorations-in-effect", P{ .inherited = true, .initial = "none" } },
    .{ "-webkit-text-emphasis", P{} },
    .{ "-webkit-text-emphasis-color", P{ .inherited = true, .initial = "rgb(0, 0, 0)", .computed = false } },
    .{ "-webkit-text-emphasis-position", P{ .inherited = true, .initial = "over", .computed = false } },
    .{ "-webkit-text-emphasis-style", P{ .inherited = true, .initial = "none", .computed = false } },
    .{ "-webkit-text-fill-color", P{ .inherited = true, .initial = "currentcolor" } },
    .{ "-webkit-text-orientation", P{ .inherited = true, .initial = "vertical-right" } },
    .{ "-webkit-text-security", P{ .inherited = true, .initial = "none" } },
    .{ "-webkit-text-size-adjust", P{ .inherited = true, .initial = "auto", .computed = false } },
    .{ "-webkit-text-stroke", P{} },
    .{ "-webkit-text-stroke-color", P{ .inherited = true, .initial = "rgb(0, 0, 0)" } },
    .{ "-webkit-text-stroke-width", P{ .inherited = true, .initial = "0px" } },
    .{ "-webkit-transform", P{ .initial = "none", .computed = false } },
    .{ "-webkit-transform-origin", P{ .initial = "50% 50%", .computed = false } },
    .{ "-webkit-transform-origin-x", P{ .initial = "" } },
    .{ "-webkit-transform-origin-y", P{ .initial = "" } },
    .{ "-webkit-transform-origin-z", P{ .initial = "" } },
    .{ "-webkit-transform-style", P{ .initial = "flat", .computed = false } },
    .{ "-webkit-transition", P{} },
    .{ "-webkit-transition-delay", P{ .initial = "0s", .computed = false } },
    .{ "-webkit-transition-duration", P{ .initial = "0s", .computed = false } },
    .{ "-webkit-transition-property", P{ .initial = "all", .computed = false } },
    .{ "-webkit-transition-timing-function", P{ .initial = "ease", .computed = false } },
    .{ "-webkit-user-drag", P{ .initial = "auto" } },
    .{ "-webkit-user-modify", P{ .inherited = true, .initial = "read-only" } },
    .{ "-webkit-user-select", P{ .inherited = true, .initial = "auto", .computed = false } },
    .{ "-webkit-writing-mode", P{ .inherited = true, .initial = "horizontal-tb" } },
    .{ "accent-color", P{ .inherited = true, .initial = "auto" } },
    .{ "align-content", P{ .initial = "normal" } },
    .{ "align-items", P{ .initial = "normal" } },
    .{ "align-self", P{ .initial = "auto" } },
    .{ "alignment-baseline", P{ .initial = "auto" } },
    .{ "all", P{ .initial = "" } },
    .{ "anchor-name", P{ .initial = "none" } },
    .{ "anchor-scope", P{ .initial = "none" } },
    .{ "animation", P{} },
    .{ "animation-composition", P{ .initial = "replace" } },
    .{ "animation-delay", P{ .initial = "0s" } },
    .{ "animation-direction", P{ .initial = "normal" } },
    .{ "animation-duration", P{ .initial = "0s" } },
    .{ "animation-fill-mode", P{ .initial = "none" } },
    .{ "animation-iteration-count", P{ .initial = "1" } },
    .{ "animation-name", P{ .initial = "none" } },
    .{ "animation-play-state", P{ .initial = "running" } },
    .{ "animation-range", P{} },
    .{ "animation-range-end", P{ .initial = "normal" } },
    .{ "animation-range-start", P{ .initial = "normal" } },
    .{ "animation-timeline", P{ .initial = "auto" } },
    .{ "animation-timing-function", P{ .initial = "ease" } },
    .{ "animation-trigger", P{ .initial = "none" } },
    .{ "app-region", P{ .initial = "none" } },
    .{ "appearance", P{ .initial = "none" } },
    .{ "aspect-ratio", P{ .initial = "auto" } },
    .{ "backdrop-filter", P{ .initial = "none" } },
    .{ "backface-visibility", P{ .initial = "visible" } },
    .{ "background", P{} },
    .{ "background-attachment", P{ .initial = "scroll" } },
    .{ "background-blend-mode", P{ .initial = "normal" } },
    .{ "background-clip", P{ .initial = "border-box" } },
    .{ "background-color", P{ .initial = "rgba(0, 0, 0, 0)" } },
    .{ "background-image", P{ .initial = "none" } },
    .{ "background-origin", P{ .initial = "padding-box" } },
    .{ "background-position", P{ .initial = "0% 0%", .computed = false } },
    .{ "background-position-x", P{ .initial = "0%" } },
    .{ "background-position-y", P{ .initial = "0%" } },
    .{ "background-repeat", P{ .initial = "repeat" } },
    .{ "background-size", P{ .initial = "auto" } },
    .{ "baseline-shift", P{ .initial = "0px" } },
    .{ "baseline-source", P{ .initial = "auto" } },
    .{ "block-size", P{ .initial = "auto" } },
    .{ "border", P{} },
    .{ "border-block", P{} },
    .{ "border-block-color", P{} },
    .{ "border-block-end", P{} },
    .{ "border-block-end-color", P{ .initial = "rgb(0, 0, 0)" } },
    .{ "border-block-end-style", P{ .initial = "none" } },
    .{ "border-block-end-width", P{ .initial = "0px" } },
    .{ "border-block-start", P{} },
    .{ "border-block-start-color", P{ .initial = "rgb(0, 0, 0)" } },
    .{ "border-block-start-style", P{ .initial = "none" } },
    .{ "border-block-start-width", P{ .initial = "0px" } },
    .{ "border-block-style", P{} },
    .{ "border-block-width", P{} },
    .{ "border-bottom", P{} },
    .{ "border-bottom-color", P{ .initial = "rgb(0, 0, 0)" } },
    .{ "border-bottom-left-radius", P{ .initial = "0px" } },
    .{ "border-bottom-right-radius", P{ .initial = "0px" } },
    .{ "border-bottom-style", P{ .initial = "none" } },
    .{ "border-bottom-width", P{ .initial = "0px" } },
    .{ "border-collapse", P{ .inherited = true, .initial = "separate" } },
    .{ "border-color", P{} },
    .{ "border-end-end-radius", P{ .initial = "0px" } },
    .{ "border-end-start-radius", P{ .initial = "0px" } },
    .{ "border-image", P{} },
    .{ "border-image-outset", P{ .initial = "0" } },
    .{ "border-image-repeat", P{ .initial = "stretch" } },
    .{ "border-image-slice", P{ .initial = "100%" } },
    .{ "border-image-source", P{ .initial = "none" } },
    .{ "border-image-width", P{ .initial = "1" } },
    .{ "border-inline", P{} },
    .{ "border-inline-color", P{} },
    .{ "border-inline-end", P{} },
    .{ "border-inline-end-color", P{ .initial = "rgb(0, 0, 0)" } },
    .{ "border-inline-end-style", P{ .initial = "none" } },
    .{ "border-inline-end-width", P{ .initial = "0px" } },
    .{ "border-inline-start", P{} },
    .{ "border-inline-start-color", P{ .initial = "rgb(0, 0, 0)" } },
    .{ "border-inline-start-style", P{ .initial = "none" } },
    .{ "border-inline-start-width", P{ .initial = "0px" } },
    .{ "border-inline-style", P{} },
    .{ "border-inline-width", P{} },
    .{ "border-left", P{} },
    .{ "border-left-color", P{ .initial = "rgb(0, 0, 0)" } },
    .{ "border-left-style", P{ .initial = "none" } },
    .{ "border-left-width", P{ .initial = "0px" } },
    .{ "border-radius", P{} },
    .{ "border-right", P{} },
    .{ "border-right-color", P{ .initial = "rgb(0, 0, 0)" } },
    .{ "border-right-style", P{ .initial = "none" } },
    .{ "border-right-width", P{ .initial = "0px" } },
    .{ "border-shape", P{ .initial = "none" } },
    .{ "border-spacing", P{} },
    .{ "border-start-end-radius", P{ .initial = "0px" } },
    .{ "border-start-start-radius", P{ .initial = "0px" } },
    .{ "border-style", P{} },
    .{ "border-top", P{} },
    .{ "border-top-color", P{ .initial = "rgb(0, 0, 0)" } },
    .{ "border-top-left-radius", P{ .initial = "0px" } },
    .{ "border-top-right-radius", P{ .initial = "0px" } },
    .{ "border-top-style", P{ .initial = "none" } },
    .{ "border-top-width", P{ .initial = "0px" } },
    .{ "border-width", P{} },
    .{ "bottom", P{ .initial = "auto" } },
    .{ "box-decoration-break", P{ .initial = "slice" } },
    .{ "box-shadow", P{ .initial = "none" } },
    .{ "box-sizing", P{ .initial = "content-box" } },
    .{ "break-after", P{ .initial = "auto" } },
    .{ "break-before", P{ .initial = "auto" } },
    .{ "break-inside", P{ .initial = "auto" } },
    .{ "buffered-rendering", P{ .initial = "auto" } },
    .{ "caption-side", P{ .inherited = true, .initial = "top" } },
    .{ "caret-animation", P{ .inherited = true, .initial = "auto" } },
    .{ "caret-color", P{ .inherited = true, .initial = "rgb(0, 0, 0)" } },
    .{ "caret-shape", P{ .inherited = true, .initial = "auto" } },
    .{ "clear", P{ .initial = "none" } },
    .{ "clip", P{ .initial = "auto" } },
    .{ "clip-path", P{ .initial = "none" } },
    .{ "clip-rule", P{ .inherited = true, .initial = "nonzero" } },
    .{ "color", P{ .inherited = true, .initial = "rgb(0, 0, 0)" } },
    .{ "color-interpolation", P{ .inherited = true, .initial = "srgb" } },
    .{ "color-interpolation-filters", P{ .inherited = true, .initial = "linearrgb" } },
    .{ "color-rendering", P{ .inherited = true, .initial = "auto" } },
    .{ "color-scheme", P{ .inherited = true, .initial = "normal" } },
    .{ "column-count", P{ .initial = "auto" } },
    .{ "column-fill", P{ .initial = "balance" } },
    .{ "column-gap", P{ .initial = "normal" } },
    .{ "column-height", P{ .initial = "auto" } },
    .{ "column-rule", P{} },
    .{ "column-rule-break", P{ .initial = "normal" } },
    .{ "column-rule-color", P{ .initial = "rgb(0, 0, 0)" } },
    .{ "column-rule-inset", P{} },
    .{ "column-rule-inset-cap", P{} },
    .{ "column-rule-inset-cap-end", P{ .initial = "0px" } },
    .{ "column-rule-inset-cap-start", P{ .initial = "0px" } },
    .{ "column-rule-inset-end", P{} },
    .{ "column-rule-inset-junction", P{} },
    .{ "column-rule-inset-junction-end", P{ .initial = "0px" } },
    .{ "column-rule-inset-junction-start", P{ .initial = "0px" } },
    .{ "column-rule-inset-start", P{} },
    .{ "column-rule-style", P{ .initial = "none" } },
    .{ "column-rule-visibility-items", P{ .initial = "normal" } },
    .{ "column-rule-width", P{ .initial = "3px" } },
    .{ "column-span", P{ .initial = "none" } },
    .{ "column-width", P{ .initial = "auto" } },
    .{ "column-wrap", P{ .initial = "auto" } },
    .{ "columns", P{} },
    .{ "contain", P{ .initial = "none" } },
    .{ "contain-intrinsic-block-size", P{ .initial = "none" } },
    .{ "contain-intrinsic-height", P{ .initial = "none" } },
    .{ "contain-intrinsic-inline-size", P{ .initial = "none" } },
    .{ "contain-intrinsic-size", P{ .initial = "none", .computed = false } },
    .{ "contain-intrinsic-width", P{ .initial = "none" } },
    .{ "container", P{} },
    .{ "container-name", P{ .initial = "none" } },
    .{ "container-type", P{ .initial = "normal" } },
    .{ "content", P{ .initial = "normal" } },
    .{ "content-visibility", P{ .initial = "visible" } },
    .{ "corner-block-end-shape", P{} },
    .{ "corner-block-start-shape", P{} },
    .{ "corner-bottom-left-shape", P{ .initial = "round" } },
    .{ "corner-bottom-right-shape", P{ .initial = "round" } },
    .{ "corner-bottom-shape", P{} },
    .{ "corner-end-end-shape", P{ .initial = "round" } },
    .{ "corner-end-start-shape", P{ .initial = "round" } },
    .{ "corner-inline-end-shape", P{} },
    .{ "corner-inline-start-shape", P{} },
    .{ "corner-left-shape", P{} },
    .{ "corner-right-shape", P{} },
    .{ "corner-shape", P{} },
    .{ "corner-start-end-shape", P{ .initial = "round" } },
    .{ "corner-start-start-shape", P{ .initial = "round" } },
    .{ "corner-top-left-shape", P{ .initial = "round" } },
    .{ "corner-top-right-shape", P{ .initial = "round" } },
    .{ "corner-top-shape", P{} },
    .{ "counter-increment", P{ .initial = "none" } },
    .{ "counter-reset", P{ .initial = "none" } },
    .{ "counter-set", P{ .initial = "none" } },
    .{ "cursor", P{ .inherited = true, .initial = "auto" } },
    .{ "cx", P{ .initial = "0px" } },
    .{ "cy", P{ .initial = "0px" } },
    .{ "d", P{ .initial = "none" } },
    .{ "direction", P{ .inherited = true, .initial = "ltr" } },
    .{ "display", P{ .initial = "inline" } },
    .{ "dominant-baseline", P{ .inherited = true, .initial = "auto" } },
    .{ "dynamic-range-limit", P{ .inherited = true, .initial = "no-limit" } },
    .{ "empty-cells", P{ .inherited = true, .initial = "show" } },
    .{ "field-sizing", P{ .initial = "fixed" } },
    .{ "fill", P{ .inherited = true, .initial = "rgb(0, 0, 0)" } },
    .{ "fill-opacity", P{ .inherited = true, .initial = "1" } },
    .{ "fill-rule", P{ .inherited = true, .initial = "nonzero" } },
    .{ "filter", P{ .initial = "none" } },
    .{ "flex", P{} },
    .{ "flex-basis", P{ .initial = "auto" } },
    .{ "flex-direction", P{ .initial = "row" } },
    .{ "flex-flow", P{} },
    .{ "flex-grow", P{ .initial = "0" } },
    .{ "flex-line-count", P{ .initial = "1" } },
    .{ "flex-shrink", P{ .initial = "1" } },
    .{ "flex-wrap", P{ .initial = "nowrap" } },
    .{ "float", P{ .initial = "none" } },
    .{ "flood-color", P{ .initial = "rgb(0, 0, 0)" } },
    .{ "flood-opacity", P{ .initial = "1" } },
    .{ "font", P{} },
    .{ "font-family", P{ .inherited = true, .initial = "\"Times New Roman\"" } },
    .{ "font-feature-settings", P{ .inherited = true, .initial = "normal" } },
    .{ "font-kerning", P{ .inherited = true, .initial = "auto" } },
    .{ "font-language-override", P{ .inherited = true, .initial = "normal" } },
    .{ "font-optical-sizing", P{ .inherited = true, .initial = "auto" } },
    .{ "font-palette", P{ .inherited = true, .initial = "normal" } },
    .{ "font-size", P{ .inherited = true, .initial = "16px" } },
    .{ "font-size-adjust", P{ .inherited = true, .initial = "none" } },
    .{ "font-stretch", P{ .inherited = true, .initial = "100%" } },
    .{ "font-style", P{ .inherited = true, .initial = "normal" } },
    .{ "font-synthesis", P{} },
    .{ "font-synthesis-small-caps", P{ .inherited = true, .initial = "auto" } },
    .{ "font-synthesis-style", P{ .inherited = true, .initial = "auto" } },
    .{ "font-synthesis-weight", P{ .inherited = true, .initial = "auto" } },
    .{ "font-variant", P{ .initial = "normal", .computed = false } },
    .{ "font-variant-alternates", P{ .inherited = true, .initial = "normal" } },
    .{ "font-variant-caps", P{ .inherited = true, .initial = "normal" } },
    .{ "font-variant-east-asian", P{ .inherited = true, .initial = "normal" } },
    .{ "font-variant-emoji", P{ .inherited = true, .initial = "normal" } },
    .{ "font-variant-ligatures", P{ .inherited = true, .initial = "normal" } },
    .{ "font-variant-numeric", P{ .inherited = true, .initial = "normal" } },
    .{ "font-variant-position", P{ .inherited = true, .initial = "normal" } },
    .{ "font-variation-settings", P{ .inherited = true, .initial = "normal" } },
    .{ "font-weight", P{ .inherited = true, .initial = "400" } },
    .{ "forced-color-adjust", P{ .inherited = true, .initial = "auto" } },
    .{ "gap", P{} },
    .{ "grid", P{} },
    .{ "grid-area", P{} },
    .{ "grid-auto-columns", P{ .initial = "auto" } },
    .{ "grid-auto-flow", P{ .initial = "row" } },
    .{ "grid-auto-rows", P{ .initial = "auto" } },
    .{ "grid-column", P{} },
    .{ "grid-column-end", P{ .initial = "auto" } },
    .{ "grid-column-gap", P{ .initial = "normal", .computed = false } },
    .{ "grid-column-start", P{ .initial = "auto" } },
    .{ "grid-gap", P{} },
    .{ "grid-row", P{} },
    .{ "grid-row-end", P{ .initial = "auto" } },
    .{ "grid-row-gap", P{ .initial = "normal", .computed = false } },
    .{ "grid-row-start", P{ .initial = "auto" } },
    .{ "grid-template", P{} },
    .{ "grid-template-areas", P{ .initial = "none" } },
    .{ "grid-template-columns", P{ .initial = "none" } },
    .{ "grid-template-rows", P{ .initial = "none" } },
    .{ "height", P{ .initial = "auto" } },
    .{ "hyphenate-character", P{ .inherited = true, .initial = "auto" } },
    .{ "hyphenate-limit-chars", P{ .inherited = true, .initial = "auto" } },
    .{ "hyphens", P{ .inherited = true, .initial = "manual" } },
    .{ "image-orientation", P{ .inherited = true, .initial = "from-image" } },
    .{ "image-rendering", P{ .inherited = true, .initial = "auto" } },
    .{ "initial-letter", P{ .initial = "normal" } },
    .{ "inline-size", P{ .initial = "auto" } },
    .{ "inset", P{} },
    .{ "inset-block", P{} },
    .{ "inset-block-end", P{ .initial = "auto" } },
    .{ "inset-block-start", P{ .initial = "auto" } },
    .{ "inset-inline", P{} },
    .{ "inset-inline-end", P{ .initial = "auto" } },
    .{ "inset-inline-start", P{ .initial = "auto" } },
    .{ "interactivity", P{ .inherited = true, .initial = "auto" } },
    .{ "interest-delay", P{} },
    .{ "interest-delay-end", P{ .initial = "normal" } },
    .{ "interest-delay-start", P{ .initial = "normal" } },
    .{ "interpolate-size", P{ .inherited = true, .initial = "numeric-only" } },
    .{ "isolation", P{ .initial = "auto" } },
    .{ "justify-content", P{ .initial = "normal" } },
    .{ "justify-items", P{ .initial = "normal" } },
    .{ "justify-self", P{ .initial = "auto" } },
    .{ "left", P{ .initial = "auto" } },
    .{ "letter-spacing", P{ .inherited = true, .initial = "normal" } },
    .{ "lighting-color", P{ .initial = "rgb(255, 255, 255)" } },
    .{ "line-break", P{ .inherited = true, .initial = "auto" } },
    .{ "line-height", P{ .inherited = true, .initial = "normal" } },
    .{ "list-style", P{} },
    .{ "list-style-image", P{ .inherited = true, .initial = "none" } },
    .{ "list-style-position", P{ .inherited = true, .initial = "outside" } },
    .{ "list-style-type", P{ .inherited = true, .initial = "disc" } },
    .{ "margin", P{} },
    .{ "margin-block", P{} },
    .{ "margin-block-end", P{ .initial = "0px" } },
    .{ "margin-block-start", P{ .initial = "0px" } },
    .{ "margin-bottom", P{ .initial = "0px" } },
    .{ "margin-inline", P{} },
    .{ "margin-inline-end", P{ .initial = "0px" } },
    .{ "margin-inline-start", P{ .initial = "0px" } },
    .{ "margin-left", P{ .initial = "0px" } },
    .{ "margin-right", P{ .initial = "0px" } },
    .{ "margin-top", P{ .initial = "0px" } },
    .{ "marker", P{} },
    .{ "marker-end", P{ .inherited = true, .initial = "none" } },
    .{ "marker-mid", P{ .inherited = true, .initial = "none" } },
    .{ "marker-start", P{ .inherited = true, .initial = "none" } },
    .{ "mask", P{} },
    .{ "mask-clip", P{ .initial = "border-box" } },
    .{ "mask-composite", P{ .initial = "add" } },
    .{ "mask-image", P{ .initial = "none" } },
    .{ "mask-mode", P{ .initial = "match-source" } },
    .{ "mask-origin", P{ .initial = "border-box" } },
    .{ "mask-position", P{ .initial = "0% 0%", .computed = false } },
    .{ "mask-repeat", P{ .initial = "repeat" } },
    .{ "mask-size", P{ .initial = "auto" } },
    .{ "mask-type", P{ .initial = "luminance" } },
    .{ "math-depth", P{ .inherited = true, .initial = "0" } },
    .{ "math-shift", P{ .inherited = true, .initial = "normal" } },
    .{ "math-style", P{ .inherited = true, .initial = "normal" } },
    .{ "max-block-size", P{ .initial = "none" } },
    .{ "max-height", P{ .initial = "none" } },
    .{ "max-inline-size", P{ .initial = "none" } },
    .{ "max-width", P{ .initial = "none" } },
    .{ "min-block-size", P{ .initial = "0px" } },
    .{ "min-height", P{ .initial = "0px" } },
    .{ "min-inline-size", P{ .initial = "0px" } },
    .{ "min-width", P{ .initial = "0px" } },
    .{ "mix-blend-mode", P{ .initial = "normal" } },
    .{ "object-fit", P{ .initial = "fill" } },
    .{ "object-position", P{ .initial = "50% 50%" } },
    .{ "object-view-box", P{ .initial = "none" } },
    .{ "offset", P{} },
    .{ "offset-anchor", P{ .initial = "auto" } },
    .{ "offset-distance", P{ .initial = "0px" } },
    .{ "offset-path", P{ .initial = "none" } },
    .{ "offset-position", P{ .initial = "normal" } },
    .{ "offset-rotate", P{ .initial = "auto 0deg" } },
    .{ "opacity", P{ .initial = "1" } },
    .{ "order", P{ .initial = "0" } },
    .{ "orphans", P{ .inherited = true, .initial = "2" } },
    .{ "outline", P{} },
    .{ "outline-color", P{ .initial = "rgb(0, 0, 0)" } },
    .{ "outline-offset", P{ .initial = "0px" } },
    .{ "outline-style", P{ .initial = "none" } },
    .{ "outline-width", P{ .initial = "3px" } },
    .{ "overflow", P{} },
    .{ "overflow-anchor", P{ .initial = "auto" } },
    .{ "overflow-block", P{ .initial = "visible" } },
    .{ "overflow-clip-margin", P{ .initial = "0px" } },
    .{ "overflow-inline", P{ .initial = "visible" } },
    .{ "overflow-wrap", P{ .inherited = true, .initial = "normal" } },
    .{ "overflow-x", P{ .initial = "visible" } },
    .{ "overflow-y", P{ .initial = "visible" } },
    .{ "overlay", P{ .initial = "none" } },
    .{ "overscroll-behavior", P{} },
    .{ "overscroll-behavior-block", P{ .initial = "auto" } },
    .{ "overscroll-behavior-inline", P{ .initial = "auto" } },
    .{ "overscroll-behavior-x", P{ .initial = "auto" } },
    .{ "overscroll-behavior-y", P{ .initial = "auto" } },
    .{ "padding", P{} },
    .{ "padding-block", P{} },
    .{ "padding-block-end", P{ .initial = "0px" } },
    .{ "padding-block-start", P{ .initial = "0px" } },
    .{ "padding-bottom", P{ .initial = "0px" } },
    .{ "padding-inline", P{} },
    .{ "padding-inline-end", P{ .initial = "0px" } },
    .{ "padding-inline-start", P{ .initial = "0px" } },
    .{ "padding-left", P{ .initial = "0px" } },
    .{ "padding-right", P{ .initial = "0px" } },
    .{ "padding-top", P{ .initial = "0px" } },
    .{ "page", P{ .initial = "auto" } },
    .{ "page-break-after", P{} },
    .{ "page-break-before", P{} },
    .{ "page-break-inside", P{} },
    .{ "page-margin-safety", P{ .initial = "" } },
    .{ "page-orientation", P{ .initial = "" } },
    .{ "paint-order", P{ .inherited = true, .initial = "normal" } },
    .{ "perspective", P{ .initial = "none" } },
    .{ "perspective-origin", P{ .initial = "50% 50%" } },
    .{ "place-content", P{} },
    .{ "place-items", P{} },
    .{ "place-self", P{} },
    .{ "pointer-events", P{ .inherited = true, .initial = "auto" } },
    .{ "position", P{ .initial = "static" } },
    .{ "position-anchor", P{ .initial = "normal" } },
    .{ "position-area", P{ .initial = "none" } },
    .{ "position-try", P{} },
    .{ "position-try-fallbacks", P{ .initial = "none" } },
    .{ "position-try-order", P{ .initial = "normal" } },
    .{ "position-visibility", P{ .initial = "anchors-visible" } },
    .{ "print-color-adjust", P{ .inherited = true, .initial = "economy" } },
    .{ "quotes", P{ .inherited = true, .initial = "auto" } },
    .{ "r", P{ .initial = "0px" } },
    .{ "reading-flow", P{ .initial = "normal" } },
    .{ "reading-order", P{ .initial = "0" } },
    .{ "resize", P{ .initial = "none" } },
    .{ "right", P{ .initial = "auto" } },
    .{ "rotate", P{ .initial = "none" } },
    .{ "row-gap", P{ .initial = "normal" } },
    .{ "row-rule", P{} },
    .{ "row-rule-break", P{ .initial = "normal" } },
    .{ "row-rule-color", P{ .initial = "rgb(0, 0, 0)" } },
    .{ "row-rule-inset", P{} },
    .{ "row-rule-inset-cap", P{} },
    .{ "row-rule-inset-cap-end", P{ .initial = "0px" } },
    .{ "row-rule-inset-cap-start", P{ .initial = "0px" } },
    .{ "row-rule-inset-end", P{} },
    .{ "row-rule-inset-junction", P{} },
    .{ "row-rule-inset-junction-end", P{ .initial = "0px" } },
    .{ "row-rule-inset-junction-start", P{ .initial = "0px" } },
    .{ "row-rule-inset-start", P{} },
    .{ "row-rule-style", P{ .initial = "none" } },
    .{ "row-rule-visibility-items", P{ .initial = "normal" } },
    .{ "row-rule-width", P{ .initial = "3px" } },
    .{ "ruby-align", P{ .inherited = true, .initial = "space-around" } },
    .{ "ruby-overhang", P{ .inherited = true, .initial = "auto" } },
    .{ "ruby-position", P{ .inherited = true, .initial = "over" } },
    .{ "rule", P{} },
    .{ "rule-break", P{} },
    .{ "rule-color", P{} },
    .{ "rule-inset", P{} },
    .{ "rule-inset-cap", P{} },
    .{ "rule-inset-end", P{} },
    .{ "rule-inset-junction", P{} },
    .{ "rule-inset-start", P{} },
    .{ "rule-overlap", P{ .initial = "row-over-column" } },
    .{ "rule-style", P{} },
    .{ "rule-visibility-items", P{} },
    .{ "rule-width", P{} },
    .{ "rx", P{ .initial = "auto" } },
    .{ "ry", P{ .initial = "auto" } },
    .{ "scale", P{ .initial = "none" } },
    .{ "scroll-behavior", P{ .initial = "auto" } },
    .{ "scroll-initial-target", P{ .initial = "none" } },
    .{ "scroll-margin", P{} },
    .{ "scroll-margin-block", P{} },
    .{ "scroll-margin-block-end", P{ .initial = "0px" } },
    .{ "scroll-margin-block-start", P{ .initial = "0px" } },
    .{ "scroll-margin-bottom", P{ .initial = "0px" } },
    .{ "scroll-margin-inline", P{} },
    .{ "scroll-margin-inline-end", P{ .initial = "0px" } },
    .{ "scroll-margin-inline-start", P{ .initial = "0px" } },
    .{ "scroll-margin-left", P{ .initial = "0px" } },
    .{ "scroll-margin-right", P{ .initial = "0px" } },
    .{ "scroll-margin-top", P{ .initial = "0px" } },
    .{ "scroll-marker-group", P{ .initial = "none" } },
    .{ "scroll-padding", P{} },
    .{ "scroll-padding-block", P{} },
    .{ "scroll-padding-block-end", P{ .initial = "auto" } },
    .{ "scroll-padding-block-start", P{ .initial = "auto" } },
    .{ "scroll-padding-bottom", P{ .initial = "auto" } },
    .{ "scroll-padding-inline", P{} },
    .{ "scroll-padding-inline-end", P{ .initial = "auto" } },
    .{ "scroll-padding-inline-start", P{ .initial = "auto" } },
    .{ "scroll-padding-left", P{ .initial = "auto" } },
    .{ "scroll-padding-right", P{ .initial = "auto" } },
    .{ "scroll-padding-top", P{ .initial = "auto" } },
    .{ "scroll-snap-align", P{ .initial = "none" } },
    .{ "scroll-snap-stop", P{ .initial = "normal" } },
    .{ "scroll-snap-type", P{ .initial = "none" } },
    .{ "scroll-target-group", P{ .initial = "none" } },
    .{ "scroll-timeline", P{} },
    .{ "scroll-timeline-axis", P{ .initial = "block" } },
    .{ "scroll-timeline-name", P{ .initial = "none" } },
    .{ "scrollbar-color", P{ .inherited = true, .initial = "auto" } },
    .{ "scrollbar-gutter", P{ .initial = "auto" } },
    .{ "scrollbar-width", P{ .initial = "auto" } },
    .{ "shape-image-threshold", P{ .initial = "0" } },
    .{ "shape-margin", P{ .initial = "0px" } },
    .{ "shape-outside", P{ .initial = "none" } },
    .{ "shape-rendering", P{ .inherited = true, .initial = "auto" } },
    .{ "size", P{ .initial = "" } },
    .{ "speak", P{ .inherited = true, .initial = "normal" } },
    .{ "stop-color", P{ .initial = "rgb(0, 0, 0)" } },
    .{ "stop-opacity", P{ .initial = "1" } },
    .{ "stroke", P{ .inherited = true, .initial = "none" } },
    .{ "stroke-dasharray", P{ .inherited = true, .initial = "none" } },
    .{ "stroke-dashoffset", P{ .inherited = true, .initial = "0px" } },
    .{ "stroke-linecap", P{ .inherited = true, .initial = "butt" } },
    .{ "stroke-linejoin", P{ .inherited = true, .initial = "miter" } },
    .{ "stroke-miterlimit", P{ .inherited = true, .initial = "4" } },
    .{ "stroke-opacity", P{ .inherited = true, .initial = "1" } },
    .{ "stroke-width", P{ .inherited = true, .initial = "1px" } },
    .{ "tab-size", P{ .inherited = true, .initial = "8" } },
    .{ "table-layout", P{ .initial = "auto" } },
    .{ "text-align", P{ .inherited = true, .initial = "start" } },
    .{ "text-align-last", P{ .inherited = true, .initial = "auto" } },
    .{ "text-anchor", P{ .inherited = true, .initial = "start" } },
    .{ "text-autospace", P{ .inherited = true, .initial = "no-autospace" } },
    .{ "text-box", P{} },
    .{ "text-box-edge", P{ .inherited = true, .initial = "auto" } },
    .{ "text-box-trim", P{ .initial = "none" } },
    .{ "text-combine-upright", P{ .inherited = true, .initial = "none" } },
    .{ "text-decoration", P{ .initial = "none", .computed = false } },
    .{ "text-decoration-color", P{ .initial = "rgb(0, 0, 0)" } },
    .{ "text-decoration-line", P{ .initial = "none" } },
    .{ "text-decoration-skip-ink", P{ .inherited = true, .initial = "auto" } },
    .{ "text-decoration-style", P{ .initial = "solid" } },
    .{ "text-decoration-thickness", P{ .initial = "auto" } },
    .{ "text-emphasis", P{} },
    .{ "text-emphasis-color", P{ .inherited = true, .initial = "rgb(0, 0, 0)" } },
    .{ "text-emphasis-position", P{ .inherited = true, .initial = "over" } },
    .{ "text-emphasis-style", P{ .inherited = true, .initial = "none" } },
    .{ "text-fit", P{ .inherited = true, .initial = "none" } },
    .{ "text-indent", P{ .inherited = true, .initial = "0px" } },
    .{ "text-justify", P{ .inherited = true, .initial = "auto" } },
    .{ "text-orientation", P{ .inherited = true, .initial = "mixed" } },
    .{ "text-overflow", P{ .initial = "clip" } },
    .{ "text-rendering", P{ .inherited = true, .initial = "auto" } },
    .{ "text-shadow", P{ .inherited = true, .initial = "none" } },
    .{ "text-size-adjust", P{ .inherited = true, .initial = "auto" } },
    .{ "text-spacing-trim", P{ .inherited = true, .initial = "normal" } },
    .{ "text-transform", P{ .inherited = true, .initial = "none" } },
    .{ "text-underline-offset", P{ .inherited = true, .initial = "auto" } },
    .{ "text-underline-position", P{ .inherited = true, .initial = "auto" } },
    .{ "text-wrap", P{} },
    .{ "text-wrap-mode", P{ .inherited = true, .initial = "wrap" } },
    .{ "text-wrap-style", P{ .inherited = true, .initial = "auto" } },
    .{ "timeline-scope", P{ .initial = "none" } },
    .{ "timeline-trigger", P{} },
    .{ "timeline-trigger-activation-range", P{} },
    .{ "timeline-trigger-activation-range-end", P{ .initial = "normal" } },
    .{ "timeline-trigger-activation-range-start", P{ .initial = "normal" } },
    .{ "timeline-trigger-active-range", P{} },
    .{ "timeline-trigger-active-range-end", P{ .initial = "auto" } },
    .{ "timeline-trigger-active-range-start", P{ .initial = "auto" } },
    .{ "timeline-trigger-name", P{ .initial = "none" } },
    .{ "timeline-trigger-source", P{ .initial = "auto" } },
    .{ "top", P{ .initial = "auto" } },
    .{ "touch-action", P{ .initial = "auto" } },
    .{ "transform", P{ .initial = "none" } },
    .{ "transform-box", P{ .initial = "view-box" } },
    .{ "transform-origin", P{ .initial = "50% 50%" } },
    .{ "transform-style", P{ .initial = "flat" } },
    .{ "transition", P{} },
    .{ "transition-behavior", P{ .initial = "normal" } },
    .{ "transition-delay", P{ .initial = "0s" } },
    .{ "transition-duration", P{ .initial = "0s" } },
    .{ "transition-property", P{ .initial = "all" } },
    .{ "transition-timing-function", P{ .initial = "ease" } },
    .{ "translate", P{ .initial = "none" } },
    .{ "trigger-scope", P{ .initial = "none" } },
    .{ "unicode-bidi", P{ .initial = "normal" } },
    .{ "user-select", P{ .inherited = true, .initial = "auto" } },
    .{ "vector-effect", P{ .initial = "none" } },
    .{ "vertical-align", P{ .initial = "baseline" } },
    .{ "view-timeline", P{} },
    .{ "view-timeline-axis", P{ .initial = "block" } },
    .{ "view-timeline-inset", P{ .initial = "auto" } },
    .{ "view-timeline-name", P{ .initial = "none" } },
    .{ "view-transition-class", P{ .initial = "none" } },
    .{ "view-transition-group", P{ .initial = "normal" } },
    .{ "view-transition-name", P{ .initial = "none" } },
    .{ "view-transition-scope", P{ .initial = "none" } },
    .{ "visibility", P{ .inherited = true, .initial = "visible" } },
    .{ "white-space", P{} },
    .{ "white-space-collapse", P{ .inherited = true, .initial = "collapse" } },
    .{ "widows", P{ .inherited = true, .initial = "2" } },
    .{ "width", P{ .initial = "auto" } },
    .{ "will-change", P{ .initial = "auto" } },
    .{ "word-break", P{ .inherited = true, .initial = "normal" } },
    .{ "word-spacing", P{ .inherited = true, .initial = "0px" } },
    .{ "word-wrap", P{ .inherited = true, .initial = "normal", .computed = false } },
    .{ "writing-mode", P{ .inherited = true, .initial = "horizontal-tb" } },
    .{ "x", P{ .initial = "0px" } },
    .{ "y", P{ .initial = "0px" } },
    .{ "z-index", P{ .initial = "auto" } },
    .{ "zoom", P{ .initial = "1" } },
});
