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

// The duration of an audio or video file, from its container headers. Nothing
// is decoded: MP4, WebM/Matroska, MP3 and WAV are read, other formats have no
// known duration. For MP4 and WebM/Matroska, the video's size too.

const std = @import("std");

// How much of a file is read, from its start or from an MP4's moov. Enough for
// the headers of the formats we read.
pub const prefix_size = 16 * 1024;

pub const Result = union(enum) {
    // In seconds.
    duration: f64,
    // An MP4 whose `moov` box isn't in the bytes read: the next top-level box
    // starts at this file offset. ffmpeg writes `moov` after the media data
    // unless told otherwise.
    seek: u64,
    unknown,
};

/// `bytes` are a prefix of the file, or for an MP4 the bytes at `offset`, a
/// `seek` from an earlier call. `total` is the file's size, when known.
pub fn parse(bytes: []const u8, offset: u64, total: ?u64) Result {
    if (offset > 0) {
        return mp4(bytes, offset, total);
    }
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[4..8], "ftyp")) {
        return mp4(bytes, 0, total);
    }
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "\x1a\x45\xdf\xa3")) {
        return matroska(bytes);
    }
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WAVE")) {
        return wav(bytes);
    }
    return mp3(bytes, total);
}

pub const Size = struct { width: u32, height: u32 };

/// The size of the first video track, from the bytes `parse` found the
/// duration in: an MP4 track header's, or a Matroska video track's display
/// size (else its pixel size). Null for audio and the other formats.
pub fn videoSize(bytes: []const u8, offset: u64) ?Size {
    if (offset > 0 or (bytes.len >= 8 and std.mem.eql(u8, bytes[4..8], "ftyp"))) {
        return mp4VideoSize(bytes);
    }
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "\x1a\x45\xdf\xa3")) {
        return matroskaVideoSize(bytes);
    }
    return null;
}

fn seconds(value: f64) Result {
    if (std.math.isFinite(value) == false or value <= 0) {
        return .unknown;
    }
    return .{ .duration = value };
}

// --- MP4 (ISO BMFF) -----------------------------------------------------------

const Box = struct {
    kind: *const [4]u8,
    header: usize,
    // null: the box runs to the end of the file.
    size: ?u64,
};

fn box(bytes: []const u8) ?Box {
    if (bytes.len < 8) {
        return null;
    }
    const size = std.mem.readInt(u32, bytes[0..4], .big);
    const kind = bytes[4..8];
    return switch (size) {
        0 => .{ .kind = kind, .header = 8, .size = null },
        1 => {
            if (bytes.len < 16) return null;
            const large = std.mem.readInt(u64, bytes[8..16], .big);
            if (large < 16) return null;
            return .{ .kind = kind, .header = 16, .size = large };
        },
        else => if (size < 8) null else .{ .kind = kind, .header = 8, .size = size },
    };
}

// Where a box that starts at `pos` ends in `bytes`: the sizes come from the
// network, so `pos + size` can overflow.
fn boxEnd(bytes: []const u8, pos: usize, size: ?u64) usize {
    const s = size orelse return bytes.len;
    return if (s < bytes.len - pos) pos + @as(usize, @intCast(s)) else bytes.len;
}

fn mp4(bytes: []const u8, offset: u64, total: ?u64) Result {
    var pos: usize = 0;
    while (true) {
        const b = box(bytes[pos..]) orelse {
            // A header cut by the end of a full read: the box starts here.
            const cut = bytes.len - pos < 16 and bytes.len == prefix_size and pos > 0;
            return if (cut) seekTo(offset, pos, 0, total) else .unknown;
        };
        if (std.mem.eql(u8, b.kind, "moov")) {
            return moov(bytes[pos + b.header .. boxEnd(bytes, pos, b.size)]);
        }
        // Nothing follows a box that runs to the end of the file.
        const size = b.size orelse return .unknown;
        if (size > bytes.len - pos) {
            return seekTo(offset, pos, size, total);
        }
        pos += @intCast(size);
    }
}

