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

const js = @import("js.zig");
const TaggedOpaque = @import("TaggedOpaque.zig");

const v8 = js.v8;
const bridge = js.bridge;

const Allocator = std.mem.Allocator;

const Value = @This();

local: *const js.Local,
handle: *const v8.Value,

pub fn isObject(self: Value) bool {
    return v8.v8__Value__IsObject(self.handle);
}

pub fn isString(self: Value) ?js.String {
    const handle = self.handle;
    if (!v8.v8__Value__IsString(handle)) {
        return null;
    }
    return .{ .local = self.local, .handle = @ptrCast(handle) };
}

pub fn isArray(self: Value) bool {
    return v8.v8__Value__IsArray(self.handle);
}

pub fn isSymbol(self: Value) bool {
    return v8.v8__Value__IsSymbol(self.handle);
}

pub fn isFunction(self: Value) bool {
    return v8.v8__Value__IsFunction(self.handle);
}

pub fn isNativeError(self: Value) bool {
    return v8.v8__Value__IsNativeError(self.handle);
}

pub const ErrorLocation = struct {
    url: []const u8 = "",
    line: u32 = 0,
    column: u32 = 0,
    // https://html.spec.whatwg.org/multipage/webappapis.html#muted-errors
    // The message's script was compiled with js.Local.CompileOptions.muted.
    muted: bool = false,
};

pub fn isNull(self: Value) bool {
    return v8.v8__Value__IsNull(self.handle);
}

pub fn isUndefined(self: Value) bool {
    return v8.v8__Value__IsUndefined(self.handle);
}

pub fn isNullOrUndefined(self: Value) bool {
    return v8.v8__Value__IsNullOrUndefined(self.handle);
}

pub fn isNumber(self: Value) bool {
    return v8.v8__Value__IsNumber(self.handle);
}

pub fn isNumberObject(self: Value) bool {
    return v8.v8__Value__IsNumberObject(self.handle);
}

pub fn isInt32(self: Value) bool {
    return v8.v8__Value__IsInt32(self.handle);
}

pub fn isUint32(self: Value) bool {
    return v8.v8__Value__IsUint32(self.handle);
}

pub fn isBigInt(self: Value) bool {
    return v8.v8__Value__IsBigInt(self.handle);
}

pub fn isBigIntObject(self: Value) bool {
    return v8.v8__Value__IsBigIntObject(self.handle);
}

pub fn isBoolean(self: Value) bool {
    return v8.v8__Value__IsBoolean(self.handle);
}

pub fn isBooleanObject(self: Value) bool {
    return v8.v8__Value__IsBooleanObject(self.handle);
}

pub fn isTrue(self: Value) bool {
    return v8.v8__Value__IsTrue(self.handle);
}

pub fn isFalse(self: Value) bool {
    return v8.v8__Value__IsFalse(self.handle);
}

/// `self instanceof T`, for a type the bridge registers
pub fn instanceOf(self: Value, comptime T: type) bool {
    const local = self.local;
    const class = v8.v8__FunctionTemplate__GetFunction(local.ctx.templates[T.JsApi.Meta.class_id], local.handle) orelse return false;
    var out: v8.MaybeBool = undefined;
    v8.v8__Value__InstanceOf(self.handle, local.handle, @ptrCast(class), &out);
    return out.has_value and out.value;
}

/// Whether the object carries the private flag `name` (see Env.PrivateSymbols)
pub fn hasPrivateFlag(self: Value, comptime name: []const u8) bool {
    if (!self.isObject()) {
        return false;
    }
    var out: v8.MaybeBool = undefined;
    v8.v8__Object__HasPrivate(@ptrCast(self.handle), self.local.handle, self.privateKey(name), &out);
    return out.has_value and out.value;
}

/// Sets the private flag `name` on the object. A non-object is left alone.
pub fn setPrivateFlag(self: Value, comptime name: []const u8) void {
    if (!self.isObject()) {
        return;
    }
    var out: v8.MaybeBool = undefined;
    v8.v8__Object__SetPrivate(@ptrCast(self.handle), self.local.handle, self.privateKey(name), self.local.isolate.initTrue(), &out);
}

fn privateKey(self: Value, comptime name: []const u8) *const v8.Private {
    const local = self.local;
    return v8.v8__Global__Get(&@field(local.ctx.env.private_symbols, name).handle, local.isolate.handle).?;
}

pub fn isTypedArray(self: Value) bool {
    return v8.v8__Value__IsTypedArray(self.handle);
}

pub fn isArrayBufferView(self: Value) bool {
    return v8.v8__Value__IsArrayBufferView(self.handle);
}

pub fn isArrayBuffer(self: Value) bool {
    return v8.v8__Value__IsArrayBuffer(self.handle);
}

pub fn isSharedArrayBuffer(self: Value) bool {
    return v8.v8__Value__IsSharedArrayBuffer(self.handle);
}

/// Reads the buffer's internal slot: the `detached` property is an accessor
/// that page code can redefine.
pub fn isDetachedArrayBuffer(self: Value) bool {
    // caller must ensure self.isArrayBuffer()
    return v8.v8__ArrayBuffer__WasDetached(@ptrCast(self.handle));
}

/// False for the buffer of a WebAssembly.Memory.
pub fn isDetachableArrayBuffer(self: Value) bool {
    // caller must ensure self.isArrayBuffer()
    return v8.v8__ArrayBuffer__IsDetachable(@ptrCast(self.handle));
}

/// Detaches the buffer itself: its `transfer` method is page code's to
/// redefine.
pub fn detachArrayBuffer(self: Value) !void {
    // caller must ensure self.isDetachableArrayBuffer(): V8 aborts otherwise
    var out: v8.MaybeBool = undefined;
    v8.v8__ArrayBuffer__Detach(@ptrCast(self.handle), &out);
    if (!out.has_value) {
        return error.JsException;
    }
}

/// Whether this converts to a WebIDL BufferSource: an ArrayBuffer, or a view
/// onto one. Without [AllowShared], a SharedArrayBuffer, or a view onto one,
/// doesn't.
pub fn isBufferSource(self: Value) bool {
    if (self.isArrayBuffer()) {
        return true;
    }
    if (!self.isArrayBufferView()) {
        return false;
    }
    const view: *const v8.ArrayBufferView = @ptrCast(self.handle);
    return !js.arrayBufferIsShared(v8.v8__ArrayBufferView__Buffer(view).?);
}

