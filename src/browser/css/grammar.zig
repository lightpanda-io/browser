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

//! The grammars of the properties whose values are checked: the lengths when
//! they're declared (see Cascade.acceptsLength), the others only when
//! getComputedStyle reads them (css/Cascade.zig), so that a rule nobody reads
//! costs nothing. A property without one here accepts any value.

const std = @import("std");

const properties = @import("properties.zig");
const Tokenizer = @import("Tokenizer.zig");

const Token = Tokenizer.Token;

/// The document's mode: a quirks one takes a number as px for a few lengths.
pub const Mode = enum { standards, quirks };

/// Whether `value`, with no var() left in it, is valid for `id`.
pub fn accepts(id: properties.Id, value: []const u8, mode: Mode) bool {
    if (lengthGrammar(id)) |grammar| {
        // read in the scan of every candidate rule: the common case first
        return isLengthValue(grammar, value, if (isQuirky(id)) mode else .standards) or isCssWideKeyword(value);
    }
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
        .@"line-height" => isLineHeight,
        .clip => return isCssWideKeyword(value) or isClip(value, mode),
        // Most reads: nothing to tokenize
        else => return true,
    };
    return isCssWideKeyword(value) or check(value);
}

/// The properties a quirks mode document gives the unitless length quirk:
/// https://quirks.spec.whatwg.org/#the-unitless-length-quirk
pub fn isQuirky(id: properties.Id) bool {
    return switch (id) {
        .width, .height, .@"min-width", .@"min-height", .@"max-width", .@"max-height" => true,
        .@"margin-top", .@"margin-right", .@"margin-bottom", .@"margin-left" => true,
        .@"padding-top", .@"padding-right", .@"padding-bottom", .@"padding-left" => true,
        .top, .right, .bottom, .left => true,
        .@"border-top-width", .@"border-right-width", .@"border-bottom-width", .@"border-left-width" => true,
        .@"border-spacing", .clip, .@"font-size", .@"letter-spacing", .@"word-spacing", .@"text-indent", .@"vertical-align" => true,
        else => false,
    };
}

// A value of up to `max` components: lengths (and percentages, with
// `percent`) or one of `keywords` or `functions`. A `flags` keyword goes with
// a length, never alone.
const LengthGrammar = struct {
    sign: Component.Sign = .any,
    percent: bool = true,
    keywords: []const []const u8 = &.{},
    functions: []const []const u8 = &.{},
    flags: []const []const u8 = &.{},
    max: u8 = 1,
};

const size_keywords = [_][]const u8{ "auto", "min-content", "max-content", "fit-content", "stretch", "-webkit-fill-available", "-webkit-min-content", "-webkit-max-content", "-webkit-fit-content" };
const max_size_keywords = [_][]const u8{ "none", "min-content", "max-content", "fit-content", "stretch", "-webkit-fill-available", "-webkit-min-content", "-webkit-max-content", "-webkit-fit-content" };

