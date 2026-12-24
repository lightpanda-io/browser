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
const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const Factory = @import("../../Factory.zig");
const PageGroup = @import("../../PageGroup.zig");

const Node = @import("../Node.zig");
const Element = @import("../Element.zig");

const NodeLive = @import("node_live.zig").NodeLive;

const String = lp.String;

const Mode = enum {
    tag,
    tag_name,
    tag_name_ns,
    class_name,
    all_elements,
    child_elements,
    child_tag,
    cells,
    table_rows,
    select_options,
    selected_options,
    links,
    anchors,
    form,
    listed,
    document_named,
    empty,
};

const HTMLCollection = @This();

pub const _prototype_root = true;

// Finds the collection getElementsByTagName already returned for a root and
// name. The name is as the caller wrote it: 'P' and 'p' are two collections.
pub const TagNameLookup = std.HashMapUnmanaged(TagNameKey, *HTMLCollection, TagNameContext, std.hash_map.default_max_load_percentage);

const TagNameKey = struct {
    root: *Node,
    name: String,
};

const TagNameContext = struct {
    pub fn hash(_: TagNameContext, key: TagNameKey) u64 {
        return std.hash.Wyhash.hash(@intFromPtr(key.root), key.name.str());
    }

    pub fn eql(_: TagNameContext, a: TagNameKey, b: TagNameKey) bool {
        return a.root == b.root and a.name.eql(b.name);
    }
};

_data: union(Mode) {
    tag: NodeLive(.tag),
    tag_name: NodeLive(.tag_name),
    tag_name_ns: NodeLive(.tag_name_ns),
    class_name: NodeLive(.class_name),
    all_elements: NodeLive(.all_elements),
    child_elements: NodeLive(.child_elements),
    child_tag: NodeLive(.child_tag),
    cells: NodeLive(.cells),
    table_rows: NodeLive(.table_rows),
    select_options: NodeLive(.select_options),
    selected_options: NodeLive(.selected_options),
    links: NodeLive(.links),
    anchors: NodeLive(.anchors),
    form: NodeLive(.form),
    listed: NodeLive(.listed),
    document_named: NodeLive(.document_named),
    empty: void,
},
_rc: lp.RC = .{},
// The refcount is shared with the chain leaf (when there is one), so the
// last release can dispatch deinit through either pointer. The root must
// know its allocation shape to destroy the right thing.
_chained: enum(u8) { standalone, form_controls, options } = .standalone,
// Our entry in PageGroup.tag_name_collections, if we have one.
_tag_name_key: ?TagNameKey = null,

pub fn deinit(self: *HTMLCollection, group: *PageGroup) void {
    if (self._tag_name_key) |key| {
        // before the filter's arena goes, it can own key.name
        _ = group.tag_name_collections.remove(key);
    }
    switch (self._data) {
        .empty => {},
        inline else => |*impl| impl.deinit(),
    }
    switch (self._chained) {
        .standalone => group.factory.destroyStandalone(self),
        .form_controls => group.factory.destroy(self.chainLeaf(@import("HTMLFormControlsCollection.zig"))),
        .options => group.factory.destroy(self.chainLeaf(@import("HTMLOptionsCollection.zig"))),
    }
}

fn chainLeaf(self: *HTMLCollection, comptime Leaf: type) *Leaf {
    const offset = comptime Factory.chainOffsetOf(Leaf, Leaf) - Factory.chainOffsetOf(Leaf, HTMLCollection);
    return @ptrFromInt(@intFromPtr(self) + offset);
}

pub fn releaseRef(self: *HTMLCollection, group: *PageGroup) void {
    self._rc.release(self, group);
}

pub fn acquireRef(self: *HTMLCollection) void {
    self._rc.acquire();
}

pub fn length(self: *HTMLCollection, frame: *const Frame) u32 {
    return switch (self._data) {
        .empty => 0,
        inline else => |*impl| impl.length(frame),
    };
}

pub fn getAtIndex(self: *HTMLCollection, index: usize, frame: *const Frame) ?*Element {
    return switch (self._data) {
        .empty => null,
        inline else => |*impl| impl.getAtIndex(index, frame),
    };
}

