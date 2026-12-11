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

//! The grammars of the properties whose sheet values getComputedStyle checks
//! when it reads them (css/Cascade.zig), never at sheet parse: a rule nobody
//! reads costs nothing. A property without one here accepts any value.

const std = @import("std");

const properties = @import("properties.zig");
const Tokenizer = @import("Tokenizer.zig");

const Token = Tokenizer.Token;

/// Whether `value`, with no var() left in it, is valid for `id`.
pub fn accepts(id: properties.Id, value: []const u8) bool {
    const check: *const fn ([]const u8) bool = switch (id) {
        .@"row-gap", .@"column-gap" => isGap,
        .@"flex-grow", .@"flex-shrink" => isFlexFactor,
        .order => isOrder,
        .@"flex-basis" => isSingleFlexBasis,
        .@"flex-direction" => isFlexDirection,
        .@"flex-wrap" => isFlexWrap,
        .@"align-items" => isAlignItems,
        .@"align-self" => isAlignSelf,
        .@"text-combine-upright" => isTextCombineUpright,
        .@"shape-outside" => isShapeOutside,
        .@"font-size" => isFontSize,
        .@"line-height" => isLineHeight,
        .@"border-top-width", .@"border-right-width", .@"border-bottom-width", .@"border-left-width", .@"outline-width", .@"column-rule-width" => isLineWidth,
        // Most reads: nothing to tokenize
        else => return true,
    };
    return isCssWideKeyword(value) or check(value);
}

fn isGap(value: []const u8) bool {
    const c = single(value) orelse return false;
    return c.isKeyword(&.{"normal"}) or c.isLengthPercentage(.non_negative);
}

fn isFontSize(value: []const u8) bool {
    const c = single(value) orelse return false;
    return c.isKeyword(&.{ "xx-small", "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large", "larger", "smaller", "math" }) or c.isLengthPercentage(.non_negative);
}

fn isLineHeight(value: []const u8) bool {
    const c = single(value) orelse return false;
    return c.isKeyword(&.{"normal"}) or (c.number() orelse -1) >= 0 or c.isLengthPercentage(.non_negative);
}

fn isLineWidth(value: []const u8) bool {
    const c = single(value) orelse return false;
    return c.isKeyword(&.{ "thin", "medium", "thick" }) or c.isLength(.non_negative);
}

fn isFlexFactor(value: []const u8) bool {
    const c = single(value) orelse return false;
    return c.isUnchecked() or (c.number() orelse return false) >= 0;
}

fn isOrder(value: []const u8) bool {
    const c = single(value) orelse return false;
    return c.isUnchecked() or c.integer() != null;
}

fn isSingleFlexBasis(value: []const u8) bool {
    const c = single(value) orelse return false;
    return isFlexBasis(c);
}

fn isFlexDirection(value: []const u8) bool {
    const c = single(value) orelse return false;
    return c.isKeyword(&flex_directions);
}

fn isFlexWrap(value: []const u8) bool {
    const c = single(value) orelse return false;
    return c.isKeyword(&flex_wraps);
}

fn isAlignItems(value: []const u8) bool {
    return isAlignment(value, &.{ "normal", "stretch", "anchor-center" });
}

fn isAlignSelf(value: []const u8) bool {
    return isAlignment(value, &.{ "auto", "normal", "stretch", "anchor-center" });
}

/// Whether `value` has a var(): its type is only known once that's substituted.
pub fn usesVar(value: []const u8) bool {
    var tokenizer: Tokenizer = .{ .input = value };
    while (tokenizer.next()) |token| {
        switch (token) {
            .function => |name| if (std.ascii.eqlIgnoreCase(name, "var")) return true,
            else => {},
        }
    }
    return false;
}

pub fn isCssWideKeyword(value: []const u8) bool {
    const c = single(value) orelse return false;
    return c.isKeyword(&.{ "initial", "inherit", "unset", "revert", "revert-layer" });
}

