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

//! A list of `<image>`s (background-image) as getComputedStyle reports it,
//! the way Chrome computes it: url()s absolute and quoted, gradient colors
//! as rgb() and their defaults dropped, angles in degrees. What doesn't
//! parse is written as it is.

const std = @import("std");

const URL = @import("../URL.zig");
const color = @import("../color.zig");

const escape = @import("escape.zig");
const grammar = @import("grammar.zig");
const shorthands = @import("shorthands.zig");

const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;
const Component = grammar.Component;

const Error = Writer.Error || error{Invalid};

/// `value`'s computed form, its relative url()s resolved against `base`.
/// Allocates in `arena`, which the result is in.
pub fn computed(arena: Allocator, value: []const u8, base: []const u8) []const u8 {
    var buf = Writer.Allocating.init(arena);
    writeList(arena, value, base, &buf.writer) catch return value;
    return buf.written();
}

fn writeList(arena: Allocator, value: []const u8, base: []const u8, w: *Writer) Writer.Error!void {
    var it: grammar.Components = .init(value);
    while (it.next()) |c| {
        if (c.token == .comma) {
            try w.writeAll(", ");
            continue;
        }
        try writeImage(arena, c, base, w);
    }
}

fn writeImage(arena: Allocator, c: Component, base: []const u8, w: *Writer) Writer.Error!void {
    if (c.isKeyword(&.{"none"})) {
        return w.writeAll("none");
    }
    switch (c.token) {
        .url => |raw| return writeUrl(arena, raw, base, w),
        .function => |name| {
            const args = functionArgs(c);
            if (std.ascii.eqlIgnoreCase(name, "url") or std.ascii.eqlIgnoreCase(name, "src")) {
                if (grammar.single(args)) |arg| {
                    if (arg.token == .string) {
                        return writeUrl(arena, arg.token.string, base, w);
                    }
                }
            }
            // Written to the side: one that doesn't parse is written as it is
            var aw = Writer.Allocating.init(arena);
            const ok = if (Gradient.of(name)) |gradient|
                gradient.write(arena, args, &aw.writer)
            else if (std.ascii.eqlIgnoreCase(name, "image-set") or std.ascii.eqlIgnoreCase(name, "-webkit-image-set"))
                writeImageSet(arena, name, args, base, &aw.writer)
            else
                error.Invalid;

            if (ok) |_| {
                return w.writeAll(aw.written());
            } else |err| switch (err) {
                error.WriteFailed => return error.WriteFailed,
                error.Invalid => {},
            }
        },
        else => {},
    }
    try w.writeAll(c.text);
}

// What's between a function's parentheses
fn functionArgs(c: Component) []const u8 {
    const open = std.mem.findScalar(u8, c.text, '(').? + 1;
    const end = if (std.mem.endsWith(u8, c.text, ")")) c.text.len - 1 else c.text.len;
    return c.text[open..@max(open, end)];
}

// `raw` is the url's source, escapes and all
fn writeUrl(arena: Allocator, raw: []const u8, base: []const u8, w: *Writer) Writer.Error!void {
    var decoded = Writer.Allocating.init(arena);
    try escape.writeUnescaped(raw, &decoded.writer);
    const url = decoded.written();
    try w.writeAll("url(");
    // An empty url and a fragment one stay as they are
    if (url.len == 0 or url[0] == '#') {
        try escape.writeString(w, raw);
    } else {
        const base_z = arena.dupeSentinel(u8, base, 0) catch return error.WriteFailed;
        const resolved = URL.resolve(arena, base_z, url, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.WriteFailed,
            else => url,
        };
        try writeQuoted(resolved, w);
    }
    try w.writeByte(')');
}