/// Whether this is an ArrayBuffer, or a view onto one, that has been detached.
pub fn isDetachedBufferSource(self: Value) bool {
    if (self.isArrayBuffer()) {
        return self.isDetachedArrayBuffer();
    }
    if (!self.isArrayBufferView()) {
        return false;
    }
    const view: *const v8.ArrayBufferView = @ptrCast(self.handle);
    return v8.v8__ArrayBuffer__WasDetached(v8.v8__ArrayBufferView__Buffer(view).?);
}

pub fn taggedOpaque(self: Value) ?TaggedOpaque {
    // caller must ensure self.isObject()
    return TaggedOpaque.fromObject(self.local.isolate.handle, @ptrCast(self.handle));
}

// === for JS values: identity for objects, value equality for primitives.
pub fn strictEquals(self: Value, other: Value) bool {
    return v8.v8__Value__StrictEquals(self.handle, other.handle);
}

pub fn isDate(self: Value) bool {
    return v8.v8__Value__IsDate(self.handle);
}

pub fn dateValue(self: Value) f64 {
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(self.isDate());
    }
    return v8.v8__Date__ValueOf(@ptrCast(self.handle));
}

pub fn isMap(self: Value) bool {
    return v8.v8__Value__IsMap(self.handle);
}

pub fn isSet(self: Value) bool {
    return v8.v8__Value__IsSet(self.handle);
}

pub fn isWeakMap(self: Value) bool {
    return v8.v8__Value__IsWeakMap(self.handle);
}

pub fn isWeakSet(self: Value) bool {
    return v8.v8__Value__IsWeakSet(self.handle);
}

pub fn isRegExp(self: Value) bool {
    return v8.v8__Value__IsRegExp(self.handle);
}

pub fn isProxy(self: Value) bool {
    return v8.v8__Value__IsProxy(self.handle);
}

pub fn isGeneratorObject(self: Value) bool {
    return v8.v8__Value__IsGeneratorObject(self.handle);
}

pub fn isUint8Array(self: Value) bool {
    return v8.v8__Value__IsUint8Array(self.handle);
}

pub fn isUint8ClampedArray(self: Value) bool {
    return v8.v8__Value__IsUint8ClampedArray(self.handle);
}

pub fn isInt8Array(self: Value) bool {
    return v8.v8__Value__IsInt8Array(self.handle);
}

pub fn isUint16Array(self: Value) bool {
    return v8.v8__Value__IsUint16Array(self.handle);
}

pub fn isInt16Array(self: Value) bool {
    return v8.v8__Value__IsInt16Array(self.handle);
}

pub fn isUint32Array(self: Value) bool {
    return v8.v8__Value__IsUint32Array(self.handle);
}

pub fn isInt32Array(self: Value) bool {
    return v8.v8__Value__IsInt32Array(self.handle);
}

pub fn isBigUint64Array(self: Value) bool {
    return v8.v8__Value__IsBigUint64Array(self.handle);
}

pub fn isBigInt64Array(self: Value) bool {
    return v8.v8__Value__IsBigInt64Array(self.handle);
}

pub fn isFloat16Array(self: Value) bool {
    return v8.v8__Value__IsFloat16Array(self.handle);
}

pub fn isFloat32Array(self: Value) bool {
    return v8.v8__Value__IsFloat32Array(self.handle);
}

pub fn isFloat64Array(self: Value) bool {
    return v8.v8__Value__IsFloat64Array(self.handle);
}

// A few places in the code take various types, but want a string. This is a
// type-aware version of toString(). If you do:
//    (new ArrayBuffer(100)).toString()
// You'll get "[object ArrayBuffer]". But this `toStringSmart()` knows about
// buffers, and Blobs, etc and will try to return the real underlying string
// value. It _does_ ultimately fallback to toString() - callers should check
// for types they _don't_ want before calling this. For example, `Response`
// checks for null or undefined before calling this to apply specific handling
// to those cases.
pub fn toStringSmart(self: Value) ![]const u8 {
    if (self.isString()) |js_str| {
        return try js_str.toSlice();
    }

    const Blob = @import("../webapi/Blob.zig");
    if (self.local.jsValueToZig(*Blob, self)) |blob_obj| {
        return blob_obj._slice;
    } else |_| {}

    var byte_offset: usize = 0;
    var byte_len: usize = undefined;
    var array_buffer: ?*const v8.ArrayBuffer = null;

    if (self.isTypedArray() or self.isArrayBufferView()) {
        const buffer_handle: *const v8.ArrayBufferView = @ptrCast(self.handle);
        byte_len = v8.v8__ArrayBufferView__ByteLength(buffer_handle);
        byte_offset = v8.v8__ArrayBufferView__ByteOffset(buffer_handle);
        array_buffer = v8.v8__ArrayBufferView__Buffer(buffer_handle);
    } else if (self.isArrayBuffer()) {
        array_buffer = @ptrCast(self.handle);
        byte_len = v8.v8__ArrayBuffer__ByteLength(array_buffer);
    } else {
        return self.toStringSlice();
    }

    const buffer = array_buffer orelse return "";
    if (byte_len == 0) {
        return &[_]u8{};
    }

    const data = js.arrayBufferData(buffer) orelse return "";
    const base = @as([*]const u8, @ptrCast(data)) + byte_offset;

    return base[0..byte_len];
}

pub fn isPromise(self: Value) bool {
    return v8.v8__Value__IsPromise(self.handle);
}

pub fn toBool(self: Value) bool {
    return v8.v8__Value__BooleanValue(self.handle, self.local.isolate.handle);
}

pub fn toF16(self: Value) !f16 {
    return @floatCast(try self.toF64());
}

pub fn toF32(self: Value) !f32 {
    return @floatCast(try self.toF64());
}

pub fn toF64(self: Value) !f64 {
    var maybe: v8.MaybeF64 = undefined;
    v8.v8__Value__NumberValue(self.handle, self.local.handle, &maybe);
    if (!maybe.has_value) {
        return error.JsException;
    }
    return maybe.value;
}

pub fn toI32(self: Value) !i32 {
    var maybe: v8.MaybeI32 = undefined;
    v8.v8__Value__Int32Value(self.handle, self.local.handle, &maybe);
    if (!maybe.has_value) {
        return error.JsException;
    }
    return maybe.value;
}

pub fn toU32(self: Value) !u32 {
    var maybe: v8.MaybeU32 = undefined;
    v8.v8__Value__Uint32Value(self.handle, self.local.handle, &maybe);
    if (!maybe.has_value) {
        return error.JsException;
    }
    return maybe.value;
}

pub fn toPromise(self: Value) js.Promise {
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(self.isPromise());
    }
    return .{
        .local = self.local,
        .handle = @ptrCast(self.handle),
    };
}

