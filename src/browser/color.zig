// Copyright (C) 2023-2025  Lightpanda (Selecy SAS)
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
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Tokenizer = @import("css/Tokenizer.zig");
const color_space = @import("color_space.zig");

fn isHexColor(value: []const u8) bool {
    if (value.len == 0) {
        return false;
    }

    if (value[0] != '#') {
        return false;
    }

    const hex_part = value[1..];
    switch (hex_part.len) {
        3, 4, 6, 8 => for (hex_part) |c| if (!std.ascii.isHex(c)) return false,
        else => return false,
    }

    return true;
}

pub const RGBA = packed struct(u32) {
    r: u8,
    g: u8,
    b: u8,
    /// Opaque by default.
    a: u8 = std.math.maxInt(u8),

    pub const Named = struct {
        // Basic colors (CSS Level 1)
        pub const black: RGBA = .init(0, 0, 0, 1);
        pub const silver: RGBA = .init(192, 192, 192, 1);
        pub const gray: RGBA = .init(128, 128, 128, 1);
        pub const white: RGBA = .init(255, 255, 255, 1);
        pub const maroon: RGBA = .init(128, 0, 0, 1);
        pub const red: RGBA = .init(255, 0, 0, 1);
        pub const purple: RGBA = .init(128, 0, 128, 1);
        pub const fuchsia: RGBA = .init(255, 0, 255, 1);
        pub const green: RGBA = .init(0, 128, 0, 1);
        pub const lime: RGBA = .init(0, 255, 0, 1);
        pub const olive: RGBA = .init(128, 128, 0, 1);
        pub const yellow: RGBA = .init(255, 255, 0, 1);
        pub const navy: RGBA = .init(0, 0, 128, 1);
        pub const blue: RGBA = .init(0, 0, 255, 1);
        pub const teal: RGBA = .init(0, 128, 128, 1);
        pub const aqua: RGBA = .init(0, 255, 255, 1);

        // Extended colors (CSS Level 2+)
        pub const aliceblue: RGBA = .init(240, 248, 255, 1);
        pub const antiquewhite: RGBA = .init(250, 235, 215, 1);
        pub const aquamarine: RGBA = .init(127, 255, 212, 1);
        pub const azure: RGBA = .init(240, 255, 255, 1);
        pub const beige: RGBA = .init(245, 245, 220, 1);
        pub const bisque: RGBA = .init(255, 228, 196, 1);
        pub const blanchedalmond: RGBA = .init(255, 235, 205, 1);
        pub const blueviolet: RGBA = .init(138, 43, 226, 1);
        pub const brown: RGBA = .init(165, 42, 42, 1);
        pub const burlywood: RGBA = .init(222, 184, 135, 1);
        pub const cadetblue: RGBA = .init(95, 158, 160, 1);
        pub const chartreuse: RGBA = .init(127, 255, 0, 1);
        pub const chocolate: RGBA = .init(210, 105, 30, 1);
        pub const coral: RGBA = .init(255, 127, 80, 1);
        pub const cornflowerblue: RGBA = .init(100, 149, 237, 1);
        pub const cornsilk: RGBA = .init(255, 248, 220, 1);
        pub const crimson: RGBA = .init(220, 20, 60, 1);
        pub const cyan: RGBA = .init(0, 255, 255, 1); // Synonym of aqua
        pub const darkblue: RGBA = .init(0, 0, 139, 1);
        pub const darkcyan: RGBA = .init(0, 139, 139, 1);
        pub const darkgoldenrod: RGBA = .init(184, 134, 11, 1);
        pub const darkgray: RGBA = .init(169, 169, 169, 1);
        pub const darkgreen: RGBA = .init(0, 100, 0, 1);
        pub const darkgrey: RGBA = .init(169, 169, 169, 1); // Synonym of darkgray
        pub const darkkhaki: RGBA = .init(189, 183, 107, 1);
        pub const darkmagenta: RGBA = .init(139, 0, 139, 1);
        pub const darkolivegreen: RGBA = .init(85, 107, 47, 1);
        pub const darkorange: RGBA = .init(255, 140, 0, 1);
        pub const darkorchid: RGBA = .init(153, 50, 204, 1);
        pub const darkred: RGBA = .init(139, 0, 0, 1);
        pub const darksalmon: RGBA = .init(233, 150, 122, 1);
        pub const darkseagreen: RGBA = .init(143, 188, 143, 1);
        pub const darkslateblue: RGBA = .init(72, 61, 139, 1);
        pub const darkslategray: RGBA = .init(47, 79, 79, 1);
        pub const darkslategrey: RGBA = .init(47, 79, 79, 1); // Synonym of darkslategray
        pub const darkturquoise: RGBA = .init(0, 206, 209, 1);
        pub const darkviolet: RGBA = .init(148, 0, 211, 1);
        pub const deeppink: RGBA = .init(255, 20, 147, 1);
        pub const deepskyblue: RGBA = .init(0, 191, 255, 1);
        pub const dimgray: RGBA = .init(105, 105, 105, 1);
        pub const dimgrey: RGBA = .init(105, 105, 105, 1); // Synonym of dimgray
        pub const dodgerblue: RGBA = .init(30, 144, 255, 1);
        pub const firebrick: RGBA = .init(178, 34, 34, 1);
        pub const floralwhite: RGBA = .init(255, 250, 240, 1);
        pub const forestgreen: RGBA = .init(34, 139, 34, 1);
        pub const gainsboro: RGBA = .init(220, 220, 220, 1);
        pub const ghostwhite: RGBA = .init(248, 248, 255, 1);
        pub const gold: RGBA = .init(255, 215, 0, 1);
        pub const goldenrod: RGBA = .init(218, 165, 32, 1);
        pub const greenyellow: RGBA = .init(173, 255, 47, 1);
        pub const grey: RGBA = .init(128, 128, 128, 1); // Synonym of gray
        pub const honeydew: RGBA = .init(240, 255, 240, 1);
        pub const hotpink: RGBA = .init(255, 105, 180, 1);
        pub const indianred: RGBA = .init(205, 92, 92, 1);
        pub const indigo: RGBA = .init(75, 0, 130, 1);
        pub const ivory: RGBA = .init(255, 255, 240, 1);
        pub const khaki: RGBA = .init(240, 230, 140, 1);
        pub const lavender: RGBA = .init(230, 230, 250, 1);
        pub const lavenderblush: RGBA = .init(255, 240, 245, 1);
        pub const lawngreen: RGBA = .init(124, 252, 0, 1);
        pub const lemonchiffon: RGBA = .init(255, 250, 205, 1);
        pub const lightblue: RGBA = .init(173, 216, 230, 1);
        pub const lightcoral: RGBA = .init(240, 128, 128, 1);
        pub const lightcyan: RGBA = .init(224, 255, 255, 1);
        pub const lightgoldenrodyellow: RGBA = .init(250, 250, 210, 1);
        pub const lightgray: RGBA = .init(211, 211, 211, 1);
        pub const lightgreen: RGBA = .init(144, 238, 144, 1);
        pub const lightgrey: RGBA = .init(211, 211, 211, 1); // Synonym of lightgray
        pub const lightpink: RGBA = .init(255, 182, 193, 1);
        pub const lightsalmon: RGBA = .init(255, 160, 122, 1);
        pub const lightseagreen: RGBA = .init(32, 178, 170, 1);
        pub const lightskyblue: RGBA = .init(135, 206, 250, 1);
        pub const lightslategray: RGBA = .init(119, 136, 153, 1);
        pub const lightslategrey: RGBA = .init(119, 136, 153, 1); // Synonym of lightslategray
        pub const lightsteelblue: RGBA = .init(176, 196, 222, 1);
        pub const lightyellow: RGBA = .init(255, 255, 224, 1);
        pub const limegreen: RGBA = .init(50, 205, 50, 1);
        pub const linen: RGBA = .init(250, 240, 230, 1);
        pub const magenta: RGBA = .init(255, 0, 255, 1); // Synonym of fuchsia
        pub const mediumaquamarine: RGBA = .init(102, 205, 170, 1);
        pub const mediumblue: RGBA = .init(0, 0, 205, 1);
        pub const mediumorchid: RGBA = .init(186, 85, 211, 1);
        pub const mediumpurple: RGBA = .init(147, 112, 219, 1);
        pub const mediumseagreen: RGBA = .init(60, 179, 113, 1);
        pub const mediumslateblue: RGBA = .init(123, 104, 238, 1);
        pub const mediumspringgreen: RGBA = .init(0, 250, 154, 1);
        pub const mediumturquoise: RGBA = .init(72, 209, 204, 1);
        pub const mediumvioletred: RGBA = .init(199, 21, 133, 1);
        pub const midnightblue: RGBA = .init(25, 25, 112, 1);
        pub const mintcream: RGBA = .init(245, 255, 250, 1);
        pub const mistyrose: RGBA = .init(255, 228, 225, 1);
        pub const moccasin: RGBA = .init(255, 228, 181, 1);
        pub const navajowhite: RGBA = .init(255, 222, 173, 1);
        pub const oldlace: RGBA = .init(253, 245, 230, 1);
        pub const olivedrab: RGBA = .init(107, 142, 35, 1);
        pub const orange: RGBA = .init(255, 165, 0, 1);
        pub const orangered: RGBA = .init(255, 69, 0, 1);
        pub const orchid: RGBA = .init(218, 112, 214, 1);
        pub const palegoldenrod: RGBA = .init(238, 232, 170, 1);
        pub const palegreen: RGBA = .init(152, 251, 152, 1);
        pub const paleturquoise: RGBA = .init(175, 238, 238, 1);
        pub const palevioletred: RGBA = .init(219, 112, 147, 1);
        pub const papayawhip: RGBA = .init(255, 239, 213, 1);
        pub const peachpuff: RGBA = .init(255, 218, 185, 1);
        pub const peru: RGBA = .init(205, 133, 63, 1);
        pub const pink: RGBA = .init(255, 192, 203, 1);
        pub const plum: RGBA = .init(221, 160, 221, 1);
        pub const powderblue: RGBA = .init(176, 224, 230, 1);
        pub const rebeccapurple: RGBA = .init(102, 51, 153, 1);
        pub const rosybrown: RGBA = .init(188, 143, 143, 1);
        pub const royalblue: RGBA = .init(65, 105, 225, 1);
        pub const saddlebrown: RGBA = .init(139, 69, 19, 1);
        pub const salmon: RGBA = .init(250, 128, 114, 1);
        pub const sandybrown: RGBA = .init(244, 164, 96, 1);
        pub const seagreen: RGBA = .init(46, 139, 87, 1);
        pub const seashell: RGBA = .init(255, 245, 238, 1);
        pub const sienna: RGBA = .init(160, 82, 45, 1);
        pub const skyblue: RGBA = .init(135, 206, 235, 1);
        pub const slateblue: RGBA = .init(106, 90, 205, 1);
        pub const slategray: RGBA = .init(112, 128, 144, 1);
        pub const slategrey: RGBA = .init(112, 128, 144, 1); // Synonym of slategray
        pub const snow: RGBA = .init(255, 250, 250, 1);
        pub const springgreen: RGBA = .init(0, 255, 127, 1);
        pub const steelblue: RGBA = .init(70, 130, 180, 1);
        pub const tan: RGBA = .init(210, 180, 140, 1);
        pub const thistle: RGBA = .init(216, 191, 216, 1);
        pub const tomato: RGBA = .init(255, 99, 71, 1);
        pub const transparent: RGBA = .init(0, 0, 0, 0);
        pub const turquoise: RGBA = .init(64, 224, 208, 1);
        pub const violet: RGBA = .init(238, 130, 238, 1);
        pub const wheat: RGBA = .init(245, 222, 179, 1);
        pub const whitesmoke: RGBA = .init(245, 245, 245, 1);
        pub const yellowgreen: RGBA = .init(154, 205, 50, 1);
    };

    fn init(r: u8, g: u8, b: u8, a: f32) RGBA {
        const clamped = std.math.clamp(a, 0, 1);
        return .{ .r = r, .g = g, .b = b, .a = @trunc(clamped * 255) };
    }

    /// Finds a color by its name.
    fn find(name: []const u8) ?RGBA {
        const match = std.meta.stringToEnum(std.meta.DeclEnum(Named), name) orelse return null;

        return switch (match) {
            inline else => |comptime_enum| @field(Named, @tagName(comptime_enum)),
        };
    }

    /// Parses the given color.
    /// Currently we only parse hex colors and named colors; other variants
    /// require CSS evaluation.
    pub fn parse(input: []const u8) !RGBA {
        if (!isHexColor(input)) {
            // Try named colors.
            return find(input) orelse return error.Invalid;
        }

        const slice = input[1..];
        switch (slice.len) {
            // This means the digit for a color is repeated.
            // Given HEX is #f0c, its interpreted the same as #FF00CC.
            3 => {
                const r = try std.fmt.parseInt(u8, &.{ slice[0], slice[0] }, 16);
                const g = try std.fmt.parseInt(u8, &.{ slice[1], slice[1] }, 16);
                const b = try std.fmt.parseInt(u8, &.{ slice[2], slice[2] }, 16);
                return .{ .r = r, .g = g, .b = b, .a = 255 };
            },
            4 => {
                const r = try std.fmt.parseInt(u8, &.{ slice[0], slice[0] }, 16);
                const g = try std.fmt.parseInt(u8, &.{ slice[1], slice[1] }, 16);
                const b = try std.fmt.parseInt(u8, &.{ slice[2], slice[2] }, 16);
                const a = try std.fmt.parseInt(u8, &.{ slice[3], slice[3] }, 16);
                return .{ .r = r, .g = g, .b = b, .a = a };
            },
            // Regular HEX format.
            6 => {
                const r = try std.fmt.parseInt(u8, slice[0..2], 16);
                const g = try std.fmt.parseInt(u8, slice[2..4], 16);
                const b = try std.fmt.parseInt(u8, slice[4..6], 16);
                return .{ .r = r, .g = g, .b = b, .a = 255 };
            },
            8 => {
                const r = try std.fmt.parseInt(u8, slice[0..2], 16);
                const g = try std.fmt.parseInt(u8, slice[2..4], 16);
                const b = try std.fmt.parseInt(u8, slice[4..6], 16);
                const a = try std.fmt.parseInt(u8, slice[6..8], 16);
                return .{ .r = r, .g = g, .b = b, .a = a };
            },
            else => return error.Invalid,
        }
    }

    /// By default, browsers prefer lowercase formatting.
    const format_upper = false;

    /// Formats the `Color` according to web expectations.
    /// If color is opaque, HEX is preferred; RGBA otherwise.
    pub fn format(self: *const RGBA, writer: *Io.Writer) Io.Writer.Error!void {
        if (self.isOpaque()) {
            // Convert RGB to HEX.
            // https://gristle.tripod.com/hexconv.html
            // Hexadecimal characters up to 15.
            const char: []const u8 = "0123456789" ++ if (format_upper) "ABCDEF" else "abcdef";
            // This variant always prefers 6 digit format, +1 is for hash char.
            const buffer = [7]u8{
                '#',
                char[self.r >> 4],
                char[self.r & 15],
                char[self.g >> 4],
                char[self.g & 15],
                char[self.b >> 4],
                char[self.b & 15],
            };

            return writer.writeAll(&buffer);
        }

        // Prefer RGBA format for everything else.
        try writer.print("rgba({d}, {d}, {d}, ", .{ self.r, self.g, self.b });
        try writeNumber(writer, byteAlpha(self.a), 3);
        try writer.writeByte(')');
    }

    /// Returns true if `Color` is opaque.
    inline fn isOpaque(self: *const RGBA) bool {
        return self.a == std.math.maxInt(u8);
    }
};

