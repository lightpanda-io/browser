// Copyright (C) 2026 Lightpanda (Selecy SAS)
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as published
// by the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

const std = @import("std");

pub const Dimensions = struct { width: u32, height: u32 };

/// Read only the image header. The caller supplies a bounded prefix; an
/// unsupported format or a JPEG with its SOF beyond that prefix has no known
/// dimensions. No bitmap data is decoded.
pub fn parse(bytes: []const u8) ?Dimensions {
    if (bytes.len >= 24 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n") and
        std.mem.eql(u8, bytes[8..12], "\x00\x00\x00\x0d") and std.mem.eql(u8, bytes[12..16], "IHDR"))
    {
        return valid(std.mem.readInt(u32, bytes[16..20], .big), std.mem.readInt(u32, bytes[20..24], .big));
    }

    if (bytes.len >= 10 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"))) {
        return valid(std.mem.readInt(u16, bytes[6..8], .little), std.mem.readInt(u16, bytes[8..10], .little));
    }

    if (bytes.len >= 4 and bytes[0] == 0xff and bytes[1] == 0xd8) {
        return jpeg(bytes);
    }

    if (bytes.len >= 25 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) {
        if (bytes.len >= 30 and std.mem.eql(u8, bytes[12..16], "VP8X")) {
            const width = @as(u32, bytes[24]) | @as(u32, bytes[25]) << 8 | @as(u32, bytes[26]) << 16;
            const height = @as(u32, bytes[27]) | @as(u32, bytes[28]) << 8 | @as(u32, bytes[29]) << 16;
            return valid(width + 1, height + 1);
        }
        if (bytes.len >= 30 and std.mem.eql(u8, bytes[12..16], "VP8 ") and std.mem.eql(u8, bytes[23..26], "\x9d\x01\x2a")) {
            return valid(std.mem.readInt(u16, bytes[26..28], .little) & 0x3fff, std.mem.readInt(u16, bytes[28..30], .little) & 0x3fff);
        }
        if (std.mem.eql(u8, bytes[12..16], "VP8L") and bytes[20] == 0x2f) {
            const width = @as(u32, bytes[21]) | (@as(u32, bytes[22]) & 0x3f) << 8;
            const height = @as(u32, bytes[22]) >> 6 | @as(u32, bytes[23]) << 2 | (@as(u32, bytes[24]) & 0x0f) << 10;
            return valid(width + 1, height + 1);
        }
    }

    if (bytes.len >= 16 and std.mem.eql(u8, bytes[4..8], "ftyp")) {
        return avif(bytes);
    }
    if (svgRoot(bytes)) |attrs| {
        return svg(attrs);
    }
    return null;
}

// An ISOBMFF box: its four-character type and its body (header skipped).
const Box = struct { kind: []const u8, body: []const u8 };

// The box at `pos.*` in `bytes`, moving `pos` past it; null at the end or
// when its size runs past `bytes` (a truncated prefix).
fn nextBox(bytes: []const u8, pos: *usize) ?Box {
    if (bytes.len - pos.* < 8) {
        return null;
    }
    const start = pos.*;
    var header: usize = 8;
    var size: u64 = std.mem.readInt(u32, bytes[start..][0..4], .big);
    if (size == 1) {
        if (bytes.len - start < 16) {
            return null;
        }
        size = std.mem.readInt(u64, bytes[start + 8 ..][0..8], .big);
        header = 16;
    } else if (size == 0) {
        size = bytes.len - start; // to the end
    }
    if (size < header or size > bytes.len - start) {
        return null;
    }
    pos.* = start + @as(usize, @intCast(size));
    return .{ .kind = bytes[start + 4 .. start + 8], .body = bytes[start + header .. pos.*] };
}