pub const flex_directions = [_][]const u8{ "row", "row-reverse", "column", "column-reverse" };
pub const flex_wraps = [_][]const u8{ "nowrap", "wrap", "wrap-reverse" };

pub fn isFlexBasis(c: Component) bool {
    if (c.isKeyword(&.{ "auto", "content", "min-content", "max-content", "fit-content", "stretch", "-webkit-fill-available" })) {
        return true;
    }
    if (c.isFunction(&.{"fit-content"})) {
        return true;
    }
    return c.isLengthPercentage(.non_negative);
}

const self_positions = [_][]const u8{ "center", "start", "end", "self-start", "self-end", "flex-start", "flex-end" };

// `<keywords> | <baseline-position> | <overflow-position>? <self-position>`
fn isAlignment(value: []const u8, keywords: []const []const u8) bool {
    var it: Components = .init(value);
    const first = it.next() orelse return false;
    const second = it.next() orelse {
        return first.isKeyword(keywords) or first.isKeyword(&.{"baseline"}) or first.isKeyword(&self_positions);
    };
    if (it.next() != null) {
        return false;
    }
    if (first.isKeyword(&.{ "first", "last" })) {
        return second.isKeyword(&.{"baseline"});
    }
    return first.isKeyword(&.{ "safe", "unsafe" }) and second.isKeyword(&self_positions);
}

// `none | all`: Chrome doesn't support the spec's `digits <integer>?`
fn isTextCombineUpright(value: []const u8) bool {
    const c = single(value) orelse return false;
    return c.isKeyword(&.{ "none", "all" });
}

const basic_shapes = [_][]const u8{ "inset", "circle", "ellipse", "polygon", "path", "rect", "xywh", "shape" };
const shape_boxes = [_][]const u8{ "margin-box", "border-box", "padding-box", "content-box" };
const images = [_][]const u8{ "url", "image", "image-set", "-webkit-image-set", "cross-fade", "linear-gradient", "radial-gradient", "conic-gradient", "repeating-linear-gradient", "repeating-radial-gradient", "repeating-conic-gradient" };

// `none | <shape-box> || <basic-shape> | <image>`
fn isShapeOutside(value: []const u8) bool {
    var it: Components = .init(value);
    const first = it.next() orelse return false;
    const second = it.next() orelse {
        if (first.token == .url or first.isFunction(&images)) {
            return true;
        }
        return first.isKeyword(&.{"none"}) or first.isKeyword(&shape_boxes) or isBasicShape(first);
    };
    if (it.next() != null) {
        return false;
    }
    if (first.isKeyword(&shape_boxes)) {
        return isBasicShape(second);
    }
    return isBasicShape(first) and second.isKeyword(&shape_boxes);
}

// Only what the shapes share is checked: a length is never a bare number but
// 0, and inset(), circle() and ellipse() take no comma.
fn isBasicShape(c: Component) bool {
    if (c.isFunction(&basic_shapes) == false) {
        return false;
    }
    const name = c.token.function;
    const commas = std.ascii.eqlIgnoreCase(name, "polygon") or std.ascii.eqlIgnoreCase(name, "path") or std.ascii.eqlIgnoreCase(name, "shape") or std.ascii.eqlIgnoreCase(name, "rect") or std.ascii.eqlIgnoreCase(name, "xywh");
    var tokenizer: Tokenizer = .{ .input = c.text, .position = name.len + 1 };
    var depth: usize = 0;
    while (tokenizer.next()) |token| {
        switch (token) {
            .function, .parenthesis_block, .square_bracket_block, .curly_bracket_block => depth += 1,
            .close_parenthesis, .close_square_bracket, .close_curly_bracket => depth -|= 1,
            // A math function's arguments are numbers.
            .number => |n| if (depth == 0 and n.value != 0) return false,
            .comma => if (depth == 0 and commas == false) return false,
            else => {},
        }
    }
    return true;
}