// CSS <color> values: parsing and the CSSOM serializations.
// https://drafts.csswg.org/css-color-4/#serializing-sRGB-values

/// What `parse` made of a CSS `<color>` value.
const Parsed = union(enum) {
    invalid,
    // possibly valid, but we don't support it (e.g. light-dark(), var())
    // written as-is.
    unsupported,
    value: Value,
};

/// A color resolved to numbers in a color space, as computed.
const Absolute = color_space.Color;

const Value = union(enum) {
    /// A named color or `transparent`.
    named: struct { name: []const u8, rgb: Rgb },

    /// `currentcolor`, a system color or a CSS-wide keyword, lowercased.
    keyword: []const u8,

    rgb: Rgb,

    /// An rgb()/hsl()/hwb() with a `none` component.
    missing: Missing,

    /// lab(), lch(), oklab(), oklch() or color().
    space: Space,

    /// A function with `from <color>`.
    relative: *const Relative,

    mix: *const Mix,

    pub fn writeSpecified(self: Value, writer: *Io.Writer) Io.Writer.Error!void {
        switch (self) {
            .named => |n| try writer.writeAll(n.name),
            .keyword => |k| try writer.writeAll(k),
            .rgb => |rgb| try rgb.writeLegacy(writer),
            .missing => |m| switch (m.function) {
                // Legacy serialization, with none as 0.
                .rgb => try (Rgb{
                    .r = m.channels[0] orelse 0,
                    .g = m.channels[1] orelse 0,
                    .b = m.channels[2] orelse 0,
                    .alpha = m.alpha orelse 0,
                }).writeLegacy(writer),
                .hsl, .hwb => try m.writeModern(writer, ""),
            },
            .space => |space| try space.writeSpecified(writer),
            .relative => |relative| try relative.writeSpecified(writer),
            .mix => |mix| try mix.writeSpecified(writer),
        }
    }

    pub fn writeComputed(self: Value, writer: *Io.Writer) Io.Writer.Error!void {
        switch (self) {
            .named => |n| try n.rgb.writeLegacy(writer),
            .keyword => |k| try writer.writeAll(k),
            .rgb => |rgb| try rgb.writeLegacy(writer),
            .missing => |m| switch (m.function) {
                // Missing components survive computation, which legacy
                // rgb() can't express.
                .rgb => {
                    try writer.writeAll("color(srgb");
                    for (m.channels) |channel| {
                        try writer.writeByte(' ');
                        try writeComponent(writer, if (channel) |c| c / 255 else null, 8, "");
                    }
                    try m.writeAlpha(writer);
                    try writer.writeByte(')');
                },
                .hsl, .hwb => try m.writeModern(writer, "%"),
            },
            .space => |space| try writeAbsolute(space.resolve(), writer),
            .relative, .mix => if (self.resolve()) |absolute| {
                try writeAbsolute(absolute, writer);
            } else {
                // Depends on currentcolor or a system color.
                try self.writeSpecified(writer);
            },
        }
    }

    // Inside color-mix() or as an origin. A computed value is parsed back
    // from the specified one, so where the legacy rgb() drops a `none` this
    // keeps it (Chrome writes rgb(0, 51, 102) for rgb(none 51 102)).
    fn writeNested(self: Value, writer: *Io.Writer) Io.Writer.Error!void {
        if (self == .missing and self.missing.function == .rgb) {
            return self.missing.writeModern(writer, "");
        }
        return self.writeSpecified(writer);
    }

    /// Null for a color only known at used-value time (currentcolor).
    fn resolve(self: Value) ?Absolute {
        return switch (self) {
            .named => |n| n.rgb.resolve(),
            .keyword => null,
            .rgb => |rgb| rgb.resolve(),
            .missing => |m| m.resolve(),
            .space => |space| space.resolve(),
            .relative => |relative| relative.resolve(),
            .mix => |mix| mix.resolve(),
        };
    }
};

/// Channels 0-255 and alpha 0-1, both clamped.
const Rgb = struct {
    r: f64,
    g: f64,
    b: f64,
    alpha: f64 = 1,
    // the hsl()/hwb() this was written as, which an interpolation or a
    // relative color in that space starts from
    polar: ?Polar = null,

    const Polar = struct {
        function: enum { hsl, hwb },
        channels: [3]f64,
    };

    fn writeLegacy(self: Rgb, writer: *Io.Writer) Io.Writer.Error!void {
        const r = channelByte(self.r);
        const g = channelByte(self.g);
        const b = channelByte(self.b);
        if (self.alpha == 1) {
            return writer.print("rgb({d}, {d}, {d})", .{ r, g, b });
        }
        try writer.print("rgba({d}, {d}, {d}, ", .{ r, g, b });
        try writeNumber(writer, self.alpha, 6);
        try writer.writeByte(')');
    }

    fn fromRGBA(rgba: RGBA) Rgb {
        return .{
            .r = @floatFromInt(rgba.r),
            .g = @floatFromInt(rgba.g),
            .b = @floatFromInt(rgba.b),
            .alpha = byteAlpha(rgba.a),
        };
    }

    fn resolve(self: Rgb) Absolute {
        if (self.polar) |polar| {
            const space: color_space.Space = switch (polar.function) {
                .hsl => .hsl,
                .hwb => .hwb,
            };
            return .{ .space = space, .channels = .{ polar.channels[0], polar.channels[1], polar.channels[2] }, .alpha = self.alpha };
        }
        return .{ .space = .srgb, .channels = .{ self.r / 255, self.g / 255, self.b / 255 }, .alpha = self.alpha };
    }
};

const Missing = struct {
    function: enum { rgb, hsl, hwb },
    /// rgb: 0-255. hsl/hwb: hue in degrees, then two 0-100 values.
    channels: [3]?f64,
    alpha: ?f64,

    fn writeModern(self: Missing, writer: *Io.Writer, percent: []const u8) Io.Writer.Error!void {
        try writer.writeAll(@tagName(self.function));
        try writer.writeByte('(');
        try writeComponent(writer, self.channels[0], 6, "");
        try writer.writeByte(' ');
        try writeComponent(writer, self.channels[1], 6, percent);
        try writer.writeByte(' ');
        try writeComponent(writer, self.channels[2], 6, percent);
        try self.writeAlpha(writer);
        try writer.writeByte(')');
    }

    fn writeAlpha(self: Missing, writer: *Io.Writer) Io.Writer.Error!void {
        if (self.alpha == 1) return;
        try writer.writeAll(" / ");
        try writeComponent(writer, self.alpha, 6, "");
    }

    fn resolve(self: Missing) Absolute {
        return switch (self.function) {
            .rgb => blk: {
                var channels: [3]?f64 = undefined;
                for (self.channels, &channels) |channel, *out| {
                    out.* = if (channel) |c| c / 255 else null;
                }
                break :blk .{ .space = .srgb, .channels = channels, .alpha = self.alpha };
            },
            .hsl => .{ .space = .hsl, .channels = self.channels, .alpha = self.alpha },
            .hwb => .{ .space = .hwb, .channels = self.channels, .alpha = self.alpha },
        };
    }
};

/// A color in one of the CSS Color 4 spaces, as specified: a plain component
/// is already in its canonical range, a calc() is kept until computed-value
/// time.
const Space = struct {
    function: Function,
    // color()'s predefined space
    profile: Profile = .srgb,
    channels: [3]Channel,
    alpha: Channel,

    const Function = enum { lab, lch, oklab, oklch, color };

    const Profile = enum {
        srgb,
        @"srgb-linear",
        @"display-p3",
        @"display-p3-linear",
        @"a98-rgb",
        @"prophoto-rgb",
        rec2020,
        @"xyz-d50",
        @"xyz-d65",

        fn parse(raw: []const u8) ?Profile {
            var buf: [24]u8 = undefined;
            const name = lowerName(raw, &buf) orelse return null;
            if (std.mem.eql(u8, name, "xyz")) {
                return .@"xyz-d65";
            }
            return std.meta.stringToEnum(Profile, name);
        }

        fn colorSpace(self: Profile) color_space.Space {
            return switch (self) {
                inline else => |profile| @field(color_space.Space, @tagName(profile)),
            };
        }

        fn isXyz(self: Profile) bool {
            return self == .@"xyz-d50" or self == .@"xyz-d65";
        }
    };

    const Channel = union(enum) {
        none,
        value: f64,
        calc: Calculated,
    };

    const Calculated = struct {
        value: f64,
        unit: enum { number, percent, angle },
    };

    const Kind = enum { lightness, chroma, hue, other };

    fn kind(self: Space, index: usize) Kind {
        return switch (self.function) {
            .lab, .oklab => if (index == 0) .lightness else .other,
            .lch, .oklch => switch (index) {
                0 => .lightness,
                1 => .chroma,
                else => .hue,
            },
            .color => .other,
        };
    }

    // What 100% is for channel `index`.
    fn percentScale(self: Space, index: usize) f64 {
        return switch (self.function) {
            .lab => if (index == 0) 100 else 125,
            .lch => if (index == 0) 100 else 150,
            .oklab, .oklch => if (index == 0) 1 else 0.4,
            .color => 1,
        };
    }

    fn maxLightness(self: Space) f64 {
        return if (self.function == .lab or self.function == .lch) 100 else 1;
    }

    // A channel's value clamped to its range: the specified form of a plain
    // value, and every computed one.
    fn clampChannel(self: Space, index: usize, value: f64) f64 {
        return switch (self.kind(index)) {
            .lightness => std.math.clamp(value, 0, self.maxLightness()),
            .chroma => @max(value, 0),
            .hue => color_space.normalizeHue(value),
            .other => value,
        };
    }

    fn colorSpace(self: Space) color_space.Space {
        return switch (self.function) {
            .lab => .lab,
            .lch => .lch,
            .oklab => .oklab,
            .oklch => .oklch,
            .color => self.profile.colorSpace(),
        };
    }

    fn writeSpecified(self: Space, writer: *Io.Writer) Io.Writer.Error!void {
        try self.writeOpen(writer);
        for (self.channels, 0..) |channel, i| {
            if (i > 0) try writer.writeByte(' ');
            switch (channel) {
                .none => try writer.writeAll("none"),
                .value => |v| try writeSignificant(writer, v),
                .calc => |c| try writeCalc(writer, c),
            }
        }
        switch (self.alpha) {
            .value => |a| if (a != 1) {
                try writer.writeAll(" / ");
                try writeSignificant(writer, a);
            },
            .none => try writer.writeAll(" / none"),
            .calc => |c| {
                try writer.writeAll(" / ");
                try writeCalc(writer, c);
            },
        }
        try writer.writeByte(')');
    }

    fn resolve(self: Space) Absolute {
        var result: Absolute = .{ .space = self.colorSpace(), .channels = undefined, .alpha = null };
        for (self.channels, &result.channels, 0..) |channel, *out, i| {
            out.* = switch (channel) {
                .none => null,
                .value => |v| v,
                .calc => |c| blk: {
                    if (std.math.isNan(c.value)) break :blk 0;
                    if (self.kind(i) == .hue and std.math.isInf(c.value)) break :blk 0;
                    const v = if (c.unit == .percent) c.value / 100 * self.percentScale(i) else c.value;
                    break :blk self.clampChannel(i, v);
                },
            };
        }
        result.alpha = switch (self.alpha) {
            .none => null,
            .value => |a| a,
            .calc => |c| calcAlpha(c),
        };
        return result;
    }

    fn writeOpen(self: Space, writer: *Io.Writer) Io.Writer.Error!void {
        if (self.function == .color) {
            return writer.print("color({t} ", .{self.profile});
        }
        return writer.print("{t}(", .{self.function});
    }

    fn calcAlpha(c: Calculated) f64 {
        if (std.math.isNan(c.value)) return 0;
        const v = if (c.unit == .percent) c.value / 100 else c.value;
        return std.math.clamp(v, 0, 1);
    }
};