fn lengthGrammar(id: properties.Id) ?LengthGrammar {
    return switch (id) {
        .width, .height, .@"inline-size", .@"block-size" => .{ .sign = .non_negative, .keywords = &size_keywords, .functions = &.{ "anchor-size", "calc-size" } },
        .@"min-width", .@"min-height", .@"min-inline-size", .@"min-block-size" => .{ .sign = .non_negative, .keywords = &size_keywords, .functions = &.{ "anchor-size", "calc-size" } },
        .@"max-width", .@"max-height", .@"max-inline-size", .@"max-block-size" => .{ .sign = .non_negative, .keywords = &max_size_keywords, .functions = &.{"anchor-size"} },
        .@"margin-top", .@"margin-right", .@"margin-bottom", .@"margin-left" => .{ .keywords = &.{"auto"}, .functions = &.{"anchor-size"} },
        .@"margin-block-start", .@"margin-block-end", .@"margin-inline-start", .@"margin-inline-end" => .{ .keywords = &.{"auto"}, .functions = &.{"anchor-size"} },
        .@"padding-top", .@"padding-right", .@"padding-bottom", .@"padding-left" => .{ .sign = .non_negative },
        .@"padding-block-start", .@"padding-block-end", .@"padding-inline-start", .@"padding-inline-end" => .{ .sign = .non_negative },
        .top, .right, .bottom, .left, .@"inset-block-start", .@"inset-block-end", .@"inset-inline-start", .@"inset-inline-end" => .{ .keywords = &.{"auto"}, .functions = &.{ "anchor", "anchor-size" } },
        .@"letter-spacing", .@"word-spacing" => .{ .keywords = &.{"normal"} },
        .@"text-indent" => .{ .flags = &.{ "hanging", "each-line" }, .max = 3 },
        .@"vertical-align" => .{ .keywords = &.{ "baseline", "sub", "super", "text-top", "text-bottom", "middle", "top", "bottom", "-webkit-baseline-middle" } },
        .@"border-spacing" => .{ .sign = .non_negative, .percent = false, .max = 2 },
        .@"font-size" => .{ .sign = .non_negative, .keywords = &.{ "xx-small", "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large", "larger", "smaller", "math" } },
        .@"border-top-width", .@"border-right-width", .@"border-bottom-width", .@"border-left-width", .@"outline-width", .@"column-rule-width" => .{ .sign = .non_negative, .percent = false, .keywords = &.{ "thin", "medium", "thick" } },
        else => null,
    };
}

pub fn isLengthProperty(id: properties.Id) bool {
    return switch (id) {
        .@"flex-basis", .@"row-gap", .@"column-gap" => true,
        else => lengthGrammar(id) != null,
    };
}

/// Whether `value` is an unsigned `12px`, `1.5em` or `2rem`, or `0`, which
/// every length property takes. Most declared lengths are one.
pub fn isPlainLength(value: []const u8) bool {
    var i: usize = 0;
    while (i < value.len and std.ascii.isDigit(value[i])) {
        i += 1;
    }
    if (i == 0) {
        return false;
    }
    if (i + 1 < value.len and value[i] == '.' and std.ascii.isDigit(value[i + 1])) {
        i += 2;
        while (i < value.len and std.ascii.isDigit(value[i])) {
            i += 1;
        }
    }
    const unit = value[i..];
    return switch (unit.len) {
        0 => value.len == 1 and value[0] == '0',
        2 => (unit[0] == 'p' and unit[1] == 'x') or (unit[0] == 'e' and unit[1] == 'm'),
        3 => std.mem.eql(u8, unit, "rem"),
        else => false,
    };
}

fn isLengthValue(grammar: LengthGrammar, value: []const u8, mode: Mode) bool {
    if (oneToken(value)) |token| {
        // Most values: a length or a keyword, no component split needed
        switch (token) {
            .dimension => |d| return isLengthUnit(d.unit) and (grammar.sign == .any or d.value >= 0),
            .percentage => |p| return grammar.percent and (grammar.sign == .any or p.unit_value >= 0),
            .number => |n| return n.value == 0 or (mode == .quirks and (grammar.sign == .any or n.value >= 0)),
            .ident => |ident| {
                for (grammar.keywords) |keyword| {
                    if (std.ascii.eqlIgnoreCase(ident, keyword)) return true;
                }
                // a CSS-wide keyword, or invalid
                return false;
            },
            else => {},
        }
    }
    var it: Components = .init(value);
    const first = it.next() orelse return false;
    if (it.next() == null and (first.isKeyword(grammar.keywords) or first.isFunction(grammar.functions))) {
        return true;
    }
    it = .init(value);
    var lengths: u8 = 0;
    var flags: u8 = 0;
    var count: u8 = 0;
    while (it.next()) |c| {
        count += 1;
        if (count > grammar.max) {
            return false;
        }
        if (isQuirkyLength(c, grammar, mode)) {
            lengths += 1;
            continue;
        }
        // each at most once
        if (c.isKeyword(grammar.flags) == false) {
            return false;
        }
        const bit = @as(u8, 1) << @intCast(flagIndex(grammar.flags, c));
        if (flags & bit != 0) {
            return false;
        }
        flags |= bit;
    }
    // text-indent's one length, border-spacing's one or two
    return lengths >= 1 and (grammar.flags.len == 0 or lengths == 1);
}