pub fn toString(self: Value) !js.String {
    const l = self.local;
    const value_handle: *const v8.Value = blk: {
        if (self.isSymbol()) {
            break :blk @ptrCast(v8.v8__Symbol__Description(@ptrCast(self.handle), l.isolate.handle).?);
        }
        break :blk self.handle;
    };

    const str_handle = v8.v8__Value__ToString(value_handle, l.handle) orelse return error.JsException;
    return .{ .local = self.local, .handle = str_handle };
}

pub fn toSSO(self: Value, comptime global: bool) !(if (global) lp.String.Global else lp.String) {
    return (try self.toString()).toSSO(global);
}
pub fn toSSOWithAlloc(self: Value, allocator: Allocator) !lp.String {
    return (try self.toString()).toSSOWithAlloc(allocator);
}

pub fn toStringSlice(self: Value) ![]u8 {
    return (try self.toString()).toSlice();
}
pub fn toStringSliceZ(self: Value) ![:0]u8 {
    return (try self.toString()).toSliceZ();
}
pub fn toStringSliceWithAlloc(self: Value, allocator: Allocator) ![]u8 {
    return (try self.toString()).toSliceWithAlloc(allocator);
}

/// `JSON.stringify(self)`, or null where that returns undefined: undefined, a
/// function, a symbol, or a `toJSON` that returns one of those.
pub fn toJson(self: Value, allocator: Allocator) !?[]u8 {
    const local = self.local;
    const str_handle = v8.v8__JSON__Stringify(local.handle, self.handle, null) orelse return error.JsException;
    const json = try js.String.toSliceWithAlloc(.{ .local = local, .handle = str_handle }, allocator);
    // V8 coerces JSON.stringify's undefined to the string "undefined", which
    // no JSON text can be.
    return if (std.mem.eql(u8, json, "undefined")) null else json;
}

pub fn jsonStringify(self: Value, jws: anytype) !void {
    const local = self.local;
    // Unserializable at the top level: write what JSON.stringify emits for
    // one in an array slot.
    const v = (self.toJson(local.call_arena) catch return error.WriteFailed) orelse return jws.write(null);
    jws.beginWriteRaw() catch return error.WriteFailed;
    jws.writer.writeAll(v) catch return error.WriteFailed;
    jws.endWriteRaw();
}

// Clones host objects listed in cloneable_types; throws a DataCloneError for
// any other. Transferring MessagePorts goes through serializeTransfer /
// deserializeTransfer (see MessagePort.cloneMessage).
pub fn structuredClone(self: Value) !Value {
    return self.structuredCloneTo(self.local);
}

// Clone a value to a different context (within the same isolate).
// Used for cross-context messaging (e.g., Worker <-> Page).
pub fn structuredCloneTo(self: Value, target: *const js.Local) !Value {
    const serialized = try self.serialize();
    defer serialized.deinit();
    return deserialize(target, serialized.bytes());
}

// A structured-serialized value: a V8-owned byte buffer. Caller must free it
// and must dupe the bytes if they want it to outlive the current local scope.
pub const Serialized = struct {
    data: [*c]u8,
    size: usize,

    pub fn bytes(self: Serialized) []const u8 {
        return self.data[0..self.size];
    }

    pub fn deinit(self: Serialized) void {
        v8.v8__ValueSerializer__FreeBuffer(self.data);
    }
};

// Serialize `self` into a V8-owned buffer. The caller must call deinit on the
// result. Raises a JS exception (DataCloneError) for unserializable values.
pub fn serialize(self: Value) !Serialized {
    return self.serializeTransfer(&.{});
}

// Like serialize, but each MessagePort in `transfer` is written as its index
// in that list, for deserializeTransfer to swap in the moved port. A port not
// in `transfer` is still a DataCloneError.
pub fn serializeTransfer(self: Value, transfer: []const *MessagePort) !Serialized {
    var delegate_ctx = CloneDelegate.SerializeContext{
        .local = self.local,
        .serializer = undefined,
        .transfer = transfer,
    };
    const serializer = v8.v8__ValueSerializer__New(self.local.isolate.handle, &.{
        .data = &delegate_ctx,
        .get_shared_array_buffer_id = CloneDelegate.getSharedArrayBufferId,
        .write_host_object = CloneDelegate.writeHostObject,
        .throw_data_clone_error = CloneDelegate.throwDataCloneError,
    }) orelse return error.JsException;
    defer v8.v8__ValueSerializer__DELETE(serializer);

    // the delegate callbacks only fire during WriteValue, after this is set
    delegate_ctx.serializer = serializer;

    var write_result: v8.MaybeBool = undefined;
    v8.v8__ValueSerializer__WriteHeader(serializer);
    v8.v8__ValueSerializer__WriteValue(serializer, self.local.handle, self.handle, &write_result);
    if (!write_result.has_value or !write_result.value) {
        return error.JsException;
    }

    var size: usize = undefined;
    const data = v8.v8__ValueSerializer__Release(serializer, &size) orelse return error.JsException;
    return .{ .data = data, .size = size };
}

// Deserialize a structured-serialized buffer (from `serialize`) into a value in
// `local`'s context. A malformed buffer surfaces as error.JsException.
pub fn deserialize(local: *const js.Local, bytes: []const u8) !Value {
    return deserializeTransfer(local, bytes, &.{});
}

// `ports` are the transferred ports, already moved into `local`'s context, in
// the order of the `transfer` list given to serializeTransfer.
pub fn deserializeTransfer(local: *const js.Local, bytes: []const u8, ports: []const *MessagePort) !Value {
    var delegate_ctx = CloneDelegate.DeserializeContext{
        .local = local,
        .deserializer = undefined,
        .ports = ports,
    };
    const deserializer = v8.v8__ValueDeserializer__New(local.isolate.handle, bytes.ptr, bytes.len, &.{
        .data = &delegate_ctx,
        .read_host_object = CloneDelegate.readHostObject,
    }) orelse return error.JsException;
    defer v8.v8__ValueDeserializer__DELETE(deserializer);
    delegate_ctx.deserializer = deserializer;

    var read_header_result: v8.MaybeBool = undefined;
    v8.v8__ValueDeserializer__ReadHeader(deserializer, local.handle, &read_header_result);
    if (!read_header_result.has_value or !read_header_result.value) {
        return error.JsException;
    }

    const handle = v8.v8__ValueDeserializer__ReadValue(deserializer, local.handle) orelse return error.JsException;
    return .{ .local = local, .handle = handle };
}