pub fn getByName(self: *HTMLCollection, name: []const u8) ?*Element {
    if (name.len == 0) {
        return null;
    }

    return switch (self._data) {
        .empty => null,
        inline else => |*impl| impl.getByName(name),
    };
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(HTMLCollection);

    pub const Meta = struct {
        pub const name = "HTMLCollection";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const length = bridge.accessor(HTMLCollection.length, null, .{});
    pub const @"[int]" = bridge.indexedFull(HTMLCollection.getAtIndex, setAtIndex, deleteAtIndex, queryAtIndex, defineAtIndex, getIndexes, .{ .null_as_undefined = true });
    pub const @"[str]" = bridge.namedIndexedFull(struct {
        pub fn wrap(self: *HTMLCollection, name: []const u8) !?*Element {
            if (name.len == 0) {
                return error.NotHandled;
            }

            return self.getByName(name) orelse error.NotHandled;
        }
    }.wrap, null, deleteByName, getNames, queryByName, defineByName, describeByName, .{ .null_as_undefined = true });

    // Named properties are [LegacyUnenumerableNamedProperties]: the query
    // reports them non-enumerable, so for-in skips them while
    // Object.getOwnPropertyNames still lists them via the enumerator.
    fn queryByName(self: *HTMLCollection, name: []const u8) !u32 {
        if (name.len > 0 and self.getByName(name) != null) {
            return js.v8.DontEnum;
        }
        return error.NotHandled;
    }

    // HTMLCollection has no indexed setter: per Web IDL, assigning to or
    // defining any array index property fails (TypeError in strict mode).
    fn setAtIndex(_: *HTMLCollection, _: u32, _: js.Value) bool {
        return false;
    }

    fn defineAtIndex(_: *HTMLCollection, _: u32) bool {
        return false;
    }

    // Supported indexed properties are enumerable, configurable, read-only.
    fn queryAtIndex(self: *HTMLCollection, idx: u32, frame: *Frame) !u32 {
        if (idx < self.length(frame)) {
            return js.v8.ReadOnly;
        }
        return error.NotHandled;
    }

    // Redefining a supported named property fails; unsupported names follow
    // the ordinary path, so expandos remain allowed. Note there is no named
    // setter and no named query: a direct assignment falls through to the
    // ordinary [[Set]] which ends up in defineByName, while an assignment
    // through a derived object (the collection as prototype) must ignore the
    // named property entirely and create an expando on the receiver.
    fn defineByName(self: *HTMLCollection, name: []const u8) !bool {
        if (name.len > 0 and self.getByName(name) != null) {
            return false;
        }
        return error.NotHandled;
    }

    // Named properties are [LegacyUnenumerableNamedProperties]: not
    // enumerable, configurable, read-only.
    fn describeByName(self: *HTMLCollection, name: []const u8) !Descriptor {
        if (name.len > 0) {
            if (self.getByName(name)) |element| {
                return .{
                    .value = element,
                    .writable = false,
                    .enumerable = false,
                    .configurable = true,
                };
            }
        }
        return error.NotHandled;
    }

    const Descriptor = struct {
        value: *Element,
        writable: bool,
        enumerable: bool,
        configurable: bool,
    };

    fn getIndexes(self: *HTMLCollection, frame: *Frame) !js.Array {
        const len = self.length(frame);
        var arr = frame.js.local.?.newArray(len);
        for (0..len) |i| {
            _ = try arr.set(@intCast(i), i, .{});
        }
        return arr;
    }

    // The supported property names: for each element represented by the
    // collection, in tree order, its id and (for HTML elements) its name
    // attribute, skipping empty values and duplicates.
    fn getNames(self: *HTMLCollection, frame: *Frame) !js.Array {
        var names: std.ArrayList([]const u8) = .empty;
        const arena = frame.local_arena;

        const len = self.length(frame);
        for (0..len) |i| {
            const element = self.getAtIndex(i, frame) orelse break;
            if (element.getId()) |id| {
                if (id.len > 0 and !contains(names.items, id)) {
                    try names.append(arena, id);
                }
            }
            if (element._namespace == .html) {
                if (element.getName()) |name| {
                    if (name.len > 0 and !contains(names.items, name)) {
                        try names.append(arena, name);
                    }
                }
            }
        }

        var arr = frame.js.local.?.newArray(@intCast(names.items.len));
        for (names.items, 0..) |name, i| {
            _ = try arr.set(@intCast(i), name, .{});
        }
        return arr;
    }

    fn contains(names: []const []const u8, name: []const u8) bool {
        for (names) |n| {
            if (std.mem.eql(u8, n, name)) return true;
        }
        return false;
    }

    // Supported indexed and named properties can't be deleted (delete returns
    // false, which throws a TypeError in strict mode); unsupported ones follow
    // the ordinary [[Delete]] path.
    fn deleteAtIndex(self: *HTMLCollection, idx: u32, frame: *Frame) !bool {
        if (idx < self.length(frame)) {
            return false;
        }
        return error.NotHandled;
    }

    fn deleteByName(self: *HTMLCollection, name: []const u8) !bool {
        if (self.getByName(name) != null) {
            return false;
        }
        return error.NotHandled;
    }

    pub const item = bridge.function(_item, .{});
    fn _item(self: *HTMLCollection, index: u32, frame: *Frame) ?*Element {
        return self.getAtIndex(index, frame);
    }

    pub const namedItem = bridge.function(HTMLCollection.getByName, .{});
    pub const array_iterator = bridge.arrayIterator(.{ .iterable = false });
};

const testing = @import("../../../testing.zig");
test "WebApi: indexed properties" {
    try testing.htmlRunner("collections/indexed_properties.html", .{});
    try testing.htmlRunner("collections/item.html", .{});
}

test "WebApi: collections' Array.prototype iterators" {
    try testing.htmlRunner("collections/array_iterators.html", .{});
}

test "WebApi: [SameObject] collections" {
    try testing.htmlRunner("collections/same_object.html", .{});
}