fn flagIndex(flags: []const []const u8, c: Component) usize {
    for (flags, 0..) |flag, i| {
        if (std.ascii.eqlIgnoreCase(c.token.ident, flag)) {
            return i;
        }
    }
    unreachable;
}

fn isQuirkyLength(c: Component, grammar: LengthGrammar, mode: Mode) bool {
    if (c.isNumberMath()) {
        // calc(1) isn't a length, even in quirks mode
        return false;
    }
    if (if (grammar.percent) c.isLengthPercentage(grammar.sign) else c.isLength(grammar.sign)) {
        return true;
    }
    // A number as px, never inside a function
    const n = c.number() orelse return false;
    return mode == .quirks and (grammar.sign == .any or n >= 0);
}

// `auto | rect(<top>, <right>, <bottom>, <left>)`, each a length or auto;
// commas or spaces between, never both.
fn isClip(value: []const u8, mode: Mode) bool {
    const c = single(value) orelse return false;
    if (c.isKeyword(&.{"auto"})) {
        return true;
    }
    if (c.isFunction(&.{"rect"}) == false) {
        return false;
    }
    const name = c.token.function;
    // inside the parens
    var it: Components = .init(c.text[name.len + 1 .. c.text.len - 1]);
    if (c.text[c.text.len - 1] != ')') {
        return false;
    }
    const grammar: LengthGrammar = .{ .percent = false };
    var sides: u8 = 0;
    var commas: u8 = 0;
    while (it.next()) |arg| {
        if (arg.token == .comma) {
            commas += 1;
            if (commas != sides) {
                return false;
            }
            continue;
        }
        if (arg.isKeyword(&.{"auto"}) == false and isQuirkyLength(arg, grammar, mode) == false) {
            return false;
        }
        sides += 1;
    }
    return sides == 4 and (commas == 0 or commas == 3);
}

fn isGap(value: []const u8) bool {
    const c = single(value) orelse return false;
    return c.isKeyword(&.{"normal"}) or c.isLengthPercentage(.non_negative);
}