// Host object types that support structured cloning via structuredSerialize /
// structuredDeserialize hooks. The tag identifies the type in the serialized
// payload, which can be persisted (IndexedDB) and read by another build: never
// change a tag, or reuse one from a removed type. The same goes for the values
// of any enum that a hook writes.
const cloneable_types = [_]Cloneable{
    .{ .tag = 0, .type = @import("../webapi/Blob.zig") },
    .{ .tag = 1, .type = @import("../webapi/File.zig") },
    .{ .tag = 2, .type = @import("../webapi/FileList.zig") },
    .{ .tag = 3, .type = @import("../webapi/ImageData.zig") },
    .{ .tag = 4, .type = @import("../webapi/DOMPointReadOnly.zig") },
    .{ .tag = 5, .type = @import("../webapi/DOMPoint.zig") },
    .{ .tag = 6, .type = @import("../webapi/DOMRectReadOnly.zig") },
    .{ .tag = 7, .type = @import("../webapi/DOMRect.zig") },
    .{ .tag = 8, .type = @import("../webapi/DOMException.zig") },
    .{ .tag = 9, .type = @import("../webapi/webcodecs/encoded_chunk.zig").EncodedAudioChunk },
    .{ .tag = 10, .type = @import("../webapi/webcodecs/encoded_chunk.zig").EncodedVideoChunk },
    .{ .tag = 11, .type = @import("../webapi/webcodecs/AudioData.zig") },
    .{ .tag = 12, .type = @import("../webapi/webcodecs/VideoFrame.zig") },
    .{ .tag = 13, .type = @import("../webapi/CryptoKey.zig") },
};

const Cloneable = struct {
    tag: u32,
    type: type,
};

const MessagePort = @import("../webapi/MessagePort.zig");

// Shares the tag space of cloneable_types.
const transferred_port_tag: u32 = std.math.maxInt(u32);

comptime {
    // writeHostObject relies on subtypes coming after their prototypes.
    for (cloneable_types, 0..) |a, i| {
        if (a.tag == transferred_port_tag) {
            @compileError(@typeName(a.type) ++ " uses the tag of a transferred MessagePort");
        }
        for (cloneable_types[i + 1 ..]) |b| {
            if (a.tag == b.tag) {
                @compileError(@typeName(a.type) ++ " and " ++ @typeName(b.type) ++ " have the same tag");
            }
            if (bridge.inheritsOrIs(a.type.JsApi, b.type.JsApi)) {
                @compileError(@typeName(a.type) ++ " must come after " ++ @typeName(b.type));
            }
        }
    }
}

// Passed to a type's structuredSerialize hook to write its payload into the
// V8 serialization buffer.
pub const StructuredWriter = struct {
    local: *const js.Local,
    serializer: *v8.ValueSerializer,

    pub fn writeUint32(self: *const StructuredWriter, value: u32) void {
        v8.v8__ValueSerializer__WriteUint32(self.serializer, value);
    }

    pub fn writeUint64(self: *const StructuredWriter, value: u64) void {
        v8.v8__ValueSerializer__WriteUint64(self.serializer, value);
    }

    pub fn writeBytes(self: *const StructuredWriter, bytes: []const u8) !void {
        const len = std.math.cast(u32, bytes.len) orelse return error.DataClone;
        v8.v8__ValueSerializer__WriteUint32(self.serializer, len);
        if (bytes.len > 0) {
            v8.v8__ValueSerializer__WriteRawBytes(self.serializer, bytes.ptr, bytes.len);
        }
    }
};

// Passed to a type's structuredDeserialize hook to read back the payload its
// structuredSerialize hook wrote.
pub const StructuredReader = struct {
    local: *const js.Local,
    deserializer: *v8.ValueDeserializer,

    pub fn readUint32(self: *const StructuredReader) !u32 {
        var out: u32 = undefined;
        if (!v8.v8__ValueDeserializer__ReadUint32(self.deserializer, &out)) {
            return error.DataClone;
        }
        return out;
    }

    pub fn readUint64(self: *const StructuredReader) !u64 {
        var out: u64 = undefined;
        if (!v8.v8__ValueDeserializer__ReadUint64(self.deserializer, &out)) {
            return error.DataClone;
        }
        return out;
    }

    // The returned slice points into the serialization buffer; dupe anything
    // that must outlive deserialization.
    pub fn readBytes(self: *const StructuredReader) ![]const u8 {
        const len = try self.readUint32();
        if (len == 0) {
            return "";
        }
        var ptr: ?*const anyopaque = null;
        if (!v8.v8__ValueDeserializer__ReadRawBytes(self.deserializer, len, &ptr)) {
            return error.DataClone;
        }
        return @as([*]const u8, @ptrCast(ptr.?))[0..len];
    }
};