// AVIF (an HEIF still image): the size is the primary item's `ispe`
// property, and an `irot` of 90° or 270° swaps it, as browsers apply it.
fn avif(bytes: []const u8) ?Dimensions {
    var pos: usize = 0;
    const ftyp = nextBox(bytes, &pos) orelse return null;
    if (!std.mem.eql(u8, ftyp.kind, "ftyp") or ftyp.body.len < 8) {
        return null;
    }
    var is_avif = isAvifBrand(ftyp.body[0..4]);
    var brand: usize = 8;
    while (!is_avif and brand + 4 <= ftyp.body.len) : (brand += 4) {
        is_avif = isAvifBrand(ftyp.body[brand..][0..4]);
    }
    if (!is_avif) {
        return null;
    }

    const meta = while (nextBox(bytes, &pos)) |b| {
        if (std.mem.eql(u8, b.kind, "meta")) break b;
    } else return null;
    if (meta.body.len < 4) {
        return null;
    }

    var primary: ?u32 = null;
    var ipco: ?[]const u8 = null;
    var ipma: ?[]const u8 = null;
    var mpos: usize = 4; // meta is a full box
    while (nextBox(meta.body, &mpos)) |b| {
        if (std.mem.eql(u8, b.kind, "pitm") and b.body.len >= 6) {
            primary = if (b.body[0] == 0) std.mem.readInt(u16, b.body[4..6], .big) else if (b.body.len >= 8) std.mem.readInt(u32, b.body[4..8], .big) else null;
        } else if (std.mem.eql(u8, b.kind, "iprp")) {
            var ppos: usize = 0;
            while (nextBox(b.body, &ppos)) |p| {
                if (std.mem.eql(u8, p.kind, "ipco")) ipco = p.body;
                if (std.mem.eql(u8, p.kind, "ipma") and ipma == null) ipma = p.body;
            }
        }
    }
    const props = ipco orelse return null;

    var size: ?Dimensions = null;
    var quarter_turn = false;
    if (primary != null and ipma != null) {
        // The properties associated with the primary item, by their 1-based
        // index in ipco.
        const m = ipma.?;
        if (m.len < 8) {
            return null;
        }
        const version = m[0];
        const wide_index = m[3] & 1 == 1;
        const count = std.mem.readInt(u32, m[4..8], .big);
        var at: usize = 8;
        for (0..count) |_| {
            const id_len: usize = if (version < 1) 2 else 4;
            if (m.len - at < id_len + 1) {
                return null;
            }
            const id: u32 = if (version < 1) std.mem.readInt(u16, m[at..][0..2], .big) else std.mem.readInt(u32, m[at..][0..4], .big);
            const n = m[at + id_len];
            at += id_len + 1;
            const entry_len: usize = if (wide_index) 2 else 1;
            if (m.len - at < n * entry_len) {
                return null;
            }
            if (id == primary.?) {
                for (0..n) |k| {
                    const index: u16 = if (wide_index) std.mem.readInt(u16, m[at + k * 2 ..][0..2], .big) & 0x7fff else m[at + k] & 0x7f;
                    const prop = property(props, index) orelse continue;
                    if (std.mem.eql(u8, prop.kind, "ispe") and prop.body.len >= 12) {
                        size = .{ .width = std.mem.readInt(u32, prop.body[4..8], .big), .height = std.mem.readInt(u32, prop.body[8..12], .big) };
                    } else if (std.mem.eql(u8, prop.kind, "irot") and prop.body.len >= 1) {
                        quarter_turn = prop.body[0] & 1 == 1;
                    }
                }
                break;
            }
            at += n * entry_len;
        }
    } else {
        // No primary item or associations to go by: the first ispe.
        var ppos: usize = 0;
        while (nextBox(props, &ppos)) |prop| {
            if (std.mem.eql(u8, prop.kind, "ispe") and prop.body.len >= 12) {
                size = .{ .width = std.mem.readInt(u32, prop.body[4..8], .big), .height = std.mem.readInt(u32, prop.body[8..12], .big) };
                break;
            }
        }
    }

    const d = size orelse return null;
    return if (quarter_turn) valid(d.height, d.width) else valid(d.width, d.height);
}

fn isAvifBrand(brand: []const u8) bool {
    return std.mem.eql(u8, brand, "avif") or std.mem.eql(u8, brand, "avis");
}

// The `index`th (1-based) property box in ipco.
fn property(ipco: []const u8, index: u16) ?Box {
    if (index == 0) {
        return null;
    }
    var pos: usize = 0;
    var i: u16 = 1;
    while (nextBox(ipco, &pos)) |b| : (i += 1) {
        if (i == index) return b;
    }
    return null;
}

