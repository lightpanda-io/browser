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
const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");

const Allocator = std.mem.Allocator;

pub fn registerTypes() []const type {
    return &.{Storage};
}

pub const Cookie = @import("Cookie.zig");

pub const Shed = struct {
    _origins: std.StringHashMapUnmanaged(*Bucket) = .empty,

    pub fn deinit(self: *Shed, allocator: Allocator) void {
        var it = self._origins.iterator();
        while (it.next()) |kv| {
            allocator.free(kv.key_ptr.*);
            kv.value_ptr.*.deinit();
            allocator.destroy(kv.value_ptr.*);
        }
        self._origins.deinit(allocator);
    }

    pub fn get(self: *const Shed, origin: []const u8) ?*Bucket {
        return self._origins.get(origin);
    }

    pub fn getOrPut(self: *Shed, allocator: Allocator, origin: []const u8) !*Bucket {
        const gop = try self._origins.getOrPut(allocator, origin);
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer std.debug.assert(self._origins.remove(origin));

        const bucket = try allocator.create(Bucket);
        errdefer allocator.destroy(bucket);
        bucket.* = .init(allocator);

        gop.key_ptr.* = try allocator.dupe(u8, origin);
        gop.value_ptr.* = bucket;
        return bucket;
    }
};

// The storage area is keyed by the tuple origin (scheme, host, port).
// document.domain rewrites js.origin.key into a '!'-marked effective domain
// and drops the port; that key is only for DOM access. The tuple origin stays
// on the frame. Until a navigation commits, js.origin is still the parent's
// or an opaque one, and that is what selects storage, so only the '!' marker
// falls back to frame.origin.
pub fn areaKey(frame: *const Frame) []const u8 {
    const key = frame.js.origin.key;
    if (key.len != 0 and key[0] == '!') {
        return frame.origin orelse key;
    }
    return key;
}

pub const Bucket = struct {
    local: Lookup,
    session: Lookup,

    pub fn init(allocator: Allocator) Bucket {
        return .{
            .local = .{ ._allocator = allocator },
            .session = .{ ._allocator = allocator },
        };
    }

    pub fn deinit(self: *Bucket) void {
        self.local.deinit();
        self.session.deinit();
    }
};

pub const Lookup = struct {
    _data: std.StringHashMapUnmanaged([]const u8) = .empty,
    _size: usize = 0,
    _allocator: Allocator,

    const max_size = 5 * 1024 * 1024;

    pub fn deinit(self: *Lookup) void {
        var it = self._data.iterator();
        while (it.next()) |entry| {
            self._allocator.free(entry.key_ptr.*);
            self._allocator.free(entry.value_ptr.*);
        }
        self._data.deinit(self._allocator);
        self._size = 0;
    }

    pub fn getItem(self: *const Lookup, k: []const u8) ?[]const u8 {
        return self._data.get(k);
    }

    pub fn setItem(self: *Lookup, k: []const u8, value: []const u8) !void {
        const old_len = if (self._data.get(k)) |old| old.len else 0;
        std.debug.assert(old_len <= self._size);
        if (self._size - old_len + value.len > max_size) {
            return error.QuotaExceeded;
        }

        if (self._data.getPtr(k)) |value_ptr| {
            const value_owned = try self._allocator.dupe(u8, value);
            self._size -= value_ptr.*.len;
            self._allocator.free(value_ptr.*);
            value_ptr.* = value_owned;
            self._size += value.len;
        } else {
            const key_owned = try self._allocator.dupe(u8, k);
            errdefer self._allocator.free(key_owned);
            const value_owned = try self._allocator.dupe(u8, value);
            errdefer self._allocator.free(value_owned);

            try self._data.put(self._allocator, key_owned, value_owned);
            self._size += value.len;
        }
    }

    pub fn removeItem(self: *Lookup, k: []const u8) void {
        const kv = self._data.fetchRemove(k) orelse return;
        self._size -= kv.value.len;
        self._allocator.free(kv.key);
        self._allocator.free(kv.value);
    }

    pub fn clear(self: *Lookup) void {
        var it = self._data.iterator();
        while (it.next()) |entry| {
            self._allocator.free(entry.key_ptr.*);
            self._allocator.free(entry.value_ptr.*);
        }
        self._data.clearRetainingCapacity();
        self._size = 0;
    }

    pub fn key(self: *const Lookup, index: u32) ?[]const u8 {
        var it = self._data.keyIterator();
        var i: u32 = 0;
        while (it.next()) |k| {
            if (i == index) {
                return k.*;
            }
            i += 1;
        }
        return null;
    }

    pub fn iterator(self: *const Lookup) std.StringHashMapUnmanaged([]const u8).Iterator {
        return self._data.iterator();
    }

    pub fn getLength(self: *const Lookup) u32 {
        return @intCast(self._data.count());
    }

    fn hasItem(self: *const Lookup, k: []const u8) bool {
        return self._data.contains(k);
    }

    pub fn keys(self: *const Lookup, exec: *const js.Execution) !js.Array {
        const local = exec.js.local.?;
        var arr = local.newArray(self.getLength());
        var it = self._data.keyIterator();
        var i: u32 = 0;
        while (it.next()) |k| : (i += 1) {
            _ = try arr.set(i, k.*, .{});
        }
        return arr;
    }
};