const CloneDelegate = struct {
    const SerializeContext = struct {
        local: *const js.Local,
        serializer: *v8.ValueSerializer,
        transfer: []const *MessagePort,
    };

    const DeserializeContext = struct {
        local: *const js.Local,
        deserializer: *v8.ValueDeserializer,
        ports: []const *MessagePort,
    };

    // Called when V8 encounters an object with embedder fields, i.e. one of
    // our wrapped Zig instances. Serialize it if its type (or a prototype)
    // is in cloneable_types, otherwise throw a DataCloneError. V8 asserts
    // has_exception() after a false return, so we must throw here.
    fn writeHostObject(data: ?*anyopaque, isolate: ?*v8.Isolate, object: ?*const v8.Object) callconv(.c) v8.MaybeBool {
        const ctx: *SerializeContext = @ptrCast(@alignCast(data.?));

        blk: {
            const obj = object orelse break :blk;
            const tao = TaggedOpaque.fromObject(isolate.?, obj) orelse break :blk;

            if (tao.as(MessagePort)) |port| {
                const index = std.mem.findScalar(*MessagePort, ctx.transfer, port) orelse break :blk;
                v8.v8__ValueSerializer__WriteUint32(ctx.serializer, transferred_port_tag);
                v8.v8__ValueSerializer__WriteUint32(ctx.serializer, @intCast(index));
                return .{ .has_value = true, .value = true };
            }

            // Serialize as the closest cloneable type: subtypes are listed
            // after their prototypes, so the last match is the closest.
            inline for (0..cloneable_types.len) |i| {
                const cloneable = cloneable_types[cloneable_types.len - 1 - i];
                if (tao.as(cloneable.type)) |instance| {
                    return writeCloneable(ctx, cloneable.tag, instance);
                }
            }
        }

        throwDataCloneException(ctx.local, null);
        return .{ .has_value = true, .value = false };
    }

    fn writeCloneable(ctx: *SerializeContext, tag: u32, instance: anytype) v8.MaybeBool {
        v8.v8__ValueSerializer__WriteUint32(ctx.serializer, tag);
        var writer = StructuredWriter{ .local = ctx.local, .serializer = ctx.serializer };
        instance.structuredSerialize(&writer) catch {
            throwDataCloneException(ctx.local, null);
            return .{ .has_value = true, .value = false };
        };
        return .{ .has_value = true, .value = true };
    }

    // Called by V8 to read back what writeHostObject wrote. Returning null
    // aborts deserialization, so we throw first to surface a proper error.
    fn readHostObject(data: ?*anyopaque, _: ?*v8.Isolate) callconv(.c) ?*const v8.Object {
        const ctx: *DeserializeContext = @ptrCast(@alignCast(data.?));
        const local = ctx.local;

        var tag: u32 = undefined;
        if (v8.v8__ValueDeserializer__ReadUint32(ctx.deserializer, &tag)) {
            if (tag == transferred_port_tag) {
                return readTransferredPort(ctx) orelse {
                    throwDataCloneException(local, null);
                    return null;
                };
            }
            var reader = StructuredReader{ .local = local, .deserializer = ctx.deserializer };
            inline for (cloneable_types) |cloneable| {
                if (tag == cloneable.tag) {
                    return readCloneable(cloneable.type, &reader) orelse {
                        throwDataCloneException(local, null);
                        return null;
                    };
                }
            }
        }

        throwDataCloneException(local, null);
        return null;
    }

    fn readTransferredPort(ctx: *DeserializeContext) ?*const v8.Object {
        var index: u32 = undefined;
        if (!v8.v8__ValueDeserializer__ReadUint32(ctx.deserializer, &index)) {
            return null;
        }
        if (index >= ctx.ports.len) {
            return null;
        }
        const js_obj = ctx.local.mapZigInstanceToJs(null, ctx.ports[index]) catch return null;
        return js_obj.handle;
    }

    fn readCloneable(comptime T: type, reader: *StructuredReader) ?*const v8.Object {
        const local = reader.local;
        const instance = T.structuredDeserialize(reader, local.ctx.page) catch return null;
        const js_obj = local.mapZigInstanceToJs(null, instance) catch return null;
        return js_obj.handle;
    }

    // Called by V8 when a built-in can't be serialized (e.g. an out-of-bounds
    // TypedArray). The delegate is responsible for actually throwing.
    fn throwDataCloneError(data: ?*anyopaque, message: ?*const v8.String) callconv(.c) void {
        const ctx: *SerializeContext = @ptrCast(@alignCast(data.?));
        const local = ctx.local;
        const msg: ?[]const u8 = blk: {
            const handle = message orelse break :blk null;
            const str = js.String{ .local = local, .handle = handle };
            break :blk str.toSliceWithAlloc(local.ctx.identity_arena) catch null;
        };
        throwDataCloneException(local, msg);
    }

    // Called when V8 encounters a SharedArrayBuffer. We don't support sharing
    // them across contexts, so throw a DataCloneError and return false. V8's
    // WriteJSArrayBuffer calls RETURN_VALUE_IF_EXCEPTION after this, so
    // throwing prevents the fatal FromJust call.
    fn getSharedArrayBufferId(data: ?*anyopaque, _: ?*v8.Isolate, _: ?*const v8.SharedArrayBuffer, _: ?*u32) callconv(.c) bool {
        const ctx: *SerializeContext = @ptrCast(@alignCast(data.?));
        throwDataCloneException(ctx.local, "SharedArrayBuffer cannot be cloned");
        return false;
    }

    fn throwDataCloneException(local: *const js.Local, message: ?[]const u8) void {
        const DOMException = @import("../webapi/DOMException.zig");
        const isolate = local.isolate;
        const js_value = local.zigValueToJs(DOMException.init(message, "DataCloneError"), .{}) catch {
            const str = v8.v8__String__NewFromUtf8(isolate.handle, "The object can not be cloned", v8.kNormal, -1);
            const error_value = v8.v8__Exception__Error(str) orelse return;
            _ = v8.v8__Isolate__ThrowException(isolate.handle, error_value);
            return;
        };
        _ = isolate.throwException(js_value.handle);
    }
};

pub fn persist(self: Value) !Global {
    return .{ .slot = try js.newTrackedSlot(self.local.ctx, self.handle) };
}

// like persist, but not tracked by the page. Caller takes responsibility for
// resetting and freeing the allocation.
pub fn persistBare(self: Value, arena: std.mem.Allocator) !*js.GlobalSlot {
    const slot = try arena.create(js.GlobalSlot);
    var global: v8.Global = undefined;
    v8.v8__Global__New(self.local.ctx.isolate.handle, self.handle, &global);
    slot.* = .{ .handle = global, .tracker = null, .gindex = undefined };
    return slot;
}

pub fn toZig(self: Value, comptime T: type) !T {
    return self.local.jsValueToZig(T, self);
}

pub fn toObject(self: Value) js.Object {
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(self.isObject());
    }

    return .{
        .local = self.local,
        .handle = @ptrCast(self.handle),
    };
}

pub fn toArray(self: Value) js.Array {
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(self.isArray());
    }

    return .{
        .local = self.local,
        .handle = @ptrCast(self.handle),
    };
}

pub fn toFunction(self: Value) js.Function {
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(self.isFunction());
    }

    return .{
        .local = self.local,
        .handle = @ptrCast(self.handle),
    };
}

pub fn toBigInt(self: Value) js.BigInt {
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(self.isBigInt());
    }

    return .{
        .handle = @ptrCast(self.handle),
    };
}

pub fn format(self: Value, writer: *std.Io.Writer) !void {
    const inert: Inert = .{ .value = self };
    return inert.format(writer);
}