/// A relative color: `<function>(from <color> ...)`, whose channels refer to
/// the origin color's by keyword.
/// https://drafts.csswg.org/css-color-5/#relative-colors
const Relative = struct {
    function: Function,
    // color()'s predefined space
    profile: Space.Profile = .srgb,
    origin: Value,
    channels: [3]Arg,
    // null when omitted: the origin's alpha
    alpha: ?Arg,

    const Function = enum { rgb, hsl, hwb, lab, lch, oklab, oklch, color };

    const Arg = union(enum) {
        none,
        // a keyword or a number as written
        plain: Calc.Node,
        calc: Calc.Node,

        fn node(self: Arg) ?Calc.Node {
            return switch (self) {
                .none => null,
                .plain, .calc => |n| n,
            };
        }
    };

    /// The channel keywords, then `alpha`.
    fn names(self: *const Relative) *const [4][]const u8 {
        return switch (self.function) {
            .rgb => &.{ "r", "g", "b", "alpha" },
            .hsl => &.{ "h", "s", "l", "alpha" },
            .hwb => &.{ "h", "w", "b", "alpha" },
            .lab, .oklab => &.{ "l", "a", "b", "alpha" },
            .lch, .oklch => &.{ "l", "c", "h", "alpha" },
            .color => if (self.profile.isXyz()) &.{ "x", "y", "z", "alpha" } else &.{ "r", "g", "b", "alpha" },
        };
    }

    fn colorSpace(self: *const Relative) color_space.Space {
        return switch (self.function) {
            .rgb => .srgb,
            .hsl => .hsl,
            .hwb => .hwb,
            .lab => .lab,
            .lch => .lch,
            .oklab => .oklab,
            .oklch => .oklch,
            .color => self.profile.colorSpace(),
        };
    }

    fn isHue(self: *const Relative, index: usize) bool {
        return self.colorSpace().hueIndex() == index;
    }

    // What 100% is for channel `index`, in the keywords' units.
    fn percentScale(self: *const Relative, index: usize) f64 {
        return switch (self.function) {
            .rgb => 255,
            .hsl, .hwb => 100,
            .lab => if (index == 0) 100 else 125,
            .lch => if (index == 0) 100 else 150,
            .oklab, .oklch => if (index == 0) 1 else 0.4,
            .color => 1,
        };
    }

    fn writeSpecified(self: *const Relative, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.print("{t}(from ", .{self.function});
        try self.origin.writeNested(writer);
        if (self.function == .color) {
            try writer.print(" {t}", .{self.profile});
        }
        const keywords = self.names();
        for (self.channels) |arg| {
            try writer.writeByte(' ');
            try writeArg(arg, keywords, writer);
        }
        if (self.alpha) |alpha| {
            try writer.writeAll(" / ");
            try writeArg(alpha, keywords, writer);
        }
        try writer.writeByte(')');
    }

    fn writeArg(arg: Arg, keywords: *const [4][]const u8, writer: *Io.Writer) Io.Writer.Error!void {
        switch (arg) {
            .none => try writer.writeAll("none"),
            .plain => |n| try Calc.write(n, keywords, .bare, writer),
            .calc => |n| try Calc.write(n, keywords, .calc, writer),
        }
    }

    fn resolve(self: *const Relative) ?Absolute {
        const origin = self.origin.resolve() orelse return null;
        const space = self.colorSpace();
        const base = color_space.convert(origin, space);

        // The keywords in the function's own units: rgb() is 0-255.
        var keywords: [4]?f64 = .{ base.channels[0], base.channels[1], base.channels[2], base.alpha };
        if (self.function == .rgb) {
            for (keywords[0..3]) |*keyword| {
                if (keyword.*) |*k| k.* *= 255;
            }
        }
        // A calculation reads a missing component as 0.
        var values: [4]f64 = undefined;
        for (keywords, &values) |keyword, *value| {
            value.* = keyword orelse 0;
        }

        var result: Absolute = .{ .space = space, .channels = undefined, .alpha = keywords[3] };
        for (self.channels, &result.channels, 0..) |arg, *channel, i| {
            channel.* = self.resolveArg(arg, i, keywords, values);
            if (channel.*) |*c| {
                c.* = self.clampChannel(i, c.*);
                if (self.function == .rgb) c.* /= 255;
            }
        }
        if (self.alpha) |alpha| {
            result.alpha = if (self.resolveArg(alpha, 3, keywords, values)) |a| std.math.clamp(a, 0, 1) else null;
        }
        return result;
    }

    fn resolveArg(self: *const Relative, arg: Arg, index: usize, keywords: [4]?f64, values: [4]f64) ?f64 {
        const node = arg.node() orelse return null;
        if (arg == .plain and node == .keyword) {
            // A bare keyword passes a missing component through.
            return keywords[node.keyword];
        }
        const value = Calc.evaluate(node, values);
        if (std.math.isNan(value)) return 0;
        const t = Calc.typeOf(node) catch unreachable;
        if (t.percents == 1) {
            const scale: f64 = if (index == 3) 1 else self.percentScale(index);
            return value / 100 * scale;
        }
        return value;
    }

    fn clampChannel(self: *const Relative, index: usize, value: f64) f64 {
        if (self.isHue(index)) {
            return if (std.math.isInf(value)) 0 else color_space.normalizeHue(value);
        }
        return switch (self.function) {
            .lab, .lch, .oklab, .oklch => blk: {
                const space: Space = .{ .function = switch (self.function) {
                    .lab => .lab,
                    .lch => .lch,
                    .oklab => .oklab,
                    .oklch => .oklch,
                    else => unreachable,
                }, .channels = undefined, .alpha = .none };
                break :blk space.clampChannel(index, value);
            },
            else => value,
        };
    }
};

/// https://drafts.csswg.org/css-color-5/#color-mix
const Mix = struct {
    // the interpolation space
    space: color_space.Space = .oklab,
    hue: Hue = .shorter,
    items: []const Item,

    const Hue = enum { shorter, longer, increasing, decreasing };

    const Item = struct {
        color: Value,
        percent: ?Percent,
    };

    const Percent = struct {
        value: f64,
        calc: bool,
    };

    fn writeSpecified(self: *const Mix, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.writeAll("color-mix(");
        // oklab is the default
        if (self.space != .oklab) {
            try writer.print("in {t}", .{self.space});
            if (self.hue != .shorter) {
                try writer.print(" {t} hue", .{self.hue});
            }
            try writer.writeAll(", ");
        }

        // Omitted percentages share what the given ones leave; all equal
        // ones are omitted. A calc() keeps them all as written.
        var calc = false;
        var omitted: usize = 0;
        for (self.items) |item| {
            const percent = item.percent orelse {
                omitted += 1;
                continue;
            };
            if (percent.calc) calc = true;
        }
        const fill = self.omittedPercent();
        var write_percents = omitted < self.items.len;
        if (write_percents and calc == false) {
            const even = 100 / @as(f64, @floatFromInt(self.items.len));
            write_percents = for (self.items) |item| {
                const percent = if (item.percent) |p| p.value else fill;
                if (@abs(percent - even) > 1e-9) break true;
            } else false;
        }

        for (self.items, 0..) |item, i| {
            if (i > 0) try writer.writeAll(", ");
            try item.color.writeNested(writer);
            if (calc) {
                if (item.percent) |percent| {
                    try writer.writeByte(' ');
                    if (percent.calc) try writer.writeAll("calc(");
                    try writeSignificant(writer, percent.value);
                    try writer.writeByte('%');
                    if (percent.calc) try writer.writeByte(')');
                }
            } else if (write_percents) {
                try writer.writeByte(' ');
                try writeSignificant(writer, if (item.percent) |p| p.value else fill);
                try writer.writeByte('%');
            }
        }
        try writer.writeByte(')');
    }

    // What each omitted percentage is.
    fn omittedPercent(self: *const Mix) f64 {
        var sum: f64 = 0;
        var omitted: f64 = 0;
        for (self.items) |item| {
            if (item.percent) |percent| {
                sum += percent.value;
            } else {
                omitted += 1;
            }
        }
        if (omitted == 0) return 0;
        return @max(100 - sum, 0) / omitted;
    }

    // https://drafts.csswg.org/css-color-5/#color-mix-result
    fn resolve(self: *const Mix) ?Absolute {
        const fill = self.omittedPercent();
        var result: Absolute = undefined;
        var weight: f64 = 0;
        for (self.items, 0..) |item, i| {
            const color = color_space.convert(item.color.resolve() orelse return null, self.space);
            const percent = if (item.percent) |p| p.value else fill;
            if (i == 0) {
                result = color;
            } else {
                // Folded in pairs; when both weigh nothing, halfway.
                const total = weight + percent;
                const t = if (total == 0) 0.5 else percent / total;
                result = interpolate(result, color, t, self.hue);
            }
            weight += percent;
        }
        // Percentages adding up to less than 100% make the result
        // transparent in proportion.
        if (weight < 100) {
            if (result.alpha) |*alpha| {
                alpha.* *= weight / 100;
            }
        }
        return result;
    }

    // https://drafts.csswg.org/css-color-4/#interpolation
    fn interpolate(a: Absolute, b: Absolute, t: f64, hue: Hue) Absolute {
        // A missing component takes the other color's.
        const alpha_a = a.alpha orelse b.alpha;
        const alpha_b = b.alpha orelse a.alpha;
        const weight_a = alpha_a orelse 1;
        const weight_b = alpha_b orelse 1;
        const alpha = lerp(weight_a, weight_b, t);

        var result: Absolute = .{ .space = a.space, .channels = undefined, .alpha = if (alpha_a == null) null else alpha };
        const hue_index = a.space.hueIndex();
        for (a.channels, b.channels, &result.channels, 0..) |channel_a, channel_b, *out, i| {
            const value_a = channel_a orelse channel_b orelse {
                out.* = null;
                continue;
            };
            const value_b = channel_b orelse value_a;
            if (hue_index == i) {
                out.* = interpolateHue(value_a, value_b, t, hue);
                continue;
            }
            // Premultiplied.
            const value = lerp(value_a * weight_a, value_b * weight_b, t);
            out.* = if (alpha == 0) value else value / alpha;
        }
        return result;
    }

    fn interpolateHue(a: f64, b: f64, t: f64, hue: Hue) f64 {
        var h1 = color_space.normalizeHue(a);
        var h2 = color_space.normalizeHue(b);
        const diff = h2 - h1;
        switch (hue) {
            .shorter => if (diff > 180) {
                h1 += 360;
            } else if (diff < -180) {
                h2 += 360;
            },
            .longer => if (diff > 0 and diff < 180) {
                h1 += 360;
            } else if (diff > -180 and diff <= 0) {
                h2 += 360;
            },
            .increasing => if (diff < 0) {
                h2 += 360;
            },
            .decreasing => if (diff > 0) {
                h1 += 360;
            },
        }
        return color_space.normalizeHue(lerp(h1, h2, t));
    }

    fn lerp(a: f64, b: f64, t: f64) f64 {
        return a + (b - a) * t;
    }
};