// The file offset `offset + pos + size`, unless it's past the end of the file
// or too large to read from.
fn seekTo(offset: u64, pos: usize, size: u64, total: ?u64) Result {
    const next = std.math.add(u64, offset, pos) catch return .unknown;
    const at = std.math.add(u64, next, size) catch return .unknown;
    if (at > std.math.maxInt(u64) - prefix_size) {
        return .unknown;
    }
    if (total) |t| {
        if (at >= t) return .unknown;
    }
    return .{ .seek = at };
}

fn moov(bytes: []const u8) Result {
    var timescale: u32 = 0;
    var duration: u64 = 0;
    // A fragmented MP4's mvhd duration is 0: mehd has the total.
    var fragments: u64 = 0;

    var pos: usize = 0;
    while (box(bytes[pos..])) |b| {
        const end = boxEnd(bytes, pos, b.size);
        const body = bytes[pos + b.header .. end];
        if (std.mem.eql(u8, b.kind, "mvhd")) {
            if (body.len > 0 and body[0] == 1) {
                if (body.len < 32) return .unknown;
                timescale = std.mem.readInt(u32, body[20..24], .big);
                duration = std.mem.readInt(u64, body[24..32], .big);
            } else if (body.len >= 20) {
                timescale = std.mem.readInt(u32, body[12..16], .big);
                duration = std.mem.readInt(u32, body[16..20], .big);
                // all ones: unknown
                if (duration == std.math.maxInt(u32)) duration = 0;
            }
        } else if (std.mem.eql(u8, b.kind, "mvex")) {
            fragments = mehd(body);
        }
        if (b.size == null or end == bytes.len) {
            break;
        }
        pos = end;
    }

    if (timescale == 0) {
        return .unknown;
    }
    const ticks = if (duration > 0 and duration != std.math.maxInt(u64)) duration else fragments;
    return seconds(@as(f64, @floatFromInt(ticks)) / @as(f64, @floatFromInt(timescale)));
}

fn mp4VideoSize(bytes: []const u8) ?Size {
    const moov_box = childBox(bytes, "moov") orelse return null;
    var pos: usize = 0;
    while (box(moov_box[pos..])) |b| {
        const end = boxEnd(moov_box, pos, b.size);
        if (std.mem.eql(u8, b.kind, "trak")) {
            if (childBox(moov_box[pos + b.header .. end], "tkhd")) |tkhd| {
                if (trackSize(tkhd)) |size| return size;
            }
        }
        if (b.size == null or end == moov_box.len) {
            break;
        }
        pos = end;
    }
    return null;
}

// The body of the first box of this kind in `bytes`, which may run past the
// end of `bytes`.
fn childBox(bytes: []const u8, kind: *const [4]u8) ?[]const u8 {
    var pos: usize = 0;
    while (box(bytes[pos..])) |b| {
        const end = boxEnd(bytes, pos, b.size);
        if (std.mem.eql(u8, b.kind, kind)) {
            return bytes[pos + b.header .. end];
        }
        if (b.size == null or end == bytes.len) {
            return null;
        }
        pos = end;
    }
    return null;
}

// A track header's width and height, 16.16 fixed point after the matrix. An
// audio track's are 0.
fn trackSize(tkhd: []const u8) ?Size {
    const at: usize = if (tkhd.len > 0 and tkhd[0] == 1) 88 else 76;
    if (tkhd.len < at + 8) {
        return null;
    }
    const width = std.mem.readInt(u32, tkhd[at..][0..4], .big) >> 16;
    const height = std.mem.readInt(u32, tkhd[at + 4 ..][0..4], .big) >> 16;
    if (width == 0 or height == 0) {
        return null;
    }
    // The size is before the matrix (a b u, c d v, x y w), which turns a
    // phone's portrait video stored landscape by 90° or 270°: a and d are 0.
    // Chrome reports the turned size.
    const matrix = tkhd[at - 36 ..][0..36];
    const a = std.mem.readInt(u32, matrix[0..4], .big);
    const b = std.mem.readInt(u32, matrix[4..8], .big);
    const c = std.mem.readInt(u32, matrix[12..16], .big);
    const d = std.mem.readInt(u32, matrix[16..20], .big);
    if (a == 0 and d == 0 and b != 0 and c != 0) {
        return .{ .width = height, .height = width };
    }
    return .{ .width = width, .height = height };
}

