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

// Conversions between the CSS Color 4 color spaces, after the spec's sample
// code: https://drafts.csswg.org/css-color-4/#color-conversion-code

const std = @import("std");

pub const Space = enum {
    srgb,
    @"srgb-linear",
    @"display-p3",
    @"display-p3-linear",
    @"a98-rgb",
    @"prophoto-rgb",
    rec2020,
    @"xyz-d50",
    @"xyz-d65",
    lab,
    lch,
    oklab,
    oklch,
    // hue in degrees, then two 0-100 values
    hsl,
    hwb,

    pub fn hueIndex(self: Space) ?usize {
        return switch (self) {
            .hsl, .hwb => 0,
            .lch, .oklch => 2,
            else => null,
        };
    }
};

/// A color whose channels are numbers in its space, null for `none`.
pub const Color = struct {
    space: Space,
    channels: [3]?f64,
    alpha: ?f64,

    fn allMissing(self: Color) bool {
        for (self.channels) |channel| {
            if (channel != null) return false;
        }
        return true;
    }
};

/// `color` in the space `to`. A component that is powerless in `to` (the
/// hue of a gray) is missing, and so is one analogous to a component missing
/// in `color`.
/// https://drafts.csswg.org/css-color-4/#interpolation-missing
pub fn convert(color: Color, to: Space) Color {
    if (color.space == to) {
        return color;
    }
    var values: [3]f64 = undefined;
    for (color.channels, &values) |channel, *value| {
        value.* = channel orelse 0;
    }
    const converted = convertValues(color.space, to, values);
    var result: Color = .{ .space = to, .channels = undefined, .alpha = color.alpha };
    for (converted, &result.channels) |value, *channel| {
        channel.* = if (std.math.isNan(value)) null else value;
    }
    carryForward(color, &result);
    return result;
}

const Category = enum { red, green, blue, lightness, colorfulness, hue, opponent_a, opponent_b, whiteness, blackness };

fn categories(space: Space) [3]Category {
    return switch (space) {
        .lab, .oklab => .{ .lightness, .opponent_a, .opponent_b },
        .lch, .oklch => .{ .lightness, .colorfulness, .hue },
        .hsl => .{ .hue, .colorfulness, .lightness },
        .hwb => .{ .hue, .whiteness, .blackness },
        else => .{ .red, .green, .blue },
    };
}

fn carryForward(from: Color, to: *Color) void {
    if (from.allMissing()) {
        to.channels = @splat(null);
        return;
    }
    const from_categories = categories(from.space);
    const to_categories = categories(to.space);
    for (from.channels, from_categories) |channel, category| {
        if (channel == null) {
            missCategory(to, to_categories, category);
        }
    }
    // Pairs that describe the same thing as a whole: a and b are chroma and
    // hue together, whiteness and blackness are colorfulness and lightness.
    const pairs = [_][2][2]Category{
        .{ .{ .opponent_a, .opponent_b }, .{ .colorfulness, .hue } },
        .{ .{ .whiteness, .blackness }, .{ .colorfulness, .lightness } },
    };
    for (pairs) |pair| {
        for ([_][2]usize{ .{ 0, 1 }, .{ 1, 0 } }) |sides| {
            if (pairMissing(from, from_categories, pair[sides[0]])) {
                for (pair[sides[1]]) |category| {
                    missCategory(to, to_categories, category);
                }
            }
        }
    }
}

fn pairMissing(color: Color, color_categories: [3]Category, pair: [2]Category) bool {
    for (pair) |category| {
        const index = std.mem.indexOfScalar(Category, &color_categories, category) orelse return false;
        if (color.channels[index] != null) return false;
    }
    return true;
}

fn missCategory(color: *Color, color_categories: [3]Category, category: Category) void {
    for (color_categories, &color.channels) |c, *channel| {
        if (c == category) channel.* = null;
    }
}

/// The values converted, with NaN for a powerless hue.
fn convertValues(from: Space, to: Space, values: [3]f64) [3]f64 {
    if (from == to) {
        return values;
    }
    if (srgbBased(from) and srgbBased(to)) {
        return fromSrgb(to, toSrgb(from, values));
    }
    return fromXyz(to, toXyz(from, values));
}