/// A computed color in a space with no legacy form: color(), lab() and the
/// like, or hsl()/hwb() with a missing component.
fn writeAbsolute(color: Absolute, writer: *Io.Writer) Io.Writer.Error!void {
    switch (color.space) {
        .hsl, .hwb => {
            var missing = color.alpha == null;
            for (color.channels) |channel| {
                if (channel == null) missing = true;
            }
            if (missing == false) {
                return writeAbsolute(color_space.convert(color, .srgb), writer);
            }
            try writer.print("{t}(", .{color.space});
        },
        .lab, .lch, .oklab, .oklch => try writer.print("{t}(", .{color.space}),
        else => try writer.print("color({t} ", .{color.space}),
    }
    const polar = color.space == .hsl or color.space == .hwb;
    for (color.channels, 0..) |channel, i| {
        if (i > 0) try writer.writeByte(' ');
        if (channel) |c| {
            try writeResolved(writer, c);
            if (polar and i > 0) try writer.writeByte('%');
        } else {
            try writer.writeAll("none");
        }
    }
    if (color.alpha) |a| {
        if (a != 1) {
            try writer.writeAll(" / ");
            try writeSignificant(writer, a);
        }
    } else {
        try writer.writeAll(" / none");
    }
    try writer.writeByte(')');
}

// Computed values can still be infinite (an infinite chroma).
fn writeResolved(writer: *Io.Writer, value: f64) Io.Writer.Error!void {
    if (std.math.isInf(value)) {
        return writer.writeAll(if (value > 0) "calc(infinity)" else "calc(-infinity)");
    }
    return writeSignificant(writer, value);
}

fn writeCalc(writer: *Io.Writer, c: Space.Calculated) Io.Writer.Error!void {
    try writer.writeAll("calc(");
    try writeCalcNumber(writer, c.value);
    try writer.writeAll(switch (c.unit) {
        .number => "",
        .percent => "%",
        .angle => "deg",
    });
    try writer.writeByte(')');
}

fn writeCalcNumber(writer: *Io.Writer, value: f64) Io.Writer.Error!void {
    if (std.math.isNan(value)) {
        return writer.writeAll("NaN");
    }
    if (std.math.isInf(value)) {
        return writer.writeAll(if (value > 0) "infinity" else "-infinity");
    }
    return writeSignificant(writer, value);
}

// Six significant digits, as Chrome serializes the CSS Color 4 functions.
fn writeSignificant(writer: *Io.Writer, value: f64) Io.Writer.Error!void {
    if (value == 0) {
        return writer.writeByte('0');
    }
    const digits: i32 = @intFromFloat(@floor(std.math.log10(@abs(value))) + 1);
    const decimals: usize = @intCast(std.math.clamp(6 - digits, 0, 15));
    return writeNumber(writer, value, decimals);
}

fn writeComponent(writer: *Io.Writer, value: ?f64, decimals: usize, unit: []const u8) Io.Writer.Error!void {
    const v = value orelse return writer.writeAll("none");
    try writeNumber(writer, v, decimals);
    try writer.writeAll(unit);
}

fn writeNumber(writer: *Io.Writer, value: f64, decimals: usize) Io.Writer.Error!void {
    var buf: [400]u8 = undefined;
    var str: []const u8 = std.fmt.bufPrint(&buf, "{d:.[1]}", .{ value, decimals }) catch unreachable;
    if (std.mem.indexOfScalar(u8, str, '.') != null) {
        str = std.mem.trimEnd(u8, std.mem.trimEnd(u8, str, "0"), ".");
    }
    try writer.writeAll(if (std.mem.eql(u8, str, "-0")) "0" else str);
}

fn channelByte(value: f64) u8 {
    // The epsilon keeps a computed exact half (hwb(320 30% 40%)'s blue is
    // 127.5) from rounding down after float error.
    return @intFromFloat(@floor(std.math.clamp(value, 0, 255) + 0.5 + 1e-6));
}

// An 8-bit alpha serializes as the shortest decimal that maps back to the
// same byte: #ffffff80 is rgba(255, 255, 255, 0.5).
fn byteAlpha(a: u8) f64 {
    const byte: f64 = @floatFromInt(a);
    const two = @round(byte / 255 * 100) / 100;
    if (@round(two * 255) == byte) {
        return two;
    }
    return @round(byte / 255 * 1000) / 1000;
}

/// `arena` holds what a relative color or color-mix() is made of, which the
/// value points to.
pub fn parse(arena: Allocator, input: []const u8) Allocator.Error!Parsed {
    if (usesSubstitution(input)) {
        return .unsupported;
    }

    var stream: Stream = .{ .arena = arena, .tokenizer = .{ .input = input } };
    const value = parseValue(&stream, false) catch |err| return switch (err) {
        error.Invalid => .invalid,
        error.Unsupported => .unsupported,
        error.OutOfMemory => error.OutOfMemory,
    };
    if (stream.next() != null) {
        return .invalid;
    }
    return .{ .value = value };
}

const Stream = struct {
    arena: Allocator,
    tokenizer: Tokenizer,
    peeked: ?Tokenizer.Token = null,
    // how many math functions (sign(), min(), ...) the calc parser is in
    math_depth: u8 = 0,

    fn next(self: *Stream) ?Tokenizer.Token {
        if (self.peeked) |token| {
            self.peeked = null;
            return token;
        }
        while (self.tokenizer.next()) |token| {
            switch (token) {
                .white_space, .comment => {},
                else => return token,
            }
        }
        return null;
    }

    fn peek(self: *Stream) ?Tokenizer.Token {
        if (self.peeked == null) {
            self.peeked = self.next();
        }
        return self.peeked;
    }

    // Consumes the next token if it's the ident `keyword`.
    fn skipIdent(self: *Stream, keyword: []const u8) bool {
        const raw = switch (self.peek() orelse return false) {
            .ident => |raw| raw,
            else => return false,
        };
        var buf: [8]u8 = undefined;
        const name = lowerName(raw, &buf) orelse return false;
        if (std.mem.eql(u8, name, keyword) == false) {
            return false;
        }
        _ = self.next();
        return true;
    }
};

// var() and friends substitute at computed-value time; the value can't be
// checked or split before then.
/// Any CSS <color> as 8-bit sRGB, as canvas styles take them. Null when
/// invalid, or only known at used-value time (currentcolor, system colors).
pub fn parseRGBA(input: []const u8) ?RGBA {
    var buf: [1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const value = switch (parse(fba.allocator(), input) catch return null) {
        .value => |v| v,
        .invalid, .unsupported => return null,
    };
    const srgb = color_space.convert(value.resolve() orelse return null, .srgb);
    return .{
        .r = channelByte((srgb.channels[0] orelse 0) * 255),
        .g = channelByte((srgb.channels[1] orelse 0) * 255),
        .b = channelByte((srgb.channels[2] orelse 0) * 255),
        .a = @intFromFloat(@round(std.math.clamp(srgb.alpha orelse 0, 0, 1) * 255)),
    };
}

pub fn usesSubstitution(input: []const u8) bool {
    var tokenizer: Tokenizer = .{ .input = input };
    while (tokenizer.next()) |token| {
        const raw = switch (token) {
            .function => |raw| raw,
            else => continue,
        };
        var buf: [8]u8 = undefined;
        const name = lowerName(raw, &buf) orelse continue;
        for ([_][]const u8{ "var", "env", "attr", "if", "inherit" }) |substitution| {
            if (std.mem.eql(u8, name, substitution)) {
                return true;
            }
        }
    }
    return false;
}

/// The ASCII-lowercased ident with escapes decoded, or null when it doesn't
/// fit `buf` or decodes to a non-ASCII code point (no keyword we match has
/// one).
fn lowerName(raw: []const u8, buf: []u8) ?[]const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        var c = raw[i];
        i += 1;
        if (c == '\\' and i < raw.len) {
            if (std.ascii.isHex(raw[i])) {
                var code: u32 = 0;
                var digits: usize = 0;
                while (i < raw.len and digits < 6 and std.ascii.isHex(raw[i])) : (digits += 1) {
                    code = code * 16 + (std.fmt.charToDigit(raw[i], 16) catch unreachable);
                    i += 1;
                }
                if (i < raw.len and std.ascii.isWhitespace(raw[i])) {
                    i += 1;
                }
                if (code == 0 or code > 127) {
                    return null;
                }
                c = @intCast(code);
            } else {
                c = raw[i];
                i += 1;
            }
        }
        if (len == buf.len) {
            return null;
        }
        buf[len] = std.ascii.toLower(c);
        len += 1;
    }
    return buf[0..len];
}

const css_wide_keywords = [_][]const u8{ "inherit", "initial", "unset", "revert", "revert-layer" };

const color_keywords = [_][]const u8{
    "currentcolor",
    // System colors
    "accentcolor",
    "accentcolortext",
    "activetext",
    "buttonborder",
    "buttonface",
    "buttontext",
    "canvas",
    "canvastext",
    "field",
    "fieldtext",
    "graytext",
    "highlight",
    "highlighttext",
    "linktext",
    "mark",
    "marktext",
    "selecteditem",
    "selecteditemtext",
    "visitedtext",
    // Deprecated system colors
    "activeborder",
    "activecaption",
    "appworkspace",
    "background",
    "buttonhighlight",
    "buttonshadow",
    "captiontext",
    "inactiveborder",
    "inactivecaption",
    "inactivecaptiontext",
    "infobackground",
    "infotext",
    "menu",
    "menutext",
    "scrollbar",
    "threeddarkshadow",
    "threedface",
    "threedhighlight",
    "threedlightshadow",
    "threedshadow",
    "window",
    "windowframe",
    "windowtext",
};

const ParseError = error{ Invalid, Unsupported, OutOfMemory };

/// One color. `nested` inside color-mix() or as an origin, where a CSS-wide
/// keyword isn't a color.
fn parseValue(stream: *Stream, nested: bool) ParseError!Value {
    const token = stream.next() orelse return error.Invalid;
    return switch (token) {
        .ident => |raw| parseKeyword(raw, nested),
        .id_hash, .unrestricted_hash => |hex| parseHex(hex),
        .function => |raw| parseFunction(raw, stream),
        else => error.Invalid,
    };
}

fn parseKeyword(raw: []const u8, nested: bool) ParseError!Value {
    // Vendor keywords (-webkit-link, ...)
    if (std.mem.startsWith(u8, raw, "-")) return error.Unsupported;

    var buf: [32]u8 = undefined;
    const name = lowerName(raw, &buf) orelse return error.Invalid;
    if (std.meta.stringToEnum(std.meta.DeclEnum(RGBA.Named), name)) |match| {
        const rgba = switch (match) {
            inline else => |comptime_enum| @field(RGBA.Named, @tagName(comptime_enum)),
        };
        return .{ .named = .{ .name = @tagName(match), .rgb = .fromRGBA(rgba) } };
    }
    for (color_keywords) |keyword| {
        if (std.mem.eql(u8, name, keyword)) {
            return .{ .keyword = keyword };
        }
    }
    if (nested == false) {
        for (css_wide_keywords) |keyword| {
            if (std.mem.eql(u8, name, keyword)) {
                return .{ .keyword = keyword };
            }
        }
    }
    return error.Invalid;
}

fn parseHex(hex: []const u8) ParseError!Value {
    var buf: [9]u8 = undefined;
    if (hex.len >= buf.len) {
        return error.Invalid;
    }
    buf[0] = '#';
    @memcpy(buf[1..][0..hex.len], hex);
    const rgba = RGBA.parse(buf[0 .. hex.len + 1]) catch return error.Invalid;
    return .{ .rgb = .fromRGBA(rgba) };
}

// Color functions we don't parse but mustn't reject.
const unsupported_functions = [_][]const u8{
    "light-dark", "alpha", "device-cmyk", "color-layers", "contrast-color",
};

fn parseFunction(raw: []const u8, stream: *Stream) ParseError!Value {
    if (std.mem.startsWith(u8, raw, "-")) {
        return error.Unsupported;
    }

    var buf: [16]u8 = undefined;
    const name = lowerName(raw, &buf) orelse return error.Invalid;
    if (std.mem.eql(u8, name, "rgb") or std.mem.eql(u8, name, "rgba")) {
        if (stream.skipIdent("from")) return parseRelative(stream, .rgb);
        return parseRgb(stream);
    }
    if (std.mem.eql(u8, name, "hsl") or std.mem.eql(u8, name, "hsla")) {
        if (stream.skipIdent("from")) return parseRelative(stream, .hsl);
        return parseHslLike(stream, .hsl);
    }
    if (std.mem.eql(u8, name, "hwb")) {
        if (stream.skipIdent("from")) return parseRelative(stream, .hwb);
        return parseHslLike(stream, .hwb);
    }
    if (std.meta.stringToEnum(Space.Function, name)) |function| {
        if (stream.skipIdent("from")) return parseRelative(stream, switch (function) {
            inline else => |f| @field(Relative.Function, @tagName(f)),
        });
        return parseSpace(stream, function);
    }
    if (std.mem.eql(u8, name, "color-mix")) {
        return parseMix(stream);
    }
    for (unsupported_functions) |unsupported| {
        if (std.mem.eql(u8, name, unsupported)) {
            return error.Unsupported;
        }
    }
    return error.Invalid;
}

