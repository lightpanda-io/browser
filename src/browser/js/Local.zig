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

const string = @import("../../string.zig");

const PageGroup = @import("../PageGroup.zig");

const js = @import("js.zig");
const bridge = @import("bridge.zig");
const Factory = @import("../Factory.zig");
const DomGc = @import("../DomGc.zig");
const Node = @import("../webapi/Node.zig");
const reflect = @import("../reflect.zig");
const Caller = @import("Caller.zig");
const Context = @import("Context.zig");
const Isolate = @import("Isolate.zig");
const TaggedOpaque = @import("TaggedOpaque.zig");

const v8 = js.v8;
const log = lp.log;
const CallOpts = Caller.CallOpts;
const FinalizerCallback = js.FinalizerCallback;

// Where js.Context has a lifetime tied to the frame, and holds the
// v8::Global<v8::Context>, this has a much shorter lifetime and holds a
// v8::Local<v8::Context>. In V8, you need a Local<v8::Context> or get anything
// done, but the local only exists for the lifetime of the HandleScope it was
// created on. When V8 calls into Zig, things are pretty straightforward, since
// that callback gives us the currently-entered V8::Local<Context>. But when Zig
// has to call into V8, it's a bit more messy.
// As a general rule, think of it this way:
// 1 - Caller.zig is for V8 -> Zig
// 2 - Context.zig is for Zig -> V8
// The Local is encapsulates the data and logic they both need. It just happens
// that it's easier to use Local from Caller than from Context.
const Local = @This();

ctx: *Context,
handle: *const v8.Context,

// available on ctx, but accessed often, so pushed into the Local
isolate: Isolate,
call_arena: std.mem.Allocator,

pub fn newString(self: *const Local, str: []const u8) !js.String {
    return .{
        .local = self,
        .handle = try self.isolate.initStringHandle(str),
    };
}

pub fn newObject(self: *const Local) js.Object {
    return .{
        .local = self,
        .handle = v8.v8__Object__New(self.isolate.handle).?,
    };
}

pub fn newDate(self: *const Local, time_ms: f64) !js.Value {
    const handle = v8.v8__Date__New(self.handle, time_ms) orelse return error.JsException;
    return .{ .local = self, .handle = handle };
}

// StringToBigInt semantics: arbitrary precision, sign-aware, and it never
// consults the page's globals. Fails on non-numeric digits.
pub fn newBigInt(self: *const Local, digits: []const u8) !js.Value {
    const str: *const v8.Value = @ptrCast(try self.isolate.initStringHandle(digits));
    const handle = v8.v8__Value__ToBigInt(str, self.handle) orelse return error.JsException;
    return .{ .local = self, .handle = @ptrCast(handle) };
}

pub fn newNumber(self: *const Local, f: f64) !js.Value {
    return .{
        .local = self,
        .handle = self.isolate.initNumber(f).handle,
    };
}

pub fn newArray(self: *const Local, len: u32) js.Array {
    return .{
        .local = self,
        .handle = v8.v8__Array__New(self.isolate.handle, @intCast(len)).?,
    };
}

/// Creates a new typed array. Memory is owned by JS context.
/// https://developer.mozilla.org/en-US/docs/Web/JavaScript/Guide/Typed_arrays
pub fn createTypedArray(self: *const Local, comptime array_type: js.ArrayType, size: usize) js.ArrayBufferRef(array_type) {
    return .init(self, size);
}

pub fn newCallback(
    self: *const Local,
    callback: anytype,
    data: anytype,
) js.Function {
    const external = self.isolate.createExternal(data);
    const handle = v8.v8__Function__New__DEFAULT2(self.handle, struct {
        fn wrap(info_handle: ?*const js.v8.FunctionCallbackInfo) callconv(.c) void {
            Caller.Function.call(@TypeOf(data), info_handle.?, callback, .{ .embedded_receiver = true });
        }
    }.wrap, @ptrCast(external)).?;
    return .{ .local = self, .handle = handle };
}

pub fn runMacrotasks(self: *const Local) void {
    const env = self.ctx.env;
    env.pumpMessageLoop();
    env.runMicrotasks(); // macrotasks can cause microtasks to queue
}

pub fn runMicrotasks(self: *const Local) void {
    self.ctx.env.runMicrotasks();
}

// == Executors ==
pub fn eval(self: *const Local, src: []const u8, name: ?[]const u8) !void {
    _ = try self.exec(src, name);
}

pub fn exec(self: *const Local, src: []const u8, name: ?[]const u8) !js.Value {
    return self.compileAndRun(src, name);
}

/// Compiles a function body as function.
///
/// https://v8.github.io/api/head/classv8_1_1ScriptCompiler.html#a3a15bb5a7dfc3f998e6ac789e6b4646a
pub fn compileFunction(
    self: *const Local,
    src: anytype,
    /// We tend to know how many params we'll pass; can remove the comptime if necessary.
    comptime parameter_names: []const []const u8,
    extensions: []const *const v8.Object,
) !js.Function {
    // TODO: Make configurable.
    const script_name = try self.isolate.initStringHandle("anonymous");
    const script_source = if (@TypeOf(src) == js.String) src.handle else try self.isolate.initStringHandle(src);

    var parameter_list: [parameter_names.len]*const v8.String = undefined;
    inline for (0..parameter_names.len) |i| {
        parameter_list[i] = try self.isolate.initStringHandle(parameter_names[i]);
    }

    // Create `ScriptOrigin`.
    var origin: v8.ScriptOrigin = undefined;
    v8.v8__ScriptOrigin__CONSTRUCT(&origin, script_name);

    // Create `ScriptCompilerSource`.
    var script_compiler_source: v8.ScriptCompilerSource = undefined;
    v8.v8__ScriptCompiler__Source__CONSTRUCT2(script_source, &origin, null, &script_compiler_source);
    defer v8.v8__ScriptCompiler__Source__DESTRUCT(&script_compiler_source);

    // Compile the function.
    const result = v8.v8__ScriptCompiler__CompileFunction(
        self.handle,
        &script_compiler_source,
        parameter_list.len,
        &parameter_list,
        extensions.len,
        extensions.ptr,
        v8.kNoCompileOptions,
        v8.kNoCacheNoReason,
    ) orelse return error.CompilationError;

    return .{ .local = self, .handle = result };
}

pub fn compileAndRun(self: *const Local, src: []const u8, name: ?[]const u8) !js.Value {
    const result = try self.compile(src, name, .{});
    return result.script.run();
}

// Where a script's source starts in the resource `name`, e.g. an inline script
// in its document. 0-based, the column in UTF-16 code units. V8 adds it to the
// positions it reports, the column only on the source's first line.
pub const SourcePosition = struct {
    line: u32 = 0,
    column: u32 = 0,
};

const CompileResult = struct {
    script: js.Script,
    // True only when `cached_data` was supplied AND V8 rejected it (source,
    // V8 version, or flag mismatch) and recompiled from source. Always false
    // when no cached_data was passed. Callers should drop/refresh a rejected
    // cache entry.
    cache_rejected: bool,
};

// Options for compile. `cached_data` is a previously compiled and
// serialized script (see Script.Unbound.createCodeCache). `muted` marks the
// script's origin as opaque (HTML's "muted errors" flag,
// https://html.spec.whatwg.org/multipage/webappapis.html#muted-errors): V8
// tags every function compiled from it, including closures that escape to
// run later (timers, event listeners), so an exception thrown from any of
// them reports through Message.IsOpaque() rather than just at this call site.
pub const CompileOptions = struct {
    position: SourcePosition = .{},
    cached_data: ?[]const u8 = null,
    muted: bool = false,
};