// The attributes of an SVG document's root element (between `<svg` and its
// `>`), after any BOM, XML declaration, comments and doctype; null when the
// document doesn't start with an svg element.
fn svgRoot(bytes: []const u8) ?[]const u8 {
    var rest = bytes;
    if (std.mem.startsWith(u8, rest, "\xef\xbb\xbf")) rest = rest[3..];
    while (true) {
        rest = std.mem.trimStart(u8, rest, " \t\r\n");
        const close: []const u8 = if (std.mem.startsWith(u8, rest, "<?"))
            "?>"
        else if (std.mem.startsWith(u8, rest, "<!--"))
            "-->"
        else if (std.mem.startsWith(u8, rest, "<!"))
            ">"
        else
            break;
        const end = std.mem.indexOf(u8, rest, close) orelse return null;
        rest = rest[end + close.len ..];
    }
    if (!std.mem.startsWith(u8, rest, "<svg") or rest.len < 5) {
        return null;
    }
    switch (rest[4]) {
        ' ', '\t', '\r', '\n', '>', '/' => {},
        else => return null,
    }
    const end = std.mem.indexOfScalar(u8, rest, '>') orelse return null;
    return rest[4..end];
}

// The value of attribute `name` in an element's attribute text.
fn attribute(attrs: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < attrs.len) {
        while (i < attrs.len and std.ascii.isWhitespace(attrs[i])) : (i += 1) {}
        const name_start = i;
        while (i < attrs.len and attrs[i] != '=' and !std.ascii.isWhitespace(attrs[i]) and attrs[i] != '/') : (i += 1) {}
        const this = attrs[name_start..i];
        while (i < attrs.len and std.ascii.isWhitespace(attrs[i])) : (i += 1) {}
        if (i >= attrs.len or attrs[i] != '=') {
            if (i == name_start) i += 1; // a stray character
            continue;
        }
        i += 1;
        while (i < attrs.len and std.ascii.isWhitespace(attrs[i])) : (i += 1) {}
        if (i >= attrs.len or (attrs[i] != '"' and attrs[i] != '\'')) {
            return null;
        }
        const quote = attrs[i];
        const value_start = i + 1;
        const value_end = std.mem.indexOfScalarPos(u8, attrs, value_start, quote) orelse return null;
        if (std.mem.eql(u8, this, name)) {
            return attrs[value_start..value_end];
        }
        i = value_end + 1;
    }
    return null;
}

// A number at the start of `text`, and what follows it.
fn leadingNumber(text: []const u8) ?struct { value: f64, rest: []const u8 } {
    var i: usize = 0;
    if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
    while (i < text.len and (std.ascii.isDigit(text[i]) or text[i] == '.')) : (i += 1) {}
    // An exponent, but not the "e" of "em" or "ex"
    if (i + 1 < text.len and (text[i] == 'e' or text[i] == 'E')) {
        var j = i + 1;
        if (text[j] == '+' or text[j] == '-') j += 1;
        if (j < text.len and std.ascii.isDigit(text[j])) {
            i = j;
            while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {}
        }
    }
    const value = std.fmt.parseFloat(f64, text[0..i]) catch return null;
    return .{ .value = value, .rest = text[i..] };
}

// An absolute length in CSS pixels ("120", "40.5px", "72pt", "1em"); null
// for a percentage, an unknown unit or a negative length.
fn svgLength(text: []const u8) ?f64 {
    const n = leadingNumber(std.mem.trim(u8, text, " \t\r\n")) orelse return null;
    if (n.value < 0) {
        return null;
    }
    const units = [_]struct { []const u8, f64 }{
        .{ "", 1 },    .{ "px", 1 },           .{ "pt", 96.0 / 72.0 }, .{ "pc", 16 },
        .{ "in", 96 }, .{ "cm", 96.0 / 2.54 }, .{ "mm", 96.0 / 25.4 }, .{ "q", 96.0 / 101.6 },
        .{ "em", 16 }, .{ "rem", 16 },
    };
    for (units) |u| {
        if (std.ascii.eqlIgnoreCase(n.rest, u[0])) return n.value * u[1];
    }
    return null;
}

