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

const js = @import("../../js/js.zig");
const PageGroup = @import("../../PageGroup.zig");
const Frame = @import("../../Frame.zig");
const Touch = @import("Touch.zig");
const TouchEvent = @import("TouchEvent.zig");

// One of a TouchEvent's touches, targetTouches or changedTouches. It's in the
// event's arena and keeps the event alive, which keeps its touches alive.
const TouchList = @This();

_event: *TouchEvent,
_touches: []const *Touch,

pub fn acquireRef(self: *TouchList) void {
    self._event.asEvent().acquireRef();
}

pub fn releaseRef(self: *TouchList, group: *PageGroup) void {
    self._event.asEvent().releaseRef(group);
}

fn length(self: *const TouchList) u32 {
    return @intCast(self._touches.len);
}

pub fn item(self: *TouchList, index: usize) ?*Touch {
    if (index >= self._touches.len) {
        return null;
    }
    return self._touches[index];
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(TouchList);

    pub const Meta = struct {
        pub const name = "TouchList";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const length = bridge.accessor(TouchList.length, null, .{});
    pub const @"[]" = bridge.indexed(TouchList.item, getIndexes, .{ .null_as_undefined = true });
    pub const array_iterator = bridge.arrayIterator(.{ .iterable = false });
    pub const item = bridge.function(TouchList.item, .{});

    fn getIndexes(self: *TouchList, frame: *Frame) !js.Array {
        const len = self.length();
        var arr = frame.js.local.?.newArray(len);
        for (0..len) |i| {
            _ = try arr.set(@intCast(i), i, .{});
        }
        return arr;
    }
};
