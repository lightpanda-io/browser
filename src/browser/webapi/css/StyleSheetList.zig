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

const std = @import("std");

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");

const Node = @import("../Node.zig");
const Document = @import("../Document.zig");
const ShadowRoot = @import("../ShadowRoot.zig");
const GenericIterator = @import("../collections/iterator.zig").Entry;

const CSSStyleSheet = @import("CSSStyleSheet.zig");

const StyleSheetList = @This();

pub fn registerTypes() []const type {
    return &.{ StyleSheetList, ValueIterator };
}

_sheets: std.ArrayList(*CSSStyleSheet) = .empty,

pub fn init(frame: *Frame) !*StyleSheetList {
    return frame._factory.create(StyleSheetList{});
}

// The list a <style> or <link> adds its sheet to. Null when it isn't in a
// document or a shadow tree.
pub fn forNode(node: *Node, frame: *Frame) !?*StyleSheetList {
    const root = node.getRootNode(.{});
    if (root.is(ShadowRoot)) |shadow| {
        return try shadow.getStyleSheets(frame);
    }
    if (root.is(Document)) |doc| {
        return try doc.getStyleSheets(frame);
    }
    return null;
}

pub fn length(self: *const StyleSheetList) u32 {
    return @intCast(self._sheets.items.len);
}

pub fn item(self: *const StyleSheetList, index: usize) ?*CSSStyleSheet {
    if (index >= self._sheets.items.len) return null;
    return self._sheets.items[index];
}

pub fn add(self: *StyleSheetList, sheet: *CSSStyleSheet, frame: *Frame) !void {
    try self._sheets.append(frame.page_arena, sheet);
}

pub fn remove(self: *StyleSheetList, sheet: *CSSStyleSheet) void {
    for (self._sheets.items, 0..) |s, i| {
        if (s == sheet) {
            _ = self._sheets.orderedRemove(i);
            return;
        }
    }
}

fn values(self: *StyleSheetList, frame: *Frame) !*ValueIterator {
    return .init(.{ .list = self }, frame);
}

const ValueIterator = GenericIterator(Iterator, null);

const Iterator = struct {
    index: u32 = 0,
    list: *StyleSheetList,

    pub fn next(self: *Iterator, _: *Frame) ?*CSSStyleSheet {
        const sheet = self.list.item(self.index) orelse return null;
        self.index += 1;
        return sheet;
    }
};

pub const JsApi = struct {
    pub const bridge = js.Bridge(StyleSheetList);

    pub const Meta = struct {
        pub const name = "StyleSheetList";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const length = bridge.accessor(StyleSheetList.length, null, .{});
    pub const @"[]" = bridge.indexed(StyleSheetList.item, null, .{ .null_as_undefined = true });
    pub const symbol_iterator = bridge.iterator(StyleSheetList.values, .{});
};
