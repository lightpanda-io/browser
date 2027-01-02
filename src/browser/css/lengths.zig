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

//! The computed value of a length property as getComputedStyle reports it,
//! the way Chrome computes it: lengths in px, percentages as written, and a
//! calc() folded to its percentage and px; a rendered box's padding all in
//! px; min(), max() and clamp() too, when their arguments are in one unit,
//! and a percentage's base is known when they have percentages. What doesn't
//! parse (min() of two units, font-relative units we don't size) is written
//! as it is.

const std = @import("std");

const units = @import("units.zig");
const grammar = @import("grammar.zig");
const Tokenizer = @import("Tokenizer.zig");
const properties = @import("properties.zig");

const Calc = @import("../StyleManager.zig").Calc;

const Allocator = std.mem.Allocator;

pub const Kind = enum {
    length,
    padding,
    line_height,
    line_width,
};

pub fn kind(id: properties.Id) ?Kind {
    return switch (id) {
        .width, .height, .@"min-width", .@"min-height", .@"max-width", .@"max-height" => .length,
        .@"inline-size", .@"block-size", .@"min-inline-size", .@"min-block-size", .@"max-inline-size", .@"max-block-size" => .length,
        .@"margin-top", .@"margin-right", .@"margin-bottom", .@"margin-left" => .length,
        .@"padding-top", .@"padding-right", .@"padding-bottom", .@"padding-left" => .padding,
        .top, .right, .bottom, .left, .@"inset-block-start", .@"inset-block-end", .@"inset-inline-start", .@"inset-inline-end" => .length,
        .@"row-gap", .@"column-gap", .@"letter-spacing", .@"word-spacing", .@"text-indent", .@"flex-basis" => .length,
        .@"border-top-left-radius", .@"border-top-right-radius", .@"border-bottom-left-radius", .@"border-bottom-right-radius" => .length,
        .@"outline-offset", .@"column-width", .@"vertical-align", .@"text-underline-offset", .@"text-decoration-thickness" => .length,
        .perspective, .@"shape-margin", .translate, .@"border-spacing", .clip => .length,
        .@"scroll-margin-top", .@"scroll-margin-right", .@"scroll-margin-bottom", .@"scroll-margin-left" => .length,
        .@"scroll-padding-top", .@"scroll-padding-right", .@"scroll-padding-bottom", .@"scroll-padding-left" => .length,
        .@"line-height" => .line_height,
        .@"border-top-width", .@"border-right-width", .@"border-bottom-width", .@"border-left-width", .@"outline-width", .@"column-rule-width" => .line_width,
        else => null,
    };
}

/// The style that zeroes a line width when it's none or hidden
pub fn lineStyle(id: properties.Id) ?properties.Id {
    return switch (id) {
        .@"border-top-width" => .@"border-top-style",
        .@"border-right-width" => .@"border-right-style",
        .@"border-bottom-width" => .@"border-bottom-style",
        .@"border-left-width" => .@"border-left-style",
        else => null,
    };
}

/// Whether a line width's style leaves it no line.
pub fn isNoLine(style: []const u8) bool {
    return std.ascii.eqlIgnoreCase(style, "none") or std.ascii.eqlIgnoreCase(style, "hidden");
}

