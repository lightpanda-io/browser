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

const Event = @import("../Event.zig");
const EventTarget = @import("../EventTarget.zig");

const Navigation = @import("Navigation.zig");
const NavigationState = @import("root.zig").NavigationState;

const NavigationHistoryEntry = @This();

pub const Proto = EventTarget;

// https://developer.mozilla.org/en-US/docs/Web/API/NavigationHistoryEntry
_proto: *EventTarget,
_navigation: *Navigation,
_id: []const u8,
_key: []const u8,
_url: ?[:0]const u8,
_state: NavigationState,
// The document this entry belongs to (Frame._history_document_id). Entries
// created by pushState/replaceState or a fragment navigation share their
// document's id; traversing between them stays in that document.
_document_id: u32,

pub fn asEventTarget(self: *NavigationHistoryEntry) *EventTarget {
    return self._proto;
}

// Null once the entry's frame is removed: its getters then return empty values.
fn targetFrame(self: *const NavigationHistoryEntry, running: *Frame) ?*Frame {
    return self._navigation.targetFrame(running);
}

fn id(self: *const NavigationHistoryEntry, frame: *Frame) []const u8 {
    if (self.targetFrame(frame) == null) {
        return "";
    }
    return self._id;
}

pub fn index(self: *const NavigationHistoryEntry, frame: *Frame) i32 {
    for (self._navigation.entries(frame), 0..) |entry, i| {
        if (std.mem.eql(u8, entry._id, self._id)) {
            return @intCast(i);
        }
    }

    return -1;
}

fn key(self: *const NavigationHistoryEntry, frame: *Frame) []const u8 {
    if (self.targetFrame(frame) == null) {
        return "";
    }
    return self._key;
}

// https://html.spec.whatwg.org/multipage/browsing-the-web.html#traverse-the-history
// Same document means the entry's document is the frame's current one, not
// that the URLs match: pushState can change the path or query of an entry
// without leaving its document.
pub fn sameDocument(self: *const NavigationHistoryEntry, frame: *Frame) bool {
    return self._document_id == frame._history_document_id;
}

fn url(self: *const NavigationHistoryEntry, frame: *Frame) ?[:0]const u8 {
    if (self.targetFrame(frame) == null) {
        // The spec says null. Chrome returns an empty string.
        return "";
    }
    return self._url;
}

// The serialized Navigation API state, not the History API's.
pub fn navigationState(self: *const NavigationHistoryEntry) ?[]const u8 {
    if (self._state.source == .navigation) {
        return self._state.value;
    }
    return null;
}

const StateReturn = union(enum) { value: ?js.Value, undefined: void };

pub fn getState(self: *const NavigationHistoryEntry, frame: *Frame) !StateReturn {
    if (self.targetFrame(frame) == null) {
        return .undefined;
    }
    const state = self.navigationState() orelse return .undefined;
    return .{ .value = try frame.js.local.?.parseJSON(state) };
}

pub fn fireDispose(self: *NavigationHistoryEntry, frame: *Frame) !void {
    if (!frame.hasDirectListeners(self.asEventTarget(), "dispose")) return;

    const event = try Event.initTrusted(comptime .wrap("dispose"), .{}, frame.page);
    try frame.dispatch(self.asEventTarget(), event, .{ .context = "NavigationHistoryEntry" });
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(NavigationHistoryEntry);

    pub const Meta = struct {
        pub const name = "NavigationHistoryEntry";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const id = bridge.accessor(NavigationHistoryEntry.id, null, .{});
    pub const index = bridge.accessor(NavigationHistoryEntry.index, null, .{});
    pub const key = bridge.accessor(NavigationHistoryEntry.key, null, .{});
    pub const sameDocument = bridge.accessor(struct {
        fn wrap(self: *const NavigationHistoryEntry, frame: *Frame) bool {
            const target = self.targetFrame(frame) orelse return false;
            return self.sameDocument(target);
        }
    }.wrap, null, .{});
    pub const url = bridge.accessor(NavigationHistoryEntry.url, null, .{});
    pub const getState = bridge.function(NavigationHistoryEntry.getState, .{});
    pub const ondispose = EventTarget.handlerAccessor(NavigationHistoryEntry, "dispose");
};
