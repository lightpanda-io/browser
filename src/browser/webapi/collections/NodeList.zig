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

const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const PageGroup = @import("../../PageGroup.zig");
const Frame = @import("../../Frame.zig");

const Node = @import("../Node.zig");

const ChildNodes = @import("ChildNodes.zig");
const RadioNodeList = @import("RadioNodeList.zig");
const SelectorList = @import("../selector/List.zig");
const NodeLive = @import("node_live.zig").NodeLive;

const NodeList = @This();

_data: union(enum) {
    child_nodes: ChildNodes,
    selector_list: *SelectorList,
    radio_node_list: *RadioNodeList,
    name: *ByName,
},
_rc: lp.RC = .{},

// Done this way to keep NodeList small, else every querySelectorAll() is
// @sizeOf(NodeLive(.name))
const ByName = struct {
    arena: *lp.Arena, // holds ByName, the name value and the NodeList
    live: NodeLive(.name),
};

pub fn initByName(root: *Node, name: []const u8, frame: *Frame) !*NodeList {
    const arena = try frame.getArena(.tiny, "getElementsByName");
    errdefer arena.release();
    const allocator = arena.allocator();

    const by_name = try allocator.create(ByName);
    by_name.* = .{
        .arena = arena,
        .live = .init(root, try allocator.dupe(u8, name), frame),
    };

    const list = try allocator.create(NodeList);
    list.* = .{ ._data = .{ .name = by_name } };
    return list;
}

pub fn deinit(self: *NodeList, group: *PageGroup) void {
    switch (self._data) {
        .child_nodes => group.factory.destroy(self),
        .selector_list => |list| list.deinit(group),
        .radio_node_list => |rnl| rnl._form_collection.releaseRef(group),
        .name => |by_name| by_name.arena.release(),
    }
}

pub fn releaseRef(self: *NodeList, group: *PageGroup) void {
    self._rc.release(self, group);
}

pub fn acquireRef(self: *NodeList) void {
    self._rc.acquire();
}

pub fn length(self: *NodeList, frame: *Frame) u32 {
    return switch (self._data) {
        .child_nodes => |*impl| impl.length(frame),
        .selector_list => |impl| @intCast(impl.getLength()),
        .radio_node_list => |impl| impl.getLength(),
        .name => |by_name| by_name.live.length(frame),
    };
}

fn indexedGet(self: *NodeList, index: usize, frame: *Frame) !*Node {
    return self.getAtIndex(index, frame) orelse return error.NotHandled;
}

pub fn getAtIndex(self: *NodeList, index: usize, frame: *Frame) ?*Node {
    return switch (self._data) {
        .child_nodes => |*impl| impl.getAtIndex(index, frame),
        .selector_list => |impl| impl.getAtIndex(index),
        .radio_node_list => |impl| impl.getAtIndex(index),
        .name => |by_name| if (by_name.live.getAtIndex(index, frame)) |el| el.asNode() else null,
    };
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(NodeList);

    pub const Meta = struct {
        pub const name = "NodeList";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const length = bridge.accessor(NodeList.length, null, .{});
    pub const @"[]" = bridge.indexed(NodeList.indexedGet, getIndexes, .{ .null_as_undefined = true });
    pub const item = bridge.function(_item, .{});
    // An unsigned long: -1 wraps to past the end, what isn't a number is 0
    fn _item(self: *NodeList, index: u32, frame: *Frame) ?*Node {
        return self.getAtIndex(index, frame);
    }
    pub const array_iterator = bridge.arrayIterator(.{ .iterable = true });

    fn getIndexes(self: *NodeList, frame: *Frame) !js.Array {
        const len = self.length(frame);
        var arr = frame.js.local.?.newArray(len);
        for (0..len) |i| {
            _ = try arr.set(@intCast(i), i, .{});
        }
        return arr;
    }
};