/// A function argument. Percentages are in percent (50% is 50), angles in
/// degrees.
const Component = union(enum) {
    number: f64,
    percent: f64,
    angle: f64,
    none,
};

const RawArg = union(enum) {
    comma,
    slash,
    value: Component,
    // a calc(), which the modern functions serialize as one
    calc: Component,
};

/// The arguments of a color function: legacy (comma-separated, no `none`)
/// or modern (space-separated, `/ alpha`).
const Args = struct {
    legacy: bool,
    channels: [3]Component,
    alpha: ?Component,
    // channels, then alpha
    calc: [4]bool = @splat(false),

    // NaN is censored to zero at the top level of a calculation; the modern
    // functions keep it until computed-value time.
    fn censorNan(self: *Args) void {
        for (&self.channels) |*channel| {
            censor(channel);
        }
        if (self.alpha) |*alpha| {
            censor(alpha);
        }
    }

    fn censor(component: *Component) void {
        switch (component.*) {
            .number, .percent, .angle => |*v| if (std.math.isNan(v.*)) {
                v.* = 0;
            },
            .none => {},
        }
    }
};

fn readArgs(stream: *Stream) ParseError!Args {
    var buf: [8]RawArg = undefined;
    var len: usize = 0;
    while (stream.next()) |token| {
        const arg: RawArg = switch (token) {
            .close_parenthesis => break,
            .comma => .comma,
            .delim => |d| if (d == '/') .slash else return error.Invalid,
            .ident => |raw| blk: {
                var name_buf: [8]u8 = undefined;
                const name = lowerName(raw, &name_buf) orelse return error.Invalid;
                if (std.mem.eql(u8, name, "none")) {
                    break :blk .{ .value = .none };
                }
                return error.Invalid;
            },
            .function => |raw| .{ .calc = try calcComponent(raw, stream) },
            else => .{ .value = try numeric(token) },
        };
        if (len == buf.len) return error.Invalid;
        buf[len] = arg;
        len += 1;
    }
    // An unclosed function at the end of the input closes there.

    const args = buf[0..len];
    var comma_count: usize = 0;
    for (args) |arg| {
        if (arg == .comma) {
            comma_count += 1;
        }
    }

    if (comma_count > 0) {
        if (len != 5 and len != 7) {
            return error.Invalid;
        }
        var values: [4]Component = undefined;
        for (0..len / 2 + 1) |i| {
            values[i] = switch (args[i * 2]) {
                .value, .calc => |v| if (v == .none) return error.Invalid else v,
                else => return error.Invalid,
            };
            if (i * 2 + 1 < len and args[i * 2 + 1] != .comma) {
                return error.Invalid;
            }
        }
        return .{
            .legacy = true,
            .channels = values[0..3].*,
            .alpha = if (len == 7) values[3] else null,
        };
    }

    if (len != 3 and len != 5) {
        return error.Invalid;
    }
    var values: [4]Component = undefined;
    var calc: [4]bool = @splat(false);
    for (args, 0..) |arg, i| {
        if (i == 3) {
            if (arg != .slash) {
                return error.Invalid;
            }
            continue;
        }
        const index = if (i == 4) 3 else i;
        values[index] = switch (arg) {
            .value => |v| v,
            .calc => |v| blk: {
                calc[index] = true;
                break :blk v;
            },
            else => return error.Invalid,
        };
    }
    return .{
        .legacy = false,
        .channels = values[0..3].*,
        .alpha = if (len == 5) values[3] else null,
        .calc = calc,
    };
}

fn numeric(token: Tokenizer.Token) ParseError!Component {
    switch (token) {
        .number => |n| return .{ .number = widen(n.value) },
        .percentage => |p| return .{
            .percent = if (p.int_value) |int| @floatFromInt(int) else widen(p.unit_value) * 100,
        },
        .dimension => |d| {
            const value = widen(d.value);
            var buf: [8]u8 = undefined;
            const unit = lowerName(d.unit, &buf) orelse return error.Invalid;
            if (std.mem.eql(u8, unit, "deg")) {
                return .{ .angle = value };
            }
            if (std.mem.eql(u8, unit, "grad")) {
                return .{ .angle = value * 0.9 };
            }
            if (std.mem.eql(u8, unit, "rad")) {
                return .{ .angle = std.math.radiansToDegrees(value) };
            }
            if (std.mem.eql(u8, unit, "turn")) {
                return .{ .angle = value * 360 };
            }
            return error.Invalid;
        },
        else => return error.Invalid,
    }
}

// The tokenizer's f32, as the shortest decimal that reads back the same: 0.8
// stays 0.8, not 0.800000011920929.
fn widen(value: f32) f64 {
    var buf: [64]u8 = undefined;
    const str = std.fmt.bufPrint(&buf, "{d}", .{value}) catch return value;
    return std.fmt.parseFloat(f64, str) catch value;
}

// A calc() or math function with no keywords, as the component it folds to.
// Anything needing layout (1em) is left unevaluated.
fn calcComponent(raw: []const u8, stream: *Stream) ParseError!Component {
    const node = try parseCalc(raw, stream, &.{});
    const value = switch (node) {
        .value => |v| v,
        else => return error.Unsupported,
    };
    return value.toComponent() orelse error.Invalid;
}

fn magnitude(component: Component) f64 {
    return switch (component) {
        .number, .percent, .angle => |v| v,
        .none => unreachable,
    };
}

fn parseRgb(stream: *Stream) ParseError!Value {
    var args = try readArgs(stream);
    args.censorNan();
    if (args.legacy) {
        // Legacy channels are all numbers or all percentages.
        const tag = std.meta.activeTag(args.channels[0]);
        for (args.channels) |channel| {
            if (std.meta.activeTag(channel) != tag) {
                return error.Invalid;
            }
        }
    }

    var channels: [3]?f64 = undefined;
    var missing = false;
    for (args.channels, &channels) |component, *channel| {
        channel.* = switch (component) {
            .number => |n| std.math.clamp(n, 0, 255),
            .percent => |p| std.math.clamp(p / 100 * 255, 0, 255),
            .none => null,
            .angle => return error.Invalid,
        };
        if (channel.* == null) missing = true;
    }
    const alpha = try parseAlpha(args.alpha);
    if (missing or alpha == null) {
        return .{ .missing = .{ .function = .rgb, .channels = channels, .alpha = alpha } };
    }
    return .{ .rgb = .{ .r = channels[0].?, .g = channels[1].?, .b = channels[2].?, .alpha = alpha.? } };
}

fn parseAlpha(component: ?Component) ParseError!?f64 {
    return switch (component orelse return 1) {
        .number => |n| std.math.clamp(n, 0, 1),
        .percent => |p| std.math.clamp(p / 100, 0, 1),
        .none => null,
        .angle => error.Invalid,
    };
}

fn parseHslLike(stream: *Stream, function: @FieldType(Missing, "function")) ParseError!Value {
    var args = try readArgs(stream);
    args.censorNan();
    if (args.legacy and function == .hwb) {
        return error.Invalid;
    }

    var channels: [3]?f64 = undefined;
    channels[0] = switch (args.channels[0]) {
        // Hue normalization sends infinities to 0 too.
        .number, .angle => |h| if (std.math.isFinite(h)) h else 0,
        .none => null,
        .percent => return error.Invalid,
    };
    for (args.channels[1..], channels[1..]) |component, *channel| {
        channel.* = switch (component) {
            .percent => |p| p,
            // Legacy hsl() only takes percentages.
            .number => |n| if (args.legacy) return error.Invalid else n,
            .none => null,
            .angle => return error.Invalid,
        };
    }
    // Negative saturation clamps to 0 at parse time.
    if (function == .hsl) {
        if (channels[1]) |*s| s.* = @max(s.*, 0);
    }

    const alpha = try parseAlpha(args.alpha);
    const hue = channels[0] orelse return missingValue(function, channels, alpha);
    const second = channels[1] orelse return missingValue(function, channels, alpha);
    const third = channels[2] orelse return missingValue(function, channels, alpha);
    const a = alpha orelse return missingValue(function, channels, alpha);

    const polar: Rgb.Polar = switch (function) {
        .hsl => .{ .function = .hsl, .channels = .{ hue, std.math.clamp(second, 0, 100), std.math.clamp(third, 0, 100) } },
        .hwb => .{ .function = .hwb, .channels = .{ hue, @max(second, 0), @max(third, 0) } },
        .rgb => unreachable,
    };
    const rgb = switch (polar.function) {
        .hsl => color_space.hslToSrgb(hue, polar.channels[1] / 100, polar.channels[2] / 100),
        .hwb => color_space.hwbToSrgb(hue, polar.channels[1] / 100, polar.channels[2] / 100),
    };
    return .{ .rgb = .{
        .r = std.math.clamp(rgb[0] * 255, 0, 255),
        .g = std.math.clamp(rgb[1] * 255, 0, 255),
        .b = std.math.clamp(rgb[2] * 255, 0, 255),
        .alpha = a,
        .polar = polar,
    } };
}

fn parseSpace(stream: *Stream, function: Space.Function) ParseError!Value {
    var profile: Space.Profile = .srgb;
    if (function == .color) {
        const raw = switch (stream.next() orelse return error.Invalid) {
            .ident => |raw| raw,
            else => return error.Invalid,
        };
        profile = Space.Profile.parse(raw) orelse return error.Invalid;
    }

    const args = try readArgs(stream);
    if (args.legacy) {
        return error.Invalid;
    }

    var space: Space = .{ .function = function, .profile = profile, .channels = undefined, .alpha = .{ .value = 1 } };
    for (args.channels, &space.channels, 0..) |component, *channel, i| {
        const is_hue = space.kind(i) == .hue;
        switch (component) {
            .none => channel.* = .none,
            .angle => if (is_hue == false) return error.Invalid,
            .percent => if (is_hue) return error.Invalid,
            .number => {},
        }
        if (component == .none) {
            continue;
        }
        if (args.calc[i]) {
            channel.* = .{ .calc = .{ .value = magnitude(component), .unit = switch (component) {
                .number => .number,
                .percent => .percent,
                .angle => .angle,
                .none => unreachable,
            } } };
            continue;
        }
        const value = if (component == .percent) magnitude(component) / 100 * space.percentScale(i) else magnitude(component);
        channel.* = .{ .value = space.clampChannel(i, value) };
    }

    if (args.alpha) |alpha| {
        space.alpha = switch (alpha) {
            .none => .none,
            .angle => return error.Invalid,
            .number, .percent => if (args.calc[3])
                .{ .calc = .{ .value = magnitude(alpha), .unit = if (alpha == .percent) .percent else .number } }
            else
                .{ .value = (try parseAlpha(alpha)).? },
        };
    }
    return .{ .space = space };
}

fn missingValue(function: @FieldType(Missing, "function"), channels: [3]?f64, alpha: ?f64) Value {
    return .{ .missing = .{ .function = function, .channels = channels, .alpha = alpha } };
}

/// After `<function>(from`.
fn parseRelative(stream: *Stream, function: Relative.Function) ParseError!Value {
    const relative = try stream.arena.create(Relative);
    relative.* = .{ .function = function, .origin = try parseValue(stream, true), .channels = undefined, .alpha = null };
    if (function == .color) {
        const raw = switch (stream.next() orelse return error.Invalid) {
            .ident => |raw| raw,
            else => return error.Invalid,
        };
        relative.profile = Space.Profile.parse(raw) orelse return error.Invalid;
    }

    for (&relative.channels, 0..) |*arg, i| {
        arg.* = try parseRelativeArg(stream, relative.names(), relative.isHue(i));
    }
    // An unclosed function at the end of the input closes there.
    const token = stream.next() orelse return .{ .relative = relative };
    switch (token) {
        .close_parenthesis => {},
        .delim => |d| {
            if (d != '/') return error.Invalid;
            relative.alpha = try parseRelativeArg(stream, relative.names(), false);
            if (stream.next()) |close| {
                if (close != .close_parenthesis) return error.Invalid;
            }
        },
        else => return error.Invalid,
    }
    return .{ .relative = relative };
}

fn parseRelativeArg(stream: *Stream, names: *const [4][]const u8, hue: bool) ParseError!Relative.Arg {
    const token = stream.next() orelse return error.Invalid;
    const arg: Relative.Arg = switch (token) {
        .ident => |raw| blk: {
            var buf: [8]u8 = undefined;
            const name = lowerName(raw, &buf) orelse return error.Invalid;
            if (std.mem.eql(u8, name, "none")) {
                return .none;
            }
            const index = Calc.keyword(names, name) orelse return error.Invalid;
            break :blk .{ .plain = .{ .keyword = index } };
        },
        .function => |raw| .{ .calc = try parseCalc(raw, stream, names) },
        else => .{ .plain = .{ .value = .fromComponent(try numeric(token)) } },
    };
    // Keywords are numbers: a hue takes an angle too, the rest a percentage.
    const t = Calc.typeOf(arg.node().?) catch return error.Invalid;
    const allowed = t.eql(.number) or (if (hue) t.eql(.angle) else t.eql(.percentage));
    if (allowed == false) {
        return error.Invalid;
    }
    return arg;
}