fn mehd(mvex: []const u8) u64 {
    var pos: usize = 0;
    while (box(mvex[pos..])) |b| {
        const size = b.size orelse return 0;
        if (size > mvex.len - pos) return 0;
        const body = mvex[pos + b.header .. pos + size];
        if (std.mem.eql(u8, b.kind, "mehd")) {
            if (body.len >= 12 and body[0] == 1) return std.mem.readInt(u64, body[4..12], .big);
            if (body.len >= 8) return std.mem.readInt(u32, body[4..8], .big);
            return 0;
        }
        pos += @intCast(size);
    }
    return 0;
}

// --- WebM / Matroska (EBML) ---------------------------------------------------

const ebml_segment = 0x18538067;
const ebml_info = 0x1549A966;
const ebml_cluster = 0x1F43B675;
const ebml_timecode_scale = 0x2AD7B1;
const ebml_duration = 0x4489;
const ebml_tracks = 0x1654AE6B;
const ebml_track_entry = 0xAE;
const ebml_video = 0xE0;
const ebml_pixel_width = 0xB0;
const ebml_pixel_height = 0xBA;
const ebml_display_width = 0x54B0;
const ebml_display_height = 0x54BA;

const Element = struct {
    id: u32,
    // null: unknown size (a live stream's Segment or Cluster)
    size: ?u64,
    // where the element's data starts
    data: usize,
};

// Reads the variable-length integer at `pos.*`. An id keeps its length
// marker, a size doesn't.
fn vint(bytes: []const u8, pos: *usize, comptime keep_marker: bool) ?u64 {
    if (pos.* >= bytes.len or bytes[pos.*] == 0) {
        return null;
    }
    const first = bytes[pos.*];
    const len: usize = @as(usize, @clz(first)) + 1;
    if (len > bytes.len - pos.*) {
        return null;
    }
    var value: u64 = if (keep_marker) first else first & (@as(u64, 0xff) >> @intCast(len));
    for (bytes[pos.* + 1 .. pos.* + len]) |b| {
        value = value << 8 | b;
    }
    pos.* += len;
    return value;
}

fn element(bytes: []const u8, at: usize) ?Element {
    var pos = at;
    const id = vint(bytes, &pos, true) orelse return null;
    if (id > std.math.maxInt(u32)) {
        return null;
    }
    const start = pos;
    const size = vint(bytes, &pos, false) orelse return null;
    const len = pos - start;
    // all value bits set
    const unknown = size == (@as(u64, 1) << @intCast(7 * len)) - 1;
    return .{ .id = @intCast(id), .size = if (unknown) null else size, .data = pos };
}

fn matroska(bytes: []const u8) Result {
    // Info comes before the first Cluster, usually right after the SeekHead.
    const data = segmentChild(bytes, ebml_info) orelse return .unknown;
    return info(data);
}

// The data of the Segment's first child with this id, when it comes before
// the first Cluster and is whole in `bytes`.
fn segmentChild(bytes: []const u8, id: u32) ?[]const u8 {
    // The EBML header, then the Segment.
    const header = element(bytes, 0) orelse return null;
    const header_size = header.size orelse return null;
    if (header_size > bytes.len - header.data) {
        return null;
    }
    const segment = element(bytes, header.data + @as(usize, @intCast(header_size))) orelse return null;
    if (segment.id != ebml_segment) {
        return null;
    }

    var pos = segment.data;
    while (element(bytes, pos)) |el| {
        if (el.id == ebml_cluster) {
            return null;
        }
        const size = el.size orelse return null;
        if (size > bytes.len - el.data) {
            return null;
        }
        const data = bytes[el.data..][0..@intCast(size)];
        if (el.id == id) {
            return data;
        }
        pos = el.data + data.len;
    }
    return null;
}