/// The one component of `value`, null when it has none or more.
pub fn single(value: []const u8) ?Component {
    var it: Components = .init(value);
    const c = it.next() orelse return null;
    if (it.next() != null) {
        return null;
    }
    return c;
}

/// A value split at its top level: by whitespace, with a `/` or `,` a
/// component of its own. `rgb(1, 2, 3)` stays one.
pub const Components = struct {
    tokenizer: Tokenizer,

    pub fn init(value: []const u8) Components {
        return .{ .tokenizer = .{ .input = value } };
    }

    pub fn next(self: *Components) ?Component {
        const input = self.tokenizer.input;
        while (true) {
            const start = self.tokenizer.position;
            const first = self.tokenizer.next() orelse return null;
            switch (first) {
                .white_space, .comment => continue,
                .delim => |d| if (d == '/') return .{ .text = input[start..self.tokenizer.position], .token = first, .start = start },
                .comma => return .{ .text = input[start..self.tokenizer.position], .token = first, .start = start },
                else => {},
            }
            var depth: usize = if (opens(first)) 1 else 0;
            while (true) {
                var probe = self.tokenizer;
                const token = probe.next() orelse break;
                if (depth == 0) {
                    switch (token) {
                        .white_space, .comment, .comma => break,
                        .delim => |d| if (d == '/') break,
                        else => {},
                    }
                }
                if (opens(token)) {
                    depth += 1;
                } else if (closes(token)) {
                    depth -|= 1;
                }
                self.tokenizer = probe;
            }
            return .{ .text = input[start..self.tokenizer.position], .token = first, .start = start };
        }
    }

    fn opens(token: Token) bool {
        return switch (token) {
            .function, .parenthesis_block, .square_bracket_block, .curly_bracket_block => true,
            else => false,
        };
    }

    fn closes(token: Token) bool {
        return switch (token) {
            .close_parenthesis, .close_square_bracket, .close_curly_bracket => true,
            else => false,
        };
    }
};

pub const Component = struct {
    text: []const u8,
    // its first
    token: Token,
    // where it starts in the value
    start: usize,

    pub fn isKeyword(self: Component, keywords: []const []const u8) bool {
        const ident = switch (self.token) {
            .ident => |ident| ident,
            else => return false,
        };
        if (ident.len != self.text.len) {
            return false;
        }
        for (keywords) |keyword| {
            if (std.ascii.eqlIgnoreCase(ident, keyword)) {
                return true;
            }
        }
        return false;
    }

    pub fn isFunction(self: Component, names: []const []const u8) bool {
        const name = switch (self.token) {
            .function => |name| name,
            else => return false,
        };
        for (names) |n| {
            if (std.ascii.eqlIgnoreCase(name, n)) {
                return true;
            }
        }
        return false;
    }

    pub fn isDelim(self: Component, d: u8) bool {
        return switch (self.token) {
            .delim => |c| c == d,
            else => false,
        };
    }

    pub fn number(self: Component) ?f32 {
        return switch (self.token) {
            .number => |n| if (self.isWhole()) n.value else null,
            else => null,
        };
    }

    pub fn integer(self: Component) ?i32 {
        return switch (self.token) {
            .number => |n| if (self.isWhole()) n.int_value else null,
            else => null,
        };
    }

    /// calc() and the other math functions, whose type is left unchecked.
    pub fn isMath(self: Component) bool {
        return self.isFunction(&.{ "calc", "min", "max", "clamp", "round", "mod", "rem", "abs", "sign", "-webkit-calc" });
    }

    /// A math function, or a substitution other than var() (which the cascade
    /// substitutes before checking): its type is left unchecked.
    pub fn isUnchecked(self: Component) bool {
        return self.isMath() or self.isFunction(&.{ "env", "attr", "if", "inherit" });
    }

    /// A math function with no length or percentage in it: a number.
    pub fn isNumberMath(self: Component) bool {
        if (self.isMath() == false) {
            return false;
        }
        var tokenizer: Tokenizer = .{ .input = self.text };
        while (tokenizer.next()) |token| {
            switch (token) {
                .dimension, .percentage => return false,
                else => {},
            }
        }
        return true;
    }

    pub const Sign = enum { any, non_negative };

    pub fn isLength(self: Component, sign: Sign) bool {
        return switch (self.token) {
            .dimension => |d| self.isWhole() and isLengthUnit(d.unit) and (sign == .any or d.value >= 0),
            // only 0 can drop its unit
            .number => |n| self.isWhole() and n.value == 0,
            else => self.isUnchecked(),
        };
    }

    pub fn isLengthPercentage(self: Component, sign: Sign) bool {
        return switch (self.token) {
            .percentage => |p| self.isWhole() and (sign == .any or p.unit_value >= 0),
            else => self.isLength(sign),
        };
    }

    pub fn isAngle(self: Component) bool {
        return switch (self.token) {
            .dimension => |d| self.isWhole() and isAngleUnit(d.unit),
            else => self.isMath(),
        };
    }

    // A component of exactly one token (a function's is its arguments too)
    fn isWhole(self: Component) bool {
        var tokenizer: Tokenizer = .{ .input = self.text };
        _ = tokenizer.next();
        return tokenizer.position == self.text.len;
    }
};

