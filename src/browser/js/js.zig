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
const lp = @import("lightpanda");

pub const v8 = @import("v8").c;

pub const Intercepted = struct {
    pub const yes: u32 = 0;
    pub const no: u32 = 1;
};

const string = @import("../../string.zig");

pub const Env = @import("Env.zig");
pub const bridge = @import("bridge.zig");
pub const Caller = @import("Caller.zig");
pub const Origin = @import("Origin.zig");
pub const Identity = @import("Identity.zig");
pub const Context = @import("Context.zig");
pub const Execution = @import("Execution.zig");
pub const FrameHandle = @import("handle.zig").FrameHandle;
pub const ExecutionHandle = @import("handle.zig").ExecutionHandle;
pub const Local = @import("Local.zig");
pub const TaggedOpaque = @import("TaggedOpaque.zig");
pub const Inspector = @import("Inspector.zig");
pub const Snapshot = @import("Snapshot.zig");
pub const Platform = @import("Platform.zig");
pub const Isolate = @import("Isolate.zig");
pub const HandleScope = @import("HandleScope.zig");
pub const Attribution = @import("Attribution.zig");

pub const Value = @import("Value.zig");
pub const StructuredWriter = Value.StructuredWriter;
pub const StructuredReader = Value.StructuredReader;
pub const Array = @import("Array.zig");
pub const String = @import("String.zig");
pub const Object = @import("Object.zig");
pub const TryCatch = @import("TryCatch.zig");
pub const Thrown = @import("Thrown.zig");
pub const Function = @import("Function.zig");
pub const Promise = @import("Promise.zig");
pub const RegExp = @import("RegExp.zig");
pub const Module = @import("Module.zig");
pub const Script = @import("Script.zig");
pub const BigInt = @import("BigInt.zig");
pub const Number = @import("Number.zig");
pub const Integer = @import("Integer.zig");
pub const PromiseResolver = @import("PromiseResolver.zig");
pub const PromiseRejection = @import("PromiseRejection.zig");

const js = @This();
const Allocator = std.mem.Allocator;

pub fn Bridge(comptime T: type) type {
    return bridge.Builder(T);
}

// Our wrapper around a v8::Global designed to be tracked (in a GlobalTracker).
pub const GlobalSlot = struct {
    handle: v8.Global,
    tracker: ?*GlobalTracker, // null for Bare globals (see IndexedDB)
    gindex: u32, // position in GlobalTracker, used to efficiently remove + reuse

    pub fn reset(self: *GlobalSlot) void {
        v8.v8__Global__Reset(&self.handle);
    }

    // Eager free: reset the handle and, if page-tracked, drop the slot from the
    // tracker and return it to the pool. Idempotent for bare slots.
    pub fn release(self: *GlobalSlot) void {
        self.reset();
        if (self.tracker) |t| {
            t.untrack(self);
        }
    }

    pub fn local(self: *const GlobalSlot, l: *const Local) Value {
        return .{
            .local = l,
            .handle = @ptrCast(v8.v8__Global__Get(&self.handle, l.isolate.handle)),
        };
    }
};

// Per-page owner of persisted v8 handles (v8::Global). Teardown resets all globals
pub const GlobalTracker = struct {
    allocator: Allocator,
    list: std.ArrayList(*GlobalSlot) = .empty,
    pool: std.heap.MemoryPool(GlobalSlot),

    pub fn init(allocator: Allocator) GlobalTracker {
        return .{ .allocator = allocator, .pool = .empty };
    }

    pub fn deinit(self: *GlobalTracker) void {
        for (self.list.items) |slot| {
            slot.reset();
        }
        self.list.deinit(self.allocator);
        self.pool.deinit(self.allocator);
    }

    pub fn track(self: *GlobalTracker, handle: v8.Global) !*GlobalSlot {
        const allocator = self.allocator;
        const slot = try self.pool.create(allocator);
        errdefer self.pool.destroy(slot);
        slot.* = .{
            .handle = handle,
            .tracker = self,
            .gindex = @intCast(self.list.items.len),
        };
        try self.list.append(allocator, slot);
        return slot;
    }

    // swapRemove + updating the moved's index
    fn untrack(self: *GlobalTracker, slot: *GlobalSlot) void {
        const idx = slot.gindex;
        const moved = self.list.pop().?;
        if (moved != slot) {
            self.list.items[idx] = moved;
            // moved has..well...moved, we need to update its gindex
            moved.gindex = idx;
        }
        self.pool.destroy(slot);
    }
};