fn matroskaVideoSize(bytes: []const u8) ?Size {
    const tracks = segmentChild(bytes, ebml_tracks) orelse return null;
    var it: Children = .{ .bytes = tracks };
    while (it.next()) |entry| {
        if (entry.id != ebml_track_entry) continue;
        var in_entry: Children = .{ .bytes = entry.data };
        while (in_entry.next()) |video| {
            if (video.id != ebml_video) continue;
            var pixel: [2]u64 = .{ 0, 0 };
            var display: [2]u64 = .{ 0, 0 };
            var in_video: Children = .{ .bytes = video.data };
            while (in_video.next()) |field| {
                switch (field.id) {
                    ebml_pixel_width => pixel[0] = uint(field.data),
                    ebml_pixel_height => pixel[1] = uint(field.data),
                    ebml_display_width => display[0] = uint(field.data),
                    ebml_display_height => display[1] = uint(field.data),
                    else => {},
                }
            }
            const size = if (display[0] > 0 and display[1] > 0) display else pixel;
            if (size[0] == 0 or size[1] == 0 or size[0] > std.math.maxInt(u32) or size[1] > std.math.maxInt(u32)) {
                return null;
            }
            return .{ .width = @intCast(size[0]), .height = @intCast(size[1]) };
        }
    }
    return null;
}

// The whole children of a Matroska element's data, in order.
const Children = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn next(self: *Children) ?struct { id: u32, data: []const u8 } {
        const el = element(self.bytes, self.pos) orelse return null;
        const size = el.size orelse return null;
        if (size > self.bytes.len - el.data) {
            return null;
        }
        const data = self.bytes[el.data..][0..@intCast(size)];
        self.pos = el.data + data.len;
        return .{ .id = el.id, .data = data };
    }
};

fn uint(data: []const u8) u64 {
    if (data.len == 0 or data.len > 8) {
        return 0;
    }
    var value: u64 = 0;
    for (data) |b| value = value << 8 | b;
    return value;
}

fn info(bytes: []const u8) Result {
    var scale: u64 = 1_000_000;
    var duration: ?f64 = null;
    var pos: usize = 0;
    while (element(bytes, pos)) |child| {
        const size = child.size orelse return .unknown;
        if (size > bytes.len - child.data) {
            break;
        }
        const data = bytes[child.data..][0..@intCast(size)];
        switch (child.id) {
            ebml_timecode_scale => if (data.len > 0 and data.len <= 8) {
                scale = uint(data);
            },
            ebml_duration => duration = switch (data.len) {
                4 => @as(f32, @bitCast(std.mem.readInt(u32, data[0..4], .big))),
                8 => @bitCast(std.mem.readInt(u64, data[0..8], .big)),
                else => null,
            },
            else => {},
        }
        pos = child.data + data.len;
    }
    // A live stream has no Duration.
    const ticks = duration orelse return .unknown;
    return seconds(ticks * @as(f64, @floatFromInt(scale)) / 1e9);
}

// --- WAV ----------------------------------------------------------------------

// Only the header: the data chunk's declared size gives the length.
fn wav(bytes: []const u8) Result {
    var sample_rate: u32 = 0;
    var block_align: u16 = 0;
    var pos: usize = 12;
    while (bytes.len - pos >= 8) {
        const id = bytes[pos..][0..4];
        const size = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
        pos += 8;
        if (std.mem.eql(u8, id, "fmt ")) {
            if (bytes.len - pos < 14) return .unknown;
            sample_rate = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
            block_align = std.mem.readInt(u16, bytes[pos + 12 ..][0..2], .little);
        } else if (std.mem.eql(u8, id, "data")) {
            // A streamed file leaves the size 0 or all ones.
            if (sample_rate == 0 or block_align == 0 or size == 0 or size == std.math.maxInt(u32)) {
                return .unknown;
            }
            const frames: f64 = @floatFromInt(size / block_align);
            return seconds(frames / @as(f64, @floatFromInt(sample_rate)));
        }
        // chunks are padded to an even size
        const skip = @as(usize, size) + (size & 1);
        if (skip > bytes.len - pos) {
            return .unknown;
        }
        pos += skip;
    }
    return .unknown;
}

// --- MP3 ----------------------------------------------------------------------

// kbps, by [version is MPEG-1][layer - 1][index]. Layers II and III share
// MPEG-2's table.
const bitrates = [2][3][15]u16{
    .{
        .{ 0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256 },
        .{ 0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160 },
        .{ 0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160 },
    },
    .{
        .{ 0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448 },
        .{ 0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384 },
        .{ 0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320 },
    },
};