/// The computed `value` of `id`, whose kind() isn't null. `ctx` gives the px
/// in an em, a rem, a vw and a vh (em(), rem(), vw(), vh()), asked only for a
/// value that uses one, and paddingBase(): the width a padding percentage is
/// of, null to keep it as written. In `.quirks`, a number is px (`id`'s
/// grammar allowed it only where the unitless length quirk does).
pub fn computed(allocator: Allocator, id: properties.Id, value: []const u8, mode: grammar.Mode, ctx: anytype) ![]const u8 {
    const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
    const quirks = mode == .quirks;
    switch (kind(id).?) {
        .length => {
            if (unprefixed(trimmed)) |keyword| {
                return keyword;
            }
            if (id == .@"word-spacing" and std.ascii.eqlIgnoreCase(trimmed, "normal")) {
                return "0px";
            }
            if (id == .@"letter-spacing") {
                if (single(trimmed, null, quirks, ctx)) |px| {
                    if (px == 0) return "normal";
                }
            }
            return walk(allocator, trimmed, null, quirks, ctx);
        },
        .padding => {
            const base = if (std.mem.indexOfScalar(u8, trimmed, '%') != null) ctx.paddingBase() else null;
            if (single(trimmed, base, quirks, ctx)) |px| {
                return pxString(allocator, @max(0, px));
            }
            return walk(allocator, trimmed, null, quirks, ctx);
        },
        .line_height => {
            if (std.ascii.eqlIgnoreCase(trimmed, "normal")) {
                return "normal";
            }
            const em = ctx.em();
            if (std.fmt.parseFloat(f64, trimmed)) |number| {
                return pxString(allocator, number * em);
            } else |_| {}
            return walk(allocator, trimmed, em, false, ctx);
        },
        .line_width => {
            const px = keywordWidth(trimmed) orelse single(trimmed, null, quirks, ctx) orelse return trimmed;
            // Whole px, a thin line no thinner than one
            return pxString(allocator, if (px > 0 and px < 1) 1 else @floor(px));
        },
    }
}

/// The px of `value` when it's one length or a calc() of lengths, a
/// percent of `percent_base`. Null otherwise
pub fn toPx(value: []const u8, percent_base: ?f64, mode: grammar.Mode, ctx: anytype) ?f64 {
    return single(std.mem.trim(u8, value, &std.ascii.whitespace), percent_base, mode == .quirks, ctx);
}

// The sizes Chrome reports without their prefix
fn unprefixed(value: []const u8) ?[]const u8 {
    const aliases = [_]struct { []const u8, []const u8 }{
        .{ "-webkit-fill-available", "stretch" },
        .{ "-webkit-min-content", "min-content" },
        .{ "-webkit-max-content", "max-content" },
        .{ "-webkit-fit-content", "fit-content" },
    };
    for (aliases) |alias| {
        if (std.ascii.eqlIgnoreCase(value, alias[0])) return alias[1];
    }
    return null;
}

fn keywordWidth(value: []const u8) ?f64 {
    const widths = [_]struct { []const u8, f64 }{ .{ "thin", 1 }, .{ "medium", 3 }, .{ "thick", 5 } };
    for (widths) |w| {
        if (std.ascii.eqlIgnoreCase(value, w[0])) return w[1];
    }
    return null;
}

pub fn pxString(allocator: Allocator, px: f64) ![]const u8 {
    var buf: std.Io.Writer.Allocating = .init(allocator);
    try writePx(&buf.writer, px);
    return buf.written();
}

fn writePx(writer: *std.Io.Writer, px: f64) !void {
    try writeNumber(writer, px);
    try writer.writeAll("px");
}

/// The px of a value that's one length, or a calc() of lengths
fn single(value: []const u8, percent_base: ?f64, quirks: bool, ctx: anytype) ?f64 {
    var tokenizer: Tokenizer = .{ .input = value };
    const token = tokenizer.next() orelse return null;
    const px: f64 = switch (token) {
        .dimension => |d| dimensionPx(d.value, d.unit, ctx) orelse return null,
        .number => |n| if (n.value == 0 or quirks) n.value else return null,
        .percentage => |p| @as(f64, p.unit_value) * (percent_base orelse return null),
        .function => |name| blk: {
            if (isMath(name) == false) {
                return null;
            }
            var parser: Calc.Parser = .{ .tokenizer = .{ .input = value } };
            const calc = parser.calc() orelse return null;
            tokenizer.position = parser.tokenizer.position;
            const folded = fold(calc, ctx) orelse return null;
            if (folded.percent != 0 and percent_base == null) {
                return null;
            }
            break :blk folded.px + folded.percent / 100.0 * (percent_base orelse 0);
        },
        else => return null,
    };
    while (tokenizer.next()) |rest| {
        switch (rest) {
            .white_space, .comment => {},
            else => return null,
        }
    }
    return if (std.math.isFinite(px)) px else null;
}