fn isLineHeight(value: []const u8) bool {
    const c = single(value) orelse return false;
    return c.isKeyword(&.{"normal"}) or (c.number() orelse -1) >= 0 or c.isLengthPercentage(.non_negative);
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

// The one token of `value`, whitespace around it aside. Null when there are
// more, or a function or block (whose arguments are tokens too).
fn oneToken(value: []const u8) ?Token {
    var tokenizer: Tokenizer = .{ .input = value };
    var first: ?Token = null;
    while (tokenizer.next()) |token| {
        switch (token) {
            .white_space => continue,
            .function, .parenthesis_block, .square_bracket_block, .curly_bracket_block => return null,
            else => {},
        }
        if (first != null) {
            return null;
        }
        first = token;
    }
    return first;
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

test "grammar: isPlainLength" {
    for ([_][]const u8{ "0", "12px", "1.5em", "2rem", "0px" }) |value| {
        try testing.expect(isPlainLength(value));
        try testing.expect(accepts(.@"border-top-width", value, .standards));
    }
    for ([_][]const u8{ "", "10", "00", "-1px", ".5em", "1.px", "1.", "10%", "10pxx", "10px 1px", "px", "auto", "1.5.5px" }) |value| {
        try testing.expect(isPlainLength(value) == false);
    }
}

test "grammar: accepts" {
    try testing.expect(accepts(.@"row-gap", "normal", .standards));
    try testing.expect(accepts(.@"row-gap", "10px", .standards));
    try testing.expect(accepts(.@"row-gap", "5%", .standards));
    try testing.expect(accepts(.@"row-gap", "calc(1px + 2%)", .standards));
    try testing.expect(accepts(.@"row-gap", "inherit", .standards));
    try testing.expect(accepts(.@"row-gap", "-10px", .standards) == false);
    try testing.expect(accepts(.@"row-gap", "10px 1px", .standards) == false);
    try testing.expect(accepts(.@"row-gap", "3rad", .standards) == false);
    try testing.expect(accepts(.@"row-gap", "none", .standards) == false);
    try testing.expect(accepts(.@"row-gap", "", .standards) == false);

    try testing.expect(accepts(.@"flex-grow", "2.5", .standards));
    try testing.expect(accepts(.@"flex-grow", "-1", .standards) == false);
    try testing.expect(accepts(.@"flex-grow", "1px", .standards) == false);
    try testing.expect(accepts(.order, "-3", .standards));
    try testing.expect(accepts(.order, "1.5", .standards) == false);
    try testing.expect(accepts(.@"flex-direction", "Column-Reverse", .standards));
    try testing.expect(accepts(.@"flex-direction", "filler", .standards) == false);

    try testing.expect(accepts(.@"align-items", "first baseline", .standards));
    try testing.expect(accepts(.@"align-items", "unsafe flex-end", .standards));
    try testing.expect(accepts(.@"align-items", "auto", .standards) == false);
    try testing.expect(accepts(.@"align-self", "auto", .standards));
    try testing.expect(accepts(.@"align-self", "safe stretch", .standards) == false);

    try testing.expect(accepts(.@"text-combine-upright", "all", .standards));
    try testing.expect(accepts(.@"text-combine-upright", "digits", .standards) == false);
    try testing.expect(accepts(.@"text-combine-upright", "digits 3", .standards) == false);
    try testing.expect(accepts(.@"text-combine-upright", "digits calc(1 + 2)", .standards) == false);
    try testing.expect(accepts(.@"row-gap", "env(safe-area-inset-top)", .standards));

    try testing.expect(accepts(.@"shape-outside", "circle(50% at 50% 50%)", .standards));
    try testing.expect(accepts(.@"shape-outside", "content-box polygon(0 0, 10px 0, 5px 5px)", .standards));
    try testing.expect(accepts(.@"shape-outside", "url(a.png)", .standards));
    try testing.expect(accepts(.@"shape-outside", "linear-gradient(red, blue)", .standards));
    try testing.expect(accepts(.@"shape-outside", "circle(calc(10 * 1px))", .standards));
    try testing.expect(accepts(.@"shape-outside", "invalid(50px,50px)", .standards) == false);
    try testing.expect(accepts(.@"shape-outside", "inset(-50 -50px 50px 50px)", .standards) == false);
    try testing.expect(accepts(.@"shape-outside", "ellipse(50px, 50px)", .standards) == false);

    try testing.expect(accepts(.@"font-size", "x-Large", .standards));
    try testing.expect(accepts(.@"font-size", "1.5em", .standards));
    try testing.expect(accepts(.@"font-size", "0", .standards));
    try testing.expect(accepts(.@"font-size", "calc(1em - 2px)", .standards));
    try testing.expect(accepts(.@"font-size", "1.5", .standards) == false);
    try testing.expect(accepts(.@"font-size", "-1px", .standards) == false);
    try testing.expect(accepts(.@"font-size", "bogus", .standards) == false);

    try testing.expect(accepts(.@"line-height", "1.5", .standards));
    try testing.expect(accepts(.@"line-height", "Normal", .standards));
    try testing.expect(accepts(.@"line-height", "150%", .standards));
    try testing.expect(accepts(.@"line-height", "-1", .standards) == false);
    try testing.expect(accepts(.@"border-left-width", "thick", .standards));
    try testing.expect(accepts(.@"border-left-width", "2em", .standards));
    try testing.expect(accepts(.@"border-left-width", "10%", .standards) == false);
    try testing.expect(accepts(.@"outline-width", "auto", .standards) == false);

    try testing.expect(accepts(.cursor, "anything at all", .standards));
}

test "grammar: lengths and the unitless length quirk" {
    const cases = [_]struct { properties.Id, []const u8, bool, bool }{
        // id, value, standards, quirks
        .{ .width, "1", false, true },
        .{ .width, "+1.5", false, true },
        .{ .width, "-1", false, false },
        .{ .width, "0", true, true },
        .{ .width, "10%", true, true },
        .{ .width, "fit-content(10px)", false, false },
        .{ .width, "anchor-size(width)", true, true },
        .{ .@"max-width", "calc-size(auto, size)", false, false },
        .{ .width, "Max-Content", true, true },
        .{ .width, "calc(1)", false, false },
        .{ .width, "calc(2 * 2px)", true, true },
        .{ .width, "1a", false, false },
        .{ .width, "a", false, false },
        .{ .width, "\\31 ", false, false },
        .{ .width, "+/**/1", false, false },
        .{ .width, "#1", false, false },
        .{ .width, "\"1\"", false, false },
        .{ .width, "url(1)", false, false },
        .{ .width, "1px 2px", false, false },
        .{ .@"max-width", "none", true, true },
        .{ .@"max-width", "auto", false, false },
        .{ .@"margin-top", "-1", false, true },
        .{ .@"margin-top", "auto", true, true },
        .{ .@"padding-left", "-1px", false, false },
        .{ .@"padding-left", "1", false, true },
        .{ .@"margin-inline-start", "auto", true, true },
        .{ .@"margin-inline-start", "1", false, false },
        .{ .@"padding-inline-start", "-1px", false, false },
        .{ .top, "-1.5", false, true },
        .{ .@"inset-block-start", "1", false, false },
        .{ .@"letter-spacing", "normal", true, true },
        .{ .@"letter-spacing", "-1", false, true },
        .{ .@"text-indent", "1em hanging each-line", true, true },
        .{ .@"text-indent", "hanging", false, false },
        .{ .@"text-indent", "1em hanging hanging", false, false },
        .{ .@"text-indent", "1em 2em", false, false },
        .{ .@"vertical-align", "text-top", true, true },
        .{ .@"vertical-align", "1", false, true },
        .{ .@"border-spacing", "1px 2px", true, true },
        .{ .@"border-spacing", "1 2px", false, true },
        .{ .@"border-spacing", "10%", false, false },
        .{ .@"border-spacing", "1px 2px 3px", false, false },
        .{ .@"border-top-width", "1", false, true },
        .{ .@"outline-width", "1", false, false },
        .{ .@"column-rule-width", "1", false, false },
        .{ .@"font-size", "1.5", false, true },
        .{ .@"font-size", "-1", false, false },
        .{ .clip, "auto", true, true },
        .{ .clip, "rect(auto, auto, auto, 1px)", true, true },
        .{ .clip, "rect(1px 2px 3px auto)", true, true },
        .{ .clip, "rect(auto, auto, auto, 1)", false, true },
        .{ .clip, "rect(auto, auto auto, 1px)", false, false },
        .{ .clip, "rect(auto, auto, auto)", false, false },
        .{ .clip, "rect(auto, auto, auto, 10%)", false, false },
        .{ .clip, "rect(auto, auto, auto, calc(1))", false, false },
    };
    for (cases) |c| {
        errdefer std.debug.print("{s}: {s}\n", .{ @tagName(c[0]), c[1] });
        try testing.expectEqual(c[2], accepts(c[0], c[1], .standards));
        try testing.expectEqual(c[3], accepts(c[0], c[1], .quirks));
    }
}

test "grammar: Components" {
    var it: Components = .init(" bold  12px/1.5 rgb(1, 2, 3),serif ");
    for ([_][]const u8{ "bold", "12px", "/", "1.5", "rgb(1, 2, 3)", ",", "serif" }) |expected| {
        try testing.expectEqualStrings(expected, it.next().?.text);
    }
    try testing.expect(it.next() == null);
}
