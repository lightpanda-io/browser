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

// https://w3c.github.io/webcodecs/#videocolorspace

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const Page = @import("../../Page.zig");
const PageGroup = @import("../../PageGroup.zig");

const Execution = js.Execution;

const VideoColorSpace = @This();

_rc: lp.RC = .{},
_arena: *lp.Arena,
_value: Value,

pub const Primaries = enum(u8) {
    bt709 = 0,
    bt470bg = 1,
    smpte170m = 2,
    bt2020 = 3,
    smpte432 = 4,
};
pub const Transfer = enum(u8) {
    bt709 = 0,
    smpte170m = 1,
    @"iec61966-2-1" = 2,
    linear = 3,
    pq = 4,
    hlg = 5,
};
pub const Matrix = enum(u8) {
    rgb = 0,
    bt709 = 1,
    bt470bg = 2,
    smpte170m = 3,
    @"bt2020-ncl" = 4,
};

// Also what VideoFrame stores: it hands out a new VideoColorSpace each time.
pub const Value = struct {
    primaries: ?Primaries = null,
    transfer: ?Transfer = null,
    matrix: ?Matrix = null,
    fullRange: ?bool = null,
};

// VideoColorSpaceInit
pub const Init = struct {
    fullRange: ?bool = null,
    matrix: ?[]const u8 = null,
    primaries: ?[]const u8 = null,
    transfer: ?[]const u8 = null,

    pub fn toValue(self: Init) !Value {
        return .{
            .primaries = try parseEnum(Primaries, self.primaries),
            .transfer = try parseEnum(Transfer, self.transfer),
            .matrix = try parseEnum(Matrix, self.matrix),
            .fullRange = self.fullRange,
        };
    }
};

fn parseEnum(comptime E: type, value: ?[]const u8) !?E {
    const str = value orelse return null;
    return std.meta.stringToEnum(E, str) orelse error.TypeError;
}

fn constructor(init_: ?Init, exec: *const Execution) !*VideoColorSpace {
    const init = init_ orelse Init{};
    return create(try init.toValue(), exec.page);
}

pub fn create(value: Value, page: *Page) !*VideoColorSpace {
    const arena = try page.getPinnedArena("VideoColorSpace");
    errdefer arena.release();
    const self = try arena.create(VideoColorSpace);
    self.* = .{ ._arena = arena, ._value = value };
    return self;
}

pub fn deinit(self: *VideoColorSpace, _: *PageGroup) void {
    self._arena.release();
}

pub fn acquireRef(self: *VideoColorSpace) void {
    self._rc.acquire();
}

pub fn releaseRef(self: *VideoColorSpace, group: *PageGroup) void {
    self._rc.release(self, group);
}

fn enumName(value: anytype) ?[]const u8 {
    return if (value) |v| @tagName(v) else null;
}

fn getPrimaries(self: *const VideoColorSpace) ?[]const u8 {
    return enumName(self._value.primaries);
}

fn getTransfer(self: *const VideoColorSpace) ?[]const u8 {
    return enumName(self._value.transfer);
}

fn getMatrix(self: *const VideoColorSpace) ?[]const u8 {
    return enumName(self._value.matrix);
}

fn getFullRange(self: *const VideoColorSpace) ?bool {
    return self._value.fullRange;
}

// A VideoColorSpaceInit: WebIDL converts dictionary members in lexicographic
// order, and the bridge follows field order.
const Json = struct {
    fullRange: ?bool,
    matrix: ?[]const u8,
    primaries: ?[]const u8,
    transfer: ?[]const u8,
};

fn toJSON(self: *const VideoColorSpace) Json {
    return .{
        .fullRange = self.getFullRange(),
        .matrix = self.getMatrix(),
        .primaries = self.getPrimaries(),
        .transfer = self.getTransfer(),
    };
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(VideoColorSpace);

    pub const Meta = struct {
        pub const name = "VideoColorSpace";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(VideoColorSpace.constructor, .{});
    pub const primaries = bridge.accessor(VideoColorSpace.getPrimaries, null, .{});
    pub const transfer = bridge.accessor(VideoColorSpace.getTransfer, null, .{});
    pub const matrix = bridge.accessor(VideoColorSpace.getMatrix, null, .{});
    pub const fullRange = bridge.accessor(VideoColorSpace.getFullRange, null, .{});
    pub const toJSON = bridge.function(VideoColorSpace.toJSON, .{});
};

const testing = @import("../../../testing.zig");
test "WebApi: VideoColorSpace" {
    try testing.htmlRunner("webcodecs/video_color_space.html", .{});
}