// Compile `src` into a context-bound Script, optionally from cached_data
// and/or with a muted origin — see CompileOptions.
pub fn compile(self: *const Local, src: []const u8, name: ?[]const u8, options: CompileOptions) !CompileResult {
    const script_name = try self.isolate.initStringHandle(name orelse "anonymous");
    const script_source = try self.isolate.initStringHandle(src);

    // Create ScriptOrigin
    var origin: v8.ScriptOrigin = undefined;
    v8.v8__ScriptOrigin__CONSTRUCT2(
        &origin,
        script_name,
        std.math.lossyCast(c_int, options.position.line),
        std.math.lossyCast(c_int, options.position.column),
        false, // resource_is_shared_cross_origin
        -1, // script_id
        null, // source_map_url
        options.muted, // resource_is_opaque
        false, // is_wasm
        false, // is_module
        null, // host_defined_options
    );

    // The Source takes ownership of the CachedData pointer (it holds it in a
    // unique_ptr), so we must not delete it ourselves — Source__DESTRUCT does.
    const cached: ?*v8.ScriptCompilerCachedData = if (options.cached_data) |bytes|
        v8.v8__ScriptCompiler__CachedData__NEW(bytes.ptr, @intCast(bytes.len))
    else
        null;

    // Create ScriptCompilerSource
    var script_comp_source: v8.ScriptCompilerSource = undefined;
    v8.v8__ScriptCompiler__Source__CONSTRUCT2(script_source, &origin, cached, &script_comp_source);
    defer v8.v8__ScriptCompiler__Source__DESTRUCT(&script_comp_source);

    const compile_options: v8.CompileOptions = if (cached != null) v8.kConsumeCodeCache else v8.kNoCompileOptions;

    // Compile the script
    const v8_script = v8.v8__ScriptCompiler__Compile(
        self.handle,
        &script_comp_source,
        compile_options,
        v8.kNoCacheNoReason,
    ) orelse return error.CompilationError;

    return .{
        .script = .{ .local = self, .handle = v8_script },
        .cache_rejected = if (cached) |c| c.*.rejected else false,
    };
}

// == Zig -> JS ==

// To turn a Zig instance into a v8 object, we need to do a number of things.
// First, if it's a struct, we need to put it on the heap.
// Second, if we've already returned this instance, we should return
// the same object. Hence, our executor maintains a map of Zig objects
// to v8.Global(js.Object) (the "identity_map").
// Finally, if this is the first time we've seen this instance, we need to:
//  1 - get the FunctionTemplate (from our templates slice)
//  2 - Create the TaggedAnyOpaque so that, if needed, we can do the reverse
//      (i.e. js -> zig)
//  3 - Create a v8.Global(js.Object) (because Zig owns this object, not v8)
//  4 - Store our TaggedAnyOpaque into the persistent object
//  5 - Update our identity_map (so that, if we return this same instance again,
//      we can just grab it from the identity_map)
pub fn mapZigInstanceToJs(self: *const Local, js_obj_handle: ?*const v8.Object, value: anytype) !js.Object {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .@"struct" => {
            if (@hasDecl(T, "NoIdentityOf")) {
                return .{ .local = self, .handle = try self.wrapNoIdentity(js_obj_handle, T.NoIdentityOf, value.ptr) };
            }
            // Struct, has to be placed on the heap. It lives as long as its identity map
            // entry and strong v8.Global, which can outlive this context (e.g. an iframe
            // or popup re-navigated in place).
            const heap = try self.ctx.identity_arena.create(T);
            heap.* = value;
            return self.mapZigInstanceToJs(js_obj_handle, heap);
        },
        .pointer => return .{
            .local = self,
            .handle = try self.wrapMostSpecific(js_obj_handle, value, null),
        },
        else => @compileError("Expected a struct or pointer, got " ++ @typeName(T) ++ " (constructors must return struct or pointers)"),
    }
}

pub fn zigValueToJs(self: *const Local, value: anytype, comptime opts: CallOpts) !js.Value {
    const isolate = self.isolate;

    // Check if it's a "simple" type. This is extracted so that it can be
    // reused by other parts of the code. "simple" types only require an
    // isolate to create (specifically, they don't our templates array)
    if (try js.simpleZigValueToJs(isolate, value, false, opts.null_as_undefined)) |js_value_handle| {
        return .{ .local = self, .handle = js_value_handle };
    }

    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .void, .bool, .int, .comptime_int, .float, .comptime_float, .@"enum", .null => {
            // Need to do this to keep the compiler happy
            // simpleZigValueToJs handles all of these cases.
            unreachable;
        },
        .array => {
            var js_arr = self.newArray(value.len);
            for (value, 0..) |v, i| {
                if (try js_arr.set(@intCast(i), v, opts) == false) {
                    return error.FailedToCreateArray;
                }
            }
            return js_arr.toValue();
        },
        .pointer => |ptr| switch (ptr.size) {
            .one => {
                if (@typeInfo(ptr.child) == .@"struct" and @hasDecl(ptr.child, "JsApi")) {
                    if (bridge.JsApiLookup.has(ptr.child.JsApi)) {
                        const js_obj = try self.mapZigInstanceToJs(null, value);
                        return js_obj.toValue();
                    }
                }

                if (@typeInfo(ptr.child) == .@"struct" and @hasDecl(ptr.child, "runtimeGenericWrap")) {
                    const frame = switch (self.ctx.global) {
                        .frame => |f| f,
                        .worker => {
                            // No Worker-related API currently uses this, so haven't
                            // added support for it
                            unreachable;
                        },
                    };
                    const wrap = try value.runtimeGenericWrap(frame);
                    return self.zigValueToJs(wrap, opts);
                }

                const one_info = @typeInfo(ptr.child);
                if (one_info == .array and one_info.array.child == u8) {
                    // Need to do this to keep the compiler happy
                    // If this was the case, simpleZigValueToJs would
                    // have handled it
                    unreachable;
                }
            },
            .slice => {
                if (ptr.child == u8) {
                    // Need to do this to keep the compiler happy
                    // If this was the case, simpleZigValueToJs would
                    // have handled it
                    unreachable;
                }
                var js_arr = self.newArray(@intCast(value.len));
                for (value, 0..) |v, i| {
                    if (try js_arr.set(@intCast(i), v, opts) == false) {
                        return error.FailedToCreateArray;
                    }
                }
                return js_arr.toValue();
            },
            else => {},
        },
        .@"struct" => |s| {
            if (@hasDecl(T, "NoIdentityOf")) {
                return .{ .local = self, .handle = @ptrCast(try self.wrapNoIdentity(null, T.NoIdentityOf, value.ptr)) };
            }
            if (@hasDecl(T, "JsApi")) {
                if (bridge.JsApiLookup.has(T.JsApi)) {
                    const js_obj = try self.mapZigInstanceToJs(null, value);
                    return js_obj.toValue();
                }
            }
            if (T == string.String or T == string.Global) {
                // would have been handled by simpleZigValueToJs
                unreachable;
            }

            // zig fmt: off
            switch (T) {
                js.Value => return value,
                js.Exception => return .{ .local = self, .handle = isolate.throwException(value.handle) },

                js.ArrayBufferRef(.int8).Global, js.ArrayBufferRef(.uint8).Global,
                js.ArrayBufferRef(.uint8_clamped).Global, js.ArrayBufferRef(.int16).Global,
                js.ArrayBufferRef(.uint16).Global, js.ArrayBufferRef(.int32).Global,
                js.ArrayBufferRef(.uint32).Global, js.ArrayBufferRef(.float16).Global,
                js.ArrayBufferRef(.float32).Global, js.ArrayBufferRef(.float64).Global,
                => {
                    return .{ .local = self, .handle = value.local(self).handle };
                },

                inline
                js.Array,
                js.Function,
                js.Object,
                js.Promise,
                js.String => return .{ .local = self, .handle = @ptrCast(value.handle) },

                inline
                js.Function.Global,
                js.Value.Global,
                js.Object.Global,
                js.Promise.Global,
                js.PromiseResolver.Global,
                js.Module.Global => return .{ .local = self, .handle = @ptrCast(value.local(self).handle) },

                js.Undefined => return .{.local = self, .handle = isolate.initUndefined() },

                else => {}
            }
            // zig fmt: on

            if (@hasDecl(T, "runtimeGenericWrap")) {
                const frame = switch (self.ctx.global) {
                    .frame => |f| f,
                    .worker => {
                        // No Worker-related API currently uses this, so haven't
                        // added support for it
                        unreachable;
                    },
                };
                const wrap = try value.runtimeGenericWrap(frame);
                return self.zigValueToJs(wrap, opts);
            }

            if (s.is_tuple) {
                // return the tuple struct as an array
                var js_arr = self.newArray(@intCast(s.field_names.len));
                inline for (s.field_names, 0..) |field_name, i| {
                    if (try js_arr.set(@intCast(i), @field(value, field_name), opts) == false) {
                        return error.FailedToCreateArray;
                    }
                }
                return js_arr.toValue();
            }

            const js_obj = self.newObject();
            inline for (s.field_names) |field_name| {
                if (try js_obj.set(field_name, @field(value, field_name), opts) == false) {
                    return error.CreateObjectFailure;
                }
            }
            return js_obj.toValue();
        },
        .@"union" => |un| {
            if (T == std.json.Value) {
                return self.zigJsonToJs(value);
            }
            if (un.tag_type) |UnionTagType| {
                inline for (un.field_names) |field_name| {
                    if (value == @field(UnionTagType, field_name)) {
                        return self.zigValueToJs(@field(value, field_name), opts);
                    }
                }
                unreachable;
            }
            @compileError("Cannot use untagged union: " ++ @typeName(T));
        },
        .optional => {
            if (value) |v| {
                return self.zigValueToJs(v, opts);
            }
            // would be handled by simpleZigValueToJs
            unreachable;
        },
        .error_union => return self.zigValueToJs(try value, opts),
        else => {},
    }

    @compileError("A function returns an unsupported type: " ++ @typeName(T));
}