// Build a v8.Global from a live handle and track it on the context's page.
pub fn newTrackedSlot(ctx: *Context, handle: anytype) !*GlobalSlot {
    var global: v8.Global = undefined;
    v8.v8__Global__New(ctx.isolate.handle, handle, &global);
    errdefer v8.v8__Global__Reset(&global);
    return ctx.page.group.globals.track(global);
}

// If a function returns a []i32, should that map to a plain-old
// JavaScript array, or a Int32Array? It's ambiguous. By default, we'll
// map arrays/slices to the JavaScript arrays. If you want a TypedArray
// wrap it in this.
// Also, this type has nothing to do with the Env. But we place it here
// for consistency. Want a callback? Env.Callback. Want a JsObject?
// Env.JsObject. Want a TypedArray? Env.TypedArray.
pub fn TypedArray(comptime T: type) type {
    return struct {
        values: []const T,

        pub fn dupe(self: TypedArray(T), allocator: Allocator) !TypedArray(T) {
            return .{ .values = try allocator.dupe(T, self.values) };
        }
    };
}

pub const ArrayBuffer = struct {
    values: []const u8,

    // Larger lengths throw a RangeError. Nothing real needs more, and an
    // overcommitted buffer that size can take the whole process down.
    pub const MAX_LENGTH = 4 * 1024 * 1024 * 1024;

    pub fn dupe(self: ArrayBuffer, allocator: Allocator) !ArrayBuffer {
        return .{ .values = try allocator.dupe(u8, self.values) };
    }
};

// An ArrayBuffer or any typed array kind or a DataView, exposed as its raw bytes.
// But not from an underying SharedBuffer.
//
// The `value` is checked when it's converted, but its bytes are only read by
// `bytes()`. Don't hold the slice across anything that can run page code!
pub const BufferSource = struct {
    value: Value,

    pub inline fn bytes(self: BufferSource) []const u8 {
        return Local.bufferSourceBytes(self.value);
    }
};

// An ArrayBuffer or any typed array kind or a DataView, exposed as its raw bytes.
// The underlaying value *can* be a SharedBuffer
// Its bytes are read as BufferSource's are.
pub const AllowSharedBufferSource = struct {
    value: Value,

    pub fn bytes(self: AllowSharedBufferSource) []u8 {
        return Local.bufferSourceBytes(self.value);
    }
};

pub const ArrayType = enum(u8) {
    int8,
    uint8,
    uint8_clamped,
    int16,
    uint16,
    int32,
    uint32,
    float16,
    float32,
    float64,
};