// Frame count from a Xing/Info or VBRI header, else the bitrate of a CBR file
// over its size.
fn mp3(bytes: []const u8, total: ?u64) Result {
    var pos: usize = 0;
    if (bytes.len >= 10 and std.mem.eql(u8, bytes[0..3], "ID3")) {
        // syncsafe: 7 bits a byte
        var size: usize = 0;
        for (bytes[6..10]) |b| size = size << 7 | (b & 0x7f);
        // a footer repeats the header
        pos = 10 + size + if (bytes[5] & 0x10 != 0) @as(usize, 10) else 0;
    }
    if (pos > bytes.len or bytes.len - pos < 4) {
        return .unknown;
    }

    const h = bytes[pos..][0..4];
    if (h[0] != 0xff or h[1] & 0xe0 != 0xe0) {
        return .unknown;
    }
    // 0: MPEG-2.5, 2: MPEG-2, 3: MPEG-1
    const version = (h[1] >> 3) & 3;
    // 1: III, 2: II, 3: I
    const layer_bits = (h[1] >> 1) & 3;
    const bitrate_index = h[2] >> 4;
    const rate_index = (h[2] >> 2) & 3;
    if (version == 1 or layer_bits == 0 or bitrate_index == 15 or rate_index == 3) {
        return .unknown;
    }
    const layer: u2 = @intCast(4 - layer_bits);
    const mpeg1 = version == 3;
    const sample_rate: f64 = @floatFromInt(@as(u32, switch (rate_index) {
        0 => 44100,
        1 => 48000,
        else => 32000,
    }) >> switch (version) {
        3 => 0,
        2 => 1,
        else => 2,
    });
    const samples_per_frame: f64 = switch (layer) {
        1 => 384,
        2 => 1152,
        else => if (mpeg1) 1152 else 576,
    };

    // after the side information, whose size depends on version and channels
    const mono = h[3] >> 6 == 3;
    const xing = pos + 4 + @as(usize, if (mpeg1) (if (mono) 17 else 32) else (if (mono) 9 else 17));
    if (bytes.len >= xing + 12 and (std.mem.eql(u8, bytes[xing..][0..4], "Xing") or std.mem.eql(u8, bytes[xing..][0..4], "Info"))) {
        const flags = std.mem.readInt(u32, bytes[xing + 4 ..][0..4], .big);
        if (flags & 1 != 0) {
            const frames: f64 = @floatFromInt(std.mem.readInt(u32, bytes[xing + 8 ..][0..4], .big));
            return seconds(frames * samples_per_frame / sample_rate);
        }
    }
    const vbri = pos + 4 + 32;
    if (bytes.len >= vbri + 18 and std.mem.eql(u8, bytes[vbri..][0..4], "VBRI")) {
        const frames: f64 = @floatFromInt(std.mem.readInt(u32, bytes[vbri + 14 ..][0..4], .big));
        return seconds(frames * samples_per_frame / sample_rate);
    }

    // free format has no bitrate
    const kbps = bitrates[@intFromBool(mpeg1)][layer - 1][bitrate_index];
    const size = total orelse return .unknown;
    if (kbps == 0 or size <= pos) {
        return .unknown;
    }
    return seconds(@as(f64, @floatFromInt(size - pos)) * 8 / (@as(f64, @floatFromInt(kbps)) * 1000));
}

const testing = @import("../testing.zig");
test "media duration: MP4" {
    const fast = @embedFile("tests/fixtures/media/30s_faststart.mp4");
    try expectSeconds(30, parse(fast, 0, fast.len));
    // only as far as mvhd
    try expectSeconds(30, parse(fast[0..200], 0, null));

    // moov after mdat: ftyp (32) + free (8) + mdat (27059)
    const last = @embedFile("tests/fixtures/media/30s_moov_last.mp4");
    const prefix = last[0..prefix_size];
    try testing.expectEqual(Result{ .seek = 27099 }, parse(prefix, 0, last.len));
    try expectSeconds(30, parse(last[27099..], 27099, last.len));
    // the file ends with mdat
    try testing.expectEqual(@as(Result, .unknown), parse(prefix, 0, 27099));
}