fn zigJsonToJs(self: *const Local, value: std.json.Value) !js.Value {
    const isolate = self.isolate;

    switch (value) {
        .bool => |v| return .{ .local = self, .handle = try js.simpleZigValueToJs(isolate, v, true, false) },
        .float => |v| return .{ .local = self, .handle = try js.simpleZigValueToJs(isolate, v, true, false) },
        .integer => |v| return .{ .local = self, .handle = try js.simpleZigValueToJs(isolate, v, true, false) },
        .string => |v| return .{ .local = self, .handle = try js.simpleZigValueToJs(isolate, v, true, false) },
        .null => return .{ .local = self, .handle = isolate.initNull() },

        // TODO handle number_string.
        // It is used to represent too big numbers.
        .number_string => return error.TODO,

        .array => |v| {
            const js_arr = self.newArray(@intCast(v.items.len));
            for (v.items, 0..) |array_value, i| {
                if (try js_arr.set(@intCast(i), array_value, .{}) == false) {
                    return error.JSObjectSetValue;
                }
            }
            return js_arr.toArray();
        },
        .object => |v| {
            var js_obj = self.newObject();
            var it = v.iterator();
            while (it.next()) |kv| {
                if (try js_obj.set(kv.key_ptr.*, kv.value_ptr.*, .{}) == false) {
                    return error.JSObjectSetValue;
                }
            }
            return .{ .local = self, .handle = @ptrCast(js_obj.handle) };
        },
    }
}

// == JS -> Zig ==

pub fn jsValueToZig(self: *const Local, comptime T: type, js_val: js.Value) !T {
    switch (@typeInfo(T)) {
        .optional => |o| {
            // If type type is a ?js.Value or a ?js.Object, then we want to pass
            // a js.Object, not null. Consider a function,
            //    _doSomething(arg: ?Env.JsObject) void { ... }
            //
            // And then these two calls:
            //   doSomething();
            //   doSomething(null);
            //
            // In the first case, we'll pass `null`. But in the
            // second, we'll pass a js.Object which represents
            // null.
            // If we don't have this code, both cases will
            // pass in `null` and the the doSomething won't
            // be able to tell if `null` was explicitly passed
            // or whether no parameter was passed.
            if (comptime o.child == js.Value) {
                return js_val;
            }

            if (comptime o.child == js.NullableString) {
                if (js_val.isUndefined()) {
                    return null;
                }
                return .{ .value = try self.jsValueToZig([]const u8, js_val) };
            }

            if (comptime o.child == js.Object) {
                return js.Object{
                    .local = self,
                    .handle = @ptrCast(js_val.handle),
                };
            }

            if (js_val.isNullOrUndefined()) {
                return null;
            }
            return try self.jsValueToZig(o.child, js_val);
        },
        .float => |f| switch (f.bits) {
            0...16 => return js_val.toF16(),
            17...32 => return js_val.toF32(),
            33...64 => return js_val.toF64(),
            else => {},
        },
        .int => return jsIntToZig(T, js_val),
        .bool => return js_val.toBool(),
        .pointer => |ptr| switch (ptr.size) {
            .one => {
                if (!js_val.isObject()) {
                    return error.InvalidArgument;
                }
                if (@hasDecl(ptr.child, "JsApi")) {
                    std.debug.assert(bridge.JsApiLookup.has(ptr.child.JsApi));
                    return TaggedOpaque.fromJS(*ptr.child, self.isolate.handle, @ptrCast(js_val.handle));
                }
            },
            .slice => {
                if (ptr.sentinel() == null and ptr.child != u8) {
                    if (try self.jsValueToTypedArray(ptr.child, js_val)) |value| {
                        return value;
                    }
                }

                if (ptr.child == u8) {
                    if (ptr.sentinel()) |s| {
                        if (comptime s == 0) {
                            return try js_val.toStringSliceZ();
                        }
                    } else {
                        return try js_val.toStringSlice();
                    }
                }

                if (!js_val.isArray()) {
                    return self.iterableToSlice(ptr.child, js_val);
                }
                const js_arr = js_val.toArray();
                const arr = try self.call_arena.alloc(ptr.child, js_arr.len());
                for (arr, 0..) |*a, i| {
                    const item_value = try js_arr.get(@intCast(i));
                    a.* = try self.jsValueToZig(ptr.child, item_value);
                }
                return arr;
            },
            else => {},
        },
        .array => |arr| {
            // Retrieve fixed-size array as slice
            const slice_type = []arr.child;
            const slice_value = try self.jsValueToZig(slice_type, js_val);
            if (slice_value.len != arr.len) {
                // Exact length match, we could allow smaller arrays, but we would not be able to communicate how many were written
                return error.InvalidArgument;
            }
            return @as(*T, @ptrCast(slice_value.ptr)).*;
        },
        .@"struct" => {
            return try (self.jsValueToStruct(T, js_val)) orelse {
                return error.InvalidArgument;
            };
        },
        .@"union" => |u| {
            // see probeJsValueToZig for some explanation of what we're
            // trying to do

            // the first field that we find which the js_val could be
            // coerced to.
            var coerce_index: ?usize = null;

            // the first field that we find which the js_val is
            // compatible with. A compatible field has higher precedence
            // than a coercible, but still isn't a perfect match.
            var compatible_index: ?usize = null;
            inline for (u.field_names, u.field_types, 0..) |field_name, field_type, i| {
                switch (try self.probeJsValueToZig(field_type, js_val)) {
                    .value => |v| return @unionInit(T, field_name, v),
                    .ok => {
                        // a perfect match like above case, except the probing
                        // didn't get the value for us.
                        return @unionInit(T, field_name, try self.jsValueToZig(field_type, js_val));
                    },
                    .coerce => if (coerce_index == null) {
                        coerce_index = i;
                    },
                    .compatible => if (compatible_index == null) {
                        compatible_index = i;
                    },
                    .invalid => {},
                }
            }

            // We didn't find a perfect match.
            const closest = compatible_index orelse coerce_index orelse return error.InvalidArgument;
            inline for (u.field_names, u.field_types, 0..) |field_name, field_type, i| {
                if (i == closest) {
                    return @unionInit(T, field_name, try self.jsValueToZig(field_type, js_val));
                }
            }
            unreachable;
        },
        .@"enum" => |e| {
            if (@hasDecl(T, "js_enum_from_string")) {
                const js_str = js_val.isString() orelse return error.InvalidArgument;
                return std.meta.stringToEnum(T, try js_str.toSlice()) orelse return error.InvalidArgument;
            }
            switch (@typeInfo(e.tag_type)) {
                .int => return std.meta.intToEnum(T, try jsIntToZig(e.tag_type, js_val)),
                else => @compileError("unsupported enum parameter type: " ++ @typeName(T)),
            }
        },
        else => {},
    }

    @compileError("has an unsupported parameter type: " ++ @typeName(T));
}

// A WebIDL sequence<T> from a non-Array value: any object with an
// @@iterator method, iterated to its end (a Set, a Map's entries, a
// generator, a NodeList...). Anything else is InvalidArgument. An exception
// the page's iterator throws stays pending, as JsException.
fn iterableToSlice(self: *const Local, comptime T: type, js_val: js.Value) ![]T {
    var it = (js_val.iterator() catch |err| return iterationError(err)) orelse return error.InvalidArgument;
    var items: std.ArrayList(T) = .empty;
    while (it.next() catch |err| return iterationError(err)) |item| {
        try items.append(self.call_arena, try self.jsValueToZig(T, item));
    }
    return items.items;
}

// Value.iterator rethrows the page's exception (TryCatchRethrow): it's
// pending, so report it as one; a malformed iterator is InvalidArgument.
// Anything else (ExecutionTerminated, OutOfMemory) passes through.
fn iterationError(err: anyerror) anyerror {
    return switch (err) {
        error.TryCatchRethrow => error.JsException,
        error.TypeError => error.InvalidArgument,
        else => err,
    };
}

// Whether `js_val` is an object with an @@iterator method, without calling
// it (probing must not run the page's iterator).
fn isIterable(js_val: js.Value) !bool {
    if (!js_val.isObject()) {
        return false;
    }
    const method = try js_val.toObject().getSymbol(v8.v8__Symbol__GetIterator(js_val.local.isolate.handle).?);
    return method.isFunction();
}