pub fn ArrayBufferRef(comptime kind: ArrayType) type {
    return struct {
        const Self = @This();

        const BackingInt = switch (kind) {
            .int8 => i8,
            .uint8, .uint8_clamped => u8,
            .int16 => i16,
            .uint16 => u16,
            .int32 => i32,
            .uint32 => u32,
            .float16 => f16,
            .float32 => f32,
            .float64 => f64,
        };

        local: *const Local,
        handle: *const v8.Value,

        /// Persisted typed array.
        pub const Global = struct {
            slot: *GlobalSlot,

            pub fn deinit(self: Global) void {
                self.slot.release();
            }

            pub const release = deinit;

            pub fn local(self: Global, l: *const Local) Self {
                return .{ .local = l, .handle = v8.v8__Global__Get(&self.slot.handle, l.isolate.handle).? };
            }
        };

        pub fn init(local: *const Local, size: usize) Self {
            const ctx = local.ctx;
            const isolate = ctx.isolate;
            const bits = switch (@typeInfo(BackingInt)) {
                .int => |n| n.bits,
                .float => |f| f.bits,
                else => unreachable,
            };

            var array_buffer: *const v8.ArrayBuffer = undefined;
            if (size == 0) {
                array_buffer = v8.v8__ArrayBuffer__New(isolate.handle, 0).?;
            } else {
                const buffer_len = size * bits / 8;
                const backing_store = v8.v8__ArrayBuffer__NewBackingStore(isolate.handle, buffer_len).?;
                array_buffer = newArrayBuffer(isolate, backing_store);
            }

            const handle: *const v8.Value = switch (comptime kind) {
                .int8 => @ptrCast(v8.v8__Int8Array__New(array_buffer, 0, size).?),
                .uint8 => @ptrCast(v8.v8__Uint8Array__New(array_buffer, 0, size).?),
                .uint8_clamped => @ptrCast(v8.v8__Uint8ClampedArray__New(array_buffer, 0, size).?),
                .int16 => @ptrCast(v8.v8__Int16Array__New(array_buffer, 0, size).?),
                .uint16 => @ptrCast(v8.v8__Uint16Array__New(array_buffer, 0, size).?),
                .int32 => @ptrCast(v8.v8__Int32Array__New(array_buffer, 0, size).?),
                .uint32 => @ptrCast(v8.v8__Uint32Array__New(array_buffer, 0, size).?),
                .float16 => @ptrCast(v8.v8__Float16Array__New(array_buffer, 0, size).?),
                .float32 => @ptrCast(v8.v8__Float32Array__New(array_buffer, 0, size).?),
                .float64 => @ptrCast(v8.v8__Float64Array__New(array_buffer, 0, size).?),
            };

            return .{ .local = local, .handle = handle };
        }

        pub fn persist(self: *const Self) !Global {
            return .{ .slot = try js.newTrackedSlot(self.local.ctx, self.handle) };
        }

        // Direct view into the typed array's backing memory.
        pub fn slice(self: *const Self) []BackingInt {
            const view: *const v8.ArrayBufferView = @ptrCast(self.handle);
            const byte_len = v8.v8__ArrayBufferView__ByteLength(view);
            if (byte_len == 0) {
                return @constCast(&[_]BackingInt{});
            }
            const byte_offset = v8.v8__ArrayBufferView__ByteOffset(view);
            const array_buffer = v8.v8__ArrayBufferView__Buffer(view).?;
            const data = arrayBufferData(array_buffer).?;
            const base = @as([*]u8, @ptrCast(data)) + byte_offset;
            return @as([*]BackingInt, @ptrCast(@alignCast(base)))[0 .. byte_len / @sizeOf(BackingInt)];
        }
    };
}

fn newArrayBuffer(isolate: Isolate, backing_store: *v8.BackingStore) *const v8.ArrayBuffer {
    var backing_store_ptr = v8.v8__BackingStore__TO_SHARED_PTR(backing_store);
    defer v8.std__shared_ptr__v8__BackingStore__reset(&backing_store_ptr);
    return v8.v8__ArrayBuffer__New2(isolate.handle, &backing_store_ptr).?;
}

pub fn arrayBufferData(array_buffer: *const v8.ArrayBuffer) ?*anyopaque {
    var backing_store_ptr = v8.v8__ArrayBuffer__GetBackingStore(array_buffer);
    defer v8.std__shared_ptr__v8__BackingStore__reset(&backing_store_ptr);
    const backing_store = v8.std__shared_ptr__v8__BackingStore__get(&backing_store_ptr) orelse return null;
    return v8.v8__BackingStore__Data(backing_store);
}

pub fn arrayBufferIsShared(array_buffer: *const v8.ArrayBuffer) bool {
    var backing_store_ptr = v8.v8__ArrayBuffer__GetBackingStore(array_buffer);
    defer v8.std__shared_ptr__v8__BackingStore__reset(&backing_store_ptr);
    const backing_store = v8.std__shared_ptr__v8__BackingStore__get(&backing_store_ptr) orelse return false;
    return v8.v8__BackingStore__IsShared(backing_store);
}

// If a WebAPI takes a []const u8, then we'll coerce any JS value to that string
// so null -> "null". But if a WebAPI takes an optional string, ?[]const u8,
// how should we handle null? If the parameter _isn't_ passed, then it's obvious
// that it should be null, but what if `null` is passed? It's ambiguous, should
// that be null, or "null"? It could depend on the api. So, `null` passed to
// ?[]const u8 will be `null`. If you want it to be "null", use a `.js.NullableString`.
pub const NullableString = struct {
    value: []const u8,
};