test "media duration: MP4 v1 mvhd and fragmented" {
    // ftyp, then moov holding a version 1 mvhd (timescale 1000) and an mvex
    // whose version 0 mehd holds a fragmented file's duration.
    var file: [16 + 8 + 40 + 8 + 16]u8 = @splat(0);
    @memcpy(file[0..16], "\x00\x00\x00\x10ftypisom\x00\x00\x00\x00");
    std.mem.writeInt(u32, file[16..20], 8 + 40 + 24, .big);
    @memcpy(file[20..24], "moov");
    std.mem.writeInt(u32, file[24..28], 40, .big);
    @memcpy(file[28..32], "mvhd");
    file[32] = 1;
    std.mem.writeInt(u32, file[52..56], 1000, .big);
    std.mem.writeInt(u32, file[64..68], 24, .big);
    @memcpy(file[68..72], "mvex");
    std.mem.writeInt(u32, file[72..76], 16, .big);
    @memcpy(file[76..80], "mehd");
    std.mem.writeInt(u32, file[84..88], 12_250, .big);

    // mvhd's duration is 0
    try expectSeconds(12.25, parse(&file, 0, null));

    std.mem.writeInt(u64, file[56..64], 90_500, .big);
    try expectSeconds(90.5, parse(&file, 0, null));

    // cut inside mvhd
    try testing.expectEqual(@as(Result, .unknown), parse(file[0..56], 0, null));
}

test "media duration: MP4 sizes from the network" {
    // moov with a 64-bit size of all ones, after ftyp
    var huge: [32]u8 = @splat(0);
    @memcpy(huge[0..16], "\x00\x00\x00\x10ftypisom\x00\x00\x00\x00");
    @memcpy(huge[16..24], "\x00\x00\x00\x01moov");
    @memset(huge[24..32], 0xff);
    try testing.expectEqual(@as(Result, .unknown), parse(&huge, 0, null));

    // the same as a box to skip: its end can't be read from
    @memcpy(huge[20..24], "mdat");
    try testing.expectEqual(@as(Result, .unknown), parse(&huge, 0, null));
    try testing.expectEqual(@as(Result, .unknown), parse(huge[16..], std.math.maxInt(u64) - 8, null));

    // a box whose end is just past the prefix: the next header is cut
    var prefix: [prefix_size]u8 = @splat(0);
    @memcpy(prefix[0..16], "\x00\x00\x00\x10ftypisom\x00\x00\x00\x00");
    std.mem.writeInt(u32, prefix[16..20], prefix_size - 16 - 4, .big);
    @memcpy(prefix[20..24], "free");
    try testing.expectEqual(Result{ .seek = prefix_size - 4 }, parse(&prefix, 0, null));
    try testing.expectEqual(@as(Result, .unknown), parse(&prefix, 0, prefix_size - 4));
}

test "media duration: WebM" {
    const webm = @embedFile("tests/fixtures/media/30s.webm");
    try expectSeconds(30, parse(webm, 0, webm.len));
    try testing.expectEqual(@as(Result, .unknown), parse(webm[0..40], 0, null));
}

test "media duration: MP3" {
    // Xing/Info frame count: 419 frames of 576 samples at 8 kHz
    try expectSeconds(30.168, parse(@embedFile("tests/fixtures/media/30s_xing_head.mp3"), 0, null));

    // CBR 8 kbps: from the size, which only the whole file gives
    const cbr = @embedFile("tests/fixtures/media/30s_cbr_head.mp3");
    try testing.expectEqual(@as(Result, .unknown), parse(cbr, 0, null));
    try expectSeconds(30.168, parse(cbr, 0, 30213));
}

test "media duration: WAV header" {
    // 8 kHz mono 8-bit, 24000 bytes of data of which none are here
    var header: [44]u8 = undefined;
    @memcpy(header[0..16], "RIFF\x00\x00\x00\x00WAVEfmt ");
    std.mem.writeInt(u32, header[16..20], 16, .little);
    std.mem.writeInt(u16, header[20..22], 1, .little);
    std.mem.writeInt(u16, header[22..24], 1, .little);
    std.mem.writeInt(u32, header[24..28], 8000, .little);
    std.mem.writeInt(u32, header[28..32], 8000, .little);
    std.mem.writeInt(u16, header[32..34], 1, .little);
    std.mem.writeInt(u16, header[34..36], 8, .little);
    @memcpy(header[36..40], "data");
    std.mem.writeInt(u32, header[40..44], 24000, .little);
    try expectSeconds(3, parse(&header, 0, null));

    // streamed
    std.mem.writeInt(u32, header[40..44], 0xffffffff, .little);
    try testing.expectEqual(@as(Result, .unknown), parse(&header, 0, null));
}