const length_units = std.StaticStringMap(void).initComptime(.{
    .{ "px", {} },    .{ "em", {} },  .{ "rem", {} },  .{ "ex", {} },  .{ "rex", {} }, .{ "ch", {} },
    .{ "rch", {} },   .{ "cap", {} }, .{ "rcap", {} }, .{ "ic", {} },  .{ "ric", {} }, .{ "lh", {} },
    .{ "rlh", {} },   .{ "cm", {} },  .{ "mm", {} },   .{ "q", {} },   .{ "in", {} },  .{ "pt", {} },
    .{ "pc", {} },    .{ "vw", {} },  .{ "vh", {} },   .{ "vi", {} },  .{ "vb", {} },  .{ "vmin", {} },
    .{ "vmax", {} },  .{ "svw", {} }, .{ "svh", {} },  .{ "svi", {} }, .{ "svb", {} }, .{ "svmin", {} },
    .{ "svmax", {} }, .{ "lvw", {} }, .{ "lvh", {} },  .{ "lvi", {} }, .{ "lvb", {} }, .{ "lvmin", {} },
    .{ "lvmax", {} }, .{ "dvw", {} }, .{ "dvh", {} },  .{ "dvi", {} }, .{ "dvb", {} }, .{ "dvmin", {} },
    .{ "dvmax", {} }, .{ "cqw", {} }, .{ "cqh", {} },  .{ "cqi", {} }, .{ "cqb", {} }, .{ "cqmin", {} },
    .{ "cqmax", {} },
});

fn isLengthUnit(unit: []const u8) bool {
    var buf: [8]u8 = undefined;
    if (unit.len > buf.len) {
        return false;
    }
    return length_units.has(std.ascii.lowerString(&buf, unit));
}

fn isAngleUnit(unit: []const u8) bool {
    for ([_][]const u8{ "deg", "grad", "rad", "turn" }) |angle| {
        if (std.ascii.eqlIgnoreCase(unit, angle)) {
            return true;
        }
    }
    return false;
}

const testing = std.testing;