// A required argument that accepts null (Web IDL "T?"): unlike a Zig optional
// parameter, omitting the argument is a TypeError, while passing null or
// undefined yields .{ .value = null }. It also counts towards the JS-visible
// function length, which a plain optional would not.
pub fn Nullable(comptime T: type) type {
    return struct {
        value: ?T,

        pub const js_nullable = T;
    };
}

pub fn Variadic(comptime T: type) type {
    return struct {
        values: []const T,

        pub const js_variadic = T;

        pub fn init(values: []const T) @This() {
            return .{ .values = values };
        }
    };
}

// A WebIDL [EnforceRange] integer. NaN, +/i infinity and values outside of T's
// range are a TypeError.
pub fn EnforceRange(comptime T: type) type {
    return struct {
        value: T = 0,

        pub const js_enforce_range = T;
    };
}

pub fn enforceRange(comptime T: type, value: f64) !T {
    if (std.math.isFinite(value) == false) {
        return error.TypeError;
    }
    // [EnforceRange] long long is limited to the safe integer range.
    const min: f64 = @floatFromInt(@max(std.math.minInt(T), -9007199254740991));
    const max: f64 = @floatFromInt(@min(std.math.maxInt(T), 9007199254740991));
    const truncated = @trunc(value);
    if (truncated < min or truncated > max) {
        return error.TypeError;
    }
    return @intFromFloat(truncated);
}

pub const Exception = struct {
    local: *const Local,
    handle: *const v8.Value,
};

pub const MicrotaskQueue = struct {
    handle: *v8.MicrotaskQueue,

    pub fn deinit(self: MicrotaskQueue) void {
        v8.v8__MicrotaskQueue__DELETE(self.handle);
    }
};