// Stringify without running JS, avoiding potential side effects (e.g. getters,
// proxies, ...).
const Inert = struct {
    value: Value,

    const max_array_depth = 32;
    const max_array_items = 1_000;

    pub fn format(self: Inert, writer: *std.Io.Writer) !void {
        const local = self.value.local;
        // We might still end up calling an interceptor via
        // GetOwnPropertyDescriptor, which can throw.
        var try_catch: js.TryCatch = undefined;
        try_catch.init(local);
        defer try_catch.deinit();

        var state: State = .{ .local = local };
        return state.write(self.value.handle, writer);
    }

    const State = struct {
        depth: u32 = 0,
        local: *const js.Local,
        items_left: u32 = max_array_items,
        arrays: [max_array_depth]*const v8.Value = undefined,

        fn write(self: *State, handle: *const v8.Value, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            const local = self.local;
            const isolate = local.isolate.handle;

            if (v8.v8__Value__IsString(handle)) {
                return self.writeString(@ptrCast(handle), writer);
            }
            if (v8.v8__Value__IsStringObject(handle)) {
                return self.writeString(v8.v8__StringObject__ValueOf(@ptrCast(handle)).?, writer);
            }
            if (v8.v8__Value__IsNumberObject(handle)) {
                return self.write(@ptrCast(v8.v8__Number__New(isolate, v8.v8__NumberObject__ValueOf(@ptrCast(handle))).?), writer);
            }
            if (v8.v8__Value__IsBooleanObject(handle)) {
                return writer.writeAll(if (v8.v8__BooleanObject__ValueOf(@ptrCast(handle))) "true" else "false");
            }
            if (v8.v8__Value__IsBigIntObject(handle)) {
                return self.write(@ptrCast(v8.v8__BigIntObject__ValueOf(@ptrCast(handle)).?), writer);
            }
            if (v8.v8__Value__IsSymbolObject(handle)) {
                return self.write(@ptrCast(v8.v8__SymbolObject__ValueOf(@ptrCast(handle)).?), writer);
            }
            if (v8.v8__Value__IsSymbol(handle)) {
                try writer.writeAll("Symbol(");
                const description = v8.v8__Symbol__Description(@ptrCast(handle), isolate).?;
                if (v8.v8__Value__IsString(description)) {
                    try self.writeString(@ptrCast(description), writer);
                }
                return writer.writeByte(')');
            }
            if (v8.v8__Value__IsArray(handle)) {
                return self.writeArray(handle, writer);
            }
            if (v8.v8__Value__IsProxy(handle)) {
                return writer.writeAll("[object Proxy]");
            }
            if (v8.v8__Value__IsDate(handle)) {
                return self.writeString(v8.v8__Date__ToISOString(@ptrCast(handle)).?, writer);
            }
            if (v8.v8__Value__IsRegExp(handle)) {
                try writer.writeByte('/');
                try self.writeString(v8.v8__RegExp__GetSource(@ptrCast(handle)).?, writer);
                try writer.writeByte('/');
                const flags: u32 = @intCast(v8.v8__RegExp__GetFlags(@ptrCast(handle)));
                for (regexp_flags) |flag| {
                    if (flags & flag[0] != 0) {
                        try writer.writeByte(flag[1]);
                    }
                }
                return;
            }
            if (v8.v8__Value__IsFunction(handle)) {
                const source = v8.v8__Function__FunctionProtoToString(@ptrCast(handle), local.handle) orelse {
                    return writer.writeAll("function");
                };
                return self.writeString(source, writer);
            }
            if (v8.v8__Value__IsNativeError(handle)) {
                try self.writeString(v8.v8__Object__GetConstructorName(@ptrCast(handle)).?, writer);
                const message = self.ownDataProperty(@ptrCast(handle), "message") orelse return;
                if (v8.v8__Value__IsUndefined(message)) {
                    return;
                }
                if (v8.v8__Value__IsString(message) and v8.v8__String__Length(@ptrCast(message)) == 0) {
                    return;
                }
                try writer.writeAll(": ");
                return self.write(message, writer);
            }
            if (v8.v8__Value__IsObject(handle)) {
                try writer.writeAll("[object ");
                try self.writeString(v8.v8__Object__GetConstructorName(@ptrCast(handle)).?, writer);
                return writer.writeByte(']');
            }

            // number, bigint, boolean, null, undefined: converting a primitive runs no JS
            const str = v8.v8__Value__ToString(handle, local.handle) orelse return error.WriteFailed;
            try self.writeString(str, writer);
            if (v8.v8__Value__IsBigInt(handle)) {
                try writer.writeByte('n');
            }
        }

        fn writeArray(self: *State, handle: *const v8.Value, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            for (self.arrays[0..self.depth]) |seen| {
                if (v8.v8__Value__StrictEquals(seen, handle)) {
                    return;
                }
            }

            const len = v8.v8__Array__Length(@ptrCast(handle));
            if (len > self.items_left or self.depth == max_array_depth) {
                // V8's builder drops the whole message here; a summary keeps the rest.
                return writer.print("Array({d})", .{len});
            }
            self.items_left -= len;
            self.arrays[self.depth] = handle;
            self.depth += 1;
            defer self.depth -= 1;

            var key_buf: [10]u8 = undefined;
            for (0..len) |i| {
                if (i != 0) {
                    try writer.writeByte(',');
                }
                const key = std.mem.print(&key_buf, "{d}", .{i}) catch unreachable;
                const element = self.ownDataProperty(@ptrCast(handle), key) orelse continue;
                if (v8.v8__Value__IsNullOrUndefined(element)) {
                    continue;
                }
                try self.write(element, writer);
            }
        }

        fn writeString(self: *State, handle: *const v8.String, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            const str: js.String = .{ .local = self.local, .handle = handle };
            return str.format(writer);
        }

        fn ownDataProperty(self: *State, object: *const v8.Object, key: []const u8) ?*const v8.Value {
            const local = self.local;
            const key_handle = local.isolate.initStringHandle(key) catch return null;
            const descriptor = v8.v8__Object__GetOwnPropertyDescriptor(object, local.handle, key_handle) orelse return null;
            if (v8.v8__Value__IsObject(descriptor) == false) {
                return null;
            }

            // An accessor descriptor has no own `value`, and a Get would then reach Object.prototype.
            const value_key = local.isolate.initStringHandle("value") catch return null;
            var has: v8.MaybeBool = undefined;
            v8.v8__Object__HasOwnProperty(@ptrCast(descriptor), local.handle, value_key, &has);
            if (has.has_value == false or has.value == false) {
                return null;
            }
            return v8.v8__Object__Get(@ptrCast(descriptor), local.handle, value_key);
        }
    };

    // Same order as RegExp.prototype.flags, plus V8's `l`.
    const regexp_flags = [_]struct { u32, u8 }{
        .{ v8.kRegExpHasIndices, 'd' },
        .{ v8.kRegExpGlobal, 'g' },
        .{ v8.kRegExpIgnoreCase, 'i' },
        .{ v8.kRegExpLinear, 'l' },
        .{ v8.kRegExpMultiline, 'm' },
        .{ v8.kRegExpDotAll, 's' },
        .{ v8.kRegExpUnicode, 'u' },
        .{ v8.kRegExpUnicodeSets, 'v' },
        .{ v8.kRegExpSticky, 'y' },
    };
};