// width / height of a viewBox ("min-x min-y width height", spaces or commas).
fn viewBoxRatio(text: []const u8) ?f64 {
    var values: [4]f64 = undefined;
    var rest = text;
    for (&values) |*v| {
        rest = std.mem.trimStart(u8, rest, " \t\r\n,");
        const n = leadingNumber(rest) orelse return null;
        v.* = n.value;
        rest = n.rest;
    }
    if (values[2] <= 0 or values[3] <= 0) {
        return null;
    }
    return values[2] / values[3];
}

// As browsers size an SVG image: its width and height when they're absolute
// lengths; a missing one from the other and the viewBox's ratio, else 300
// wide or 150 tall (the replaced-element default).
fn svg(attrs: []const u8) ?Dimensions {
    const ratio = if (attribute(attrs, "viewBox")) |v| viewBoxRatio(v) else null;
    var width = if (attribute(attrs, "width")) |w| svgLength(w) else null;
    var height = if (attribute(attrs, "height")) |h| svgLength(h) else null;
    if (width == null and height == null) {
        width = 300;
    }
    if (width == null) {
        width = if (ratio) |r| height.? * r else 300;
    }
    if (height == null) {
        height = if (ratio) |r| width.? / r else 150;
    }
    const w = @round(width.?);
    const h = @round(height.?);
    if (w > std.math.maxInt(u32) or h > std.math.maxInt(u32)) {
        return null;
    }
    return valid(@intFromFloat(w), @intFromFloat(h));
}

fn jpeg(bytes: []const u8) ?Dimensions {
    var orientation: u16 = 1;
    var pos: usize = 2;
    while (pos < bytes.len) {
        if (bytes[pos] != 0xff) {
            return null;
        }
        while (pos < bytes.len and bytes[pos] == 0xff) : (pos += 1) {}
        if (pos >= bytes.len) {
            return null;
        }

        const marker = bytes[pos];
        pos += 1;
        if (marker == 0xd9 or marker == 0xda) {
            return null; // EOI or scan data
        }
        if (marker == 0x01 or (marker >= 0xd0 and marker <= 0xd7)) {
            continue;
        }

        if (bytes.len - pos < 2) {
            return null;
        }
        const len = std.mem.readInt(u16, bytes[pos..][0..2], .big);
        if (len < 2 or len > bytes.len - pos) {
            return null;
        }

        const segment = bytes[pos + 2 .. pos + len];
        if (marker == 0xe1 and orientation == 1) {
            orientation = exifOrientation(segment);
        }
        // SOF markers (except the non-frame DHT, JPG and DAC markers).
        if ((marker >= 0xc0 and marker <= 0xcf) and marker != 0xc4 and marker != 0xc8 and marker != 0xcc) {
            if (segment.len < 5) {
                return null;
            }
            const height = std.mem.readInt(u16, segment[1..3], .big);
            const width = std.mem.readInt(u16, segment[3..5], .big);
            // Browsers apply EXIF orientation by default (image-orientation:
            // from-image); 5-8 are the orientations that rotate by 90°.
            if (orientation >= 5 and orientation <= 8) {
                return valid(height, width);
            }
            return valid(width, height);
        }
        pos += len;
    }
    return null;
}

// The Orientation tag (0x0112) from IFD0 of an APP1 Exif segment, or 1
// (upright) when there isn't one.
fn exifOrientation(segment: []const u8) u16 {
    if (segment.len < 14 or std.mem.eql(u8, segment[0..6], "Exif\x00\x00") == false) {
        return 1;
    }

    const tiff = segment[6..];
    const endian: std.lang.Endian = if (std.mem.eql(u8, tiff[0..2], "II"))
        .little
    else if (std.mem.eql(u8, tiff[0..2], "MM"))
        .big
    else
        return 1;

    if (std.mem.readInt(u16, tiff[2..4], endian) != 42) {
        return 1;
    }

    const ifd = std.mem.readInt(u32, tiff[4..8], endian);
    if (ifd > tiff.len - 2) {
        return 1;
    }
    const count = std.mem.readInt(u16, tiff[ifd..][0..2], endian);
    var entry: usize = ifd + 2;
    for (0..count) |_| {
        if (tiff.len - entry < 12) {
            return 1;
        }

        if (std.mem.readInt(u16, tiff[entry..][0..2], endian) == 0x0112) {
            // SHORT: the value sits in the first two bytes of the value field.
            if (std.mem.readInt(u16, tiff[entry + 2 ..][0..2], endian) != 3) {
                return 1;
            }
            return std.mem.readInt(u16, tiff[entry + 8 ..][0..2], endian);
        }
        entry += 12;
    }
    return 1;
}