fn dimensionPx(value: f32, unit: []const u8, ctx: anytype) ?f64 {
    const parsed = units.lookup(unit) orelse return null;
    const factor: f64 = units.absoluteLengthFactor(parsed) orelse switch (parsed) {
        .em => ctx.em(),
        .ex => ctx.em() / 2.0,
        .ch => ctx.em() * units.ch_factor,
        .rem => ctx.rem(),
        .rex => ctx.rem() / 2.0,
        .rch => ctx.rem() * units.ch_factor,
        .vw => ctx.vw(),
        .vh => ctx.vh(),
        .vmin => @min(ctx.vw(), ctx.vh()),
        .vmax => @max(ctx.vw(), ctx.vh()),
        else => return null,
    };
    return @as(f64, value) * factor;
}

const Folded = struct { percent: f64, px: f64 };

fn fold(calc: Calc, ctx: anytype) ?Folded {
    if (calc.number) {
        return null;
    }
    const t = calc.terms;
    var px = t[@backingInt(Calc.Term.px)];
    if (t[@backingInt(Calc.Term.em)] != 0) {
        px += t[@backingInt(Calc.Term.em)] * ctx.em();
    }
    if (t[@backingInt(Calc.Term.rem)] != 0) {
        px += t[@backingInt(Calc.Term.rem)] * ctx.rem();
    }
    if (t[@backingInt(Calc.Term.vw)] != 0) {
        px += t[@backingInt(Calc.Term.vw)] * ctx.vw();
    }
    if (t[@backingInt(Calc.Term.vh)] != 0) {
        px += t[@backingInt(Calc.Term.vh)] * ctx.vh();
    }
    const percent = t[@backingInt(Calc.Term.percent)];
    if (std.math.isFinite(px) == false or std.math.isFinite(percent) == false) {
        return null;
    }
    return .{ .percent = percent, .px = px };
}

// Every length in `value` in px, everything else as written. A percentage is
// kept, or with a `percent_base` in px too. With `quirks`, a number is a length.
fn walk(allocator: Allocator, value: []const u8, percent_base: ?f64, quirks: bool, ctx: anytype) ![]const u8 {
    var buf: std.Io.Writer.Allocating = .init(allocator);
    const writer = &buf.writer;
    var tokenizer: Tokenizer = .{ .input = value };
    // Written up to here
    var start: usize = 0;
    while (true) {
        const before = tokenizer.position;
        const token = tokenizer.next() orelse break;
        switch (token) {
            .dimension => |d| {
                const px = dimensionPx(d.value, d.unit, ctx) orelse continue;
                try writer.writeAll(value[start..before]);
                try writePx(writer, px);
            },
            .number => |n| {
                if (n.value != 0 and quirks == false) continue;
                try writer.writeAll(value[start..before]);
                try writePx(writer, n.value);
            },
            .percentage => |p| {
                const base = percent_base orelse continue;
                try writer.writeAll(value[start..before]);
                try writePx(writer, @as(f64, p.unit_value) * base);
            },
            .function => |name| {
                if (isMath(name) == false) {
                    // its arguments are walked like the rest
                    continue;
                }
                var parser: Calc.Parser = .{ .tokenizer = .{ .input = value, .position = before } };
                const folded = if (parser.calc()) |calc| fold(calc, ctx) else null;
                // A min(), max() or clamp() of percentages with nothing to
                // resolve them against stays as written (CSS Values 4)
                const unresolved = if (folded) |f| f.percent != 0 and percent_base == null and std.ascii.eqlIgnoreCase(name, "calc") == false else false;
                if (folded == null or unresolved) {
                    // as written, all of it
                    skipBlock(&tokenizer);
                    continue;
                }
                tokenizer.position = parser.tokenizer.position;
                try writer.writeAll(value[start..before]);
                try writeFolded(writer, folded.?, percent_base);
            },
            else => continue,
        }
        start = tokenizer.position;
    }
    if (start == 0) {
        return value;
    }
    try writer.writeAll(value[start..]);
    return buf.written();
}

fn isMath(name: []const u8) bool {
    for ([_][]const u8{ "calc", "min", "max", "clamp", "-webkit-calc" }) |math| {
        if (std.ascii.eqlIgnoreCase(name, math)) return true;
    }
    return false;
}

// Past the `)` closing the function just read
fn skipBlock(tokenizer: *Tokenizer) void {
    var depth: usize = 1;
    while (tokenizer.next()) |token| {
        switch (token) {
            .function, .parenthesis_block => depth += 1,
            .close_parenthesis => {
                depth -= 1;
                if (depth == 0) {
                    return;
                }
            },
            else => {},
        }
    }
}