// Extracted so that it can be used in both jsValueToZig and in
// probeJsValueToZig. Avoids having to duplicate this logic when probing.
fn jsValueToStruct(self: *const Local, comptime T: type, js_val: js.Value) !?T {
    // js.Nullable(T): a required argument that accepts null.
    if (@hasDecl(T, "js_nullable")) {
        if (js_val.isNullOrUndefined()) {
            return T{ .value = null };
        }
        return T{ .value = try self.jsValueToZig(T.js_nullable, js_val) };
    }

    if (@hasDecl(T, "js_enforce_range")) {
        return T{ .value = try js.enforceRange(T.js_enforce_range, try js_val.toF64()) };
    }

    return switch (T) {
        js.Function, js.Function.Global => {
            if (!js_val.isFunction()) {
                return null;
            }
            const js_func = js.Function{ .local = self, .handle = @ptrCast(js_val.handle) };
            return switch (T) {
                js.Function => js_func,
                js.Function.Global => try js_func.persist(),
                else => unreachable,
            };
        },
        // zig fmt: off
        js.TypedArray(u8), js.TypedArray(u16), js.TypedArray(u32), js.TypedArray(u64),
        js.TypedArray(i8), js.TypedArray(i16), js.TypedArray(i32), js.TypedArray(i64),
        js.TypedArray(f32), js.TypedArray(f64),
        // zig fmt: on
        => {
            const ValueType = @typeInfo(@FieldType(T, "values")).pointer.child;
            const arr = (try self.jsValueToTypedArray(ValueType, js_val)) orelse return null;
            return .{ .values = arr };
        },
        js.BufferSource => {
            if (js_val.isSharedArrayBuffer()) {
                return error.TypeError;
            }
            if (js_val.isArrayBufferView() and !js_val.isBufferSource()) {
                return error.TypeError;
            }
            if (!js_val.isArrayBuffer() and !js_val.isArrayBufferView()) {
                return null;
            }
            return .{ .value = js_val };
        },
        js.AllowSharedBufferSource => {
            if (!js_val.isArrayBuffer() and !js_val.isArrayBufferView()) {
                return null;
            }
            return .{ .value = js_val };
        },
        js.Value => js_val,
        js.Value.Global => return try js_val.persist(),
        js.Object => {
            if (!js_val.isObject()) {
                return null;
            }
            return js.Object{
                .local = self,
                .handle = @ptrCast(js_val.handle),
            };
        },
        js.Object.Global => {
            if (!js_val.isObject()) {
                return null;
            }
            const obj = js.Object{
                .local = self,
                .handle = @ptrCast(js_val.handle),
            };
            return try obj.persist();
        },

        js.Promise.Global => {
            if (!js_val.isPromise()) {
                return null;
            }
            const js_promise = js.Promise{
                .local = self,
                .handle = @ptrCast(js_val.handle),
            };
            return try js_promise.persist();
        },
        js.String => return js_val.isString(),
        js.String.OneByte => {
            // Receives a "binary string": each JS code unit must fit in a byte
            // (0..255). Throws InvalidCharacterError if any code unit is out
            // of range, matching the WHATWG btoa spec — which is the main
            // intended caller, but applicable to any binary-string input.
            const js_str = js_val.isString() orelse return null;
            if (!js_str.containsOnlyOneByte()) return error.InvalidCharacterError;
            return .{ .bytes = try js_str.toOneByteSlice(self.call_arena) };
        },
        string.String => try js_val.toSSO(false),
        string.Global => try js_val.toSSO(true),
        else => {
            comptime {
                // Structs generated by Event.inheritOptions read inherited
                // members first (per Web IDL); each level is validated at
                // generation and the result carries the zero-bit marker.
                if (!@hasField(T, dictionary_group_marker)) {
                    assertDictionaryFieldOrder(T);
                }
            }

            if (!js_val.isObject()) {
                return null;
            }

            const isolate = self.isolate;
            const js_obj = js_val.toObject();

            var value: T = undefined;
            const info = @typeInfo(T).@"struct";
            inline for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attrs| {
                if (comptime std.mem.eql(u8, name, dictionary_group_marker)) {
                    continue;
                }
                const key = try isolate.initStringHandle(name);
                if (js_obj.has(key)) {
                    const member = try js_obj.get(key);
                    const default_for_undefined = comptime attrs.defaultValue(FieldType);
                    @field(value, name) = blk: {
                        if (comptime default_for_undefined) |dflt| {
                            if (member.isUndefined()) {
                                break :blk dflt;
                            }
                        }
                        break :blk try self.jsValueToZig(FieldType, member);
                    };
                } else if (@typeInfo(FieldType) == .optional) {
                    @field(value, name) = null;
                } else {
                    const dflt = attrs.defaultValue(FieldType) orelse return null;
                    @field(value, name) = dflt;
                }
            }

            return value;
        },
    };
}

// Marks a struct generated by Event.inheritOptions: inherited members come first
pub const dictionary_group_marker = "js_grouped_dictionary";

// Dictionary members must be read in lexicographic order of name. Getters must
// fire in a predictable order. Could probably comptime this to work
// automatically, but it's a lot easier just to check it and ask for a manual fix.
pub fn assertDictionaryFieldOrder(comptime T: type) void {
    const field_names = @typeInfo(T).@"struct".field_names;
    if (field_names.len < 2) return;
    for (field_names[0 .. field_names.len - 1], field_names[1..]) |prev, next| {
        if (std.mem.order(u8, prev, next) == .gt) {
            @compileError("dictionary fields must be declared in lexicographic order: " ++ @typeName(T));
        }
    }
}

// A copy, as a WebIDL sequence is: page code that runs before the slice is
// used (a later argument's getter or valueOf) can detach or shrink the buffer.
fn jsValueToTypedArray(self: *const Local, comptime T: type, js_val: js.Value) !?[]T {
    const values = (try jsValueToArrayBufferSlice(T, false, js_val)) orelse return null;
    return try self.call_arena.dupe(T, values);
}

pub fn bufferSourceBytes(js_val: js.Value) []u8 {
    return (jsValueToArrayBufferSlice(u8, true, js_val) catch unreachable).?;
}

// With `any_view`, every ArrayBufferView is accepted as a byte slice regardless
// of its element type
fn jsValueToArrayBufferSlice(comptime T: type, any_view: bool, js_val: js.Value) !?[]T {
    var force_u8 = any_view;
    var array_buffer: ?*const v8.ArrayBuffer = null;
    var byte_len: usize = undefined;
    var byte_offset: usize = undefined;

    if (js_val.isTypedArray()) {
        const buffer_handle: *const v8.ArrayBufferView = @ptrCast(js_val.handle);
        byte_len = v8.v8__ArrayBufferView__ByteLength(buffer_handle);
        byte_offset = v8.v8__ArrayBufferView__ByteOffset(buffer_handle);
        array_buffer = v8.v8__ArrayBufferView__Buffer(buffer_handle).?;
    } else if (js_val.isArrayBufferView()) {
        force_u8 = true;
        const buffer_handle: *const v8.ArrayBufferView = @ptrCast(js_val.handle);
        byte_len = v8.v8__ArrayBufferView__ByteLength(buffer_handle);
        byte_offset = v8.v8__ArrayBufferView__ByteOffset(buffer_handle);
        array_buffer = v8.v8__ArrayBufferView__Buffer(buffer_handle).?;
    } else if (js_val.isArrayBuffer()) {
        force_u8 = true;
        array_buffer = @ptrCast(js_val.handle);
        byte_len = v8.v8__ArrayBuffer__ByteLength(array_buffer);
        byte_offset = 0;
    }

    const buffer = array_buffer orelse return null;
    if (byte_len == 0) {
        return &[_]T{};
    }

    const data = js.arrayBufferData(buffer);
    const base = @as([*]u8, @ptrCast(data)) + byte_offset;

    // 2. Validate alignment
    if (@intFromPtr(base) % @alignOf(T) != 0) {
        return error.InvalidAlignment;
    }
    const num_elements = byte_len / @sizeOf(T);

    switch (T) {
        u8 => {
            if (force_u8 or js_val.isUint8Array() or js_val.isUint8ClampedArray()) {
                return base[0..num_elements];
            }
        },
        i8 => {
            if (js_val.isInt8Array()) {
                const ptr = @as([*]i8, @ptrCast(@alignCast(base)));
                return ptr[0..num_elements];
            }
        },
        u16 => {
            if (js_val.isUint16Array()) {
                const ptr = @as([*]u16, @ptrCast(@alignCast(base)));
                return ptr[0..num_elements];
            }
        },
        i16 => {
            if (js_val.isInt16Array()) {
                const ptr = @as([*]i16, @ptrCast(@alignCast(base)));
                return ptr[0..num_elements];
            }
        },
        u32 => {
            if (js_val.isUint32Array()) {
                const ptr = @as([*]u32, @ptrCast(@alignCast(base)));
                return ptr[0..num_elements];
            }
        },
        i32 => {
            if (js_val.isInt32Array()) {
                const ptr = @as([*]i32, @ptrCast(@alignCast(base)));
                return ptr[0..num_elements];
            }
        },
        u64 => {
            if (js_val.isBigUint64Array()) {
                const ptr = @as([*]u64, @ptrCast(@alignCast(base)));
                return ptr[0..num_elements];
            }
        },
        i64 => {
            if (js_val.isBigInt64Array()) {
                const ptr = @as([*]i64, @ptrCast(@alignCast(base)));
                return ptr[0..num_elements];
            }
        },
        f16 => {
            if (js_val.isFloat16Array()) {
                const ptr = @as([*]f16, @ptrCast(@alignCast(base)));
                return ptr[0..num_elements];
            }
        },
        f32 => {
            if (js_val.isFloat32Array()) {
                const ptr = @as([*]f32, @ptrCast(@alignCast(base)));
                return ptr[0..num_elements];
            }
        },
        f64 => {
            if (js_val.isFloat64Array()) {
                const ptr = @as([*]f64, @ptrCast(@alignCast(base)));
                return ptr[0..num_elements];
            }
        },
        else => {},
    }
    return error.InvalidArgument;
}