/// After `color-mix(`.
fn parseMix(stream: *Stream) ParseError!Value {
    const mix = try stream.arena.create(Mix);
    mix.* = .{ .items = &.{} };
    if (stream.skipIdent("in")) {
        try parseInterpolation(stream, mix);
        if ((stream.next() orelse return error.Invalid) != .comma) {
            return error.Invalid;
        }
    }

    var items: std.ArrayList(Mix.Item) = .empty;
    while (true) {
        var item: Mix.Item = .{ .color = undefined, .percent = null };
        var has_color = false;
        // A color and an optional percentage, in either order.
        for (0..2) |_| {
            const token = stream.peek() orelse break;
            switch (token) {
                .comma, .close_parenthesis => break,
                else => {},
            }
            if (isPercent(token)) {
                if (item.percent != null) return error.Invalid;
                item.percent = try parseMixPercent(stream);
            } else {
                if (has_color) return error.Invalid;
                item.color = try parseValue(stream, true);
                has_color = true;
            }
        }
        if (has_color == false) {
            return error.Invalid;
        }
        try items.append(stream.arena, item);
        // An unclosed function at the end of the input closes there.
        const separator = stream.next() orelse break;
        switch (separator) {
            .close_parenthesis => break,
            .comma => {},
            else => return error.Invalid,
        }
    }
    mix.items = items.items;
    return .{ .mix = mix };
}

fn parseInterpolation(stream: *Stream, mix: *Mix) ParseError!void {
    const raw = switch (stream.next() orelse return error.Invalid) {
        .ident => |raw| raw,
        else => return error.Invalid,
    };
    var buf: [24]u8 = undefined;
    const name = lowerName(raw, &buf) orelse return error.Invalid;
    mix.space = if (std.mem.eql(u8, name, "xyz")) .@"xyz-d65" else std.meta.stringToEnum(color_space.Space, name) orelse return error.Invalid;

    const hue_raw = switch (stream.peek() orelse return) {
        .ident => |hue_raw| hue_raw,
        else => return,
    };
    if (mix.space.hueIndex() == null) {
        return error.Invalid;
    }
    var hue_buf: [16]u8 = undefined;
    mix.hue = std.meta.stringToEnum(Mix.Hue, lowerName(hue_raw, &hue_buf) orelse return error.Invalid) orelse return error.Invalid;
    _ = stream.next();
    if (stream.skipIdent("hue") == false) {
        return error.Invalid;
    }
}

fn isPercent(token: Tokenizer.Token) bool {
    return switch (token) {
        .percentage => true,
        .function => |raw| blk: {
            var buf: [8]u8 = undefined;
            const name = lowerName(raw, &buf) orelse break :blk false;
            break :blk std.mem.eql(u8, name, "calc") or std.meta.stringToEnum(Calc.Function, name) != null;
        },
        else => false,
    };
}

fn parseMixPercent(stream: *Stream) ParseError!Mix.Percent {
    const token = stream.next().?;
    if (token == .function) {
        const node = try parseCalc(token.function, stream, &.{});
        const value = switch (node) {
            .value => |v| v,
            else => return error.Unsupported,
        };
        if (value.type.eql(.percentage) == false) {
            return error.Invalid;
        }
        return .{ .value = std.math.clamp(value.value, 0, 100), .calc = true };
    }
    const percent = magnitude(try numeric(token));
    if (percent < 0 or percent > 100) {
        return error.Invalid;
    }
    return .{ .value = percent, .calc = false };
}

/// A parsed calc() or math function, simplified.
fn parseCalc(raw: []const u8, stream: *Stream, names: []const []const u8) ParseError!Calc.Node {
    var buf: [8]u8 = undefined;
    const name = lowerName(raw, &buf) orelse return error.Unsupported;
    const node = try calcFunctionBody(name, stream, names);
    return Calc.simplify(stream.arena, node);
}

// What follows the name of calc() or a math function.
fn calcFunctionBody(name: []const u8, stream: *Stream, names: []const []const u8) ParseError!Calc.Node {
    if (std.mem.eql(u8, name, "calc")) {
        return calcBlock(stream, names);
    }
    const function = std.meta.stringToEnum(Calc.Function, name) orelse return error.Unsupported;
    stream.math_depth +|= 1;
    defer stream.math_depth -|= 1;
    var args: std.ArrayList(Calc.Node) = .empty;
    while (true) {
        try args.append(stream.arena, try calcSum(stream, names));
        const token = stream.next() orelse break;
        switch (token) {
            .comma => {},
            .close_parenthesis => break,
            else => return error.Invalid,
        }
    }
    const node: Calc.Node = .{ .math = .{ .function = function, .args = args.items } };
    _ = try Calc.typeOf(node);
    return node;
}

// A sum, closed by `)` (or the end of the input).
fn calcBlock(stream: *Stream, names: []const []const u8) ParseError!Calc.Node {
    const result = try calcSum(stream, names);
    if (stream.next()) |token| {
        if (token != .close_parenthesis) {
            return error.Invalid;
        }
    }
    return result;
}

fn calcSum(stream: *Stream, names: []const []const u8) ParseError!Calc.Node {
    const first = try calcProduct(stream, names);
    var terms: std.ArrayList(Calc.Node) = .empty;
    while (stream.peek()) |token| {
        const op = switch (token) {
            .delim => |d| if (d == '+' or d == '-') d else break,
            else => break,
        };
        _ = stream.next();
        const rhs = try calcProduct(stream, names);
        if (terms.items.len == 0) {
            try terms.append(stream.arena, first);
        }
        try terms.append(stream.arena, if (op == '+') rhs else .{ .negate = try Calc.box(stream.arena, rhs) });
    }
    if (terms.items.len == 0) {
        return first;
    }
    const sum: Calc.Node = .{ .sum = terms.items };
    _ = try Calc.typeOf(sum);
    return sum;
}

fn calcProduct(stream: *Stream, names: []const []const u8) ParseError!Calc.Node {
    const first = try calcValue(stream, names);
    var factors: std.ArrayList(Calc.Node) = .empty;
    while (stream.peek()) |token| {
        const op = switch (token) {
            .delim => |d| if (d == '*' or d == '/') d else break,
            else => break,
        };
        _ = stream.next();
        const rhs = try calcValue(stream, names);
        if (factors.items.len == 0) {
            try factors.append(stream.arena, first);
        }
        try factors.append(stream.arena, if (op == '*') rhs else .{ .invert = try Calc.box(stream.arena, rhs) });
    }
    if (factors.items.len == 0) {
        return first;
    }
    return .{ .product = factors.items };
}

fn calcValue(stream: *Stream, names: []const []const u8) ParseError!Calc.Node {
    const token = stream.next() orelse return error.Invalid;
    switch (token) {
        .parenthesis_block => return calcBlock(stream, names),
        .function => |raw| {
            var buf: [8]u8 = undefined;
            const name = lowerName(raw, &buf) orelse return error.Unsupported;
            return calcFunctionBody(name, stream, names);
        },
        .ident => |raw| {
            var buf: [16]u8 = undefined;
            const name = lowerName(raw, &buf) orelse return error.Invalid;
            const constants = [_]struct { []const u8, f64 }{
                .{ "e", std.math.e },
                .{ "pi", std.math.pi },
                .{ "infinity", std.math.inf(f64) },
                .{ "-infinity", -std.math.inf(f64) },
                .{ "nan", std.math.nan(f64) },
            };
            for (constants) |constant| {
                if (std.mem.eql(u8, name, constant[0])) {
                    return .{ .value = .{ .value = constant[1], .type = .number } };
                }
            }
            const index = Calc.keyword(names, name) orelse return error.Invalid;
            return .{ .keyword = index };
        },
        // A length can't be a channel, but a math function can make a
        // number of one that only layout resolves: sign(1em - 10px).
        .dimension => return .{ .value = .fromComponent(numeric(token) catch {
            return if (stream.math_depth > 0) error.Unsupported else error.Invalid;
        }) },
        else => return .{ .value = .fromComponent(try numeric(token)) },
    }
}