fn writeFolded(writer: *std.Io.Writer, folded: Folded, percent_base: ?f64) !void {
    if (percent_base) |base| {
        return writePx(writer, folded.px + folded.percent / 100.0 * base);
    }
    if (folded.percent == 0) {
        return writePx(writer, folded.px);
    }
    try writer.writeAll("calc(");
    try writeNumber(writer, folded.percent);
    try writer.writeByte('%');
    if (folded.px != 0) {
        try writer.writeAll(if (folded.px < 0) " - " else " + ");
        try writePx(writer, @abs(folded.px));
    }
    try writer.writeByte(')');
}

/// Six significant digits with trailing zeros dropped
pub fn writeNumber(writer: *std.Io.Writer, value: f64) !void {
    if (value == 0 or !std.math.isFinite(value)) {
        return writer.writeAll("0");
    }
    const exponent: i32 = @intFromFloat(@floor(std.math.log10(@abs(value))));
    var tmp: [64]u8 = undefined;
    if (exponent < -6 or exponent >= 6) {
        const str = try std.fmt.bufPrint(&tmp, "{e:.5}", .{value});
        const e_index = std.mem.indexOfScalar(u8, str, 'e').?;
        try writer.writeAll(trimFraction(str[0..e_index]));
        try writer.writeByte('e');
        const exp_str = str[e_index + 1 ..];
        if (exp_str[0] != '-') {
            try writer.writeByte('+');
        }
        return writer.writeAll(exp_str);
    }
    const decimals: usize = @intCast(5 - exponent);
    const str = try std.fmt.bufPrint(&tmp, "{d:.[1]}", .{ value, decimals });
    const trimmed = trimFraction(str);
    // a value that rounds to zero at this precision has no sign
    try writer.writeAll(if (std.mem.eql(u8, trimmed, "-0")) "0" else trimmed);
}

fn trimFraction(str: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, str, '.') == null) {
        return str;
    }
    return std.mem.trimEnd(u8, std.mem.trimEnd(u8, str, "0"), ".");
}

const testing = @import("../../testing.zig");

// 10px font-size, 20px root, 800x600 viewport
const TestContext = struct {
    padding_base: ?f64 = null,

    fn em(_: TestContext) f64 {
        return 10;
    }
    fn rem(_: TestContext) f64 {
        return 20;
    }
    fn vw(_: TestContext) f64 {
        return 8;
    }
    fn vh(_: TestContext) f64 {
        return 6;
    }
    fn paddingBase(self: TestContext) ?f64 {
        return self.padding_base;
    }
};