// Like escape.writeString, of text with no escapes
fn writeQuoted(text: []const u8, w: *Writer) Writer.Error!void {
    try w.writeByte('"');
    for (text) |c| {
        switch (c) {
            '"', '\\' => try w.print("\\{c}", .{c}),
            0x01...0x1F, 0x7F => try w.print("\\{x} ", .{c}),
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

// `image-set()`: each option's image computed, its resolution in dppx
fn writeImageSet(arena: Allocator, name: []const u8, args: []const u8, base: []const u8, w: *Writer) Error!void {
    try writeLower(name, w);
    try w.writeByte('(');
    var it: grammar.Components = .init(args);
    var first = true;
    while (it.next()) |c| {
        if (c.token == .comma) {
            try w.writeAll(", ");
            first = true;
            continue;
        }
        if (first == false) {
            try w.writeByte(' ');
        }
        first = false;
        switch (c.token) {
            // A string is a url
            .string => |raw| try writeUrl(arena, raw, base, w),
            .dimension => |d| if (std.ascii.eqlIgnoreCase(d.unit, "x")) {
                try w.print("{d}dppx", .{d.value});
            } else {
                try w.writeAll(c.text);
            },
            .function, .url => try writeImage(arena, c, base, w),
            else => try w.writeAll(c.text),
        }
    }
    try w.writeByte(')');
}

const Gradient = struct {
    kind: Kind,
    // -webkit-: its own prelude syntax, kept as written
    legacy: bool,
    name: []const u8,

    const Kind = enum { linear, radial, conic };

    fn of(name: []const u8) ?Gradient {
        var rest = name;
        const legacy = startsWithIgnoreCase(rest, "-webkit-");
        if (legacy) {
            rest = rest["-webkit-".len..];
        }
        if (startsWithIgnoreCase(rest, "repeating-")) {
            rest = rest["repeating-".len..];
        }
        const kind = inline for (comptime std.enums.values(Kind)) |k| {
            if (std.ascii.eqlIgnoreCase(rest, @tagName(k) ++ "-gradient")) {
                break k;
            }
        } else return null;
        return .{ .kind = kind, .legacy = legacy, .name = name };
    }

    fn write(self: Gradient, arena: Allocator, args: []const u8, w: *Writer) Error!void {
        try writeLower(self.name, w);
        try w.writeByte('(');
        var groups = Groups{ .it = .init(args) };
        var first = true;
        var group = groups.next() orelse return error.Invalid;
        // The prelude is what comes before the first color
        if (isColor(arena, group[0]) == false and isHint(group) == false) {
            const before = w.end;
            if (self.legacy) {
                try writeComponents(group, w);
            } else switch (self.kind) {
                .linear => try writeLinearPrelude(group, w),
                .radial => try writeRadialPrelude(group, w),
                .conic => try writeConicPrelude(group, w),
            }
            first = w.end == before;
            group = groups.next() orelse return error.Invalid;
        }
        var stops: usize = 0;
        while (true) {
            if (first == false) {
                try w.writeAll(", ");
            }
            first = false;
            if (isHint(group) == false) {
                stops += 1;
            }
            try self.writeStop(arena, group, w);
            group = groups.next() orelse break;
        }
        // Two colors at least
        if (groups.failed or stops < 2) {
            return error.Invalid;
        }
        try w.writeByte(')');
    }

    // `<color> <position>{0,2}` or a hint, `<position>`. A color with two
    // positions is two stops.
    fn writeStop(self: Gradient, arena: Allocator, group: []const Component, w: *Writer) Error!void {
        if (isHint(group)) {
            return self.writePosition(group[0], w);
        }
        if (group.len > 3) {
            return error.Invalid;
        }
        const stop_color = try computedColor(arena, group[0]);
        if (group.len == 1) {
            return w.writeAll(stop_color);
        }
        for (group[1..], 0..) |position, i| {
            if (i > 0) {
                try w.writeAll(", ");
            }
            try w.print("{s} ", .{stop_color});
            try self.writePosition(position, w);
        }
    }

    fn writePosition(self: Gradient, c: Component, w: *Writer) Error!void {
        if (self.kind == .conic) {
            if (try writeAngle(c, w)) {
                return;
            }
        }
        if (c.isLengthPercentage(.any) == false) {
            return error.Invalid;
        }
        try writeLength(c, w);
    }
};

// A gradient's arguments, comma by comma: at most 8 components each
const Groups = struct {
    it: grammar.Components,
    buf: [8]Component = undefined,
    failed: bool = false,

    fn next(self: *Groups) ?[]const Component {
        var len: usize = 0;
        while (self.it.next()) |c| {
            if (c.token == .comma) {
                break;
            }
            if (len == self.buf.len) {
                self.failed = true;
                return null;
            }
            self.buf[len] = c;
            len += 1;
        }
        if (len == 0) {
            return null;
        }
        return self.buf[0..len];
    }
};

fn isHint(group: []const Component) bool {
    return group.len == 1 and group[0].isLengthPercentage(.any);
}

// `[<angle> | to <side-or-corner>] || in <colorspace>`: `to bottom` and
// 180deg are the default, a corner is horizontal first.
fn writeLinearPrelude(group: []const Component, w: *Writer) Error!void {
    var i: usize = 0;
    var spaced = false;
    while (i < group.len) {
        const c = group[i];
        if (c.isKeyword(&.{"in"})) {
            i = try writeInterpolation(group, i, &spaced, w);
            continue;
        }
        if (c.isKeyword(&.{"to"})) {
            i += 1;
            var x: ?[]const u8 = null;
            var y: ?[]const u8 = null;
            while (i < group.len) : (i += 1) {
                const side = group[i];
                if (side.isKeyword(&.{ "left", "right" }) and x == null) {
                    x = side.token.ident;
                } else if (side.isKeyword(&.{ "top", "bottom" }) and y == null) {
                    y = side.token.ident;
                } else break;
            }
            if (x == null and y == null) {
                return error.Invalid;
            }
            if (x == null and std.ascii.eqlIgnoreCase(y.?, "bottom")) {
                continue;
            }
            try space(&spaced, w);
            try w.writeAll("to");
            if (x) |side| {
                try w.writeByte(' ');
                try writeLower(side, w);
            }
            if (y) |side| {
                try w.writeByte(' ');
                try writeLower(side, w);
            }
            continue;
        }
        if (degrees(c)) |deg| {
            i += 1;
            if (deg == 180) {
                continue;
            }
            try space(&spaced, w);
            try w.print("{d}deg", .{deg});
            continue;
        }
        if (c.isAngle()) {
            // calc(): as written
            i += 1;
            try space(&spaced, w);
            try w.writeAll(c.text);
            continue;
        }
        return error.Invalid;
    }
}

// `[<shape> || <size>] [at <position>]? || in <colorspace>`: an ellipse
// to its farthest corner at the center is the default, and a circle is
// implied by one length.
fn writeRadialPrelude(group: []const Component, w: *Writer) Error!void {
    var i: usize = 0;
    var spaced = false;
    var circle = false;
    var lengths: [2]?Component = .{ null, null };
    var extent: ?[]const u8 = null;
    while (i < group.len) {
        const c = group[i];
        if (c.isKeyword(&.{"in"})) {
            break;
        }
        if (c.isKeyword(&.{"at"})) {
            break;
        }
        i += 1;
        if (c.isKeyword(&.{"circle"})) {
            circle = true;
        } else if (c.isKeyword(&.{"ellipse"})) {
            circle = false;
        } else if (c.isKeyword(&.{ "closest-side", "closest-corner", "farthest-side", "farthest-corner" })) {
            extent = c.token.ident;
        } else if (c.isLengthPercentage(.non_negative)) {
            if (lengths[0] == null) {
                lengths[0] = c;
            } else if (lengths[1] == null) {
                lengths[1] = c;
            } else return error.Invalid;
        } else return error.Invalid;
    }
    if (lengths[0]) |first| {
        if (circle and lengths[1] != null) {
            return error.Invalid;
        }
        try space(&spaced, w);
        try writeLength(first, w);
        if (lengths[1]) |second| {
            try w.writeByte(' ');
            try writeLength(second, w);
        }
    } else {
        if (circle) {
            try space(&spaced, w);
            try w.writeAll("circle");
        }
        if (extent) |keyword| {
            if (std.ascii.eqlIgnoreCase(keyword, "farthest-corner") == false) {
                try space(&spaced, w);
                try writeLower(keyword, w);
            }
        }
    }
    try writePositionAndInterpolation(group, i, &spaced, w);
}

// `[from <angle>]? [at <position>]? || in <colorspace>`
fn writeConicPrelude(group: []const Component, w: *Writer) Error!void {
    var i: usize = 0;
    var spaced = false;
    if (group[0].isKeyword(&.{"from"})) {
        if (group.len < 2) {
            return error.Invalid;
        }
        try space(&spaced, w);
        try w.writeAll("from ");
        if (try writeAngle(group[1], w) == false) {
            return error.Invalid;
        }
        i = 2;
    }
    try writePositionAndInterpolation(group, i, &spaced, w);
}

fn writePositionAndInterpolation(group: []const Component, start: usize, spaced: *bool, w: *Writer) Error!void {
    var i = start;
    while (i < group.len) {
        const c = group[i];
        if (c.isKeyword(&.{"in"})) {
            i = try writeInterpolation(group, i, spaced, w);
            continue;
        }
        if (c.isKeyword(&.{"at"}) == false) {
            return error.Invalid;
        }
        i += 1;
        var end = i;
        while (end < group.len and group[end].isKeyword(&.{"in"}) == false) {
            end += 1;
        }
        var buf: [64]u8 = undefined;
        var position: Writer = .fixed(&buf);
        // Out of room: not a position we know
        const known = shorthands.writePosition(group[i..end], &position) catch false;
        if (known == false) {
            return error.Invalid;
        }
        i = end;
        const written = position.buffered();
        if (std.mem.eql(u8, written, "50% 50%")) {
            continue;
        }
        try space(spaced, w);
        try w.print("at {s}", .{written});
    }
}

// `in <colorspace> [<hue> hue]?`, as written. Returns where it ends.
fn writeInterpolation(group: []const Component, start: usize, spaced: *bool, w: *Writer) Error!usize {
    var i = start + 1;
    if (i == group.len) {
        return error.Invalid;
    }
    try space(spaced, w);
    try w.writeAll("in");
    while (i < group.len) : (i += 1) {
        const c = group[i];
        if (c.token != .ident or c.isKeyword(&.{ "at", "to", "from" })) {
            break;
        }
        try w.writeByte(' ');
        try writeLower(c.token.ident, w);
    }
    return i;
}

fn space(spaced: *bool, w: *Writer) Writer.Error!void {
    if (spaced.*) {
        try w.writeByte(' ');
    }
    spaced.* = true;
}

// An angle in degrees, false when `c` isn't one. calc() as written.
fn writeAngle(c: Component, w: *Writer) Writer.Error!bool {
    if (degrees(c)) |deg| {
        try w.print("{d}deg", .{deg});
        return true;
    }
    if (c.isAngle()) {
        try w.writeAll(c.text);
        return true;
    }
    return false;
}

// Rounded the way Chrome serializes them: 1.5rad is 85.9437deg
fn degrees(c: Component) ?f64 {
    const d = switch (c.token) {
        .dimension => |d| d,
        // A unitless 0 is an angle too
        .number => |n| return if (n.value == 0 and c.text.len == 1) 0 else null,
        else => return null,
    };
    if (c.isAngle() == false) {
        return null;
    }
    const value: f64 = d.value;
    const deg = if (std.ascii.eqlIgnoreCase(d.unit, "deg"))
        value
    else if (std.ascii.eqlIgnoreCase(d.unit, "grad"))
        value * 0.9
    else if (std.ascii.eqlIgnoreCase(d.unit, "rad"))
        value * 180 / std.math.pi
    else
        value * 360;
    return @round(deg * 10000) / 10000;
}

// A unitless 0 is 0px
fn writeLength(c: Component, w: *Writer) Writer.Error!void {
    switch (c.token) {
        .number => try w.writeAll("0px"),
        .dimension => |d| {
            try w.print("{d}", .{d.value});
            try writeLower(d.unit, w);
        },
        else => try w.writeAll(c.text),
    }
}

fn isColor(arena: Allocator, c: Component) bool {
    if (c.isKeyword(&.{"currentcolor"})) {
        return true;
    }
    const parsed = color.parse(arena, c.text) catch return false;
    return parsed != .invalid;
}

fn computedColor(arena: Allocator, c: Component) Error![]const u8 {
    const parsed = switch (color.parse(arena, c.text) catch return error.WriteFailed) {
        .value => |v| v,
        .unsupported => return c.text,
        .invalid => return error.Invalid,
    };
    var aw = Writer.Allocating.init(arena);
    try parsed.writeComputed(&aw.writer);
    return aw.written();
}

fn writeComponents(group: []const Component, w: *Writer) Writer.Error!void {
    for (group, 0..) |c, i| {
        if (i > 0) {
            try w.writeByte(' ');
        }
        try w.writeAll(c.text);
    }
}

fn writeLower(text: []const u8, w: *Writer) Writer.Error!void {
    for (text) |c| {
        try w.writeByte(std.ascii.toLower(c));
    }
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

const testing = std.testing;

fn expectComputed(expected: []const u8, value: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(expected, computed(arena.allocator(), value, "http://127.0.0.1/dir/page.html"));
}

test "image: url" {
    try expectComputed("url(\"http://127.0.0.1/dir/x.png\")", "url(x.png)");
    try expectComputed("url(\"http://127.0.0.1/dir/x.png\")", "URL(x.png)");
    try expectComputed("url(\"http://127.0.0.1/dir/a%20b.png\")", "url(\"a b.png\")");
    try expectComputed("url(\"http://127.0.0.1/y.png\")", "url('../y.png')");
    try expectComputed("url(\"data:image/png;base64,AAAA\")", "url(data:image/png;base64,AAAA)");
    try expectComputed("url(\"\")", "url()");
    try expectComputed("url(\"#frag\")", "url(#frag)");
    try expectComputed("url(\"http://other.test/z.png\")", "url(http://other.test/z.png)");
    try expectComputed("url(\"http://127.0.0.1/dir/a(b).png\")", "url(a\\(b\\).png)");
    try expectComputed("none", "NONE");
    try expectComputed("url(\"http://127.0.0.1/dir/x.png\"), none", "url(x.png),none");
}

test "image: linear-gradient" {
    try expectComputed("linear-gradient(rgb(255, 0, 0), rgb(0, 0, 255))", "linear-gradient(red, blue)");
    try expectComputed("linear-gradient(rgb(255, 0, 0), rgb(0, 0, 255))", "linear-gradient(to bottom, red, blue)");
    try expectComputed("linear-gradient(rgb(255, 0, 0), rgb(0, 0, 255))", "linear-gradient(180deg, red, blue)");
    try expectComputed("linear-gradient(rgb(255, 0, 0), rgb(0, 0, 255))", "Linear-Gradient(  RED ,  Blue  )");
    try expectComputed("linear-gradient(to right, rgb(255, 0, 0) 10%, rgb(0, 0, 255))", "linear-gradient(to right, red 10%, #00f)");
    try expectComputed("linear-gradient(45deg, rgba(0, 0, 0, 0.5), rgba(0, 0, 0, 0))", "linear-gradient(45deg, rgba(0,0,0,.5), transparent)");
    try expectComputed(
        "linear-gradient(90deg, rgb(255, 0, 0) 0px, rgb(255, 0, 0) 50%, rgb(0, 0, 255) 50%, rgb(0, 0, 255) 100%)",
        "linear-gradient(0.25turn, red 0 50%, blue 50% 100%)",
    );
    try expectComputed("linear-gradient(rgb(255, 0, 0), 30%, rgb(0, 0, 255))", "linear-gradient(red, 30%, blue)");
    try expectComputed("linear-gradient(to right top, rgb(0, 255, 0), rgb(0, 0, 255))", "linear-gradient(to top right, hsl(120 100% 50%), blue)");
    try expectComputed("repeating-linear-gradient(rgb(255, 0, 0) 0px, rgb(0, 0, 255) 10px)", "repeating-linear-gradient(red 0px, blue 10px)");
    try expectComputed("linear-gradient(in oklab, rgb(255, 0, 0), rgb(0, 0, 255))", "linear-gradient(in oklab, red, blue)");
    try expectComputed("linear-gradient(to right in hsl longer hue, rgb(255, 0, 0), rgb(0, 0, 255))", "linear-gradient(to right in hsl longer hue, red, blue)");
    try expectComputed("linear-gradient(85.9437deg, rgb(255, 0, 0), rgb(0, 0, 255))", "linear-gradient(1.5rad, red, blue)");
    try expectComputed("linear-gradient(0deg, rgb(255, 0, 0), rgb(0, 0, 255))", "linear-gradient(0deg, red, blue)");
    try expectComputed("linear-gradient(rgb(255, 0, 0) calc(10% + 5px), rgb(0, 0, 255))", "linear-gradient(red calc(10% + 5px), blue)");
    try expectComputed("linear-gradient(rgba(1, 2, 3, 0.5), rgb(0, 0, 255))", "linear-gradient(rgb(1 2 3 / 50%), blue)");
    try expectComputed("-webkit-linear-gradient(top, rgb(255, 0, 0), rgb(0, 0, 255))", "-webkit-linear-gradient(top, red, blue)");
    try expectComputed(
        "url(\"http://127.0.0.1/dir/x.png\"), linear-gradient(rgb(255, 0, 0), rgb(0, 0, 255))",
        "url(x.png), linear-gradient(red,blue)",
    );
    // Not a gradient: as written
    try expectComputed("linear-gradient(nope, blue)", "linear-gradient(nope, blue)");
    try expectComputed("linear-gradient(red)", "linear-gradient(red)");
    try expectComputed("linear-gradient(rgb(255, 0, 0), rgb(0, 0, 255))", "linear-gradient(red, blue");
}

test "image: radial-gradient" {
    try expectComputed("radial-gradient(rgb(255, 0, 0), rgb(0, 0, 255))", "radial-gradient(red, blue)");
    try expectComputed("radial-gradient(circle, rgb(255, 0, 0), rgb(0, 0, 255))", "radial-gradient(circle, red, blue)");
    try expectComputed("radial-gradient(circle, rgb(255, 0, 0), rgb(0, 0, 255))", "radial-gradient(circle at center, red, blue)");
    try expectComputed("radial-gradient(rgb(255, 0, 0), rgb(0, 0, 255))", "radial-gradient(ellipse farthest-corner at 50% 50%, red, blue)");
    try expectComputed("radial-gradient(10px at 0% 0%, rgb(255, 0, 0), rgb(0, 0, 255))", "radial-gradient(circle 10px at left top, red, blue)");
    try expectComputed("radial-gradient(closest-side at 20px 30px, rgb(255, 0, 0), rgb(0, 0, 255))", "radial-gradient(closest-side at 20px 30px, red, blue)");
    try expectComputed("radial-gradient(circle closest-side, rgb(255, 0, 0), rgb(0, 0, 255))", "radial-gradient(circle closest-side, red, blue)");
    try expectComputed("radial-gradient(10px 20px, rgb(255, 0, 0), rgb(0, 0, 255))", "radial-gradient(10px 20px, red, blue)");
    try expectComputed("radial-gradient(at 10px 50%, rgb(255, 0, 0), rgb(0, 0, 255))", "radial-gradient(at 10px, red, blue)");
    try expectComputed("radial-gradient(at 50% 0%, rgb(255, 0, 0), rgb(0, 0, 255))", "radial-gradient(ellipse at top, red, blue)");
}

test "image: conic-gradient, image-set" {
    try expectComputed("conic-gradient(rgb(255, 0, 0), rgb(0, 0, 255))", "conic-gradient(red, blue)");
    try expectComputed("conic-gradient(from 90deg at 10% 20%, rgb(255, 0, 0), rgb(0, 0, 255))", "conic-gradient(from 90deg at 10% 20%, red, blue)");
    try expectComputed("conic-gradient(rgb(255, 0, 0) 0deg, rgb(0, 0, 255) 180deg)", "conic-gradient(red 0deg, blue 0.5turn)");
    try expectComputed(
        "image-set(url(\"http://127.0.0.1/dir/a.png\") 1dppx, url(\"http://127.0.0.1/dir/b.png\") 2dppx)",
        "image-set(url(a.png) 1x, \"b.png\" 2x)",
    );
    try expectComputed("paint(foo)", "paint(foo)");
}