// These are simple types that we can convert to JS with only an isolate. This
// is separated from the Caller's zigValueToJs to make it available when we
// don't have a caller (i.e., when setting static attributes on types)
// Fails only for a string longer than V8 accepts (see Isolate.newString).
pub fn simpleZigValueToJs(isolate: Isolate, value: anytype, comptime fail: bool, comptime null_as_undefined: bool) error{InvalidStringLength}!(if (fail) *const v8.Value else ?*const v8.Value) {
    switch (@typeInfo(@TypeOf(value))) {
        .void => return isolate.initUndefined(),
        .null => if (comptime null_as_undefined) return isolate.initUndefined() else return isolate.initNull(),
        .bool => return if (value) isolate.initTrue() else isolate.initFalse(),
        .int => |n| {
            if (comptime n.bits <= 32) {
                return @ptrCast(isolate.initInteger(value).handle);
            }
            if (value >= 0 and value <= 4_294_967_295) {
                return @ptrCast(isolate.initInteger(@as(u32, @intCast(value))).handle);
            }
            if (value >= -2_147_483_648 and value < 0) {
                return @ptrCast(isolate.initInteger(@as(i32, @intCast(value))).handle);
            }
            // 64-bit numbers are represented as floats (that's how it works in JS)
            return @ptrCast(isolate.initNumber(@as(f64, @floatFromInt(value))).handle);
        },
        .comptime_int => {
            if (value >= -2_147_483_648 and value <= 4_294_967_295) {
                return @ptrCast(isolate.initInteger(value).handle);
            }
            return @ptrCast(isolate.initNumber(@as(f64, value)).handle);
        },
        .float, .comptime_float => return @ptrCast(isolate.initNumber(value).handle),
        .pointer => |ptr| {
            if (ptr.size == .slice and ptr.child == u8) {
                return @ptrCast(try isolate.initStringHandle(value));
            }
            if (ptr.size == .one) {
                const one_info = @typeInfo(ptr.child);
                if (one_info == .array and one_info.array.child == u8) {
                    return @ptrCast(try isolate.initStringHandle(value));
                }
            }
        },
        .array => return simpleZigValueToJs(isolate, &value, fail, null_as_undefined),
        .optional => {
            if (value) |v| {
                return simpleZigValueToJs(isolate, v, fail, null_as_undefined);
            }
            if (comptime null_as_undefined) {
                return isolate.initUndefined();
            }
            return isolate.initNull();
        },
        .@"struct" => {
            switch (@TypeOf(value)) {
                string.String => return @ptrCast(try isolate.initStringHandle(value.str())),
                String.OneByte => return @ptrCast(try isolate.initOneByteStringHandle(value.bytes)),
                ArrayBuffer => {
                    const values = value.values;
                    const len = values.len;
                    const backing_store = v8.v8__ArrayBuffer__NewBackingStore(isolate.handle, len).?;
                    if (len > 0) {
                        const data: [*]u8 = @ptrCast(@alignCast(v8.v8__BackingStore__Data(backing_store)));
                        @memcpy(data[0..len], @as([]const u8, @ptrCast(values))[0..len]);
                    }
                    return @ptrCast(newArrayBuffer(isolate, backing_store));
                },
                // zig fmt: off
                TypedArray(u8), TypedArray(u16), TypedArray(u32), TypedArray(u64),
                TypedArray(i8), TypedArray(i16), TypedArray(i32), TypedArray(i64),
                TypedArray(f32), TypedArray(f64),
                // zig fmt: on
                => {
                    const values = value.values;
                    const value_type = @typeInfo(@TypeOf(values)).pointer.child;
                    const len = values.len;
                    const bits = switch (@typeInfo(value_type)) {
                        .int => |n| n.bits,
                        .float => |f| f.bits,
                        else => @compileError("Invalid TypeArray type: " ++ @typeName(value_type)),
                    };

                    var array_buffer: *const v8.ArrayBuffer = undefined;
                    if (len == 0) {
                        array_buffer = v8.v8__ArrayBuffer__New(isolate.handle, 0).?;
                    } else {
                        const buffer_len = len * bits / 8;
                        const backing_store = v8.v8__ArrayBuffer__NewBackingStore(isolate.handle, buffer_len).?;
                        const data: [*]u8 = @ptrCast(@alignCast(v8.v8__BackingStore__Data(backing_store)));
                        @memcpy(data[0..buffer_len], @as([]const u8, @ptrCast(values))[0..buffer_len]);
                        array_buffer = newArrayBuffer(isolate, backing_store);
                    }

                    switch (@typeInfo(value_type)) {
                        .int => |n| switch (n.signedness) {
                            .unsigned => switch (n.bits) {
                                8 => return @ptrCast(v8.v8__Uint8Array__New(array_buffer, 0, len).?),
                                16 => return @ptrCast(v8.v8__Uint16Array__New(array_buffer, 0, len).?),
                                32 => return @ptrCast(v8.v8__Uint32Array__New(array_buffer, 0, len).?),
                                64 => return @ptrCast(v8.v8__BigUint64Array__New(array_buffer, 0, len).?),
                                else => {},
                            },
                            .signed => switch (n.bits) {
                                8 => return @ptrCast(v8.v8__Int8Array__New(array_buffer, 0, len).?),
                                16 => return @ptrCast(v8.v8__Int16Array__New(array_buffer, 0, len).?),
                                32 => return @ptrCast(v8.v8__Int32Array__New(array_buffer, 0, len).?),
                                64 => return @ptrCast(v8.v8__BigInt64Array__New(array_buffer, 0, len).?),
                                else => {},
                            },
                        },
                        .float => |f| switch (f.bits) {
                            32 => return @ptrCast(v8.v8__Float32Array__New(array_buffer, 0, len).?),
                            64 => return @ptrCast(v8.v8__Float64Array__New(array_buffer, 0, len).?),
                            else => {},
                        },
                        else => {},
                    }
                    // We normally don't fail in this function unless fail == true
                    // but this can never be valid.
                    @compileError("Invalid TypeArray type: " ++ @typeName(value_type));
                },
                Undefined => return isolate.initUndefined(),
                inline String, BigInt, Integer, Number, Value, Object => return value.handle,
                else => {},
            }
        },
        .@"union" => return simpleZigValueToJs(isolate, std.meta.activeTag(value), fail, null_as_undefined),
        .@"enum" => {
            const T = @TypeOf(value);
            if (@hasDecl(T, "toString")) {
                return simpleZigValueToJs(isolate, value.toString(), fail, null_as_undefined);
            }
        },
        else => {},
    }
    if (fail) {
        @compileError("Unsupported Zig type " ++ @typeName(@TypeOf(value)));
    }
    return null;
}

