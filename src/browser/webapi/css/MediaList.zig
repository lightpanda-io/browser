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
const Parser = @import("../../css/Parser.zig");
const MediaQuery = @import("../../css/MediaQuery.zig");

const CSSMediaRule = @import("CSSMediaRule.zig");

/// A CSSMediaRule's media: a view of its prelude.
const MediaList = @This();

_rule: *CSSMediaRule,

fn text(self: *const MediaList) []const u8 {
    return Parser.atRulePrelude(self._rule.asCSSRule().entry().text());
}

fn getMediaText(self: *const MediaList) []const u8 {
    return self.text();
}

// [LegacyNullToEmptyString]
fn setMediaText(self: *const MediaList, value: js.Value, frame: *Frame) !void {
    return setText(self._rule, if (value.isNull()) "" else try value.toZig([]const u8), frame);
}

pub fn setText(media_rule: *CSSMediaRule, value: []const u8, frame: *Frame) !void {
    const rule = media_rule.asCSSRule();
    try rule.entry().setPrelude(frame.page_group.recycling, try normalize(frame.local_arena, value));
    rule.changed(frame);
}

// The queries, comma separated. Like Chrome, one that holds a `{`, `}` or `;`
// is unparsable and becomes `not all`: written as is, it would end the rule
// early in cssText.
fn normalize(arena: std.mem.Allocator, value: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var it = MediaQuery.ListIterator.init(value);
    while (it.next()) |query| {
        if (out.written().len > 0) {
            try out.writer.writeAll(", ");
        }
        const valid = std.mem.findAny(u8, query, "{};") == null;
        try out.writer.writeAll(if (valid) query else "not all");
    }
    return out.written();
}

fn getLength(self: *const MediaList) u32 {
    var count: u32 = 0;
    var it = MediaQuery.ListIterator.init(self.text());
    while (it.next()) |_| {
        count += 1;
    }
    return count;
}

fn item(self: *const MediaList, index: u32) ?[]const u8 {
    var i: u32 = 0;
    var it = MediaQuery.ListIterator.init(self.text());
    while (it.next()) |query| : (i += 1) {
        if (i == index) {
            return query;
        }
    }
    return null;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(MediaList);

    pub const Meta = struct {
        pub const name = "MediaList";
        pub var class_id: bridge.ClassId = undefined;
        // Only CSSMediaRule.media hands one out, cached on the rule's wrapper
        pub const optional_identity = true;
    };

    pub const mediaText = bridge.accessor(MediaList.getMediaText, MediaList.setMediaText, .{});
    pub const length = bridge.accessor(MediaList.getLength, null, .{});
    pub const item = bridge.function(MediaList.item, .{});
    pub const @"[]" = bridge.indexed(MediaList.item, null, .{ .null_as_undefined = true });
    pub const array_iterator = bridge.arrayIterator(.{ .iterable = false });
    pub const toString = bridge.function(MediaList.getMediaText, .{});
};