fn srgbBased(space: Space) bool {
    return space == .srgb or space == .hsl or space == .hwb;
}

fn toSrgb(from: Space, values: [3]f64) [3]f64 {
    return switch (from) {
        .srgb => values,
        .hsl => hslToSrgb(values[0], values[1] / 100, values[2] / 100),
        .hwb => hwbToSrgb(values[0], values[1] / 100, values[2] / 100),
        else => unreachable,
    };
}

fn fromSrgb(to: Space, rgb: [3]f64) [3]f64 {
    return switch (to) {
        .srgb => rgb,
        .hsl => srgbToHsl(rgb),
        .hwb => srgbToHwb(rgb),
        else => unreachable,
    };
}

fn toXyz(from: Space, values: [3]f64) [3]f64 {
    return switch (from) {
        .srgb, .hsl, .hwb => mul(lin_srgb_to_xyz, linearSrgb(toSrgb(from, values))),
        .@"srgb-linear" => mul(lin_srgb_to_xyz, values),
        .@"display-p3" => mul(lin_p3_to_xyz, linearSrgb(values)),
        .@"display-p3-linear" => mul(lin_p3_to_xyz, values),
        .@"a98-rgb" => mul(lin_a98_to_xyz, map(values, linearA98)),
        .@"prophoto-rgb" => mul(d50_to_d65, mul(lin_prophoto_to_xyz_d50, map(values, linearProphoto))),
        .rec2020 => mul(lin_2020_to_xyz, map(values, linear2020)),
        .@"xyz-d50" => mul(d50_to_d65, values),
        .@"xyz-d65" => values,
        .lab => mul(d50_to_d65, labToXyzD50(values)),
        .lch => mul(d50_to_d65, labToXyzD50(polarToOpponent(values))),
        .oklab => oklabToXyz(values),
        .oklch => oklabToXyz(polarToOpponent(values)),
    };
}

fn fromXyz(to: Space, xyz: [3]f64) [3]f64 {
    return switch (to) {
        .srgb, .hsl, .hwb => fromSrgb(to, gammaSrgb(mul(xyz_to_lin_srgb, xyz))),
        .@"srgb-linear" => mul(xyz_to_lin_srgb, xyz),
        .@"display-p3" => gammaSrgb(mul(xyz_to_lin_p3, xyz)),
        .@"display-p3-linear" => mul(xyz_to_lin_p3, xyz),
        .@"a98-rgb" => map(mul(xyz_to_lin_a98, xyz), gammaA98),
        .@"prophoto-rgb" => map(mul(xyz_d50_to_lin_prophoto, mul(d65_to_d50, xyz)), gammaProphoto),
        .rec2020 => map(mul(xyz_to_lin_2020, xyz), gamma2020),
        .@"xyz-d50" => mul(d65_to_d50, xyz),
        .@"xyz-d65" => xyz,
        .lab => xyzD50ToLab(mul(d65_to_d50, xyz)),
        .lch => opponentToPolar(xyzD50ToLab(mul(d65_to_d50, xyz)), 0.0015),
        .oklab => xyzToOklab(xyz),
        .oklch => opponentToPolar(xyzToOklab(xyz), 0.000004),
    };
}

const Matrix = [3][3]f64;

fn mul(m: Matrix, v: [3]f64) [3]f64 {
    var out: [3]f64 = undefined;
    for (m, &out) |row, *o| {
        o.* = row[0] * v[0] + row[1] * v[1] + row[2] * v[2];
    }
    return out;
}

fn map(v: [3]f64, f: fn (f64) f64) [3]f64 {
    return .{ f(v[0]), f(v[1]), f(v[2]) };
}

fn signedPow(value: f64, exponent: f64) f64 {
    return std.math.copysign(std.math.pow(f64, @abs(value), exponent), value);
}

fn linearSrgb(rgb: [3]f64) [3]f64 {
    return map(rgb, struct {
        fn f(value: f64) f64 {
            if (@abs(value) <= 0.04045) return value / 12.92;
            return signedPow((@abs(value) + 0.055) / 1.055, 2.4) * std.math.sign(value);
        }
    }.f);
}