// The JS iteration protocol (@@iterator)
pub fn iterator(self: Value) !?Iterator {
    if (!self.isObject()) {
        return null;
    }
    const source = self.toObject();

    const method = try source.getSymbol(v8.v8__Symbol__GetIterator(self.local.isolate.handle).?);
    if (method.isNullOrUndefined()) {
        return null;
    }
    if (!method.isFunction()) {
        return error.TypeError;
    }
    const iterator_fn: js.Function = .{ .local = self.local, .handle = @ptrCast(method.handle) };

    const iterator_value = try iterator_fn.callWithThisRethrow(Value, source, .{});
    if (!iterator_value.isObject()) {
        return error.TypeError;
    }
    const iterator_object = iterator_value.toObject();
    const next_fn = (try iterator_object.getFunction("next")) orelse return error.TypeError;

    return .{ .object = iterator_object, .next_fn = next_fn };
}

pub const Iterator = struct {
    object: js.Object,
    next_fn: js.Function,
    pub fn next(self: *const Iterator) !?Value {
        const step = try self.next_fn.callWithThisRethrow(Value, self.object, .{});
        if (!step.isObject()) {
            return error.TypeError;
        }

        const step_object = step.toObject();
        if ((try step_object.get("done")).toBool()) {
            return null;
        }
        return try step_object.get("value");
    }
};

// Copyable handle to our v8::Global wrapper so that releasing a copy resets
// the underlying v8::Global
pub const Global = struct {
    slot: *js.GlobalSlot,

    pub fn deinit(self: Global) void {
        self.slot.release();
    }
    pub const release = deinit;

    pub fn local(self: Global, l: *const js.Local) Value {
        return .{
            .local = l,
            .handle = @ptrCast(v8.v8__Global__Get(&self.slot.handle, l.isolate.handle)),
        };
    }

    pub fn isEqual(self: Global, other: Value) bool {
        return v8.v8__Global__IsEqual(&self.slot.handle, other.handle);
    }
};

const testing = @import("../../testing.zig");
test "Value: inert formatting runs no page JS" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.exec(
        \\globalThis.probed = 0;
        \\globalThis.probe = function() { globalThis.probed++; return 'probed'; };
    , null);

    const cases = [_]struct { expr: []const u8, expected: []const u8 }{
        .{ .expr = "'str'", .expected = "str" },
        .{ .expr = "1.5", .expected = "1.5" },
        .{ .expr = "-0", .expected = "0" },
        .{ .expr = "NaN", .expected = "NaN" },
        .{ .expr = "true", .expected = "true" },
        .{ .expr = "null", .expected = "null" },
        .{ .expr = "undefined", .expected = "undefined" },
        .{ .expr = "10n", .expected = "10n" },
        .{ .expr = "Symbol('s')", .expected = "Symbol(s)" },
        .{ .expr = "Symbol()", .expected = "Symbol()" },
        .{ .expr = "new Number(42)", .expected = "42" },
        .{ .expr = "new String('w')", .expected = "w" },
        .{ .expr = "new Boolean(false)", .expected = "false" },
        .{ .expr = "Object(5n)", .expected = "5n" },
        .{ .expr = "Object(Symbol('q'))", .expected = "Symbol(q)" },
        .{ .expr = "({ toString: probe, valueOf: probe, [Symbol.toPrimitive]: probe })", .expected = "[object Object]" },
        .{ .expr = "Object.defineProperty({}, Symbol.toStringTag, { get: probe })", .expected = "[object Object]" },
        .{ .expr = "(() => { const d = document.createElement('div'); Object.defineProperty(d, 'id', { get: probe }); return d; })()", .expected = "[object HTMLDivElement]" },
        .{ .expr = "new (class Foo {})()", .expected = "[object Foo]" },
        .{ .expr = "new Proxy({}, { get: probe, getOwnPropertyDescriptor: probe, getPrototypeOf: probe })", .expected = "[object Proxy]" },
        .{ .expr = "[1, null, undefined, 'a', [2, [3]]]", .expected = "1,,,a,2,3" },
        .{ .expr = "(() => { const a = [1]; a.push(a); return a; })()", .expected = "1," },
        .{ .expr = "Object.defineProperty([1], 1, { get: probe })", .expected = "1," },
        .{ .expr = "Object.assign(new TypeError('boom'), { toString: probe })", .expected = "TypeError: boom" },
        .{ .expr = "new RangeError()", .expected = "RangeError" },
        .{ .expr = "Object.defineProperty(new Error(), 'message', { get: probe })", .expected = "Error" },
        .{ .expr = "Object.defineProperty(Object.assign(new Date(0), { toString: probe }), Symbol.toPrimitive, { value: probe })", .expected = "1970-01-01T00:00:00.000Z" },
        .{ .expr = "new Date(NaN)", .expected = "Invalid Date" },
        .{ .expr = "Object.assign(/a+/gi, { toString: probe })", .expected = "/a+/gi" },
        .{ .expr = "Object.assign(function named() {}, { toString: probe })", .expected = "function named() {}" },
    };
    for (cases) |case| {
        const value = try ls.local.exec(case.expr, null);
        const out = try testing.allocator.print("{f}", .{value});
        defer testing.allocator.free(out);
        try testing.expectEqualSlices(u8, case.expected, out);
    }

    const probed = try ls.local.exec("globalThis.probed", null);
    try testing.expectEqual(0, try probed.toF64());
}

test "Value: persisted handle early-release swap-removes and fixes up indices" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const tracker = &frame.js.page.group.globals;
    const base = tracker.list.items.len;

    var a = try (try ls.local.exec("({a:1})", null)).persist();
    var b = try (try ls.local.exec("({b:2})", null)).persist();
    var c = try (try ls.local.exec("({c:3})", null)).persist();

    try testing.expectEqual(base + 3, tracker.list.items.len);
    try testing.expectEqual(base + 0, a.slot.gindex);
    try testing.expectEqual(base + 1, b.slot.gindex);
    try testing.expectEqual(base + 2, c.slot.gindex);

    // Release the middle one: the last live slot (c) must move into b's spot and
    // have its stored index rewritten to match, or a later release corrupts.
    b.deinit();
    try testing.expectEqual(base + 2, tracker.list.items.len);
    try testing.expectEqual(base + 1, c.slot.gindex);
    try testing.expectEqual(c.slot, tracker.list.items[base + 1]);
    try testing.expectEqual(a.slot, tracker.list.items[base + 0]);

    // a and c are still usable (right handle, not b's).
    try testing.expect(a.local(&ls.local).isObject());
    try testing.expect(c.local(&ls.local).isObject());

    // Release the remaining two via the moved indices — must not corrupt.
    a.deinit();
    try testing.expectEqual(base + 1, tracker.list.items.len);
    try testing.expectEqual(base + 0, c.slot.gindex);
    try testing.expectEqual(c.slot, tracker.list.items[base + 0]);

    c.deinit();
    try testing.expectEqual(base, tracker.list.items.len);
}

