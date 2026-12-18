// Copyright (C) 2023-2026 Lightpanda (Selecy SAS)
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

const http = @import("../../../network/http.zig");
const CorsGate = @import("../../../network/CorsGate.zig");

const js = @import("../../js/js.zig");
const PageGroup = @import("../../PageGroup.zig");
const referrer = @import("../../referrer.zig");

const URL = @import("../URL.zig");
const AbortSignal = @import("../AbortSignal.zig");
const ReadableStream = @import("../streams/ReadableStream.zig");

const Headers = @import("Headers.zig");
const body_init = @import("body_init.zig");
const body_consume = @import("body_consume.zig");
const TextDecoderStream = @import("../encoding/TextDecoderStream.zig");

const Execution = js.Execution;
const BodyInit = body_init.BodyInit;

const Request = @This();

_rc: lp.RC = .{},
_url: [:0]const u8,
_method: http.Method,
// Set when the method isn't normalized: Fetch only uppercases DELETE, GET,
// HEAD, OPTIONS, POST and PUT, so "patch" stays "patch".
_method_name: ?[]const u8 = null,
_headers: ?*Headers,
_body: ?[]const u8,
_body_stream: ?*ReadableStream = null, // drained into `_body` by clone() and fetch()
_body_view: ?*ReadableStream = null, // lazily-created, exposed via the `body` getter
_arena: *lp.Arena,
_cache: Cache,
_credentials: Credentials,
_redirect: Redirect,
_mode: Mode,
// The signal this Request follows
_signal: ?*AbortSignal,
// created on first access. Fetch always gives every Request its own signal
_signal_view: ?*AbortSignal = null,
_referrer: ReferrerValue,
_referrer_policy: ?referrer.Policy,
_body_used: bool = false,

pub const Input = union(enum) {
    request: *Request,
    url: [:0]const u8,
};

pub const InitOpts = struct {
    body: ?BodyInit = null,
    cache: ?Cache = null,
    credentials: ?Credentials = null,
    headers: ?Headers.InitOpts = null,
    method: ?[]const u8 = null,
    mode: ?Mode = null,
    priority: ?[]const u8 = null,
    redirect: ?Redirect = null,
    referrer: ?[]const u8 = null,
    referrerPolicy: ?[]const u8 = null,
    signal: ?*AbortSignal = null,
};

const ReferrerValue = union(enum) {
    client,
    none,
    url: [:0]const u8,
};

const Priority = enum { high, low, auto };

const Redirect = enum {
    follow,
    manual,
    @"error",
    pub const js_enum_from_string = true;
};

const Credentials = enum {
    omit,
    include,
    @"same-origin",
    pub const js_enum_from_string = true;
};

const Cache = enum {
    default,
    @"no-store",
    reload,
    @"no-cache",
    @"force-cache",
    @"only-if-cached",
    pub const js_enum_from_string = true;
};

const Mode = enum {
    cors,
    @"no-cors",
    @"same-origin",
    navigate,
    pub const js_enum_from_string = true;
};