fn gammaSrgb(rgb: [3]f64) [3]f64 {
    return map(rgb, struct {
        fn f(value: f64) f64 {
            if (@abs(value) > 0.0031308) return std.math.sign(value) * (1.055 * std.math.pow(f64, @abs(value), 1.0 / 2.4) - 0.055);
            return 12.92 * value;
        }
    }.f);
}

fn linearA98(value: f64) f64 {
    return signedPow(value, 563.0 / 256.0);
}

fn gammaA98(value: f64) f64 {
    return signedPow(value, 256.0 / 563.0);
}

fn linearProphoto(value: f64) f64 {
    if (@abs(value) <= 16.0 / 512.0) return value / 16;
    return signedPow(value, 1.8);
}

fn gammaProphoto(value: f64) f64 {
    if (@abs(value) >= 1.0 / 512.0) return signedPow(value, 1.0 / 1.8);
    return 16 * value;
}

// A plain 2.4 power (BT.1886), not the piecewise camera curve.
fn linear2020(value: f64) f64 {
    return signedPow(value, 2.4);
}

fn gamma2020(value: f64) f64 {
    return signedPow(value, 1.0 / 2.4);
}

const lin_srgb_to_xyz: Matrix = .{
    .{ 506752.0 / 1228815.0, 87881.0 / 245763.0, 12673.0 / 70218.0 },
    .{ 87098.0 / 409605.0, 175762.0 / 245763.0, 12673.0 / 175545.0 },
    .{ 7918.0 / 409605.0, 87881.0 / 737289.0, 1001167.0 / 1053270.0 },
};

const xyz_to_lin_srgb: Matrix = .{
    .{ 12831.0 / 3959.0, -329.0 / 214.0, -1974.0 / 3959.0 },
    .{ -851781.0 / 878810.0, 1648619.0 / 878810.0, 36519.0 / 878810.0 },
    .{ 705.0 / 12673.0, -2585.0 / 12673.0, 705.0 / 667.0 },
};

const lin_p3_to_xyz: Matrix = .{
    .{ 608311.0 / 1250200.0, 189793.0 / 714400.0, 198249.0 / 1000160.0 },
    .{ 35783.0 / 156275.0, 247089.0 / 357200.0, 198249.0 / 2500400.0 },
    .{ 0, 32229.0 / 714400.0, 5220557.0 / 5000800.0 },
};

const xyz_to_lin_p3: Matrix = .{
    .{ 446124.0 / 178915.0, -333277.0 / 357830.0, -72051.0 / 178915.0 },
    .{ -14852.0 / 17905.0, 63121.0 / 35810.0, 423.0 / 17905.0 },
    .{ 11844.0 / 330415.0, -50337.0 / 660830.0, 316169.0 / 330415.0 },
};

const lin_a98_to_xyz: Matrix = .{
    .{ 573536.0 / 994567.0, 263643.0 / 1420810.0, 187206.0 / 994567.0 },
    .{ 591459.0 / 1989134.0, 6239551.0 / 9945670.0, 374412.0 / 4972835.0 },
    .{ 53769.0 / 1989134.0, 351524.0 / 4972835.0, 4929758.0 / 4972835.0 },
};

const xyz_to_lin_a98: Matrix = .{
    .{ 1829569.0 / 896150.0, -506331.0 / 896150.0, -308931.0 / 896150.0 },
    .{ -851781.0 / 878810.0, 1648619.0 / 878810.0, 36519.0 / 878810.0 },
    .{ 16779.0 / 1248040.0, -147721.0 / 1248040.0, 1266979.0 / 1248040.0 },
};

const lin_prophoto_to_xyz_d50: Matrix = .{
    .{ 0.79776664490064230, 0.13518129740053308, 0.03134773412839220 },
    .{ 0.28807482881940130, 0.71183523424187300, 0.00008993693872564 },
    .{ 0, 0, 0.82510460251046020 },
};

const xyz_d50_to_lin_prophoto: Matrix = .{
    .{ 1.34578688164715830, -0.25557208737979464, -0.05110186497554526 },
    .{ -0.54463070512490190, 1.50824774284514680, 0.02052744743642139 },
    .{ 0, 0, 1.21196754563894520 },
};