test "Value: jsonStringify maps unserializable JS values to null" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    // V8::JSON::Stringify finishes with Object::ToString on whatever
    // i::JsonStringify returns. For values JSON.stringify treats as
    // non-serializable at the top level (undefined, functions, symbols),
    // i::JsonStringify yields the undefined sentinel, and ToString coerces
    // it to the JS string "undefined". Without the jsonStringify fix, those
    // 9 bytes get written raw and the produced JSON is invalid.
    const Wrapper = struct { v: Value };
    const cases = .{
        .{ .name = "undefined", .expr = "undefined" },
        .{ .name = "function", .expr = "(function(){})" },
        .{ .name = "symbol", .expr = "Symbol('s')" },
    };
    inline for (cases) |case| {
        const value = try ls.local.exec(case.expr, null);
        const out = try std.json.Stringify.valueAlloc(
            testing.allocator,
            Wrapper{ .v = value },
            .{},
        );
        defer testing.allocator.free(out);
        try testing.expectEqualSlices(u8, "{\"v\":null}", out);
    }

    // Values that DO serialize must pass through unchanged.
    const ok_cases = .{
        .{ .expr = "null", .expected = "{\"v\":null}" },
        .{ .expr = "42", .expected = "{\"v\":42}" },
        .{ .expr = "'hi'", .expected = "{\"v\":\"hi\"}" },
        .{ .expr = "true", .expected = "{\"v\":true}" },
        .{ .expr = "({a:1})", .expected = "{\"v\":{\"a\":1}}" },
        .{ .expr = "[undefined]", .expected = "{\"v\":[null]}" },
        .{ .expr = "({x:undefined})", .expected = "{\"v\":{}}" },
        // A string literally equal to "undefined" must keep its quotes.
        .{ .expr = "'undefined'", .expected = "{\"v\":\"undefined\"}" },
    };
    inline for (ok_cases) |case| {
        const value = try ls.local.exec(case.expr, null);
        const out = try std.json.Stringify.valueAlloc(
            testing.allocator,
            Wrapper{ .v = value },
            .{},
        );
        defer testing.allocator.free(out);
        try testing.expectEqualSlices(u8, case.expected, out);
    }
}

// If this fails, IDB_VERSION has to be incremented
test "Value: reads persisted host object payloads" {
    const Fixture = struct { tag: u32, hex: []const u8, check: []const u8 };
    const fixtures = [_]Fixture{
        .{ .tag = 0, .hex = "ff105c000a746578742f706c61696e03616263", .check = "v instanceof Blob && v.size === 3 && v.type === 'text/plain'" },
        .{ .tag = 1, .hex = "ff105c010a746578742f706c61696e0361626305612e747874e807", .check = "v instanceof File && v.size === 3 && v.type === 'text/plain' && v.name === 'a.txt' && v.lastModified === 1000" },
        .{ .tag = 2, .hex = "ff105c0201000361626305612e747874e807", .check = "v instanceof FileList && v.length === 1 && v[0].name === 'a.txt' && v[0].size === 3" },
        .{ .tag = 3, .hex = "ff105c0301010401020304", .check = "v instanceof ImageData && v.width === 1 && v.height === 1 && v.data.join() === '1,2,3,4'" },
        .{ .tag = 4, .hex = "ff105c0480808080808080f83f808080808080808040808080808080808440808080808080808840", .check = "v.constructor === DOMPointReadOnly && [v.x, v.y, v.z, v.w].join() === '1,2,3,4'" },
        .{ .tag = 5, .hex = "ff105c0580808080808080f83f808080808080808040808080808080808440808080808080808840", .check = "v.constructor === DOMPoint && [v.x, v.y, v.z, v.w].join() === '1,2,3,4'" },
        .{ .tag = 6, .hex = "ff105c0680808080808080f83f808080808080808040808080808080808440808080808080808840", .check = "v.constructor === DOMRectReadOnly && [v.x, v.y, v.width, v.height].join() === '1,2,3,4'" },
        .{ .tag = 7, .hex = "ff105c0780808080808080f83f808080808080808040808080808080808440808080808080808840", .check = "v.constructor === DOMRect && [v.x, v.y, v.width, v.height].join() === '1,2,3,4'" },
        .{ .tag = 8, .hex = "ff105c080a41626f72744572726f72036d7367", .check = "v instanceof DOMException && v.name === 'AbortError' && v.message === 'msg'" },
        .{ .tag = 9, .hex = "ff105c090005010603010203", .check = "v instanceof EncodedAudioChunk && v.type === 'key' && v.timestamp === 5 && v.duration === 6 && v.byteLength === 3" },
        .{ .tag = 10, .hex = "ff105c0a0105000003010203", .check = "v instanceof EncodedVideoChunk && v.type === 'delta' && v.timestamp === 5 && v.duration === null && v.byteLength === 3" },
        .{ .tag = 11, .hex = "ff105c0b008080e8af04020105020102", .check = "v instanceof AudioData && v.format === 'u8' && v.sampleRate === 8000 && v.numberOfFrames === 2 && v.numberOfChannels === 1 && v.timestamp === 5" },
        .{ .tag = 12, .hex = "ff105c0c1301010401020304130101000001010101000005000001030102", .check = "v instanceof VideoFrame && v.format === 'RGBA' && v.codedWidth === 1 && v.codedHeight === 1 && v.timestamp === 5" },
        .{ .tag = 13, .hex = "ff105c0d0000010c040102030404484d414301075348412d323536000001200000", .check = "v instanceof CryptoKey && v.type === 'secret' && v.extractable && v.usages.join() === 'sign,verify' && v.algorithm.name === 'HMAC' && v.algorithm.hash.name === 'SHA-256'" },
    };
    comptime {
        for (cloneable_types) |cloneable| {
            for (fixtures) |fixture| {
                if (fixture.tag == cloneable.tag) break;
            } else @compileError(@typeName(cloneable.type) ++ " has no payload fixture");
        }
    }

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var buf: [128]u8 = undefined;
    inline for (fixtures) |fixture| {
        const value = try deserialize(&ls.local, try std.fmt.hexToBytes(&buf, fixture.hex));
        const check = try ls.local.exec("(v) => " ++ fixture.check, null);
        if (try check.toFunction().call(bool, .{value}) == false) {
            std.debug.print("payload of tag {d} was misread\n", .{fixture.tag});
            return error.PayloadMisread;
        }
    }
}