// marker interface
pub const Undefined = struct {};

// zig -> js without identity tracking. Should only be used with great care, as
// correctness requires that nothing in the WebAPI depends on identity.
// Requires that the type's JsApi.Meta be flagged with `optional_identity` just
// as extra precaution. When enabled, the entry isn't inserted into the
// identity_map and isn't turned into a v8.Global.
// An `empty_with_no_proto` type has no Zig instance at all: the JS object has
// no internal field to point at one. Return `.fresh` instead of `wrap(ptr)`.
// A type flagged `shared_instance` may wrap the same pointer more than once,
// each call getting its own JS object.
pub fn NoIdentity(comptime T: type) type {
    return struct {
        ptr: if (@hasDecl(T.JsApi.Meta, "empty_with_no_proto")) void else *T,

        pub const NoIdentityOf = T;

        comptime {
            // safety, to make sure someone doesn't return a NoIdentity
            // thoughtlessly.
            if (!@hasDecl(T.JsApi.Meta, "optional_identity")) {
                @compileError(@typeName(T) ++ ": js.NoIdentity needs JsApi.Meta.optional_identity");
            }
        }

        pub fn wrap(ptr: *T) @This() {
            return .{ .ptr = ptr };
        }

        pub const fresh: @This() = .{ .ptr = {} };
    };
}

// These are here, and not in Inspector.zig, because Inspector.zig isn't always
// included (e.g. in the wpt build).

// This is called from V8. Whenever the v8 inspector has to describe a value
// it'll call this function to gets its [optional] subtype - which, from V8's
// point of view, is an arbitrary string.
pub export fn v8_inspector__Client__IMPL__valueSubtype(
    _: *v8.InspectorClientImpl,
    c_value: *const v8.Value,
) callconv(.c) [*c]const u8 {
    const tao = Inspector.getTaggedOpaque(c_value) orelse return null;
    return if (inspectorSubtype(tao)) |st| @tagName(st) else null;
}

// Same as valueSubType above, but for the optional description field.
// From what I can tell, some drivers _need_ the description field to be
// present, even if it's empty. So if we have a subType for the value, we'll
// put an empty description.
pub export fn v8_inspector__Client__IMPL__descriptionForValueSubtype(
    _: *v8.InspectorClientImpl,
    v8_context: *const v8.Context,
    c_value: *const v8.Value,
) callconv(.c) [*c]const u8 {
    _ = v8_context;

    // Without a description, V8 drops the subtype, except for "error": it
    // then describes the value itself ("name: message", plus the stack).
    const tao = Inspector.getTaggedOpaque(c_value) orelse return null;
    const subtype = inspectorSubtype(tao) orelse return null;
    if (subtype == .@"error") {
        return null;
    }
    return "";
}

// The subtype the inspector reports for one of our objects, as Chrome does:
// "node" for Nodes, "error" for DOMExceptions, none for everything else.
fn inspectorSubtype(tao: TaggedOpaque) ?bridge.SubType {
    if (tao.is(@import("../webapi/Node.zig"))) {
        return .node;
    }
    if (tao.is(@import("../webapi/DOMException.zig"))) {
        return .@"error";
    }
    return null;
}

test "TaggedAnyOpaque" {
    // If we grow this, fine, but it should be a conscious decision
    // It used to be 24, and that worked ok.
    try testing.expectEqual(16, @sizeOf(TaggedOpaque));
}

test "js: ArrayBuffers crossing Zig don't keep a reference to their backing store" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var ls: Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    // Every buffer must end up owned by its ArrayBuffer alone, otherwise
    // it's never freed.
    const created = ArrayBufferRef(.uint8).init(local, 16);
    try testing.expectEqual(1, backingStoreRefs(created.handle));
    _ = created.slice();
    try testing.expectEqual(1, backingStoreRefs(created.handle));

    const typed = try simpleZigValueToJs(local.isolate, TypedArray(u8){ .values = "abc" }, true, false);
    try testing.expectEqual(1, backingStoreRefs(typed));

    const buffer = try simpleZigValueToJs(local.isolate, ArrayBuffer{ .values = "abc" }, true, false);
    try testing.expectEqual(1, backingStoreRefs(buffer));

    const from_js = try local.exec("new Uint8Array(8)", null);
    _ = try from_js.toStringSmart();
    _ = try from_js.toZig(TypedArray(u8));
    try testing.expectEqual(1, backingStoreRefs(from_js.handle));
}