test "media duration: unknown formats" {
    try testing.expectEqual(@as(Result, .unknown), parse("", 0, null));
    try testing.expectEqual(@as(Result, .unknown), parse("<!DOCTYPE html>", 0, 15));
    try testing.expectEqual(@as(Result, .unknown), parse("#EXTM3U\n#EXT-X-VERSION:3\n", 0, null));
    try testing.expectEqual(@as(Result, .unknown), parse("OggS\x00\x02", 0, null));
}

test "media duration: video size" {
    const fast = @embedFile("tests/fixtures/media/30s_faststart.mp4");
    try testing.expectEqual(Size{ .width = 16, .height = 16 }, videoSize(fast, 0).?);
    const last = @embedFile("tests/fixtures/media/30s_moov_last.mp4");
    try testing.expectEqual(Size{ .width = 32, .height = 32 }, videoSize(last[27099..], 27099).?);
    // moov isn't in the prefix
    try testing.expectEqual(null, videoSize(last[0..prefix_size], 0));

    const webm = @embedFile("tests/fixtures/media/30s.webm");
    try testing.expectEqual(Size{ .width = 16, .height = 16 }, videoSize(webm, 0).?);
    try testing.expectEqual(null, videoSize(webm[0..40], 0));

    try testing.expectEqual(null, videoSize(@embedFile("tests/fixtures/media/30s_xing_head.mp3"), 0));
    try testing.expectEqual(null, videoSize("", 0));
}

test "media duration: MP4 video size from a v1 track header, after an audio track, turned" {
    // ftyp, then moov: an audio trak (tkhd v0, 0 x 0), a video trak (tkhd v1,
    // 640 x 360)
    var file: [16 + 8 + (8 + 8 + 84) + (8 + 8 + 96)]u8 = @splat(0);
    @memcpy(file[0..16], "\x00\x00\x00\x10ftypisom\x00\x00\x00\x00");
    std.mem.writeInt(u32, file[16..20], file.len - 16, .big);
    @memcpy(file[20..24], "moov");
    var pos: usize = 24;
    for ([_]struct { version: u8, len: u32, width: u32, height: u32 }{
        .{ .version = 0, .len = 84, .width = 0, .height = 0 },
        .{ .version = 1, .len = 96, .width = 640, .height = 360 },
    }) |t| {
        std.mem.writeInt(u32, file[pos..][0..4], 16 + t.len, .big);
        @memcpy(file[pos + 4 ..][0..4], "trak");
        std.mem.writeInt(u32, file[pos + 8 ..][0..4], 8 + t.len, .big);
        @memcpy(file[pos + 12 ..][0..4], "tkhd");
        const body = file[pos + 16 ..][0..t.len];
        body[0] = t.version;
        std.mem.writeInt(u32, body[t.len - 8 ..][0..4], t.width << 16, .big);
        std.mem.writeInt(u32, body[t.len - 4 ..][0..4], t.height << 16, .big);
        pos += 16 + t.len;
    }
    try testing.expectEqual(Size{ .width = 640, .height = 360 }, videoSize(&file, 0).?);
    // cut inside the video track's header
    try testing.expectEqual(null, videoSize(file[0 .. file.len - 4], 0));

    // turned 90°, as a phone stores a portrait video: b 1, c -1
    const matrix = file[file.len - 96 + 52 ..][0..36];
    std.mem.writeInt(u32, matrix[4..8], 0x0001_0000, .big);
    std.mem.writeInt(u32, matrix[12..16], 0xFFFF_0000, .big);
    try testing.expectEqual(Size{ .width = 360, .height = 640 }, videoSize(&file, 0).?);
}

fn expectSeconds(expected: f64, result: Result) !void {
    switch (result) {
        .duration => |d| try testing.expectDelta(expected, d, 0.01),
        else => {
            std.debug.print("expected {d}s, got {any}\n", .{ expected, result });
            return error.TestExpectedEqual;
        },
    }
}