// Probing is part of trying to map a JS value to a Zig union. There's
// a lot of ambiguity in this process, in part because some JS values
// can almost always be coerced. For example, anything can be coerced
// into an integer (it just becomes 0), or a float (becomes NaN) or a
// string.
//
// The way we'll do this is that, if there's a direct match, we'll use it
// If there's a potential match, we'll keep looking for a direct match
// and only use the (first) potential match as a fallback.
//
// Finally, I considered adding this probing directly into jsValueToZig
// but I decided doing this separately was better. However, the goal is
// obviously that probing is consistent with jsValueToZig.
fn ProbeResult(comptime T: type) type {
    return union(enum) {
        // The js_value maps directly to T
        value: T,

        // The value is a T. This is almost the same as returning value: T,
        // but the caller still has to get T by calling jsValueToZig.
        // We prefer returning .{.ok => {}}, to avoid reducing duplication
        // with jsValueToZig, but in some cases where probing has a cost
        // AND yields the value anyways, we'll use .{.value = T}.
        ok: void,

        // the js_value is compatible with T (i.e. a int -> float),
        compatible: void,

        // the js_value can be coerced to T (this is a lower precedence
        // than compatible)
        coerce: void,

        // the js_value cannot be turned into T
        invalid: void,
    };
}
fn probeJsValueToZig(self: *const Local, comptime T: type, js_val: js.Value) !ProbeResult(T) {
    switch (@typeInfo(T)) {
        .optional => |o| {
            if (js_val.isNullOrUndefined()) {
                return .{ .value = null };
            }
            return self.probeJsValueToZig(o.child, js_val);
        },
        .float => {
            if (js_val.isNumber() or js_val.isNumberObject()) {
                if (js_val.isInt32() or js_val.isUint32() or js_val.isBigInt() or js_val.isBigIntObject()) {
                    // int => float is a reasonable match
                    return .{ .compatible = {} };
                }
                return .{ .ok = {} };
            }
            // anything can be coerced into a float, it becomes NaN
            return .{ .coerce = {} };
        },
        .int => {
            if (js_val.isNumber() or js_val.isNumberObject()) {
                if (js_val.isInt32() or js_val.isUint32() or js_val.isBigInt() or js_val.isBigIntObject()) {
                    return .{ .ok = {} };
                }
                // float => int is kind of reasonable, I guess
                return .{ .compatible = {} };
            }
            // anything can be coerced into a int, it becomes 0
            return .{ .coerce = {} };
        },
        .bool => {
            if (js_val.isBoolean() or js_val.isBooleanObject()) {
                return .{ .ok = {} };
            }
            // anything can be coerced into a boolean, it will become
            // true or false based on..some complex rules I don't know.
            return .{ .coerce = {} };
        },
        .pointer => |ptr| switch (ptr.size) {
            .one => {
                if (!js_val.isObject()) {
                    return .{ .invalid = {} };
                }
                if (bridge.JsApiLookup.has(ptr.child.JsApi)) {
                    // There's a bit of overhead in doing this, so instead
                    // of having a version of TaggedOpaque which
                    // returns a boolean or an optional, we rely on the
                    // main implementation and just handle the error.
                    const attempt = TaggedOpaque.fromJS(*ptr.child, self.isolate.handle, @ptrCast(js_val.handle));
                    if (attempt) |value| {
                        return .{ .value = value };
                    } else |_| {
                        return .{ .invalid = {} };
                    }
                }
                // probably an error, but not for us to deal with
                return .{ .invalid = {} };
            },
            .slice => {
                if (js_val.isTypedArray() and ptr.child != u8) {
                    switch (ptr.child) {
                        i8 => if (js_val.isInt8Array()) {
                            return .{ .ok = {} };
                        },
                        u16 => if (js_val.isUint16Array()) {
                            return .{ .ok = {} };
                        },
                        i16 => if (js_val.isInt16Array()) {
                            return .{ .ok = {} };
                        },
                        u32 => if (js_val.isUint32Array()) {
                            return .{ .ok = {} };
                        },
                        i32 => if (js_val.isInt32Array()) {
                            return .{ .ok = {} };
                        },
                        u64 => if (js_val.isBigUint64Array()) {
                            return .{ .ok = {} };
                        },
                        i64 => if (js_val.isBigInt64Array()) {
                            return .{ .ok = {} };
                        },
                        f16 => if (js_val.isFloat16Array()) {
                            return .{ .ok = {} };
                        },
                        f32 => if (js_val.isFloat32Array()) {
                            return .{ .ok = {} };
                        },
                        f64 => if (js_val.isFloat64Array()) {
                            return .{ .ok = {} };
                        },
                        else => {},
                    }
                    return .{ .invalid = {} };
                }

                if (ptr.child == u8) {
                    if (v8.v8__Value__IsString(js_val.handle)) {
                        return .{ .ok = {} };
                    }
                    // anything can be coerced into a string
                    return .{ .coerce = {} };
                }

                if (!js_val.isArray()) {
                    // A WebIDL sequence also takes any iterable object, and
                    // union conversion picks it over a record, which js.Object
                    // stands for in unions like Headers' init (a URLSearchParams
                    // or a FormData there is a sequence of pairs). An interface
                    // variant is declared, and so probed, before the sequence.
                    return if (try isIterable(js_val)) .{ .ok = {} } else .{ .invalid = {} };
                }

                // This can get tricky.
                const js_arr = js_val.toArray();

                if (js_arr.len() == 0) {
                    // not so tricky in this case.
                    return .{ .value = &.{} };
                }

                // We settle for just probing the first value. Ok, actually
                // not tricky in this case either.
                const first_val = try js_arr.get(0);
                switch (try self.probeJsValueToZig(ptr.child, first_val)) {
                    .value, .ok => return .{ .ok = {} },
                    .compatible => return .{ .compatible = {} },
                    .coerce => return .{ .coerce = {} },
                    .invalid => return .{ .invalid = {} },
                }
            },
            else => {},
        },
        .array => |arr| {
            // Retrieve fixed-size array as slice then probe
            const slice_type = []arr.child;
            switch (try self.probeJsValueToZig(slice_type, js_val)) {
                .value => |slice_value| {
                    if (slice_value.len == arr.len) {
                        return .{ .value = @as(*T, @ptrCast(slice_value.ptr)).* };
                    }
                    return .{ .invalid = {} };
                },
                .ok => {
                    // Exact length match, we could allow smaller arrays as .compatible, but we would not be able to communicate how many were written
                    if (js_val.isArray()) {
                        const js_arr = js_val.toArray();
                        if (js_arr.len() == arr.len) {
                            return .{ .ok = {} };
                        }
                    } else if (arr.child == u8) {
                        if (js_val.isString()) |js_str| {
                            if (js_str.lenUtf8(self.isolate) == arr.len) {
                                return .{ .ok = {} };
                            }
                        }
                    }
                    return .{ .invalid = {} };
                },
                .compatible => return .{ .compatible = {} },
                .coerce => return .{ .coerce = {} },
                .invalid => return .{ .invalid = {} },
            }
        },
        .@"struct" => {
            // Handle string.String and string.Global specially
            if (T == string.String or T == string.Global) {
                if (v8.v8__Value__IsString(js_val.handle)) {
                    return .{ .ok = {} };
                }
                // Anything can be coerced to a string
                return .{ .coerce = {} };
            }

            // We don't want to duplicate the code for this, so we call
            // the actual conversion function.
            const value = (try self.jsValueToStruct(T, js_val)) orelse {
                return .{ .invalid = {} };
            };
            return .{ .value = value };
        },
        else => {},
    }

    return .{ .invalid = {} };
}