const lin_2020_to_xyz: Matrix = .{
    .{ 63426534.0 / 99577255.0, 20160776.0 / 139408157.0, 47086771.0 / 278816314.0 },
    .{ 26158966.0 / 99577255.0, 472592308.0 / 697040785.0, 8267143.0 / 139408157.0 },
    .{ 0, 19567812.0 / 697040785.0, 295819943.0 / 278816314.0 },
};

const xyz_to_lin_2020: Matrix = .{
    .{ 30757411.0 / 17917100.0, -6372589.0 / 17917100.0, -4539589.0 / 17917100.0 },
    .{ -19765991.0 / 29648200.0, 47925759.0 / 29648200.0, 467509.0 / 29648200.0 },
    .{ 792561.0 / 44930125.0, -1921689.0 / 44930125.0, 42328811.0 / 44930125.0 },
};

// Bradford chromatic adaptation
const d65_to_d50: Matrix = .{
    .{ 1.0479297925449969, 0.022946870601609652, -0.05019226628920524 },
    .{ 0.02962780877005599, 0.9904344267538799, -0.017073799063418826 },
    .{ -0.009243040646204504, 0.015055191490298152, 0.7518742814281371 },
};

const d50_to_d65: Matrix = .{
    .{ 0.955473421488075, -0.02309845494876471, 0.06325924320057072 },
    .{ -0.0283697093338637, 1.0099953980813041, 0.021041441191917323 },
    .{ 0.012314014864481998, -0.020507649298898964, 1.330365926242124 },
};

const d50_white = [3]f64{ 0.3457 / 0.3585, 1, (1 - 0.3457 - 0.3585) / 0.3585 };
const lab_kappa = 24389.0 / 27.0;
const lab_epsilon = 216.0 / 24389.0;

fn xyzD50ToLab(xyz: [3]f64) [3]f64 {
    var f: [3]f64 = undefined;
    for (xyz, d50_white, &f) |value, white, *out| {
        const scaled = value / white;
        out.* = if (scaled > lab_epsilon) std.math.cbrt(scaled) else (lab_kappa * scaled + 16) / 116;
    }
    return .{ 116 * f[1] - 16, 500 * (f[0] - f[1]), 200 * (f[1] - f[2]) };
}

fn labToXyzD50(lab: [3]f64) [3]f64 {
    const f1 = (lab[0] + 16) / 116;
    const f0 = lab[1] / 500 + f1;
    const f2 = f1 - lab[2] / 200;
    const x = if (f0 * f0 * f0 > lab_epsilon) f0 * f0 * f0 else (116 * f0 - 16) / lab_kappa;
    const y = if (lab[0] > lab_kappa * lab_epsilon) f1 * f1 * f1 else lab[0] / lab_kappa;
    const z = if (f2 * f2 * f2 > lab_epsilon) f2 * f2 * f2 else (116 * f2 - 16) / lab_kappa;
    return .{ x * d50_white[0], y * d50_white[1], z * d50_white[2] };
}

const xyz_to_lms: Matrix = .{
    .{ 0.8190224379967030, 0.3619062600528904, -0.1288737815209879 },
    .{ 0.0329836539323885, 0.9292868615863434, 0.0361446663506424 },
    .{ 0.0481771893596242, 0.2642395317527308, 0.6335478284694309 },
};

const lms_to_oklab: Matrix = .{
    .{ 0.2104542683093140, 0.7936177747023054, -0.0040720430116193 },
    .{ 1.9779985324311684, -2.4285922420485799, 0.4505937096174110 },
    .{ 0.0259040424655478, 0.7827717124575296, -0.8086757549230774 },
};

const lms_to_xyz: Matrix = .{
    .{ 1.2268798758459243, -0.5578149944602171, 0.2813910456659647 },
    .{ -0.0405757452148008, 1.1122868032803170, -0.0717110580655164 },
    .{ -0.0763729366746601, -0.4214933324022432, 1.5869240198367816 },
};

const oklab_to_lms: Matrix = .{
    .{ 1, 0.3963377773761749, 0.2158037573099136 },
    .{ 1, -0.1055613458156586, -0.0638541728258133 },
    .{ 1, -0.0894841775298119, -1.2914855480194092 },
};