/// calc() trees. A relative color's channels refer to the origin's by
/// keyword, so their calculation waits until computed-value time.
/// https://drafts.csswg.org/css-values-4/#calc-func
const Calc = struct {
    /// The powers of the dimensions: angle / angle is a number.
    const Type = struct {
        angles: i8 = 0,
        percents: i8 = 0,

        const number: Type = .{};
        const percentage: Type = .{ .percents = 1 };
        const angle: Type = .{ .angles = 1 };

        fn eql(self: Type, other: Type) bool {
            return self.angles == other.angles and self.percents == other.percents;
        }

        fn times(self: Type, other: Type) Type {
            return .{ .angles = self.angles +| other.angles, .percents = self.percents +| other.percents };
        }

        fn inverse(self: Type) Type {
            return .{ .angles = 0 -| self.angles, .percents = 0 -| self.percents };
        }
    };

    const Numeric = struct {
        value: f64,
        type: Type,

        fn fromComponent(component: Component) Numeric {
            return switch (component) {
                .number => |v| .{ .value = v, .type = .number },
                .percent => |v| .{ .value = v, .type = .percentage },
                .angle => |v| .{ .value = v, .type = .angle },
                .none => unreachable,
            };
        }

        fn toComponent(self: Numeric) ?Component {
            if (self.type.eql(.number)) return .{ .number = self.value };
            if (self.type.eql(.percentage)) return .{ .percent = self.value };
            if (self.type.eql(.angle)) return .{ .angle = self.value };
            return null;
        }
    };

    const Node = union(enum) {
        value: Numeric,
        // an index into the keyword names
        keyword: u2,
        sum: []const Node,
        product: []const Node,
        negate: *const Node,
        invert: *const Node,
        math: struct { function: Function, args: []const Node },
    };

    const Function = enum { sin, cos, tan, asin, acos, atan, atan2, pow, sqrt, hypot, exp, log, abs, sign, min, max, clamp };

    fn box(arena: Allocator, node: Node) Allocator.Error!*const Node {
        const ptr = try arena.create(Node);
        ptr.* = node;
        return ptr;
    }

    fn keyword(names: []const []const u8, name: []const u8) ?u2 {
        for (names, 0..) |n, i| {
            if (std.mem.eql(u8, n, name)) return @intCast(i);
        }
        return null;
    }

    /// Fails for a sum of mismatched types or a math function given the
    /// wrong arguments.
    fn typeOf(node: Node) error{Invalid}!Type {
        switch (node) {
            .value => |v| return v.type,
            .keyword => return .number,
            .sum => |terms| {
                const first = try typeOf(terms[0]);
                for (terms[1..]) |term| {
                    if ((try typeOf(term)).eql(first) == false) return error.Invalid;
                }
                return first;
            },
            .product => |factors| {
                var result: Type = .number;
                for (factors) |factor| {
                    result = result.times(try typeOf(factor));
                }
                return result;
            },
            .negate => |child| return typeOf(child.*),
            .invert => |child| return (try typeOf(child.*)).inverse(),
            .math => |math| {
                const args = math.args;
                const arity: [2]usize = switch (math.function) {
                    .sin, .cos, .tan, .asin, .acos, .atan, .sqrt, .exp, .abs, .sign => .{ 1, 1 },
                    .atan2, .pow => .{ 2, 2 },
                    .log => .{ 1, 2 },
                    .clamp => .{ 3, 3 },
                    .hypot, .min, .max => .{ 1, std.math.maxInt(usize) },
                };
                if (args.len < arity[0] or args.len > arity[1]) return error.Invalid;
                const first = try typeOf(args[0]);
                for (args[1..]) |arg| {
                    if ((try typeOf(arg)).eql(first) == false) return error.Invalid;
                }
                return switch (math.function) {
                    .sin, .cos, .tan => if (first.eql(.number) or first.eql(.angle)) .number else error.Invalid,
                    .asin, .acos, .atan => if (first.eql(.number)) .angle else error.Invalid,
                    .atan2 => .angle,
                    .pow, .sqrt, .exp, .log => if (first.eql(.number)) .number else error.Invalid,
                    .sign => .number,
                    .abs, .hypot, .min, .max, .clamp => first,
                };
            },
        }
    }

    // https://drafts.csswg.org/css-values-4/#calc-simplification
    fn simplify(arena: Allocator, node: Node) Allocator.Error!Node {
        switch (node) {
            .value, .keyword => return node,
            .negate => |child| {
                const inner = try simplify(arena, child.*);
                return switch (inner) {
                    .value => |v| .{ .value = .{ .value = -v.value, .type = v.type } },
                    .negate => |grandchild| grandchild.*,
                    else => .{ .negate = try box(arena, inner) },
                };
            },
            .invert => |child| {
                const inner = try simplify(arena, child.*);
                return switch (inner) {
                    .value => |v| .{ .value = .{ .value = 1 / v.value, .type = v.type.inverse() } },
                    .invert => |grandchild| grandchild.*,
                    else => .{ .invert = try box(arena, inner) },
                };
            },
            .sum => |terms| {
                // Values first, one per type, then the rest in order.
                var values: std.ArrayList(Numeric) = .empty;
                var rest: std.ArrayList(Node) = .empty;
                for (terms) |term| {
                    const inner = try simplify(arena, term);
                    const single = [_]Node{inner};
                    const flat: []const Node = if (inner == .sum) inner.sum else &single;
                    for (flat) |n| {
                        if (n != .value) {
                            try rest.append(arena, n);
                            continue;
                        }
                        for (values.items) |*v| {
                            if (v.type.eql(n.value.type)) {
                                v.value += n.value.value;
                                break;
                            }
                        } else try values.append(arena, n.value);
                    }
                }
                var result: std.ArrayList(Node) = .empty;
                for (values.items) |v| {
                    try result.append(arena, .{ .value = v });
                }
                try result.appendSlice(arena, rest.items);
                if (result.items.len == 1) return result.items[0];
                return .{ .sum = result.items };
            },
            .product => |factors| {
                // The values multiplied into one coefficient, first.
                var coefficient: ?Numeric = null;
                var rest: std.ArrayList(Node) = .empty;
                for (factors) |factor| {
                    const inner = try simplify(arena, factor);
                    const single = [_]Node{inner};
                    const flat: []const Node = if (inner == .product) inner.product else &single;
                    for (flat) |n| {
                        if (n != .value) {
                            try rest.append(arena, n);
                            continue;
                        }
                        coefficient = if (coefficient) |c| .{ .value = c.value * n.value.value, .type = c.type.times(n.value.type) } else n.value;
                    }
                }
                if (rest.items.len == 0) return .{ .value = coefficient.? };
                if (coefficient) |c| {
                    // 1 / l is written as an inversion
                    if (c.value != 1 or c.type.eql(.number) == false) {
                        try rest.insert(arena, 0, .{ .value = c });
                    }
                }
                if (rest.items.len == 1) return rest.items[0];
                return .{ .product = rest.items };
            },
            .math => |math| {
                const args = try arena.alloc(Node, math.args.len);
                var constant = true;
                for (math.args, args) |arg, *out| {
                    out.* = try simplify(arena, arg);
                    if (out.* != .value) constant = false;
                }
                const simplified: Node = .{ .math = .{ .function = math.function, .args = args } };
                if (constant == false) return simplified;
                return .{ .value = .{ .value = evaluate(simplified, @splat(0)), .type = typeOf(simplified) catch unreachable } };
            },
        }
    }

    /// The value, with `keywords` for the origin's channels and alpha.
    /// Angles are in degrees.
    fn evaluate(node: Node, keywords: [4]f64) f64 {
        switch (node) {
            .value => |v| return v.value,
            .keyword => |k| return keywords[k],
            .sum => |terms| {
                var result: f64 = 0;
                for (terms) |term| result += evaluate(term, keywords);
                return result;
            },
            .product => |factors| {
                var result: f64 = 1;
                for (factors) |factor| result *= evaluate(factor, keywords);
                return result;
            },
            .negate => |child| return -evaluate(child.*, keywords),
            .invert => |child| return 1 / evaluate(child.*, keywords),
            .math => |math| {
                const args = math.args;
                const a = evaluate(args[0], keywords);
                return switch (math.function) {
                    .sin, .cos, .tan => blk: {
                        const radians = if ((typeOf(args[0]) catch unreachable).eql(.angle)) std.math.degreesToRadians(a) else a;
                        break :blk switch (math.function) {
                            .sin => @sin(radians),
                            .cos => @cos(radians),
                            else => @tan(radians),
                        };
                    },
                    .asin => std.math.radiansToDegrees(std.math.asin(a)),
                    .acos => std.math.radiansToDegrees(std.math.acos(a)),
                    .atan => std.math.radiansToDegrees(std.math.atan(a)),
                    .atan2 => std.math.radiansToDegrees(std.math.atan2(a, evaluate(args[1], keywords))),
                    .pow => std.math.pow(f64, a, evaluate(args[1], keywords)),
                    .sqrt => @sqrt(a),
                    .exp => @exp(a),
                    .log => if (args.len == 2) @log(a) / @log(evaluate(args[1], keywords)) else @log(a),
                    .abs => @abs(a),
                    .sign => std.math.sign(a),
                    .hypot => blk: {
                        var sum: f64 = 0;
                        for (args) |arg| {
                            const v = evaluate(arg, keywords);
                            sum += v * v;
                        }
                        break :blk @sqrt(sum);
                    },
                    .min, .max => blk: {
                        var result = a;
                        for (args[1..]) |arg| {
                            const v = evaluate(arg, keywords);
                            result = if (math.function == .min) @min(result, v) else @max(result, v);
                        }
                        break :blk result;
                    },
                    .clamp => @max(a, @min(evaluate(args[1], keywords), evaluate(args[2], keywords))),
                };
            },
        }
    }

    const Wrap = enum {
        // the top level: calc(...)
        calc,
        // inside a sum or product: (...)
        parens,
        // a bare value or keyword, or a math function's argument
        bare,
    };

    // https://drafts.csswg.org/css-values-4/#serialize-a-calculation-tree
    fn write(node: Node, names: *const [4][]const u8, wrap: Wrap, writer: *Io.Writer) Io.Writer.Error!void {
        switch (node) {
            .value, .keyword => {
                if (wrap == .calc) try writer.writeAll("calc(");
                if (node == .keyword) {
                    try writer.writeAll(names[node.keyword]);
                } else {
                    try writeCalcNumber(writer, node.value.value);
                    if (node.value.type.eql(.percentage)) try writer.writeByte('%');
                    if (node.value.type.eql(.angle)) try writer.writeAll("deg");
                }
                if (wrap == .calc) try writer.writeByte(')');
            },
            .math => |math| {
                try writer.print("{t}(", .{math.function});
                for (math.args, 0..) |arg, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try write(arg, names, .bare, writer);
                }
                try writer.writeByte(')');
            },
            .sum, .product, .negate, .invert => {
                try writer.writeAll(switch (wrap) {
                    .calc => "calc(",
                    .parens => "(",
                    .bare => "",
                });
                switch (node) {
                    .sum => |terms| for (terms, 0..) |term, i| {
                        if (i > 0 and term == .negate) {
                            try writer.writeAll(" - ");
                            try write(term.negate.*, names, .parens, writer);
                            continue;
                        }
                        if (i > 0) try writer.writeAll(" + ");
                        try write(term, names, .parens, writer);
                    },
                    .product => |factors| for (factors, 0..) |factor, i| {
                        if (i > 0 and factor == .invert) {
                            try writer.writeAll(" / ");
                            try write(factor.invert.*, names, .parens, writer);
                            continue;
                        }
                        if (i > 0) try writer.writeAll(" * ");
                        try write(factor, names, .parens, writer);
                    },
                    .negate => |child| {
                        try writer.writeAll("-1 * ");
                        try write(child.*, names, .parens, writer);
                    },
                    .invert => |child| {
                        try writer.writeAll("1 / ");
                        try write(child.*, names, .parens, writer);
                    },
                    else => unreachable,
                }
                if (wrap != .bare) try writer.writeByte(')');
            },
        }
    }
};

fn expectSerialized(input: []const u8, specified: ?[]const u8, computed: []const u8) !void {
    defer testing.reset();
    const parsed = try parse(testing.arena_allocator, input);
    if (parsed != .value) {
        std.debug.print("{s}: {t}\n", .{ input, parsed });
        return error.TestUnexpectedResult;
    }
    var buf: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try parsed.value.writeSpecified(&writer);
    try std.testing.expectEqualStrings(specified orelse computed, writer.buffered());
    writer = .fixed(&buf);
    try parsed.value.writeComputed(&writer);
    try std.testing.expectEqualStrings(computed, writer.buffered());
}

test "color: parse and serialize" {
    try expectSerialized("red", "red", "rgb(255, 0, 0)");
    try expectSerialized(" TransParent\n", "transparent", "rgba(0, 0, 0, 0)");
    try expectSerialized("/**/CyAn", "cyan", "rgb(0, 255, 255)");
    try expectSerialized("currentColor", "currentcolor", "currentcolor");
    try expectSerialized("ButtonFace", "buttonface", "buttonface");
    try expectSerialized("#234", null, "rgb(34, 51, 68)");
    try expectSerialized("#FEDCBA", null, "rgb(254, 220, 186)");
    try expectSerialized("#ffffff80", null, "rgba(255, 255, 255, 0.5)");
    try expectSerialized("rgb(-51, 306, 0)", null, "rgb(0, 255, 0)");
    try expectSerialized("rgb(42%, 3%, 50%)", null, "rgb(107, 8, 128)");
    try expectSerialized("rgb(/* R */0, /* G */51, /* B */255)", null, "rgb(0, 51, 255)");
    try expectSerialized("r\\67 b(00, 51, 102)", null, "rgb(0, 51, 102)");
    try expectSerialized("rgba(0, 51, 255, 0.42)", null, "rgba(0, 51, 255, 0.42)");
    try expectSerialized("rgba(0, 51, 255, 37)", null, "rgb(0, 51, 255)");
    try expectSerialized("rgb(250% 51 40%)", null, "rgb(255, 51, 102)");
    try expectSerialized("rgb(0 0 0 / 50%)", null, "rgba(0, 0, 0, 0.5)");
    try expectSerialized("rgb(calc(infinity), 0, 0)", null, "rgb(255, 0, 0)");
    try expectSerialized("rgba(0, 0, 0, calc(0 / 0))", null, "rgba(0, 0, 0, 0)");
    try expectSerialized("rgb(calc(10 + 20 * 2) 0 0)", null, "rgb(50, 0, 0)");
    try expectSerialized("rgb(128 none none)", "rgb(128, 0, 0)", "color(srgb 0.50196078 none none)");
    try expectSerialized("rgb(20% none none / none)", "rgba(51, 0, 0, 0)", "color(srgb 0.2 none none / none)");
    try expectSerialized("hsl(120 30% 50%)", null, "rgb(89, 166, 89)");
    try expectSerialized("hsla(-300, 100%, 37.5%, 0.2)", null, "rgba(191, 191, 0, 0.2)");
    try expectSerialized("hsl(30deg, 100%, 100%)", null, "rgb(255, 255, 255)");
    try expectSerialized("hsl(0.5turn 100% 50%)", null, "rgb(0, 255, 255)");
    try expectSerialized("hsl(0 -50% 40%)", null, "rgb(102, 102, 102)");
    try expectSerialized("hsl(calc(infinity) 100% 50%)", null, "rgb(255, 0, 0)");
    try expectSerialized("hsl(120 80% none)", "hsl(120 80 none)", "hsl(120 80% none)");
    try expectSerialized("hsl(120 100% 50% / none)", "hsl(120 100 50 / none)", "hsl(120 100% 50% / none)");
    try expectSerialized("hwb(320deg 30% 40%)", null, "rgb(153, 77, 128)");
    try expectSerialized("hwb(0 70% 60%)", null, "rgb(137, 137, 137)");
    try expectSerialized("hwb(none none none / none)", null, "hwb(none none none / none)");
}