pub fn init(input: Input, opts_: ?InitOpts, exec: *const Execution) !*Request {
    const arena = try exec.getPinnedArena(.medium, "Request");
    errdefer arena.release();

    const url = switch (input) {
        .url => |u| try URL.resolve(arena.allocator(), exec.base(), u, .{ .encoding = exec.charset.* }),
        .request => |r| try arena.dupeSentinel(u8, r._url, 0),
    };

    const opts = opts_ orelse InitOpts{};
    if (opts.priority) |p| {
        if (std.meta.stringToEnum(Priority, p) == null) {
            return error.InvalidArgument;
        }
    }

    const method: http.Method, const method_name: ?[]const u8 = if (opts.method) |m| blk: {
        const parsed = try parseMethod(m);
        break :blk .{ parsed, if (isNormalizedMethod(parsed)) null else try arena.dupe(u8, m) };
    } else switch (input) {
        .url => .{ .GET, null },
        .request => |r| .{ r._method, if (r._method_name) |n| try arena.dupe(u8, n) else null },
    };

    // Absent init members inherit from the input Request.
    const mode: Mode = if (opts.mode) |m| blk: {
        if (m == .navigate) {
            return error.TypeError;
        }
        break :blk m;
    } else switch (input) {
        .url => .cors,
        .request => |r| if (r._mode == .navigate and opts_ != null) .@"same-origin" else r._mode,
    };
    // https://fetch.spec.whatwg.org/#dom-request
    if (mode == .@"no-cors" and !CorsGate.isSafelistedMethod(method)) {
        return switch (method) {
            inline else => |m| exec.js.typeError("'" ++ @tagName(m) ++ "' is unsupported in no-cors mode"),
        };
    }
    const cache: Cache = opts.cache orelse switch (input) {
        .url => .default,
        .request => |r| r._cache,
    };
    const credentials: Credentials = opts.credentials orelse switch (input) {
        .url => .@"same-origin",
        .request => |r| r._credentials,
    };
    const redirect: Redirect = opts.redirect orelse switch (input) {
        .url => .follow,
        .request => |r| r._redirect,
    };

    const guard = headerGuard(mode);
    var headers = if (opts.headers) |headers_init|
        try Headers.initGuarded(headers_init, guard, exec)
    else switch (input) {
        .url => null,
        .request => |r| if (r._headers) |h| try Headers.initGuarded(.{ .obj = h }, guard, exec) else null,
    };

    var body_stream: ?*ReadableStream = null;
    const body = if (opts.body) |b| blk: {
        if (b == .stream) {
            // Drained on first use, not here: the stream may not be closed yet.
            body_stream = b.stream;
            break :blk null;
        }
        const extracted = try b.extract(arena.allocator());
        // Per Fetch §6.5 step 11, the default Content-Type only applies if
        // the user has not already set one via the headers init dict.
        if (extracted.content_type) |ct| {
            const hs = headers orelse try Headers.initGuarded(null, guard, exec);
            if (try hs.has("content-type", exec) == false) {
                try hs.append("content-type", ct, exec);
            }
            headers = hs;
        }
        break :blk extracted.bytes;
    } else switch (input) {
        .url => null,
        .request => |r| blk: {
            body_stream = r._body_stream;
            // Dupe: the source Request owns its body bytes and may be finalized
            // before this one.
            break :blk if (r._body) |b| try arena.dupe(u8, b) else null;
        },
    };

    if ((body != null or body_stream != null) and (method == .GET or method == .HEAD)) {
        return exec.js.typeError("Request with GET/HEAD method cannot have body");
    }

    const signal = if (opts.signal) |s|
        s
    else switch (input) {
        .url => null,
        .request => |r| r._signal,
    };

    const referrer_value: ReferrerValue = if (opts.referrer) |r| blk: {
        if (r.len == 0) break :blk .none;
        if (std.mem.eql(u8, r, "about:client")) break :blk .client;
        const resolved = try URL.resolve(arena.allocator(), exec.base(), r, .{ .encoding = exec.charset.* });
        if (!exec.isSameOrigin(resolved)) break :blk .client;
        break :blk .{ .url = resolved };
    } else if (opts_ != null) .client else switch (input) {
        .url => .client,
        .request => |r| switch (r._referrer) {
            .url => |u| .{ .url = try arena.dupeSentinel(u8, u, 0) },
            else => r._referrer,
        },
    };

    // Per spec, an unrecognized policy string is ignored
    // referrer.parse already returns null for that case.
    const referrer_policy: ?referrer.Policy = if (opts.referrerPolicy) |rp|
        referrer.parse(rp)
    else if (opts_ != null) null else switch (input) {
        .url => null,
        .request => |r| r._referrer_policy,
    };

    const self = try arena.create(Request);
    self.* = .{
        ._url = url,
        ._arena = arena,
        ._method = method,
        ._method_name = method_name,
        ._headers = headers,
        ._cache = cache,
        ._credentials = credentials,
        ._redirect = redirect,
        ._mode = mode,
        ._body = body,
        ._body_stream = body_stream,
        ._signal = signal,
        ._referrer = referrer_value,
        ._referrer_policy = referrer_policy,
    };
    arena.report();
    return self;
}

pub fn deinit(self: *Request, _: *PageGroup) void {
    self._arena.release();
}

pub fn releaseRef(self: *Request, group: *PageGroup) void {
    self._rc.release(self, group);
}

pub fn acquireRef(self: *Request) void {
    self._rc.acquire();
}

fn parseMethod(method: []const u8) !http.Method {
    const method_lookup = std.StaticStringMapWithEql(http.Method, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
        .{ "get", .GET },
        .{ "post", .POST },
        .{ "delete", .DELETE },
        .{ "put", .PUT },
        .{ "patch", .PATCH },
        .{ "head", .HEAD },
        .{ "options", .OPTIONS },
        .{ "propfind", .PROPFIND },
    });
    return method_lookup.get(method) orelse return error.TypeError;
}

fn isNormalizedMethod(method: http.Method) bool {
    return switch (method) {
        .GET, .POST, .DELETE, .PUT, .HEAD, .OPTIONS => true,
        .PATCH, .PROPFIND => false,
    };
}

pub fn getUrl(self: *const Request) []const u8 {
    return self._url;
}

pub fn getMethod(self: *const Request) []const u8 {
    return self._method_name orelse @tagName(self._method);
}

fn getCache(self: *const Request) []const u8 {
    return @tagName(self._cache);
}

fn getCredentials(self: *const Request) []const u8 {
    return @tagName(self._credentials);
}