pub const Kind = enum { local, session };

// Called after a web-facing mutation. CDP writes the map directly and does
// not go through here, so it does not broadcast.
pub const NotifyChange = *const fn (*Storage, *Frame, ?[]const u8, ?[]const u8, ?[]const u8) void;
pub var notify_change: ?NotifyChange = null;

// One Storage object per document. Windows of an origin share the map and
// keep distinct objects, which is what a storage event's storageArea is.
pub const Storage = struct {
    _map: *Lookup,
    _kind: Kind,
    _frame: js.FrameHandle,

    pub fn getItem(self: *const Storage, k: []const u8) ?[]const u8 {
        return self._map.getItem(k);
    }

    pub fn setItem(self: *Storage, k: []const u8, value: []const u8) !void {
        const old = self._map.getItem(k);
        if (old) |existing| if (std.mem.eql(u8, existing, value)) return;

        // setItem frees the previous value, so copy what the event needs first.
        const frame = self._frame.get();
        const old_copy, const key_copy, const value_copy = if (frame) |f| blk: {
            const arena = f.call_arena;
            break :blk .{
                if (old) |existing| try arena.dupe(u8, existing) else null,
                try arena.dupe(u8, k),
                try arena.dupe(u8, value),
            };
        } else .{ null, k, value };

        try self._map.setItem(k, value);
        if (frame) |f| {
            if (notify_change) |notify| notify(self, f, key_copy, old_copy, value_copy);
        }
    }

    pub fn removeItem(self: *Storage, k: []const u8) void {
        const old = self._map.getItem(k) orelse return;
        if (self._frame.get()) |frame| {
            if (notify_change) |notify| notify(self, frame, k, old, null);
        }
        self._map.removeItem(k);
    }

    pub fn clear(self: *Storage) void {
        if (self._map.getLength() == 0) return;
        if (self._frame.get()) |frame| {
            if (notify_change) |notify| notify(self, frame, null, null, null);
        }
        self._map.clear();
    }

    pub fn key(self: *const Storage, index: u32) ?[]const u8 {
        return self._map.key(index);
    }

    pub fn getLength(self: *const Storage) u32 {
        return self._map.getLength();
    }

    pub fn keys(self: *const Storage, exec: *const js.Execution) !js.Array {
        return self._map.keys(exec);
    }

    fn hasItem(self: *const Storage, k: []const u8) bool {
        return self._map.hasItem(k);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Storage);

        pub const Meta = struct {
            pub const name = "Storage";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const length = bridge.accessor(Storage.getLength, null, .{});
        pub const getItem = bridge.function(Storage.getItem, .{});
        pub const setItem = bridge.function(Storage.setItem, .{});
        pub const removeItem = bridge.function(Storage.removeItem, .{});
        pub const clear = bridge.function(Storage.clear, .{});
        pub const key = bridge.function(Storage.key, .{});
        pub const @"[str]" = bridge.namedIndexed(Storage.getItem, Storage.setItem, Storage.removeItem, Storage.keys, Storage.hasItem, .{ .null_as_undefined = true });
        pub const @"[int]" = bridge.indexedReadWrite(_getByIndex, _setByIndex, _removeByIndex, _indexHas, null, .{ .null_as_undefined = true });

        // v8 routes storage[9] to the indexed interceptor, so we need to do the
        // int -> string conversion
        fn _getByIndex(self: *const Storage, idx: u32) ?[]const u8 {
            var buf: [10]u8 = undefined;
            return self.getItem(std.mem.print(&buf, "{d}", .{idx}) catch unreachable);
        }

        fn _setByIndex(self: *Storage, idx: u32, value: []const u8) !void {
            var buf: [10]u8 = undefined;
            return self.setItem(std.mem.print(&buf, "{d}", .{idx}) catch unreachable, value);
        }

        fn _removeByIndex(self: *Storage, idx: u32) void {
            var buf: [10]u8 = undefined;
            self.removeItem(std.mem.print(&buf, "{d}", .{idx}) catch unreachable);
        }

        fn _indexHas(self: *const Storage, idx: u32) bool {
            var buf: [10]u8 = undefined;
            return self.hasItem(std.mem.print(&buf, "{d}", .{idx}) catch unreachable);
        }
    };
};

const testing = @import("../../../testing.zig");
test "WebApi: Storage" {
    try testing.htmlRunner("storage.html", .{});
}

test "WebApi: Storage events" {
    try testing.htmlRunner("storage_event.html", .{});
}