test "js: converted buffers don't point into a backing store page code can free" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var ls: Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    const value = try local.exec("globalThis.view = new Uint8Array([1, 2, 3]); view", null);
    const source = try value.toZig(BufferSource);
    const shared = try value.toZig(AllowSharedBufferSource);
    const typed = try value.toZig(TypedArray(u8));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, source.bytes());

    // BufferSources read their bytes when used, typed arrays are copies.
    _ = try local.exec("view.buffer.transfer(0)", null);
    try testing.expectEqual(0, source.bytes().len);
    try testing.expectEqual(0, shared.bytes().len);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, typed.values);

    // A view a shrunk buffer leaves out of bounds is empty too.
    const resizable = try local.exec("globalThis.rab = new ArrayBuffer(8, {maxByteLength: 8}); new Uint8Array(rab, 4, 4)", null);
    const tail = try resizable.toZig(BufferSource);
    try testing.expectEqual(4, tail.bytes().len);
    _ = try local.exec("rab.resize(2)", null);
    try testing.expectEqual(0, tail.bytes().len);
}

// A slice claiming `len` bytes over a 1-byte buffer. Only valid for code that
// rejects it on its length before reading any byte: V8 compares the length
// against String::kMaxLength before touching the data, and lengths that don't
// fit a c_int never reach V8.
fn overlongString(len: usize) []const u8 {
    const byte: *const [1]u8 = "a";
    const base: [*]const u8 = byte;
    return base[0..len];
}

test "js: a string longer than V8 accepts fails with RangeError instead of crashing" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var ls: Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    const State = struct {
        len: usize,

        fn text(self: *@This()) []const u8 {
            return overlongString(self.len);
        }
    };
    const driver = try local.exec("(function(text) { try { text(); } catch (e) { return String(e); } })", null);
    const driver_fn = Function{ .local = local, .handle = @ptrCast(driver.handle) };

    // Just above v8::String::kMaxLength on 64-bit builds, then past c_int.
    for ([_]usize{ 1 << 29, 1 << 31 }) |len| {
        const str = overlongString(len);
        try testing.expectError(error.InvalidStringLength, local.zigValueToJs(str, .{}));
        try testing.expectError(error.InvalidStringLength, local.zigValueToJs(String.OneByte{ .bytes = str }, .{}));
        try testing.expectError(error.InvalidStringLength, local.parseJSON(str));
        try testing.expectError(error.InvalidStringLength, local.compile(str, null, .{}));

        var state = State{ .len = len };
        const res = try driver_fn.call([]const u8, .{local.newCallback(State.text, &state)});
        try testing.expectEqual("RangeError: Invalid string length", res);

        // Nothing handles the rejection.
        testing.expectLog(&.{.page_error});
        const promise = try local.resolvePromise(str);
        try testing.expectEqual(.rejected, promise.state());
        try testing.expectEqual("RangeError: Invalid string length", try promise.result().toStringSmart());
    }
}

// References held on an ArrayBuffer's (or a view's) backing store, not
// counting the one taken here to ask.
fn backingStoreRefs(handle: *const v8.Value) i64 {
    const array_buffer: *const v8.ArrayBuffer = if (v8.v8__Value__IsArrayBuffer(handle))
        @ptrCast(handle)
    else
        v8.v8__ArrayBufferView__Buffer(@ptrCast(handle)).?;
    var backing_store_ptr = v8.v8__ArrayBuffer__GetBackingStore(array_buffer);
    defer v8.std__shared_ptr__v8__BackingStore__reset(&backing_store_ptr);
    return v8.std__shared_ptr__v8__BackingStore__use_count(&backing_store_ptr) - 1;
}

const testing = @import("../../testing.zig");

