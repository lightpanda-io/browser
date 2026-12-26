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

// Identity manages the mapping between Zig instances and their v8::Object wrappers.
// This provides object identity semantics - the same Zig instance always maps to
// the same JS object within a given Identity scope.
//
// Main world contexts share a single Identity (on Session), ensuring that
// `window.top.document === top's document` works across same-origin frames.
//
// Isolated worlds (CDP inspector) have their own Identity, ensuring their
// v8::Global wrappers don't leak into the main world.

const std = @import("std");
const js = @import("js.zig");

const reflect = @import("../reflect.zig");
const Factory = @import("../Factory.zig");

const v8 = js.v8;
const Allocator = std.mem.Allocator;
const IS_DEBUG = @import("lightpanda").IS_DEBUG;

const Identity = @This();

// not an arena, it can grow a lot, and we want to free the old space when it does
allocator: Allocator,

// Maps Zig instance pointers to their v8::Global(Object) wrappers.
identity_map: std.HashMapUnmanaged(usize, v8.Global, PtrContext, std.hash_map.default_max_load_percentage) = .empty,

// Keys of the instances wrapped without an entry above. These should never be
// handed out twice, and in debug, we track it here to catch it.
no_identity: if (IS_DEBUG) std.AutoHashMapUnmanaged(usize, void) else void = if (IS_DEBUG) .empty else {},

// Keys are object addresses, so a multiply-xorshift is enough and cheaper than
// the default Wyhash. The map takes the slot from the low bits and the
// fingerprint from the top 7, so both need mixing.
const PtrContext = struct {
    pub fn hash(_: PtrContext, key: usize) u64 {
        const h = @as(u64, key) *% 0x9e3779b97f4a7c15;
        return h ^ (h >> 32);
    }

    pub fn eql(_: PtrContext, a: usize, b: usize) bool {
        return a == b;
    }
};

// The identity_map key for a given instance. This is always the root of the
// prototype chain and it's the same value/address used in TaggedOpaque.base.
pub fn keyOf(value: anytype) usize {
    const T = reflect.Struct(@TypeOf(value));
    if (comptime Factory.chainOffsetOf(T, T) + @sizeOf(T) == 0) {
        // A zero-size allocation has no address of its own.
        @compileError(@typeName(T) ++ ": chain has no fields, add a `_pad: bool = false`");
    }
    return @intFromPtr(value) - comptime Factory.chainOffsetOf(T, T);
}

// Drops the instance's wrapper, if it has one.
pub fn remove(self: *Identity, key: usize) void {
    if (self.identity_map.fetchRemove(key)) |kv| {
        var global = kv.value;
        v8.v8__Global__Reset(&global);
    }
}

// Clears the tombstones of removed wrappers, which slow lookups down. Pointers
// into the map are invalidated, as on growth.
pub fn rehash(self: *Identity) void {
    // rehash needs an allocated map
    if (self.identity_map.capacity() > 0) {
        self.identity_map.rehash(PtrContext{});
    }
}

pub fn deinit(self: *Identity) void {
    var it = self.identity_map.valueIterator();
    while (it.next()) |global| {
        v8.v8__Global__Reset(global);
    }
    self.identity_map.deinit(self.allocator);
    // Left usable: Page.deinit's finalizer cleanup still looks entries up, and
    // a CDP isolated world reuses its Identity for the next page.
    self.identity_map = .empty;
    if (comptime IS_DEBUG) {
        self.no_identity.deinit(self.allocator);
        self.no_identity = .empty;
    }
}