fn getRedirect(self: *const Request) []const u8 {
    return @tagName(self._redirect);
}

pub fn getMode(self: *const Request) []const u8 {
    return @tagName(self._mode);
}

fn getSignal(self: *Request, exec: *const Execution) !*AbortSignal {
    if (self._signal_view) |view| {
        return view;
    }
    const view = if (self._signal) |source|
        try AbortSignal.createAny(&.{source}, exec)
    else
        try AbortSignal.init(exec);
    self._signal_view = view;
    return view;
}

fn getHeaders(self: *Request, exec: *const Execution) !*Headers {
    if (self._headers) |headers| {
        return headers;
    }

    const headers = try Headers.initGuarded(null, headerGuard(self._mode), exec);
    self._headers = headers;
    return headers;
}

fn headerGuard(mode: Mode) Headers.Guard {
    return if (mode == .@"no-cors") .request_no_cors else .request;
}

fn getBodyUsed(self: *const Request) bool {
    if (self._body == null and self._body_stream == null) {
        return false;
    }
    return self._body_used;
}

pub fn bodyBytes(self: *Request, comptime chunks: ReadableStream.BodyChunks) !?[]const u8 {
    if (self._body) |body| {
        return body;
    } else if (self._body_stream) |stream| {
        self._body = try stream.collectBodyBytes(self._arena.allocator(), chunks);
        self._body_stream = null;
        // `body` keeps returning the original stream once it's drained.
        if (self._body_view == null) {
            self._body_view = stream;
        }
        return self._body;
    } else return null;
}

// A TypeError if the body is disturbed or its exposed `body` stream is locked.
fn checkUnusable(self: *const Request, local: *const js.Local) !void {
    if (self._body_used) {
        return local.typeError("Body has already been read");
    }
    const stream = self._body_view orelse return;
    if (stream._disturbed or stream.getLocked()) {
        return local.typeError("Body is disturbed or locked");
    }
}

// A consumed body's stream stays locked and disturbed.
fn lockStream(stream: *ReadableStream, exec: *const Execution) !void {
    _ = try stream.getReader(exec);
    stream._disturbed = true;
}

// Marks a byte body consumed and returns it. A stream body is read by consumeAs.
fn consume(self: *Request, exec: *const Execution) ![]const u8 {
    const body = self._body orelse return "";
    try self.checkUnusable(exec.js.local.?);
    self._body_used = true;
    if (self._body_view) |stream| {
        try lockStream(stream, exec);
    }
    return body;
}

// https://fetch.spec.whatwg.org/#dom-body-body
pub fn getBody(self: *Request, exec: *const Execution) !?*ReadableStream {
    // If we already have a body, we just return that.
    if (self._body_view) |stream| {
        return stream;
    }

    // If our body is a stream, we should just return it.
    if (self._body_stream) |stream| {
        self._body_view = stream;
        if (self._body_used) {
            try lockStream(stream, exec);
        }

        return stream;
    }

    // This creates a new ReadableStream for the other types of body.
    // Not a stream (handled above), so `chunks` doesn't apply.
    const body = try self.bodyBytes(.uint8array) orelse return null;
    const stream = blk: {
        if (body.len == 0) {
            const stream = try ReadableStream.init(null, null, exec);
            try stream._controller.close();
            break :blk stream;
        }
        break :blk try ReadableStream.initWithData(body, exec);
    };
    self._body_view = stream;
    if (self._body_used) {
        try lockStream(stream, exec);
    }
    return stream;
}

// Returns a ReadableStream that decodes the body as UTF-8.
fn textStream(self: *Request, exec: *const Execution) !*ReadableStream {
    const local = exec.js.local.?;
    try self.checkUnusable(local);

    const byte_stream = try self.getBody(exec) orelse {
        const stream = try ReadableStream.init(null, null, exec);
        try stream._controller.close();
        return stream;
    };
    self._body_used = true;

    const decoder = try TextDecoderStream.init(null, null, exec);
    return byte_stream.pipeThrough(.{ .readable = decoder.getReadable(), .writable = decoder.getWritable() }, exec);
}

pub fn blob(self: *Request, exec: *const Execution) !js.Promise {
    return self.consumeAs(.blob, exec);
}

pub fn text(self: *Request, exec: *const Execution) !js.Promise {
    return self.consumeAs(.text, exec);
}

pub fn json(self: *Request, exec: *const Execution) !js.Promise {
    return self.consumeAs(.json, exec);
}

pub fn arrayBuffer(self: *Request, exec: *const Execution) !js.Promise {
    return self.consumeAs(.array_buffer, exec);
}

pub fn bytes(self: *Request, exec: *const Execution) !js.Promise {
    return self.consumeAs(.bytes, exec);
}

pub fn formData(self: *Request, exec: *const Execution) !js.Promise {
    // Per Fetch, a null body acts as an empty byte sequence.
    return self.consumeAs(.form_data, exec);
}