fn xyzToOklab(xyz: [3]f64) [3]f64 {
    const lms = mul(xyz_to_lms, xyz);
    return mul(lms_to_oklab, .{ std.math.cbrt(lms[0]), std.math.cbrt(lms[1]), std.math.cbrt(lms[2]) });
}

fn oklabToXyz(oklab: [3]f64) [3]f64 {
    const lms = mul(oklab_to_lms, oklab);
    return mul(lms_to_xyz, .{ lms[0] * lms[0] * lms[0], lms[1] * lms[1] * lms[1], lms[2] * lms[2] * lms[2] });
}

/// lab to lch (or oklab to oklch). The hue of a chroma within `epsilon` of 0
/// is powerless.
fn opponentToPolar(lab: [3]f64, epsilon: f64) [3]f64 {
    const chroma = @sqrt(lab[1] * lab[1] + lab[2] * lab[2]);
    if (chroma <= epsilon) {
        return .{ lab[0], chroma, std.math.nan(f64) };
    }
    return .{ lab[0], chroma, normalizeHue(std.math.radiansToDegrees(std.math.atan2(lab[2], lab[1]))) };
}

fn polarToOpponent(lch: [3]f64) [3]f64 {
    const hue = std.math.degreesToRadians(lch[2]);
    return .{ lch[0], lch[1] * @cos(hue), lch[1] * @sin(hue) };
}

pub fn normalizeHue(degrees: f64) f64 {
    const h = @mod(degrees, 360);
    return if (h < 0) h + 360 else h;
}

// https://drafts.csswg.org/css-color-4/#hsl-to-rgb
pub fn hslToSrgb(hue: f64, saturation: f64, lightness: f64) [3]f64 {
    const h = normalizeHue(hue);
    const a = saturation * @min(lightness, 1 - lightness);
    var rgb: [3]f64 = undefined;
    for ([_]f64{ 0, 8, 4 }, &rgb) |n, *channel| {
        const k = @mod(n + h / 30, 12);
        channel.* = lightness - a * @max(-1, @min(@min(k - 3, 9 - k), 1));
    }
    return rgb;
}

// https://drafts.csswg.org/css-color-4/#hwb-to-rgb
pub fn hwbToSrgb(hue: f64, white: f64, black: f64) [3]f64 {
    if (white + black >= 1) {
        const gray = white / (white + black);
        return .{ gray, gray, gray };
    }
    var rgb = hslToSrgb(hue, 1, 0.5);
    for (&rgb) |*channel| {
        channel.* = channel.* * (1 - white - black) + white;
    }
    return rgb;
}

// https://drafts.csswg.org/css-color-4/#rgb-to-hsl
fn srgbToHsl(rgb: [3]f64) [3]f64 {
    const max = @max(rgb[0], rgb[1], rgb[2]);
    const min = @min(rgb[0], rgb[1], rgb[2]);
    const lightness = (min + max) / 2;
    var hue = srgbHue(rgb);
    var saturation: f64 = 0;
    if (max != min and lightness != 0 and lightness != 1) {
        saturation = (max - lightness) / @min(lightness, 1 - lightness);
    }
    // Very out of gamut colors can produce a negative saturation.
    if (saturation < 0) {
        hue = normalizeHue(hue + 180);
        saturation = @abs(saturation);
    }
    if (saturation <= 1e-5) {
        hue = std.math.nan(f64);
    }
    return .{ hue, saturation * 100, lightness * 100 };
}

// https://drafts.csswg.org/css-color-4/#rgb-to-hwb
fn srgbToHwb(rgb: [3]f64) [3]f64 {
    const white = @min(rgb[0], rgb[1], rgb[2]);
    const black = 1 - @max(rgb[0], rgb[1], rgb[2]);
    // hsl()'s hue, without its turn for a negative saturation, which hwb()
    // has no way to undo.
    const hue = if (white + black >= 1 - 1e-5) std.math.nan(f64) else srgbHue(rgb);
    return .{ hue, white * 100, black * 100 };
}