// Every finalizable instance of Zig gets 1 FinalizerCallback registered in the
// PageGroup. This is to ensure that, if v8 doesn't finalize the value, we can
// release on PageGroup teardown.
pub const FinalizerCallback = struct {
    identity_key: usize,
    finalizer_ptr_id: usize,
    release_ref: *const fn (ptr_id: usize, group: *PageGroup) void,

    // Linked list of Identities referencing this FC.
    identities: ?*FinalizerCallback.Identity = null,
    // Count of active identities (for knowing when to clean up FC).
    identity_count: u8 = 0,

    const Browser = @import("../Browser.zig");
    const PageGroup = @import("../PageGroup.zig");

    // For every FinalizerCallback we'll have 1+ FinalizerCallback.Identity: one
    // for every identity that gets the instance. In most cases, that'll be 1.
    // Allocated from Browser.fc_identity_pool so it survives Page *and* Session
    // teardowns — V8 may fire the weak callback any time before the Isolate is
    // torn down — and lets the callback safely check the done flag.
    pub const Identity = struct {
        // The PageGroup that owns the FinalizerCallback this Identity
        // references. Only safe to dereference when `done == false`. When done
        // is true, the group may have been torn down and this pointer is stale.
        group: *PageGroup,

        // Stable handle to the pool this struct came from. The weak callback
        // reaches the pool through here (not via page/session) so it stays
        // valid to self-destruct even when `done` and the page/session are gone.
        browser: *Browser,

        // The world's identity map. Only safe to dereference when `done == false`
        // (see `browser` above) — its teardown already reset every Global.
        identity: *js.Identity,
        finalizer_ptr_id: usize,
        identity_key: usize,
        next: ?*FinalizerCallback.Identity = null,
        done: bool = false,
    };

    // Called during PageGroup teardown to force cleanup regardless of identities.
    pub fn deinit(self: *FinalizerCallback, group: *PageGroup) void {
        // Mark all identities as done so stale V8 weak callbacks
        // won't find the wrong FC if identity_key is reused.
        var id = self.identities;
        while (id) |identity| {
            identity.done = true;
            id = identity.next;
        }
        self.release_ref(self.finalizer_ptr_id, group);
    }
};

pub fn writeStackTrace(isolate: *v8.Isolate, stack_handle: *const v8.StackTrace, writer: *std.Io.Writer) !void {
    const separator = lp.log.separator();
    const frame_count = v8.v8__StackTrace__GetFrameCount(stack_handle);

    for (0..@intCast(frame_count)) |i| {
        const frame_handle = v8.v8__StackTrace__GetFrame(stack_handle, isolate, @intCast(i)).?;

        var name_buf: [512]u8 = undefined;
        var name: []const u8 = "";
        if (v8.v8__StackFrame__GetFunctionName(frame_handle)) |str| {
            const n = v8.v8__String__WriteUtf8(str, isolate, &name_buf, name_buf.len, v8.WRITE_REPLACE_INVALID_UTF8, null);
            name = name_buf[0..n];
        }
        var script_buf: [512]u8 = undefined;
        var script: []const u8 = "";
        if (v8.v8__StackFrame__GetScriptNameOrSourceURL(frame_handle)) |str| {
            const n = v8.v8__String__WriteUtf8(str, isolate, &script_buf, script_buf.len, v8.WRITE_REPLACE_INVALID_UTF8, null);
            script = script_buf[0..n];
        }

        try writer.print("{s}{s} ({s}:{d}:{d})", .{
            separator,
            if (name.len == 0) "<anonymous>" else name,
            if (script.len == 0) "<unknown>" else script,
            v8.v8__StackFrame__GetLineNumber(frame_handle),
            v8.v8__StackFrame__GetColumn(frame_handle),
        });
    }
}

test "js: enforceRange" {
    try testing.expectEqual(@as(u32, 5), try enforceRange(u32, 5.9));
    try testing.expectEqual(@as(i64, -10), try enforceRange(i64, -10));
    try testing.expectError(error.TypeError, enforceRange(u32, -1));
    try testing.expectError(error.TypeError, enforceRange(u32, 4294967296));
    try testing.expectError(error.TypeError, enforceRange(i64, std.math.nan(f64)));
    try testing.expectError(error.TypeError, enforceRange(u64, std.math.inf(f64)));
    try testing.expectError(error.TypeError, enforceRange(u64, 9007199254740992));
    try testing.expectEqual(@as(u16, 65535), try enforceRange(u16, 65535.5));
    try testing.expectError(error.TypeError, enforceRange(u16, 65536));
}