test "lengths: computed" {
    defer testing.reset();
    const cases = [_]struct { properties.Id, []const u8, []const u8 }{
        .{ .@"padding-left", "2em", "20px" },
        .{ .@"padding-left", "1.5rem", "30px" },
        .{ .@"padding-left", "12pt", "16px" },
        .{ .@"padding-left", "10vw", "80px" },
        .{ .@"padding-left", "7.25px", "7.25px" },
        .{ .@"padding-left", "0", "0px" },
        .{ .@"padding-left", "10%", "10%" },
        .{ .@"padding-left", "calc(10% + 1em)", "calc(10% + 10px)" },
        .{ .@"padding-left", "calc(10% - 1em)", "calc(10% - 10px)" },
        .{ .@"padding-left", "calc(2em - 3px)", "17px" },
        .{ .@"padding-left", "max(1em, 5px)", "max(1em, 5px)" },
        .{ .@"padding-left", "min(-10px, 5px)", "0px" },
        .{ .@"padding-left", "max(1em, 15px)", "max(1em, 15px)" },
        .{ .@"padding-left", "clamp(1px, 2em, 5px)", "clamp(1px, 2em, 5px)" },
        .{ .@"padding-left", "clamp(1px, 7px, 5px)", "5px" },
        .{ .@"text-indent", "min(1%, 2%)", "min(1%, 2%)" },
        .{ .width, "min(100%, 50%)", "min(100%, 50%)" },
        .{ .@"letter-spacing", "min(0px, 10px)", "normal" },
        .{ .@"border-left-width", "min(7.25px, 10px)", "7px" },
        .{ .@"padding-left", "calc(1em - 30px)", "0px" },
        .{ .top, "auto", "auto" },
        .{ .@"max-width", "none", "none" },
        .{ .@"max-width", "-webkit-fill-available", "stretch" },
        .{ .width, "-WEBKIT-MIN-CONTENT", "min-content" },
        .{ .@"text-indent", "-2em", "-20px" },
        .{ .@"border-top-left-radius", "1em 10%", "10px 10%" },
        .{ .translate, "1em 2rem", "10px 40px" },
        .{ .@"vertical-align", "baseline", "baseline" },
        .{ .@"letter-spacing", "0", "normal" },
        .{ .@"letter-spacing", "calc(1em - 10px)", "normal" },
        .{ .@"letter-spacing", "1em", "10px" },
        .{ .@"word-spacing", "normal", "0px" },
        .{ .@"line-height", "normal", "normal" },
        .{ .@"line-height", "1.5", "15px" },
        .{ .@"line-height", "150%", "15px" },
        .{ .@"line-height", "calc(10% + 1em)", "11px" },
        .{ .@"line-height", "2rem", "40px" },
        .{ .@"border-left-width", "thin", "1px" },
        .{ .@"border-left-width", "MEDIUM", "3px" },
        .{ .@"border-left-width", "7.25px", "7px" },
        .{ .@"border-left-width", "0.25px", "1px" },
        .{ .@"border-left-width", "calc(2em - 3px)", "17px" },
        .{ .@"outline-width", "thick", "5px" },
    };
    for (cases) |c| {
        try testing.expectEqual(c[2], try computed(testing.arena_allocator, c[0], c[1], .standards, TestContext{}));
    }
}

test "lengths: computed in quirks mode" {
    defer testing.reset();
    const cases = [_]struct { properties.Id, []const u8, []const u8 }{
        .{ .@"padding-left", "1", "1px" },
        .{ .@"padding-left", "+1.5", "1.5px" },
        .{ .top, "-1", "-1px" },
        .{ .@"border-spacing", "1 2px", "1px 2px" },
        .{ .@"border-spacing", "calc(2 * 2px)", "4px" },
        .{ .clip, "rect(auto, auto, auto, 1)", "rect(auto, auto, auto, 1px)" },
        .{ .@"border-top-width", "1.5", "1px" },
        .{ .@"letter-spacing", "0", "normal" },
    };
    for (cases) |c| {
        try testing.expectEqual(c[2], try computed(testing.arena_allocator, c[0], c[1], .quirks, TestContext{}));
    }
}

test "lengths: computed padding of a rendered box" {
    defer testing.reset();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "10%", "40px" },
        .{ "calc(10% + 1em)", "50px" },
        .{ "calc(10% - 100px)", "0px" },
        .{ "2em", "20px" },
        .{ "max(10%, 5px)", "max(10%, 5px)" },
        .{ "min(10%, 20%)", "40px" },
        .{ "clamp(5%, 1%, 10%)", "20px" },
    };
    for (cases) |c| {
        try testing.expectEqual(c[1], try computed(testing.arena_allocator, .@"padding-top", c[0], .standards, TestContext{ .padding_base = 400 }));
    }
}

test "lengths: writeNumber six significant digits" {
    const cases = [_]struct { f64, []const u8 }{
        .{ 0, "0" },
        .{ -0.0, "0" },
        .{ 1, "1" },
        .{ 10, "10" },
        .{ -2.5, "-2.5" },
        .{ 0.7071067811865476, "0.707107" },
        .{ -0.7071067811865476, "-0.707107" },
        .{ 6.123233995736766e-17, "6.12323e-17" },
        .{ 123456.7, "123457" },
        .{ 1234567, "1.23457e+6" },
        .{ 0.0001, "0.0001" },
        .{ 0.000001, "0.000001" },
        .{ -1e-7, "-1e-7" },
    };
    for (cases) |c| {
        var buf: [64]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);
        try writeNumber(&writer, c[0]);
        try testing.expectEqual(c[1], writer.buffered());
    }
}
