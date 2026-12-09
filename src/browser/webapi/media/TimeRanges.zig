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

const TimeRanges = @This();

_range: ?Range,

pub const Range = struct {
    start: f64,
    end: f64,
};

fn getLength(self: *const TimeRanges) u32 {
    return if (self._range == null) 0 else 1;
}

fn start(self: *const TimeRanges, index: u32) !f64 {
    return (try self.at(index)).start;
}

fn end(self: *const TimeRanges, index: u32) !f64 {
    return (try self.at(index)).end;
}

fn at(self: *const TimeRanges, index: u32) !Range {
    const range = self._range orelse return error.IndexSizeError;
    if (index != 0) {
        return error.IndexSizeError;
    }
    return range;
}

pub const JsApi = struct {
    const js = @import("../../js/js.zig");
    pub const bridge = js.Bridge(TimeRanges);

    pub const Meta = struct {
        pub const name = "TimeRanges";
        pub var class_id: bridge.ClassId = undefined;
        // A new object on every read of buffered, played or seekable
        pub const optional_identity = true;
    };

    pub const length = bridge.accessor(TimeRanges.getLength, null, .{});
    pub const start = bridge.function(TimeRanges.start, .{});
    pub const end = bridge.function(TimeRanges.end, .{});
};