// NaN for a gray.
fn srgbHue(rgb: [3]f64) f64 {
    const max = @max(rgb[0], rgb[1], rgb[2]);
    const d = max - @min(rgb[0], rgb[1], rgb[2]);
    if (d == 0) {
        return std.math.nan(f64);
    }
    const hue = if (max == rgb[0])
        (rgb[1] - rgb[2]) / d + @as(f64, if (rgb[1] < rgb[2]) 6 else 0)
    else if (max == rgb[1])
        (rgb[2] - rgb[0]) / d + 2
    else
        (rgb[0] - rgb[1]) / d + 4;
    return normalizeHue(hue * 60);
}

fn expectConverts(from: Space, values: [3]f64, to: Space, expected: [3]?f64) !void {
    const result = convert(.{ .space = from, .channels = .{ values[0], values[1], values[2] }, .alpha = 1 }, to);
    for (expected, result.channels) |e, actual| {
        if (e) |value| {
            try std.testing.expectApproxEqAbs(value, actual.?, 0.0001);
        } else {
            try std.testing.expectEqual(null, actual);
        }
    }
}

test "color_space: convert" {
    try expectConverts(.srgb, .{ 1, 0, 0 }, .oklab, .{ 0.627955, 0.224863, 0.125846 });
    try expectConverts(.srgb, .{ 1, 0, 0 }, .lab, .{ 54.290539, 80.804947, 69.890960 });
    try expectConverts(.srgb, .{ 1, 0, 0 }, .oklch, .{ 0.627955, 0.257683, 29.2339 });
    try expectConverts(.@"display-p3", .{ 0, 1, 0 }, .srgb, .{ -0.5116, 1.01827, -0.31067 });
    try expectConverts(.lab, .{ 100, 104.3, -50.9 }, .srgb, .{ 1.5935, 0.58776, 1.40555 });
    try expectConverts(.oklab, .{ 1, 0.365, -0.16 }, .srgb, .{ 1.59297, 0.3602, 1.38555 });
    try expectConverts(.@"xyz-d50", .{ 0.25, 0.5, 0.75 }, .srgb, .{ -0.660025, 0.874825, 0.981099 });
    try expectConverts(.srgb, .{ 0.25, 0.5, 0.75 }, .@"srgb-linear", .{ 0.0508761, 0.214041, 0.522522 });
    try expectConverts(.hsl, .{ 120, 10, 20 }, .srgb, .{ 0.18, 0.22, 0.18 });
    try expectConverts(.srgb, .{ 0.4, 0.2, 0.6 }, .hsl, .{ 270, 50, 40 });
    try expectConverts(.srgb, .{ 0.5, 0.5, 0.5 }, .hsl, .{ null, 0, 50 });
    try expectConverts(.@"display-p3", .{ 0, 0, 0 }, .lch, .{ 0, 0, null });
}

test "color_space: missing components carry forward" {
    const Case = struct { Space, [3]?f64, Space, [3]?f64 };
    const cases = [_]Case{
        .{ .hsl, .{ null, 50, 50 }, .lch, .{ 46.42043661, 59.74639249, null } },
        .{ .hsl, .{ 180, null, 50 }, .lch, .{ 53.38896474, null, null } },
        .{ .hsl, .{ 180, 50, null }, .lch, .{ null, 0, null } },
        .{ .hwb, .{ 180, null, null }, .lch, .{ null, null, 196.45478916 } },
        .{ .hwb, .{ 180, null, null }, .hsl, .{ 180, null, null } },
        .{ .lab, .{ 50, null, null }, .lch, .{ 50, null, null } },
        .{ .lab, .{ 50, null, 10 }, .lch, .{ 50, 10, 90 } },
        .{ .@"display-p3", .{ null, 0.5, 1 }, .srgb, .{ null, 0.50960895, 1.03498498 } },
        .{ .srgb, .{ null, null, null }, .lab, .{ null, null, null } },
    };
    for (cases) |case| {
        const result = convert(.{ .space = case[0], .channels = case[1], .alpha = 1 }, case[2]);
        for (case[3], result.channels) |expected, actual| {
            if (expected) |value| {
                try std.testing.expectApproxEqAbs(value, actual.?, 0.0001);
            } else {
                try std.testing.expectEqual(null, actual);
            }
        }
    }
}