fn jsIntToZig(comptime T: type, js_value: js.Value) !T {
    const n = @typeInfo(T).int;
    switch (n.signedness) {
        .signed => switch (n.bits) {
            8 => return jsSignedIntToZig(i8, -128, 127, try js_value.toI32()),
            16 => return jsSignedIntToZig(i16, -32_768, 32_767, try js_value.toI32()),
            32 => return jsSignedIntToZig(i32, -2_147_483_648, 2_147_483_647, try js_value.toI32()),
            64 => {
                if (js_value.isBigInt()) {
                    const v = js_value.toBigInt();
                    return v.getInt64();
                }
                return jsInt64ToZig(i64, try js_value.toF64());
            },
            else => {},
        },
        .unsigned => switch (n.bits) {
            8 => return jsUnsignedIntToZig(u8, 255, try js_value.toU32()),
            16 => return jsUnsignedIntToZig(u16, 65_535, try js_value.toU32()),
            32 => {
                if (js_value.isBigInt()) {
                    const v = js_value.toBigInt();
                    const large = v.getUint64();
                    if (large <= 4_294_967_295) {
                        return @intCast(large);
                    }
                    return error.InvalidArgument;
                }
                return jsUnsignedIntToZig(u32, 4_294_967_295, try js_value.toU32());
            },
            64 => {
                if (js_value.isBigInt()) {
                    const v = js_value.toBigInt();
                    return v.getUint64();
                }
                return jsInt64ToZig(u64, try js_value.toF64());
            },
            else => {},
        },
    }
    @compileError("Only i8, i16, i32, i64, u8, u16, u32 and u64 are supported");
}

fn jsSignedIntToZig(comptime T: type, comptime min: comptime_int, max: comptime_int, maybe: i32) !T {
    if (maybe >= min and maybe <= max) {
        return @intCast(maybe);
    }
    return error.InvalidArgument;
}

fn jsUnsignedIntToZig(comptime T: type, max: comptime_int, maybe: u32) !T {
    if (maybe <= max) {
        return @intCast(maybe);
    }
    return error.InvalidArgument;
}

// A JS number can't carry a full 64-bit integer, it needs to be represented as
// a f64 with fractions rounded towards zero.
fn jsInt64ToZig(comptime T: type, number: f64) !T {
    if (!std.math.isFinite(number)) {
        return error.InvalidArgument;
    }
    const truncated = @trunc(number);
    const min: f64 = if (@typeInfo(T).int.signedness == .signed) -std.math.maxInt(i54) else 0;
    if (truncated < min or truncated > std.math.maxInt(i54)) {
        return error.InvalidArgument;
    }
    return @intFromFloat(truncated);
}

// Every WebApi type has a class_id as T.JsApi.Meta.class_id. We use this to create
// a JSValue class of the correct type. However, given a Node, we don't want
// to create a Node class, we want to create a class of the most specific type.
// In other words, given a Node{._type = .{.document .{}}}, we want to create
// a Document, not a Node.
// This function recursively walks the _type union field (if there is one) to
// get the most specific class_id possible.
const Resolved = struct {
    class_id: u16,
    tagged: TaggedOpaque,
    finalizer: ?Finalizer,

    const Finalizer = struct {
        // Finalizer.ptr_id is the most specific value in a chain that defines an acquireRef
        ptr_id: usize,
        acquire_ref: *const fn (ptr_id: usize) void,
        release_ref: *const fn (handle: ?*const v8.WeakCallbackInfo) callconv(.c) void,
        release_ref_from_zig: *const fn (ptr_id: usize, group: *PageGroup) void,
    };
};
// Walks value's _type chain down to the most specific type (see Resolved) and
// returns that instance's JS object, creating it on first use. The identity
// lookup happens at the first level whose key is the chain root's (see
// keyIsChainRoot), so a hit usually skips the walk and never builds a
// Resolved. `global` is the empty identity slot once that lookup missed.
fn wrapMostSpecific(self: *const Local, js_obj_handle: ?*const v8.Object, value: anytype, global: ?*v8.Global) !*const v8.Object {
    const T = bridge.Struct(@TypeOf(value));
    const slot: ?*v8.Global = if (comptime keyIsChainRoot(T)) global orelse switch (try self.lookupIdentity(value)) {
        .found => |handle| return handle,
        .empty => |g| g,
    } else global;

    if (!@hasField(T, "_type")) {
        return self.wrapLeaf(js_obj_handle, T, value, slot);
    }

    // A bare-tag _type means the subtypes are chain members, not payloads
    // (e.g. CData); the type maps the tag to the member's type.
    if (comptime @typeInfo(@TypeOf(value._type)) == .@"enum" and @hasDecl(T, "Subtype")) {
        switch (value._type) {
            inline else => |tag| {
                const S = T.Subtype(tag);
                if (S == T) {
                    // A tag can map to the type itself (e.g. Media.generic);
                    // the value is already the most specific type.
                    return self.wrapLeaf(js_obj_handle, T, value, slot);
                }
                comptime {
                    @setEvalBranchQuota(1_000_000);
                    if (keyIsChainRoot(T) and Factory.chainOffsetOf(S, T) != Factory.chainOffsetOf(T, T)) {
                        @compileError(@typeName(T) ++ " -> " ++ @typeName(S) ++ ": identity key differs from the chain root's");
                    }
                }
                return self.wrapMostSpecific(js_obj_handle, value.subtype(S), slot);
            },
        }
    }

    if (comptime @typeInfo(@TypeOf(value._type)) != .@"union") {
        return self.wrapLeaf(js_obj_handle, T, value, slot);
    }

    const U = @typeInfo(@TypeOf(value._type)).@"union";
    inline for (U.field_names, U.field_types) |field_name, field_type| {
        if (value._type == @field(U.tag_type.?, field_name)) {
            const child = switch (@typeInfo(field_type)) {
                .pointer => @field(value._type, field_name),
                .@"struct" => &@field(value._type, field_name),
                .void => {
                    // Unusual case, but the Event (and maybe others) can be
                    // returned as-is. In that case, it has a dummy void type.
                    return self.wrapLeaf(js_obj_handle, T, value, slot);
                },
                else => @compileError(@typeName(field_type) ++ " has an unsupported _type field"),
            };
            comptime {
                @setEvalBranchQuota(1_000_000);
                const S = bridge.Struct(@TypeOf(child));
                if (keyIsChainRoot(T) and Factory.chainOffsetOf(S, T) != Factory.chainOffsetOf(T, T)) {
                    @compileError(@typeName(T) ++ " -> " ++ @typeName(S) ++ ": identity key differs from the chain root's");
                }
            }
            return self.wrapMostSpecific(js_obj_handle, child, slot);
        }
    }
    unreachable;
}

fn wrapLeaf(self: *const Local, js_obj_handle: ?*const v8.Object, comptime T: type, value: *T, global: ?*v8.Global) !*const v8.Object {
    if (comptime lp.IS_DEBUG) {
        assertChainContiguity(T, value);
    }
    // null when T keeps a subtype that embeds it (e.g. EventTarget.generic).
    const slot = global orelse switch (try self.lookupIdentity(value)) {
        .found => |handle| return handle,
        .empty => |g| g,
    };
    if (comptime lp.IS_DEBUG) {
        // A slot found higher up the chain must be this instance's.
        std.debug.assert(self.ctx.identity.identity_map.getPtr(js.Identity.keyOf(value)) == slot);
    }
    const resolved = resolveT(T, value);
    const store_tagged = comptime !@hasDecl(T.JsApi.Meta, "empty_with_no_proto");
    const handle = try self.wrapNew(js_obj_handle, &resolved, slot, store_tagged);
    if (comptime Factory.inPrototypeChain(T, Node)) {
        const node_offset = comptime Factory.chainOffsetOf(T, Node);
        DomGc.wrapped(self, @ptrFromInt(js.Identity.keyOf(value) + node_offset));
    }
    if (comptime bridge.isCrossOrigin(T.JsApi)) {
        var out: v8.MaybeBool = undefined;
        v8.v8__Object__SetPrototype(handle, self.handle, @ptrCast(self.isolate.initNull()), &out);
    }
    return handle;
}