fn valid(width: u32, height: u32) ?Dimensions {
    if (width == 0 or height == 0) return null;
    return .{ .width = width, .height = height };
}

const testing = std.testing;
test "image dimensions: PNG, GIF, JPEG, WebP" {
    try testing.expectEqual(Dimensions{ .width = 1000, .height = 750 }, parse("\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x03\xe8\x00\x00\x02\xee").?);
    try testing.expectEqual(Dimensions{ .width = 320, .height = 240 }, parse("GIF89a\x40\x01\xf0\x00").?);
    try testing.expectEqual(Dimensions{ .width = 1000, .height = 750 }, parse("\xff\xd8\xff\xe1\x00\x04\x00\x00\xff\xc0\x00\x0b\x08\x02\xee\x03\xe8\x01\x01\x11\x00").?);
    try testing.expectEqual(Dimensions{ .width = 1000, .height = 750 }, parse("RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00\xe7\x03\x00\xed\x02\x00").?);
    try testing.expectEqual(Dimensions{ .width = 1, .height = 1 }, parse("RIFF\x00\x00\x00\x00WEBPVP8L\x05\x00\x00\x00\x2f\x00\x00\x00\x00\x00").?);
}

test "image dimensions: JPEG EXIF orientation" {
    // APP1 Exif, big-endian, one IFD0 entry: Orientation (SHORT) = 6.
    const rotated = "\xff\xd8\xff\xe1\x00\x22Exif\x00\x00MM\x00\x2a\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00\x06\x00\x00\x00\x00\x00\x00" ++
        "\xff\xc0\x00\x0b\x08\x02\xee\x03\xe8\x01\x01\x11\x00";
    try testing.expectEqual(Dimensions{ .width = 750, .height = 1000 }, parse(rotated).?);

    // Same, little-endian, Orientation = 3 (180°): no swap.
    const flipped = "\xff\xd8\xff\xe1\x00\x22Exif\x00\x00II\x2a\x00\x08\x00\x00\x00\x01\x00\x12\x01\x03\x00\x01\x00\x00\x00\x03\x00\x00\x00\x00\x00\x00\x00" ++
        "\xff\xc0\x00\x0b\x08\x02\xee\x03\xe8\x01\x01\x11\x00";
    try testing.expectEqual(Dimensions{ .width = 1000, .height = 750 }, parse(flipped).?);

    // An IFD offset past the segment is ignored, not trusted.
    const bogus = "\xff\xd8\xff\xe1\x00\x10Exif\x00\x00MM\x00\x2a\xff\xff\xff\xff" ++
        "\xff\xc0\x00\x0b\x08\x02\xee\x03\xe8\x01\x01\x11\x00";
    try testing.expectEqual(Dimensions{ .width = 1000, .height = 750 }, parse(bogus).?);
}

// An AVIF header: ftyp, then meta with pitm (item 1), and iprp holding ipco
// (`props`) and ipma (item 1 -> `assoc`, 1-based indexes into ipco).
fn avifHeader(comptime brand: []const u8, comptime props: []const u8, comptime assoc: []const u8) []const u8 {
    const ftyp = "\x00\x00\x00\x14ftyp" ++ brand ++ "\x00\x00\x00\x00mif1";
    const pitm = "\x00\x00\x00\x0epitm\x00\x00\x00\x00\x00\x01";
    const ipco = boxBytes("ipco", props);
    const ipma = boxBytes("ipma", "\x00\x00\x00\x00\x00\x00\x00\x01\x00\x01" ++ .{@as(u8, assoc.len)} ++ assoc);
    const iprp = boxBytes("iprp", ipco ++ ipma);
    return ftyp ++ boxBytes("meta", "\x00\x00\x00\x00" ++ pitm ++ iprp) ++ "\x00\x00\x00\x10mdat\x00\x00\x00\x00\x00\x00\x00\x00";
}