test "grammar: accepts" {
    try testing.expect(accepts(.@"row-gap", "normal"));
    try testing.expect(accepts(.@"row-gap", "10px"));
    try testing.expect(accepts(.@"row-gap", "5%"));
    try testing.expect(accepts(.@"row-gap", "calc(1px + 2%)"));
    try testing.expect(accepts(.@"row-gap", "inherit"));
    try testing.expect(accepts(.@"row-gap", "-10px") == false);
    try testing.expect(accepts(.@"row-gap", "10px 1px") == false);
    try testing.expect(accepts(.@"row-gap", "3rad") == false);
    try testing.expect(accepts(.@"row-gap", "none") == false);
    try testing.expect(accepts(.@"row-gap", "") == false);

    try testing.expect(accepts(.@"flex-grow", "2.5"));
    try testing.expect(accepts(.@"flex-grow", "-1") == false);
    try testing.expect(accepts(.@"flex-grow", "1px") == false);
    try testing.expect(accepts(.order, "-3"));
    try testing.expect(accepts(.order, "1.5") == false);
    try testing.expect(accepts(.@"flex-direction", "Column-Reverse"));
    try testing.expect(accepts(.@"flex-direction", "filler") == false);

    try testing.expect(accepts(.@"align-items", "first baseline"));
    try testing.expect(accepts(.@"align-items", "unsafe flex-end"));
    try testing.expect(accepts(.@"align-items", "auto") == false);
    try testing.expect(accepts(.@"align-self", "auto"));
    try testing.expect(accepts(.@"align-self", "safe stretch") == false);

    try testing.expect(accepts(.@"text-combine-upright", "all"));
    try testing.expect(accepts(.@"text-combine-upright", "digits") == false);
    try testing.expect(accepts(.@"text-combine-upright", "digits 3") == false);
    try testing.expect(accepts(.@"text-combine-upright", "digits calc(1 + 2)") == false);
    try testing.expect(accepts(.@"row-gap", "env(safe-area-inset-top)"));

    try testing.expect(accepts(.@"shape-outside", "circle(50% at 50% 50%)"));
    try testing.expect(accepts(.@"shape-outside", "content-box polygon(0 0, 10px 0, 5px 5px)"));
    try testing.expect(accepts(.@"shape-outside", "url(a.png)"));
    try testing.expect(accepts(.@"shape-outside", "linear-gradient(red, blue)"));
    try testing.expect(accepts(.@"shape-outside", "circle(calc(10 * 1px))"));
    try testing.expect(accepts(.@"shape-outside", "invalid(50px,50px)") == false);
    try testing.expect(accepts(.@"shape-outside", "inset(-50 -50px 50px 50px)") == false);
    try testing.expect(accepts(.@"shape-outside", "ellipse(50px, 50px)") == false);

    try testing.expect(accepts(.@"font-size", "x-Large"));
    try testing.expect(accepts(.@"font-size", "1.5em"));
    try testing.expect(accepts(.@"font-size", "0"));
    try testing.expect(accepts(.@"font-size", "calc(1em - 2px)"));
    try testing.expect(accepts(.@"font-size", "1.5") == false);
    try testing.expect(accepts(.@"font-size", "-1px") == false);
    try testing.expect(accepts(.@"font-size", "bogus") == false);

    try testing.expect(accepts(.@"line-height", "1.5"));
    try testing.expect(accepts(.@"line-height", "Normal"));
    try testing.expect(accepts(.@"line-height", "150%"));
    try testing.expect(accepts(.@"line-height", "-1") == false);
    try testing.expect(accepts(.@"border-left-width", "thick"));
    try testing.expect(accepts(.@"border-left-width", "2em"));
    try testing.expect(accepts(.@"border-left-width", "10%") == false);
    try testing.expect(accepts(.@"outline-width", "auto") == false);

    try testing.expect(accepts(.cursor, "anything at all"));
}

test "grammar: Components" {
    var it: Components = .init(" bold  12px/1.5 rgb(1, 2, 3),serif ");
    for ([_][]const u8{ "bold", "12px", "/", "1.5", "rgb(1, 2, 3)", ",", "serif" }) |expected| {
        try testing.expectEqualStrings(expected, it.next().?.text);
    }
    try testing.expect(it.next() == null);
}