// `js_obj_handle` is the constructor's `this`, null otherwise.
fn wrapNoIdentity(self: *const Local, js_obj_handle: ?*const v8.Object, comptime T: type, value: @FieldType(js.NoIdentity(T), "ptr")) !*const v8.Object {
    if (comptime @hasDecl(T.JsApi.Meta, "empty_with_no_proto")) {
        // Nothing to link to: just an instance of the class.
        if (js_obj_handle) |handle| {
            return handle;
        }
        const template = v8.v8__FunctionTemplate__InstanceTemplate(self.ctx.templates[T.JsApi.Meta.class_id]).?;
        return v8.v8__ObjectTemplate__NewInstance(template, self.handle).?;
    }
    comptime {
        if (@hasField(T, "_type") or findFinalizerType(T) != null) {
            @compileError(@typeName(T) ++ ": js.NoIdentity needs a most specific type without a finalizer");
        }
    }
    if (comptime lp.IS_DEBUG) {
        assertChainContiguity(T, value);
        const identity = self.ctx.identity;
        const key = js.Identity.keyOf(value);
        std.debug.assert(identity.identity_map.contains(key) == false);
        const gop = try identity.no_identity.getOrPut(identity.allocator, key);
        std.debug.assert(gop.found_existing == false or @hasDecl(T.JsApi.Meta, "shared_instance"));
    }
    const resolved = resolveT(T, value);
    const store_tagged = comptime !@hasDecl(T.JsApi.Meta, "empty_with_no_proto");
    return self.wrapNew(js_obj_handle, &resolved, null, store_tagged);
}

const IdentityLookup = union(enum) {
    // We've seen this instance before: its JS object.
    found: *const v8.Object,
    // First time: the new identity slot for wrapNew to fill.
    empty: *v8.Global,
};

fn lookupIdentity(self: *const Local, value: anytype) !IdentityLookup {
    const gop = try self.ctx.addIdentity(js.Identity.keyOf(value));
    if (gop.found_existing) {
        return .{ .found = @ptrCast(v8.v8__Global__Get(gop.value_ptr, self.isolate.handle)) };
    }
    if (comptime lp.IS_DEBUG) {
        // It already went to JS as a js.NoIdentity, this would be a second object.
        std.debug.assert(self.ctx.identity.no_identity.contains(js.Identity.keyOf(value)) == false);
    }
    return .{ .empty = gop.value_ptr };
}

// Whether Identity.keyOf gives the chain root for T, whatever the most specific
// type turns out to be. It doesn't when a direct subtype holds T by value as
// its `_proto` (Node embeds EventTarget): T then sits inside that subtype.
fn keyIsChainRoot(comptime T: type) bool {
    comptime {
        if (!@hasField(T, "_type")) {
            return true;
        }
        const Tag = @FieldType(T, "_type");
        if (@typeInfo(Tag) == .@"enum" and @hasDecl(T, "Subtype")) {
            for (std.enums.values(Tag)) |tag| {
                if (embedsProto(T.Subtype(tag), T)) return false;
            }
            return true;
        }
        if (@typeInfo(Tag) == .@"union") {
            for (@typeInfo(Tag).@"union".field_types) |FT| {
                const S = switch (@typeInfo(FT)) {
                    .pointer => |ptr| ptr.child,
                    .@"struct" => FT,
                    else => continue,
                };
                if (embedsProto(S, T)) return false;
            }
        }
        return true;
    }
}

fn embedsProto(comptime S: type, comptime T: type) bool {
    return S != T and @hasField(S, "_proto") and @FieldType(S, "_proto") == T;
}

// The first time an instance goes to JS. Kept out of line: wrapLeaf is
// instantiated once per concrete type.
// `identity_slot` is null for a js.NoIdentity, which has no identity slot.
noinline fn wrapNew(self: *const Local, js_obj_handle: ?*const v8.Object, resolved: *const Resolved, identity_slot: ?*v8.Global, store_tagged: bool) !*const v8.Object {
    const ctx = self.ctx;
    const identity_key = resolved.tagged.base;
    const isolate = self.isolate;

    // Sometimes we're creating a new Object, like when
    // we're returning a value from a function. In those cases
    // we have to get the object template, and we can get an object
    // by calling initInstance its InstanceTemplate.
    // Sometimes though we already have the Object to bind to
    // for example, when we're executing a constructor, v8 has
    // already created the "this" object.
    const js_obj = js.Object{
        .local = self,
        .handle = js_obj_handle orelse blk: {
            const function_template_handle = ctx.templates[resolved.class_id];
            const object_template_handle = v8.v8__FunctionTemplate__InstanceTemplate(function_template_handle).?;
            break :blk v8.v8__ObjectTemplate__NewInstance(object_template_handle, self.handle).?;
        },
    };

    if (store_tagged) {
        // The TAO tells us the Zig instance and its type, so that
        // we can map back from JS. See TaggedOpaque for details.
        try resolved.tagged.store(js_obj.handle, ctx.identity_arena);
    } else {
        // If the struct is empty, we don't need to do all
        // the TOA stuff and setting the internal data.
        // When we try to map this from JS->Zig, in
        // TaggedOpaque, we'll also know there that
        // the type is empty and can create an empty instance.
    }

    const global = identity_slot orelse return js_obj.handle;

    // dont' use js_obj.persist(), because we don't want to track this in
    // context.global_objects, we want to track it in context.identity_map.
    v8.v8__Global__New(isolate.handle, js_obj.handle, global);
    if (resolved.finalizer) |finalizer| {
        const finalizer_ptr_id = finalizer.ptr_id;

        const group = ctx.page.group;
        const finalizer_gop = try group.finalizer_callbacks.getOrPut(group.arena, finalizer_ptr_id);
        if (finalizer_gop.found_existing == false) {
            // This is the first context (and very likely only one) to
            // see this Zig instance. We need to create the FinalizerCallback
            // so that we can cleanup on PageGroup teardown if v8 doesn't finalize.
            errdefer _ = group.finalizer_callbacks.remove(finalizer_ptr_id);
            finalizer.acquire_ref(finalizer_ptr_id);
            finalizer_gop.value_ptr.* = createFinalizerCallback(identity_key, finalizer_ptr_id, finalizer.release_ref_from_zig);
        }
        const fc = finalizer_gop.value_ptr;
        const browser = group.session.browser;
        const identity_finalizer = try browser.fc_identity_pool.create(browser.allocator);
        identity_finalizer.* = .{
            .browser = browser,
            .group = group,
            .identity = ctx.identity,
            .finalizer_ptr_id = finalizer_ptr_id,
            .identity_key = identity_key,
            .next = fc.identities,
        };
        fc.identities = identity_finalizer;
        fc.identity_count += 1;

        v8.v8__Global__SetWeakFinalizer(global, identity_finalizer, finalizer.release_ref, v8.kParameter);
    }
    return js_obj.handle;
}