fn boxBytes(comptime kind: []const u8, comptime body: []const u8) []const u8 {
    const len = body.len + 8;
    return .{ @as(u8, len >> 24), @as(u8, (len >> 16) & 0xff), @as(u8, (len >> 8) & 0xff), @as(u8, len & 0xff) } ++ kind ++ body;
}

test "image dimensions: AVIF" {
    const ispe_992x558 = comptime boxBytes("ispe", "\x00\x00\x00\x00\x00\x00\x03\xe0\x00\x00\x02\x2e");
    const ispe_64x64 = comptime boxBytes("ispe", "\x00\x00\x00\x00\x00\x00\x00\x40\x00\x00\x00\x40");
    const irot_90 = comptime boxBytes("irot", "\x01");

    try testing.expectEqual(Dimensions{ .width = 992, .height = 558 }, parse(comptime avifHeader("avif", ispe_992x558, "\x01")).?);
    // The primary item's ispe, not the first one (a grid's tiles come first)
    try testing.expectEqual(Dimensions{ .width = 992, .height = 558 }, parse(comptime avifHeader("avif", ispe_64x64 ++ ispe_992x558, "\x02")).?);
    // An essential irot of 90°: portrait
    try testing.expectEqual(Dimensions{ .width = 558, .height = 992 }, parse(comptime avifHeader("avif", ispe_992x558 ++ irot_90, "\x01\x82")).?);
    // An animated AVIF's brand
    try testing.expectEqual(Dimensions{ .width = 992, .height = 558 }, parse(comptime avifHeader("avis", ispe_992x558, "\x01")).?);
    // HEIC isn't AVIF
    try testing.expectEqual(null, parse(comptime avifHeader("heic", ispe_992x558, "\x01")));
    // Cut off inside meta
    const whole = comptime avifHeader("avif", ispe_992x558, "\x01");
    try testing.expectEqual(null, parse(whole[0..60]));
}

test "image dimensions: SVG" {
    const cases = [_]struct { []const u8, ?Dimensions }{
        .{ "<svg xmlns='http://www.w3.org/2000/svg' width='120' height='40'/>", .{ .width = 120, .height = 40 } },
        .{ "<svg width=\"120px\" height=\"40.5px\">", .{ .width = 120, .height = 41 } },
        .{ "<svg width='120' height='40' viewBox='0 0 10 10'>", .{ .width = 120, .height = 40 } },
        .{ "<svg viewBox='0 0 200 50'>", .{ .width = 300, .height = 75 } },
        .{ "<svg width='100' viewBox='0 0 200 50'>", .{ .width = 100, .height = 25 } },
        .{ "<svg height='100' viewBox='0,0,200,50'>", .{ .width = 400, .height = 100 } },
        .{ "<svg width='100'>", .{ .width = 100, .height = 150 } },
        .{ "<svg>", .{ .width = 300, .height = 150 } },
        .{ "<svg width='100%' height='50%' viewBox='0 0 200 50'>", .{ .width = 300, .height = 75 } },
        .{ "<svg width='2em' height='1em'>", .{ .width = 32, .height = 16 } },
        .{ "<svg width='72pt' height='36pt'>", .{ .width = 96, .height = 48 } },
        .{ "<svg width='10mm' height='5mm'>", .{ .width = 38, .height = 19 } },
        .{ "\xef\xbb\xbf<?xml version='1.0'?>\n<!-- logo -->\n<!DOCTYPE svg>\n<svg\n  data-x='width=\"9\"'\n  width = '64' height=\"32\">", .{ .width = 64, .height = 32 } },
        .{ "<svg style='width:50px' width='100' height='40'>", .{ .width = 100, .height = 40 } },
        .{ "<svgx width='1' height='1'>", null },
        .{ "<html><svg width='1' height='1'>", null },
        .{ "<svg width='10' height='1", null }, // cut off before '>'
    };
    for (cases) |c| {
        try testing.expectEqual(c[1], parse(c[0]));
    }
}

test "image dimensions: truncated or invalid headers" {
    try testing.expectEqual(null, parse("\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00"));
    try testing.expectEqual(null, parse("\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x00\x00\x00\x00\x01"));
    try testing.expectEqual(null, parse("\xff\xd8\xff\xe1\x00\xff\x00"));
}