test "color: CSS Color 4 spaces" {
    try expectSerialized("lab(0 0 0 / 1)", "lab(0 0 0)", "lab(0 0 0)");
    try expectSerialized("lab(400 0 10/50%)", "lab(100 0 10 / 0.5)", "lab(100 0 10 / 0.5)");
    try expectSerialized("lab(50% 50% -20%)", "lab(50 62.5 -25)", "lab(50 62.5 -25)");
    try expectSerialized("lab(calc(50 * 3) calc(0.5 - 1) calc(1.5) / calc(-0.5 + 1))", "lab(calc(150) calc(-0.5) calc(1.5) / calc(0.5))", "lab(100 -0.5 1.5 / 0.5)");
    try expectSerialized("lab(calc(50%) 50% 0.5)", "lab(calc(50%) 62.5 0.5)", "lab(50 62.5 0.5)");
    try expectSerialized("lab(calc(0 / 0) 0 0)", "lab(calc(NaN) 0 0)", "lab(0 0 0)");
    try expectSerialized("lab(none none none / none)", null, "lab(none none none / none)");
    try expectSerialized("oklab(50% 50% -20%)", "oklab(0.5 0.2 -0.08)", "oklab(0.5 0.2 -0.08)");
    try expectSerialized("oklab(-0.4 0 0)", "oklab(0 0 0)", "oklab(0 0 0)");
    try expectSerialized("lch(10 20 1.28rad)", "lch(10 20 73.3386)", "lch(10 20 73.3386)");
    try expectSerialized("lch(0.5 -20% -20)", "lch(0.5 0 340)", "lch(0.5 0 340)");
    try expectSerialized("lch(calc(-50 * 3) calc(0.5 + 1) calc(-20deg * 2) / calc(-0.5 * 2))", "lch(calc(-150) calc(1.5) calc(-40deg) / calc(-1))", "lch(0 1.5 320 / 0)");
    try expectSerialized("lch(50 calc(infinity) 0)", null, "lch(50 calc(infinity) 0)");
    try expectSerialized("lch(50 calc(-infinity) 0)", "lch(50 calc(-infinity) 0)", "lch(50 0 0)");
    try expectSerialized("lch(50 10 calc(infinity))", "lch(50 10 calc(infinity))", "lch(50 10 0)");
    try expectSerialized("oklch(20% 60% 10/0.5)", "oklch(0.2 0.24 10 / 0.5)", "oklch(0.2 0.24 10 / 0.5)");
    try expectSerialized("oklch(calc(infinity) 0 0)", "oklch(calc(infinity) 0 0)", "oklch(1 0 0)");
    try expectSerialized("color(xyz 10% none none / none)", "color(xyz-d65 0.1 none none / none)", "color(xyz-d65 0.1 none none / none)");
    try expectSerialized("COLOR(Display-P3 -200% 200 0.5 / 200%)", "color(display-p3 -2 200 0.5)", "color(display-p3 -2 200 0.5)");
    try expectSerialized("color(srgb calc(50% * 3) calc(-150% / 3) calc(50%) / calc(-50% * 3))", "color(srgb calc(150%) calc(-50%) calc(50%) / calc(-150%))", "color(srgb 1.5 -0.5 0.5 / 0)");
    try expectSerialized("color(rec2020 0 calc(-infinity) 0)", null, "color(rec2020 0 calc(-infinity) 0)");
    try expectSerialized("color(srgb 0.372222222 0.0411111 0)", "color(srgb 0.372222 0.0411111 0)", "color(srgb 0.372222 0.0411111 0)");
    try expectSerialized("lab(calc(sin(90deg) * 50) 0 0)", "lab(calc(50) 0 0)", "lab(50 0 0)");
}

test "color: relative" {
    try expectSerialized("rgb(from rebeccapurple r g b)", "rgb(from rebeccapurple r g b)", "color(srgb 0.4 0.2 0.6)");
    try expectSerialized("rgba(from rgb(20%, 40%, 60%, 80%) r 0 b / alpha)", "rgb(from rgba(51, 102, 153, 0.8) r 0 b / alpha)", "color(srgb 0.2 0 0.6 / 0.8)");
    try expectSerialized("rgb(from rebeccapurple r g none / 20%)", "rgb(from rebeccapurple r g none / 20%)", "color(srgb 0.4 0.2 none / 0.2)");
    try expectSerialized("hsl(from rebeccapurple h s none)", "hsl(from rebeccapurple h s none)", "hsl(270 50% none)");
    try expectSerialized("hsl(from rebeccapurple h 0% l)", "hsl(from rebeccapurple h 0% l)", "color(srgb 0.4 0.4 0.4)");
    try expectSerialized("hwb(from hwb(120deg 20% 50% / .5) h w b / none)", "hwb(from rgba(51, 128, 51, 0.5) h w b / none)", "hwb(120 20% 50% / none)");
    try expectSerialized("lab(from lab(50 -30 40) calc(l - 20) a b)", "lab(from lab(50 -30 40) calc(-20 + l) a b)", "lab(30 -30 40)");
    try expectSerialized("lab(from lab(50 -30 40) l calc(a / 3) calc(b / 2))", "lab(from lab(50 -30 40) l calc(0.333333 * a) calc(0.5 * b))", "lab(50 -10 20)");
    try expectSerialized("rgb(from rebeccapurple r calc(b * .5 - g * .5) 10)", "rgb(from rebeccapurple r calc((0.5 * b) - (0.5 * g)) 10)", "color(srgb 0.4 0.2 0.0392157)");
    try expectSerialized("oklch(from red calc(1 / l) c h)", "oklch(from red calc(1 / l) c h)", "oklch(1 0.257683 29.2339)");
    try expectSerialized("oklch(from oklch(0.7 0.45 30 / 40%) 2 3 400 / 500)", "oklch(from oklch(0.7 0.45 30 / 0.4) 2 3 400 / 500)", "oklch(1 3 40)");
    try expectSerialized("lab(from lab(25 none 50) l a b)", "lab(from lab(25 none 50) l a b)", "lab(25 none 50)");
    try expectSerialized("color(from color(srgb 0.25 0.5 0.75) rec2020 r g b)", "color(from color(srgb 0.25 0.5 0.75) rec2020 r g b)", "color(rec2020 0.420493 0.518024 0.741381)");
    try expectSerialized("color(from color(srgb 0.25 0.5 0.75) srgb-linear r g b)", "color(from color(srgb 0.25 0.5 0.75) srgb-linear r g b)", "color(srgb-linear 0.0508761 0.214041 0.522522)");
    try expectSerialized("color(from color(xyz 7 -20.5 100) xyz x y z)", "color(from color(xyz-d65 7 -20.5 100) xyz-d65 x y z)", "color(xyz-d65 7 -20.5 100)");
    try expectSerialized("hsl(from hsl(50 50 50) h s calc((sin(l * (50rad / (50deg * (180 / pi)))) + 1) * 50))", "hsl(from rgb(191, 170, 64) h s calc(50 * (1 + sin(l))))", "color(srgb 0.553219 0.49175 0.184406)");
    try expectSerialized("hsl(from lab(100 104.3 -50.9) h s l)", "hsl(from lab(100 104.3 -50.9) h s l)", "color(srgb 1.5935 0.587759 1.40555)");
    try expectSerialized("hwb(from lab(100 104.3 -50.9) h w b)", "hwb(from lab(100 104.3 -50.9) h w b)", "color(srgb 1.5935 0.587759 1.40555)");
    try expectSerialized("rgb(from currentcolor r g b)", "rgb(from currentcolor r g b)", "rgb(from currentcolor r g b)");
}

test "color: color-mix" {
    try expectSerialized("color-mix(in srgb, red, blue)", "color-mix(in srgb, red, blue)", "color(srgb 0.5 0 0.5)");
    try expectSerialized("color-mix(in srgb, 70% red, 50% blue)", "color-mix(in srgb, red 70%, blue 50%)", "color(srgb 0.583333 0 0.416667)");
    try expectSerialized("color-mix(in hsl, red 50%, blue)", "color-mix(in hsl, red, blue)", "color(srgb 1 0 1)");
    try expectSerialized("color-mix(in srgb, red 10%, blue)", "color-mix(in srgb, red 10%, blue 90%)", "color(srgb 0.1 0 0.9)");
    try expectSerialized("color-mix(in srgb, red calc(10%), blue)", "color-mix(in srgb, red calc(10%), blue)", "color(srgb 0.1 0 0.9)");
    try expectSerialized("color-mix(in oklab, red, blue)", "color-mix(red, blue)", "oklab(0.539985 0.096203 -0.0928409)");
    try expectSerialized("color-mix(in lch longer hue, red, blue)", "color-mix(in lch longer hue, red, blue)", "lch(41.9294 119.019 171.111)");
    try expectSerialized("color-mix(in xyz, red, blue)", "color-mix(in xyz-d65, red, blue)", "color(xyz-d65 0.296436 0.142416 0.484931)");
    try expectSerialized("color-mix(in srgb, red 0%, blue 0%)", "color-mix(in srgb, red 0%, blue 0%)", "color(srgb 0.5 0 0.5 / 0)");
    try expectSerialized("color-mix(in srgb, red, green, blue)", "color-mix(in srgb, red, green, blue)", "color(srgb 0.333333 0.16732 0.333333)");
    try expectSerialized("color-mix(in srgb, red 0%, green 0%, blue 0%)", "color-mix(in srgb, red 0%, green 0%, blue 0%)", "color(srgb 0.25 0.12549 0.5 / 0)");
    try expectSerialized("color-mix(in srgb, transparent, color(srgb 0.3 0.4 0.5))", "color-mix(in srgb, transparent, color(srgb 0.3 0.4 0.5))", "color(srgb 0.3 0.4 0.5 / 0.5)");
    try expectSerialized("color-mix(in srgb, rgb(none 50 100), color(srgb 0.11 0.33 0.44))", "color-mix(in srgb, rgb(none 50 100), color(srgb 0.11 0.33 0.44))", "color(srgb 0.11 0.263039 0.416078)");
    try expectSerialized("color-mix(in oklch, oklab(0.5 0 0), black)", "color-mix(in oklch, oklab(0.5 0 0), black)", "oklch(0.25 0 none)");
    try expectSerialized("color-mix(in hsl, hsl(120deg 10% 20%), hsl(30deg 30% 40%))", "color-mix(in hsl, rgb(46, 56, 46), rgb(133, 102, 71))", "color(srgb 0.33 0.36 0.24)");
    try expectSerialized("color-mix(in srgb, currentcolor, red)", "color-mix(in srgb, currentcolor, red)", "color-mix(in srgb, currentcolor, red)");
}

test "color: usesSubstitution" {
    try std.testing.expect(usesSubstitution("var(--x)"));
    try std.testing.expect(usesSubstitution("1px VAR(--x)"));
    try std.testing.expect(usesSubstitution("calc(env(safe-area-inset-top) + 1px)"));
    try std.testing.expect(!usesSubstitution("1px 2px"));
    try std.testing.expect(!usesSubstitution("--var"));
}

test "color: invalid and unsupported" {
    defer testing.reset();
    const invalid = [_][]const u8{
        "",                                           " /* hey */\n",                      "4",                                            "top",
        "current-Color",                              "blac\u{212A}",                      "red blue",                                     "#12",
        "#ffg",                                       "#123456789",                        "rgb",                                          "rgb()",
        "rgb(1)",                                     "rgb(1,2,3,4,5)",                    "rgb(10%, 20, 30%)",                            "rgb(none, none, none)",
        "rgb(0, 0 0)",                                "rgb(0, 0, 0,)",                     "rgb(0, 0,, 0)",                                "rgb(0, 0, 0deg)",
        "rgb(0, 0, light)",                           "rgb(257, 0, 5 / 0)",                "hsl(10, 50%, 0)",                              "hsl(50%, 50%, 0%)",
        "hsl(0, 50, 30%)",                            "hwba(120 30% 50%)",                 "hwb(90, 50%, 50%)",                            "hsl(calc(0.56turn * -0.43turn), 47%, 4884.6%)",
        "rgba(-2, 300, 400%, -0.5)",                  "foo(1)",                            "lab(0% 0 0 1)",                                "lab(40% 0 0deg)",
        "lch(20% 10 10%)",                            "oklch(20% 10 10deg 10)",            "lab(1, 2, 3)",                                 "color(lab 20% 0 10)",
        "oklch(calc(1px * sibling-index()) 0 0)",     "color(srgb 1 1)",                   "color(srgb 0deg 0 0)",                         "color()",
        "color(1 1 1)",                               "color(displayp3 1 1 1)",            "color(srgb 1 1 1 / 0deg)",                     "rgb(from rebeccapurple r 10 10deg)",
        "rgb(from rebeccapurple l g b)",              "rgb(from rebeccapurple, r, g, b)",  "rgb(from rebeccapurple calc(r + 1%) g b)",     "hsl(from rebeccapurple 10% s l)",
        "hwb(from rebeccapurple calc(h + 1deg) w b)", "lch(from lch(.70 45 30) l c 10%)",  "color(from color(xyz 7 -20.5 100) xyz r y z)", "rgb(from inherit r g b)",
        "color-mix(in hsl, red -10%, blue)",          "color-mix(in hsl, red 150%, blue)", "color-mix(in hsl hue, red, blue)",             "color-mix(in hsl shorter, red, blue)",
        "color-mix(in hsl red, blue)",                "color-mix(in hsl, red blue)",       "color-mix(red, blue, in hsl)",                 "color-mix(in srgb, red, blue blue)",
        "color-mix(in srgb longer hue, red, blue)",   "color-mix(in srgb, inherit, red)",
    };
    for (invalid) |input| {
        std.testing.expectEqual(Parsed.invalid, try parse(testing.arena_allocator, input)) catch |err| {
            std.debug.print("expected invalid: {s}\n", .{input});
            return err;
        };
    }

    const unsupported = [_][]const u8{
        "var(--x)",                                         "rgb(var(--x), 0, 0)",                                        "red var(--x)",
        "light-dark(black, white)",                         "rgb(calc(50% + (sign(1em - 10px) * 10%)), 0%, 0%)",          "-webkit-link",
        "lch(calc(50 + (sign(1em - 10px) * 10)) 30 50deg)", "color-mix(in hsl, red calc(50% * sign(100em - 1px)), blue)", "lab(from var(--x) l a b)",
        "color-mix(in srgb, light-dark(red, blue), red)",
    };
    for (unsupported) |input| {
        std.testing.expectEqual(Parsed.unsupported, try parse(testing.arena_allocator, input)) catch |err| {
            std.debug.print("expected unsupported: {s}\n", .{input});
            return err;
        };
    }
}

const testing = @import("../testing.zig");