fn resolveT(comptime T: type, value: *T) Resolved {
    const Meta = T.JsApi.Meta;
    return .{
        .class_id = if (@hasDecl(Meta, "wrap_as")) Meta.wrap_as.Meta.class_id else Meta.class_id,
        .tagged = .init(T, value),
        .finalizer = blk: {
            const FT = (comptime findFinalizerType(T)) orelse break :blk null;
            const getFinalizerPtr = comptime finalizerPtrGetter(T, FT);
            const finalizer_ptr = getFinalizerPtr(value);

            const Wrap = struct {
                fn acquireRef(ptr_id: usize) void {
                    FT.acquireRef(@ptrFromInt(ptr_id));
                }

                fn releaseRef(handle: ?*const v8.WeakCallbackInfo) callconv(.c) void {
                    const ptr = v8.v8__WeakCallbackInfo__GetParameter(handle.?).?;
                    const identity_finalizer: *FinalizerCallback.Identity = @ptrCast(@alignCast(ptr));

                    // The Identity lives in browser.fc_identity_pool, which outlives
                    // the page and the session, so freeing ourselves is always safe.
                    // `browser` is the only field we may touch unconditionally.
                    defer identity_finalizer.browser.fc_identity_pool.destroy(identity_finalizer);

                    // If done, the owning scope (page / isolated world) was already
                    // torn down: its identity.deinit() reset our Global and the FC
                    // was already released. The group, identity_map and finalizer_ptr_id
                    // are all stale (the memory may even be reused by a later Session),
                    // so we must not dereference them — just free ourselves (defer).
                    if (identity_finalizer.done) {
                        return;
                    }

                    const group = identity_finalizer.group;
                    const identity_key = identity_finalizer.identity_key;

                    // Clean up the identity map entry: the object is being collected,
                    // so our Global to it is dead.
                    identity_finalizer.identity.remove(identity_key);

                    const finalizer_ptr_id = identity_finalizer.finalizer_ptr_id;
                    const fc = group.finalizer_callbacks.getPtr(finalizer_ptr_id) orelse return;

                    {
                        // Unlink this identity from the FC's intrusive list
                        var prev: ?*FinalizerCallback.Identity = null;
                        var node = fc.identities;
                        while (node) |n| {
                            if (n == identity_finalizer) {
                                if (prev) |p| {
                                    p.next = n.next;
                                } else {
                                    fc.identities = n.next;
                                }
                                fc.identity_count -= 1;
                                break;
                            }
                            prev = n;
                            node = n.next;
                        } else {
                            if (comptime lp.IS_DEBUG) {
                                std.debug.assert(false);
                            }
                        }
                    }

                    if (fc.identity_count == 0) {
                        // Last identity - clean up the FC.
                        // Remove from map before releaseRef to prevent address reuse issues.
                        _ = group.finalizer_callbacks.remove(finalizer_ptr_id);
                        FT.releaseRef(@ptrFromInt(finalizer_ptr_id), group);
                    }
                }

                fn releaseRefFromZig(ptr_id: usize, group: *PageGroup) void {
                    FT.releaseRef(@ptrFromInt(ptr_id), group);
                }
            };
            break :blk .{
                .ptr_id = @intFromPtr(finalizer_ptr),
                .acquire_ref = Wrap.acquireRef,
                .release_ref = Wrap.releaseRef,
                .release_ref_from_zig = Wrap.releaseRefFromZig,
            };
        },
    };
}

// Debug-only check!
// Walk the full chain at wrap time; protoOf's Debug assert verifies each
// hop's _proto (or _proto_canary) against the layout arithmetic.
fn assertChainContiguity(comptime T: type, value: *T) void {
    if (comptime reflect.Proto(T) != null) {
        assertChainContiguity(reflect.Proto(T).?, Factory.protoOf(value));
    }
}

// Start at the "resolved" type (the most specific) and work our way up the
// prototype chain looking for the type that defines acquireRef
fn findFinalizerType(comptime T: type) ?type {
    const S = bridge.Struct(T);
    if (@hasDecl(S, "acquireRef")) {
        return S;
    }
    return findFinalizerType(reflect.Proto(S) orelse return null);
}

// Generate a function that follows the _proto pointer chain to get to the finalizer type
fn finalizerPtrGetter(comptime T: type, comptime FT: type) *const fn (*T) *FT {
    const S = bridge.Struct(T);
    if (S == FT) {
        return struct {
            fn get(v: *T) *FT {
                return v;
            }
        }.get;
    }
    if (reflect.Proto(S)) |P| {
        const childGetter = comptime finalizerPtrGetter(P, FT);
        return struct {
            fn get(v: *T) *FT {
                return childGetter(Factory.protoOf(v));
            }
        }.get;
    }
    @compileError("Cannot find path from " ++ @typeName(T) ++ " to " ++ @typeName(FT));
}

pub fn stackTrace(self: *const Local) !?[]const u8 {
    const isolate = self.isolate.handle;
    const stack_handle = v8.v8__StackTrace__CurrentStackTrace__STATIC(isolate, 30) orelse return null;
    var buf = std.Io.Writer.Allocating.init(self.call_arena);
    try js.writeStackTrace(isolate, stack_handle, &buf.writer);
    return buf.written();
}

// We sometimes need to reject with a specific TypeError message. We can't
// attach an anything to `error.TypeError`, but we can use a pseudo-global.
// When caller catches the error.TypeError, it'll look into env.error_message
// for the message.
pub fn typeError(self: *const Local, message: []const u8) error{TypeError} {
    return self.ctx.typeError(message);
}

// == Promise Helpers ==
pub fn rejectPromise(self: *const Local, err: js.PromiseResolver.RejectError) js.Promise {
    var resolver = js.PromiseResolver.init(self);
    resolver.rejectError("Local.rejectPromise", err);
    return resolver.promise();
}

pub fn resolvePromise(self: *const Local, value: anytype) !js.Promise {
    var resolver = js.PromiseResolver.init(self);
    resolver.resolve("Local.resolvePromise", value);
    return resolver.promise();
}

pub fn createPromiseResolver(self: *const Local) js.PromiseResolver {
    return js.PromiseResolver.init(self);
}

// == Misc ==
pub fn parseJSON(self: *const Local, json: []const u8) !js.Value {
    const string_handle = try self.isolate.initStringHandle(json);
    const value_handle = v8.v8__JSON__Parse(self.handle, string_handle) orelse return error.JsException;
    return .{
        .local = self,
        .handle = value_handle,
    };
}

pub fn newException(self: *const Local, ex: anytype) js.Exception {
    const js_val = self.zigValueToJs(ex, .{}) catch {
        return .{ .local = self, .handle = self.isolate.createError("internal error") };
    };

    return .{
        .local = self,
        .handle = js_val.handle,
    };
}

// Convert a Global (or optional Global) to a Local (or optional Local).
// Meant to be used from either frame.js.toLocal, where the context must have an
// non-null local (orelse panic), or from a LocalScope
pub fn toLocal(self: *const Local, global: anytype) ToLocalReturnType(@TypeOf(global)) {
    const T = @TypeOf(global);
    if (@typeInfo(T) == .optional) {
        const unwrapped = global orelse return null;
        return unwrapped.local(self);
    }
    return global.local(self);
}

pub fn ToLocalReturnType(comptime T: type) type {
    if (@typeInfo(T) == .optional) {
        const GlobalType = @typeInfo(T).optional.child;
        const struct_info = @typeInfo(GlobalType).@"struct";
        inline for (struct_info.decl_names) |decl_name| {
            if (std.mem.eql(u8, decl_name, "local")) {
                const Fn = @TypeOf(@field(GlobalType, "local"));
                const fn_info = @typeInfo(Fn).@"fn";
                return ?fn_info.return_type.?;
            }
        }
        @compileError("Type does not have local method");
    } else {
        const struct_info = @typeInfo(T).@"struct";
        inline for (struct_info.decl_names) |decl_name| {
            if (std.mem.eql(u8, decl_name, "local")) {
                const Fn = @TypeOf(@field(T, "local"));
                const fn_info = @typeInfo(Fn).@"fn";
                return fn_info.return_type.?;
            }
        }
        @compileError("Type does not have local method");
    }
}

pub fn debugContextId(self: *const Local) i32 {
    return v8.v8__Context__DebugContextId(self.handle);
}

fn createFinalizerCallback(
    // Key in identity map (see Identity.keyOf)
    identity_key: usize,

    // The most specific value where finalizers are defined
    // What actually gets acquired / released / deinit
    finalizer_ptr_id: usize,
    release_ref: *const fn (ptr_id: usize, group: *PageGroup) void,
) FinalizerCallback {
    return .{
        .release_ref = release_ref,
        .identity_key = identity_key,
        .finalizer_ptr_id = finalizer_ptr_id,
    };
}

// Encapsulates a Local and a HandleScope. When we're going from V8->Zig
// we easily get both a Local and a HandleScope via Caller.init.
// But when we're going from Zig -> V8, things are more complicated.

// 1 - In some cases, we're going from Zig -> V8, but the origin is actually V8,
// so it's really V8 -> Zig -> V8. For example, when element.click() is called,
// V8 will call the Element.click method, which could then call back into V8 for
// a click handler.
//
// 2 - In other cases, it's always initiated from Zig, e.g. window.setTimeout or
// window.onload.
//
// 3 - Yet in other cases, it might could be either. Event dispatching can both be
// initiated from Zig and from V8.
//
// When JS execution is Zig initiated (or if we aren't sure whether it's Zig
// initiated or not), we need to create a Local.Scope:
//
//   var ls: js.Local.Scope = udnefined;
//   frame.js.localScope(&ls);
//   defer ls.deinit();
//   // can use ls.local as needed.
//
// Note: Zig code that is 100% guaranteed to be v8-initiated can get a local via:
//   frame.js.local.?
pub const Scope = struct {
    local: Local,
    handle_scope: js.HandleScope,
    page_scope: log.PageScope,

    pub fn deinit(self: *Scope) void {
        self.page_scope.exit();
        v8.v8__Context__Exit(self.local.handle);
        self.handle_scope.deinit();
    }

    pub fn toLocal(self: *Scope, global: anytype) ToLocalReturnType(@TypeOf(global)) {
        return self.local.toLocal(global);
    }
};