// A stream body is read as it arrives, like Response does. Other bodies are
// packaged right away.
fn consumeAs(self: *Request, kind: body_consume.Package, exec: *const Execution) !js.Promise {
    const local = exec.js.local.?;
    // only blob() and formData() look at it
    const content_type = switch (kind) {
        .blob, .form_data => try (try self.getHeaders(exec)).get("content-type", exec),
        else => null,
    };

    if (self._body_stream) |stream| {
        // `body` is this stream from now on, so a lock the page took counts
        self._body_view = stream;
        try self.checkUnusable(local);
        // drained by clone() or fetch() of a Request that shares it
        if (stream._collected) {
            return local.typeError("Body has already been read");
        }
        const promise = try body_consume.StreamConsumer.start(stream, kind, content_type, exec);
        self._body_used = true;
        return promise;
    }

    const body = try self.consume(exec);
    var resolver = local.createPromiseResolver();
    try body_consume.package(kind, body, content_type, resolver, exec);
    return resolver.promise();
}

pub fn clone(self: *Request, exec: *const Execution) !*Request {
    // No stream tee: a stream body is drained so each copy owns its bytes.
    // Lenient, since a tee wouldn't read the chunks.
    const body = self.bodyBytes(.lenient) catch |err| switch (err) {
        error.TypeError => return exec.js.local.?.typeError("Failed to read ReadableStream body"),
        else => return err,
    };
    const arena = try exec.getPinnedArena(if (body) |b| b.len else 512, "Request.clone");
    errdefer arena.release();

    const request = try arena.create(Request);
    request.* = .{
        ._url = try arena.dupeSentinel(u8, self._url, 0),
        ._arena = arena,
        ._method = self._method,
        ._method_name = if (self._method_name) |n| try arena.dupe(u8, n) else null,
        ._headers = if (self._headers) |h| try Headers.initGuarded(.{ .obj = h }, h._guard, exec) else null,
        ._cache = self._cache,
        ._credentials = self._credentials,
        ._redirect = self._redirect,
        ._mode = self._mode,
        ._body = if (body) |b| try arena.dupe(u8, b) else null,
        ._signal = self._signal,
        ._referrer = switch (self._referrer) {
            .url => |u| .{ .url = try arena.dupeSentinel(u8, u, 0) },
            else => self._referrer,
        },
        ._referrer_policy = self._referrer_policy,
    };
    arena.report();
    return request;
}

fn getReferrer(self: *Request) []const u8 {
    return switch (self._referrer) {
        .client => "about:client",
        .none => "",
        .url => |url| url,
    };
}

fn getReferrerPolicy(self: *Request) []const u8 {
    const policy = self._referrer_policy orelse return "";
    return switch (policy) {
        .no_referrer => "no-referrer",
        .no_referrer_when_downgrade => "no-referrer-when-downgrade",
        .origin => "origin",
        .origin_when_cross_origin => "origin-when-cross-origin",
        .same_origin => "same-origin",
        .strict_origin => "strict-origin",
        .strict_origin_when_cross_origin => "strict-origin-when-cross-origin",
        .unsafe_url => "unsafe-url",
    };
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Request);

    pub const Meta = struct {
        pub const name = "Request";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(Request.init, .{});
    pub const url = bridge.accessor(Request.getUrl, null, .{});
    pub const method = bridge.accessor(Request.getMethod, null, .{});
    pub const headers = bridge.accessor(Request.getHeaders, null, .{});
    pub const cache = bridge.accessor(Request.getCache, null, .{});
    pub const credentials = bridge.accessor(Request.getCredentials, null, .{});
    pub const redirect = bridge.accessor(Request.getRedirect, null, .{});
    pub const mode = bridge.accessor(Request.getMode, null, .{});
    pub const signal = bridge.accessor(Request.getSignal, null, .{});
    pub const bodyUsed = bridge.accessor(Request.getBodyUsed, null, .{});
    pub const body = bridge.accessor(Request.getBody, null, .{});
    pub const blob = bridge.function(Request.blob, .{});
    pub const text = bridge.function(Request.text, .{});
    pub const json = bridge.function(Request.json, .{});
    pub const arrayBuffer = bridge.function(Request.arrayBuffer, .{});
    pub const bytes = bridge.function(Request.bytes, .{});
    pub const formData = bridge.function(Request.formData, .{});
    pub const textStream = bridge.function(Request.textStream, .{});
    pub const clone = bridge.function(Request.clone, .{});
    pub const referrer = bridge.accessor(Request.getReferrer, null, .{});
    pub const referrerPolicy = bridge.accessor(Request.getReferrerPolicy, null, .{});
};

const testing = @import("../../../testing.zig");
test "WebApi: Request" {
    try testing.htmlRunner("net/request.html", .{});
}
