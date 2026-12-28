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

const http = @import("../../../network/http.zig");
const HttpClient = @import("../../../network/HttpClient.zig");

const URL = @import("../../URL.zig");
const js = @import("../../js/js.zig");
const Mime = @import("../../Mime.zig");
const PageGroup = @import("../../PageGroup.zig");
const Frame = @import("../../Frame.zig");
const html5ever = @import("../../parser/html5ever.zig");

const Blob = @import("../Blob.zig");
const Node = @import("../Node.zig");
const Event = @import("../Event.zig");
const EventTarget = @import("../EventTarget.zig");

const Headers = @import("Headers.zig");
const body_init = @import("body_init.zig");
const XMLHttpRequestEventTarget = @import("XMLHttpRequestEventTarget.zig");
const XMLHttpRequestUpload = @import("XMLHttpRequestUpload.zig");

const log = lp.log;
const Execution = js.Execution;
const BodyInit = body_init.BodyInit;
const Transfer = HttpClient.Transfer;

const XMLHttpRequest = @This();

pub const Proto = XMLHttpRequestEventTarget;
_rc: lp.RC = .{},
_exec: js.ExecutionHandle,
_proto: *XMLHttpRequestEventTarget,
_upload: ?*XMLHttpRequestUpload = null,
_arena: *lp.Arena,
_http_transfer: ?*Transfer = null,

// number of inflight requests, we can have multiple, e.g. xhr calling its own
// send from the onload callback
_active_requests: u8 = 0,
// Keeps our JS object alive while a request is inflight. The identity map only
// holds it weakly: without this, a GC could collect a request the page doesn't
// reference, and its events would reach a new JS object, without the
// properties the page had set on it.
_strong_ref: ?*js.GlobalSlot = null,
_send_flag: bool = false,
// Bumped by every send(), so a send() that ran JS can tell whether a handler
// called open() and send() again: _ready_state and _send_flag alone look the
// same as if nothing had happened.
_send_id: u32 = 0,
// The spec's upload listener flag with its upload complete flag unset: send()
// had a body and upload listeners, and the upload hasn't finished yet.
_upload_pending: bool = false,

_url: [:0]const u8 = "",
_method: http.Method = .GET,
_request_headers: *Headers,
_request_body: ?[]const u8 = null,

_async: bool = true,

_response: ?Response = null,
// Taken from the transfer, so it lives outside _arena; see reportResponseData.
_response_data: HttpClient.Body = .empty,
_response_data_reported: usize = 0,
_response_status: u16 = 0,
_response_status_text: ?[]const u8 = null,
_response_url: [:0]const u8 = "",
_override_mime: ?Mime = null,
_response_mime: ?Mime = null,
_override_mime_raw: ?[]const u8 = null,
_response_mime_raw: ?[]const u8 = null,
_response_xml: ?*Node.Document = null,
// responseText decoded from a non-UTF-8 charset, once the body is complete.
// Lives with _response_data and is reported with it.
_response_text: ?HttpClient.Body = null,
_response_headers: std.ArrayList(http.Header) = .empty,
_response_type: ResponseType = .default,

_ready_state: ReadyState = .unsent,
_with_credentials: bool = false,
_timeout: u32 = 0,

const ReadyState = enum(u8) {
    unsent = 0,
    opened = 1,
    headers_received = 2,
    loading = 3,
    done = 4,
};

const Response = union(enum) {
    text: []const u8,
    json: js.Value.Global,
    document: *Node.Document,
    arraybuffer: js.ArrayBuffer,
    blob: *Blob,
};

const ResponseType = enum {
    default, // behaves like `text`, but its string representation is ""
    text,
    json,
    document,
    arraybuffer,
    blob,

    pub fn toString(self: ResponseType) []const u8 {
        return switch (self) {
            .default => "",
            else => @tagName(self),
        };
    }
};

pub fn init(exec: *const Execution) !*XMLHttpRequest {
    const arena = try exec.getPinnedArena("XMLHttpRequest");
    errdefer arena.release();
    const self = try exec._factory.xhrEventTarget(arena.allocator(), XMLHttpRequest{
        ._exec = exec.handle(),
        ._arena = arena,
        ._proto = undefined,
        ._request_headers = try Headers.initGuarded(null, .request, exec),
    });
    return self;
}

fn clearResponse(self: *XMLHttpRequest, group: *PageGroup) void {
    if (self._response) |res| {
        switch (res) {
            .blob => |b| b.releaseRef(group),
            .json => |js_val| js_val.release(),
            else => {},
        }
        self._response = null;
    }
}

// Sets the response to a network error: no status, headers or body.
fn resetResponse(self: *XMLHttpRequest, group: *PageGroup) void {
    self.clearResponse(group);
    self._response_xml = null;
    self.freeResponseData();
    self._response_status = 0;
    self._response_status_text = null;
    self._response_url = "";
    self._response_mime = null;
    self._response_mime_raw = null;
    self._response_headers.clearRetainingCapacity();
}

pub fn deinit(self: *XMLHttpRequest, group: *PageGroup) void {
    if (self._http_transfer) |resp| {
        resp.cancel();
        self._http_transfer = null;
    }

    self.clearResponse(group);
    self.freeResponseData();

    if (self._upload) |upload| {
        group.removeTarget(upload.asEventTarget());
    }
    group.removeTarget(self.asEventTarget());
    self._arena.release();
}

fn releaseSelfRef(self: *XMLHttpRequest) void {
    if (self._active_requests == 0) {
        return;
    }
    self._active_requests -= 1;
    if (self._active_requests == 0) {
        self._arena.report();
        self.reportResponseData();
        if (self._strong_ref) |strong_ref| {
            self._strong_ref = null;
            strong_ref.release();
        }
    }
    self.releaseRef(self._exec.pageGroup());
}

// Like _arena.report(), for the body we hold outside the arena.
fn reportResponseData(self: *XMLHttpRequest) void {
    const account = self._arena.account orelse return;
    var cap = self._response_data.capacity();
    if (self._response_text) |*text| {
        cap += text.capacity();
    }
    account.pending += @as(i64, @intCast(cap)) - @as(i64, @intCast(self._response_data_reported));
    self._response_data_reported = cap;
}

fn freeResponseData(self: *XMLHttpRequest) void {
    if (self._arena.account) |account| {
        // used to inform v8 how much memory would be freed if it GCd
        account.pending -= @intCast(self._response_data_reported);
    }
    self._response_data_reported = 0;
    self._response_data.deinit();
    if (self._response_text) |*text| {
        text.deinit();
        self._response_text = null;
    }
}

pub fn releaseRef(self: *XMLHttpRequest, group: *PageGroup) void {
    self._rc.release(self, group);
}

pub fn acquireRef(self: *XMLHttpRequest) void {
    self._rc.acquire();
}

pub fn asEventTarget(self: *XMLHttpRequest) *EventTarget {
    return self._proto._proto;
}

fn setWithCredentials(self: *XMLHttpRequest, value: bool) !void {
    if (self._ready_state != .unsent and self._ready_state != .opened) {
        return error.InvalidStateError;
    }
    self._with_credentials = value;
}

pub fn setTimeout(self: *XMLHttpRequest, value: u32, exec: *const Execution) !void {
    // https://xhr.spec.whatwg.org/#the-timeout-attribute
    if (!self._async and exec.js.global == .frame) {
        return error.InvalidAccessError;
    }

    self._timeout = value;
}

// TODO: this takes an optional 3 more parameters
// TODO: url should be a union, as it can be multiple things
pub fn open(self: *XMLHttpRequest, method_: []const u8, url: [:0]const u8, async_: ?bool) !void {
    // https://xhr.spec.whatwg.org/#the-open()-method step 1: if the document
    // of the request's global isn't fully active, throw an InvalidStateError.
    const exec = self._exec.get() orelse return error.InvalidStateError;
    // Abort any in-progress request, _send_flag unset as this should not fire
    // any events.
    self._send_flag = false;
    self._upload_pending = false;
    if (self._http_transfer) |transfer| {
        self._http_transfer = null;
        transfer.cancel();
    }

    // Reset internal state. _override_mime intentionally survives open()
    // per https://xhr.spec.whatwg.org/#the-overridemimetype()-method.
    self.resetResponse(exec.page.group);
    self._request_body = null;
    self._async = async_ orelse true;

    // https://xhr.spec.whatwg.org/#the-timeout-attribute
    // Throw if the request is sync OR if it is already sent.
    if (self._timeout != 0 and !self._async) {
        return error.InvalidAccessError;
    }

    self._method = try parseMethod(method_);
    self._url = try URL.resolve(self._arena.allocator(), exec.base(), url, .{ .encoding = exec.charset.* });
    try self.stateChanged(.opened, exec);
}

fn setRequestHeader(self: *XMLHttpRequest, name: []const u8, value: []const u8, exec: *const Execution) !void {
    if (self._ready_state != .opened) {
        return error.InvalidStateError;
    }

    if (isByteString(name) == false or isByteString(value) == false) {
        // A code point above U+00FF is a TypeError, ...
        return error.TypeError;
    }
    return self._request_headers.append(name, value, exec) catch |err| switch (err) {
        error.TypeError => {
            // ... but a valid "string" is a SyntaxError if it isn't a valid
            // header name or value
            return error.SyntaxError;
        },
        else => err,
    };
}

fn isByteString(s: []const u8) bool {
    var it = std.unicode.Utf8View.initUnchecked(s).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp > 0xFF) {
            return false;
        }
    }
    return true;
}

// https://xhr.spec.whatwg.org/#the-overridemimetype()-method
fn overrideMimeType(self: *XMLHttpRequest, mime: []const u8) !void {
    if (self._ready_state == .loading or self._ready_state == .done) {
        return error.InvalidStateError;
    }
    if (Mime.parse(mime)) |parsed| {
        self._override_mime = parsed;
        self._override_mime_raw = try self._arena.dupe(u8, std.mem.trim(u8, mime, &std.ascii.whitespace));
    } else |_| {
        // An unparseable override is application/octet-stream.
        self._override_mime = .octet_stream;
        self._override_mime_raw = "application/octet-stream";
    }
}

// After a loadstart handler ran: whether it ended the send() `send_id`
// started, by abort(), or by open() (and maybe another send()).
fn sendIsOver(self: *const XMLHttpRequest, send_id: u32) bool {
    return self._send_id != send_id or self._ready_state != .opened or !self._send_flag;
}

pub fn send(self: *XMLHttpRequest, body_: ?BodyInit, exec_: *const Execution) !void {
    if (comptime lp.IS_DEBUG) {
        log.debug(.http, "XMLHttpRequest.send", .{ .url = self._url });
    }
    // As in Chrome, nothing is fetched for a document that is gone, whatever
    // the state of the request.
    const exec = self._exec.get() orelse return error.NetworkError;
    if (self._ready_state != .opened or self._send_flag) {
        return error.InvalidStateError;
    }

    if (!self._async and exec_.js.global == .frame and
        (self._timeout != 0 or self._response_type != .default))
    {
        return error.InvalidAccessError;
    }

    if (body_) |b| {
        if (self._method != .GET and self._method != .HEAD) {
            const extracted = try b.extract(self._arena.allocator());
            self._request_body = extracted.bytes;
            // Per XHR §4.7.6 "send()" step 4, the default Content-Type only
            // applies if the author hasn't already set one via
            // setRequestHeader.
            if (extracted.content_type) |ct| {
                if (try self._request_headers.has("content-type", exec_) == false) {
                    try self._request_headers.append("content-type", ct, exec_);
                }
            }
        }
    }

    self._send_flag = true;
    self._send_id +%= 1;
    const send_id = self._send_id;

    // https://xhr.spec.whatwg.org/#the-send()-method steps 11.4-11.6: an
    // async request fires loadstart from send() itself, then the upload's
    // loadstart, before anything is fetched.
    self._upload_pending = self._async and self._request_body != null and self.hasUploadListeners();
    if (self._async) {
        // A loadstart handler can abort() or open() again, and after open()
        // it can send() again: that send() made the request, this one is
        // over. Carrying on would fire the next loadstart for a request
        // that's gone, or start a second transfer and overwrite
        // _http_transfer, leaving the first one out of abort()'s reach.
        self._proto.dispatch(.load_start, .{}, exec) catch |err| {
            if (self._send_id == send_id) {
                self._send_flag = false;
            }
            return err;
        };
        if (self.sendIsOver(send_id)) {
            return;
        }
        if (self._upload_pending) {
            const total = self._request_body.?.len;
            self._upload.?._proto.dispatch(.load_start, .{ .total = total, .length_computable = total != 0 }, exec) catch |err| {
                if (self._send_id == send_id) {
                    self._send_flag = false;
                }
                return err;
            };
            if (self.sendIsOver(send_id)) {
                return;
            }
        }
    }

    if (self._strong_ref == null) {
        errdefer self._send_flag = false;
        const js_obj = try exec_.js.local.?.zigValueToJs(self, .{});
        self._strong_ref = try js.newTrackedSlot(exec_.js, js_obj.handle);
    }
    self.acquireRef();
    self._active_requests += 1;

    const transfer = exec.newRequest(.{
        .ctx = self,
        .url = self._url,
        .method = self._method,
        .body = self._request_body,
        .credentials_mode = if (self._with_credentials) .include else .same_origin,
        .request_mode = .cors,
        .origin = exec.origin(),
        .resource_type = .xhr,
        .timeout_ms = self._timeout,
        .header_callback = httpHeaderDoneCallback,
        .done_callback = httpDoneCallback,
        .error_callback = httpErrorCallback,
        .shutdown_callback = httpShutdownCallback,
        .body_outlives_request = true,
    }) catch |err| {
        self.releaseSelfRef();
        self._send_flag = false;
        return err;
    };

    {
        errdefer {
            transfer.deinit();
            self.releaseSelfRef();
            self._send_flag = false;
        }
        try self._request_headers.populateRequestHeaders(transfer);

        if (transfer.req.credentialsAllowed()) {
            try exec.headersForRequest(transfer, .{});
        }
    }

    if (comptime lp.IS_DEBUG) {
        log.debug(.http, "request start", .{ .method = self._method, .url = self._url, .source = "xhr" });
    }

    if (self._async) {
        // Held for abort() / open() / deinit; the error, shutdown and done
        // callbacks clear it.
        self._http_transfer = transfer;

        transfer.submit() catch |err| {
            // don't releaseSelfRef, submit() has taken ownership and will call
            // our error callback
            self._send_flag = false;
            return err;
        };
        return;
    }

    const allow_wildcard = !transfer.req.credentialsAllowed();

    var resp = transfer.submitSync(.{ .copy_headers = true }) catch |err| {
        log.debug(.http, "sync request failed", .{
            .source = "xhr",
            .url = self._url,
            .err = err,
        });
        self._ready_state = .done;
        self._send_flag = false;
        self.releaseSelfRef();
        return error.NetworkError;
    };
    defer resp.deinit();
    defer self.releaseSelfRef();

    self._response_status = resp.status;
    if (resp.status_text.get()) |st| {
        self._response_status_text = try self._arena.dupe(u8, st);
    }
    self._response_url = self._url;

    for (resp.headers) |hdr| {
        if (std.mem.eql(u8, hdr.name, "content-type")) {
            try self.applyContentType(hdr.value);
            break;
        }
    }
    try self.applyResponseHeaders(resp.headers, resp.cross_origin, allow_wildcard);

    self.freeResponseData();
    self._response_data = resp.body;
    resp.body = .empty;

    var ls: js.Local.Scope = undefined;
    exec.js.localScope(&ls);
    defer ls.deinit();

    try self.stateChanged(.done, exec);
    const loaded = self._response_data.len();
    try self._proto.dispatch(.load, .{ .total = loaded, .loaded = loaded, .length_computable = true }, exec);
    try self._proto.dispatch(.load_end, .{ .total = loaded, .loaded = loaded, .length_computable = true }, exec);

    log.info(.http, "request complete", .{
        .source = "xhr",
        .url = self._url,
        .status = self._response_status,
        .len = self._response_data.len(),
    });
}

// https://xhr.spec.whatwg.org/#the-upload-attribute
// The XMLHttpRequestUpload object is created lazily and cached: scripts expect
// the same instance on every access so their event listeners stick.
fn getUpload(self: *XMLHttpRequest) !*XMLHttpRequestUpload {
    if (self._upload) |upload| {
        return upload;
    }
    const upload = try self._exec.pageGroup().factory.xhrEventTarget(
        self._arena.allocator(),
        XMLHttpRequestUpload{ ._proto = undefined, ._xhr = self },
    );
    self._upload = upload;
    return upload;
}

// https://xhr.spec.whatwg.org/#upload-listener-flag
fn hasUploadListeners(self: *XMLHttpRequest) bool {
    const upload = self._upload orelse return false;
    const exec = self._exec.get() orelse return false;
    const target = upload.asEventTarget();
    inline for (.{ "loadstart", "progress", "abort", "error", "load", "timeout", "loadend" }) |typ| {
        if (exec.hasDirectListeners(target, typ)) {
            return true;
        }
    }
    return false;
}

fn getReadyState(self: *const XMLHttpRequest) u32 {
    return @backingInt(self._ready_state);
}

// Headers are sorted by name, so all values for `name` are contiguous.
fn getResponseHeader(self: *const XMLHttpRequest, name: []const u8, exec: *const Execution) !?[]const u8 {
    const items = self._response_headers.items;
    const start = for (items, 0..) |hdr, i| {
        if (std.ascii.eqlIgnoreCase(name, hdr.name)) {
            break i;
        }
    } else return null;

    var end = start + 1;
    while (end < items.len and std.mem.eql(u8, items[end].name, items[start].name)) {
        end += 1;
    }
    if (end - start == 1) {
        return items[start].value;
    }

    var buf: std.Io.Writer.Allocating = .init(exec.local_arena);
    for (items[start..end], 0..) |hdr, i| {
        if (i > 0) {
            try buf.writer.writeAll(", ");
        }
        try buf.writer.writeAll(hdr.value);
    }
    return buf.written();
}

// Should return sorted and combined. They are already sorted, so combining
// is easy.
fn getAllResponseHeaders(self: *const XMLHttpRequest, exec: *const Execution) ![]const u8 {
    if (self._ready_state != .done) {
        // MDN says this should return null, but it seems to return an empty string
        // in every browser. Specs are too hard for a dumbo like me to understand.
        return "";
    }

    var buf: std.Io.Writer.Allocating = .init(exec.local_arena);
    for (self._response_headers.items, 0..) |hdr, i| {
        if (i > 0 and std.mem.eql(u8, hdr.name, self._response_headers.items[i - 1].name)) {
            try buf.writer.print(", {s}", .{hdr.value});
            continue;
        }
        if (i > 0) {
            try buf.writer.writeAll("\r\n");
        }
        try buf.writer.print("{s}: {s}", .{ hdr.name, hdr.value });
    }
    if (self._response_headers.items.len > 0) {
        try buf.writer.writeAll("\r\n");
    }
    return buf.written();
}

fn getResponseType(self: *const XMLHttpRequest) ResponseType {
    return self._response_type;
}

fn setResponseType(self: *XMLHttpRequest, value: []const u8, exec: *const Execution) !void {
    const rt: ResponseType = if (value.len == 0)
        .default
    else
        std.meta.stringToEnum(ResponseType, value) orelse return;

    if (rt == .document and exec.js.global != .frame) {
        // Workers have no DOM: "document" is ignored, not an error.
        return;
    }

    if (self._ready_state == .loading or self._ready_state == .done) {
        return error.InvalidStateError;
    }

    if (!self._async and exec.js.global == .frame) {
        return error.InvalidAccessError;
    }

    if (value.len == 0) {
        self._response_type = .default;
        return;
    }

    if (rt != .default) {
        self._response_type = rt;
    }
}

// https://xhr.spec.whatwg.org/#text-response
fn getResponseText(self: *XMLHttpRequest, exec: *const Execution) ![]const u8 {
    if (self._response_text) |*text| {
        return text.items();
    }

    const data = self._response_data.items();
    const encoding = self.finalEncoding() orelse html5ever.EncodingInfo.utf8();

    // A BOM wins over the charset. UTF-8 is handed to V8 as it is, minus the
    // BOM: V8 replaces invalid bytes.
    const utf8 = if (Mime.bomCharset(data)) |bom| std.mem.eql(u8, bom, "UTF-8") else encoding.isUtf8();
    if (utf8) {
        return body_init.stripUtf8Bom(data);
    }

    // V8 copies the string, so it only has to outlive this call.
    const text = try html5ever.decodeToUtf8(exec.local_arena, encoding.handle.?, data);
    if (self._ready_state != .done) {
        // more bytes may arrive, decoded again on the next read
        return text;
    }
    self._response_text = try .dupe(exec.session.browser.allocator, text);
    self.reportResponseData();
    return text;
}

// https://xhr.spec.whatwg.org/#document-response: the body is decoded with
// the final charset, else the encoding an HTML <meta> in the first 1024 bytes
// or the XML declaration names, else UTF-8. A BOM wins over all of them.
//
// Two choices differ from the spec, and match what a navigation does (see
// Frame.frameDone):
// - Bytes invalid in the encoding become U+FFFD, for XML too. The spec feeds
//   the bytes to the XML parser, where an encoding error returns null.
// - The XML document's characterSet is the encoding used. The spec only
//   computes a charset for HTML, so an XML document would report UTF-8.
fn documentText(self: *const XMLHttpRequest, exec: *const Execution, xml: bool) !struct { text: []const u8, charset: []const u8 } {
    const data = self._response_data.items();
    const final_encoding = self.finalEncoding();
    var encoding = final_encoding orelse
        html5ever.EncodingInfo.forLabel(if (xml) Mime.xmlDeclarationEncoding(data) else Mime.scanMetaCharset(data[0..@min(data.len, 1024)])) orelse
        html5ever.EncodingInfo.utf8();
    if (final_encoding == null and !xml and encoding.isUtf16()) {
        // A <meta> naming UTF-16 means UTF-8.
        encoding = html5ever.EncodingInfo.utf8();
    }
    return .{
        .text = try html5ever.validUtf8(exec.local_arena, encoding, data),
        .charset = Mime.bomCharset(data) orelse encoding.name(),
    };
}

// https://xhr.spec.whatwg.org/#final-charset
fn finalEncoding(self: *const XMLHttpRequest) ?html5ever.EncodingInfo {
    // The override's charset wins, but an override without one keeps the
    // response's charset.
    if (self._override_mime) |*m| {
        if (m.explicitCharset()) |charset| return .forLabel(charset);
    }
    const mime: *const Mime = if (self._response_mime) |*m| m else return null;
    return .forLabel(mime.explicitCharset());
}

pub fn getStatus(self: *const XMLHttpRequest) u16 {
    return self._response_status;
}

fn getStatusText(self: *const XMLHttpRequest) []const u8 {
    if (self._response_status_text) |st| {
        return st;
    }
    return std.http.Status.phrase(@fromBackingInt(@intCast(self._response_status))) orelse "";
}

fn getResponseURL(self: *XMLHttpRequest) []const u8 {
    return self._response_url;
}

fn getResponse(self: *XMLHttpRequest, exec: *const Execution) !?Response {
    // https://xhr.spec.whatwg.org/#the-response-attribute
    // default/text can be read while still loading, so we return the
    // current bytes directly instead of caching a value that would go
    // stale as more data arrives.
    if (self._response_type == .default or self._response_type == .text) {
        return .{ .text = try self.getResponseText(exec) };
    }

    if (self._ready_state != .done) {
        return null;
    }

    if (self._response) |res| {
        // was already loaded
        return res;
    }

    const data = self._response_data.items();
    const res: Response = switch (self._response_type) {
        .default, .text => unreachable,
        .json => blk: {
            const local = exec.js.local.?;

            const json_text = body_init.stripUtf8Bom(data);

            var try_catch: js.TryCatch = undefined;
            try_catch.init(local);
            defer try_catch.deinit();
            const value = local.parseJSON(json_text) catch {
                // if we fail to parse, we return null, not an error.
                const null_value = js.Value{ .local = local, .handle = local.isolate.initNull() };
                break :blk .{ .json = try null_value.persist() };
            };
            break :blk .{ .json = try value.persist() };
        },
        .document => blk: {
            // responseType=document is only meaningful in a Frame; workers
            // have no DOM. Drastically different impls -> switch on global.
            switch (exec.js.global) {
                .frame => |frame| {
                    const final: Mime = self._override_mime orelse self._response_mime orelse .{ .content_type = .text_xml };
                    if (final.isXML()) {
                        const text = try self.documentText(exec, true);
                        const document = (try Frame.parse.xmlDocument(frame, text.text)) orelse return null;
                        document.asDocument()._charset = text.charset;
                        break :blk .{ .document = document.asDocument() };
                    }
                    if (!final.isHTML()) {
                        return null;
                    }
                    const text = try self.documentText(exec, false);
                    const document = (try Frame.parse.htmlDocument(frame, text.text, .{})).asDocument();
                    document._charset = text.charset;
                    // the document can outlive this request and its arena
                    document._url = try frame.page_arena.dupeSentinel(u8, self._response_url, 0);
                    break :blk .{ .document = document };
                },
                .worker => return error.NotSupportedInWorker,
            }
        },
        .arraybuffer => .{ .arraybuffer = .{ .values = data } },
        .blob => blk: {
            const content_type = self._override_mime_raw orelse self._response_mime_raw orelse "text/xml";
            const blob = try Blob.initFromContentType(data, content_type, exec);
            blob.acquireRef();
            break :blk .{ .blob = blob };
        },
    };

    self._response = res;
    return res;
}

fn getResponseXML(self: *XMLHttpRequest, exec: *const Execution) !?*Node.Document {
    if (self._ready_state != .done) {
        return null;
    }

    // responseType="document": getResponse already parses + caches it.
    if (self._response_type == .document) {
        const res = (try self.getResponse(exec)) orelse return null;
        return switch (res) {
            .document => |doc| doc,
            else => null,
        };
    }

    if (self._response_type != .default) {
        return null;
    }

    if (self._response_xml) |document| {
        return document;
    }

    // With responseType "", only an XML final MIME type is parsed (an HTML
    // one yields null); absent a Content-Type it defaults to text/xml.
    const final: Mime = self._override_mime orelse self._response_mime orelse .{ .content_type = .text_xml };
    if (!final.isXML()) {
        return null;
    }

    switch (exec.js.global) {
        .frame => |frame| {
            const text = try self.documentText(exec, true);
            const xml_document = (try Frame.parse.xmlDocument(frame, text.text)) orelse return null;
            const document = xml_document.asDocument();
            document._charset = text.charset;
            self._response_xml = document;
            return document;
        },
        .worker => return error.NotSupportedInWorker,
    }
}

fn applyContentType(self: *XMLHttpRequest, content_type: []const u8) !void {
    // Like Chrome, the MIME type comes from the first of comma-joined values.
    const value = std.mem.trim(u8, Mime.firstValue(content_type), &std.ascii.whitespace);
    // An invalid one leaves the response MIME type unset, so it falls back to
    // text/xml; it does not fail the request.
    self._response_mime = Mime.parse(value) catch |err| {
        log.info(.http, "invalid content type", .{
            .content_type = content_type,
            .err = err,
            .url = self._url,
        });
        return;
    };
    self._response_mime_raw = try self._arena.dupe(u8, value);
}

fn applyResponseHeaders(self: *XMLHttpRequest, headers: []const http.Header, cross_origin: bool, allow_wildcard: bool) !void {
    const expose_headers = if (cross_origin) HttpClient.findHeader(headers, "access-control-expose-headers") else null;

    const allocator = self._arena.allocator();
    for (headers) |hdr| {
        if (Headers.isForbiddenResponseHeaderName(hdr.name)) {
            continue;
        }
        if (cross_origin and !Headers.isCorsExposedResponseHeaderName(hdr.name, expose_headers, allow_wildcard)) {
            continue;
        }
        try self._response_headers.append(allocator, .{
            .name = try allocator.dupe(u8, hdr.name),
            .value = try allocator.dupe(u8, hdr.value),
        });
    }

    // Comparison is by uppercased name...so things like _ sort after letters.
    std.mem.sort(http.Header, self._response_headers.items, {}, struct {
        fn lessThan(_: void, a: http.Header, b: http.Header) bool {
            const len = @min(a.name.len, b.name.len);
            for (a.name[0..len], b.name[0..len]) |ca, cb| {
                const ua = std.ascii.toUpper(ca);
                const ub = std.ascii.toUpper(cb);
                if (ua != ub) {
                    return ua < ub;
                }
            }
            return a.name.len < b.name.len;
        }
    }.lessThan);
}

fn httpHeaderDoneCallback(transfer: *Transfer) !Transfer.HeaderResult {
    const self: *XMLHttpRequest = @ptrCast(@alignCast(transfer.req.ctx));

    if (comptime lp.IS_DEBUG) {
        log.debug(.http, "request header", .{
            .source = "xhr",
            .url = self._url,
            .status = transfer.responseStatus(),
        });
    }

    // The transfer belongs to the `Frame` or `Worker`, which an isolated
    // world's request can be left with once that world is gone.
    const exec = self._exec.get() orelse return .abort;

    var ls: js.Local.Scope = undefined;
    exec.js.localScope(&ls);
    defer ls.deinit();

    // https://xhr.spec.whatwg.org/#the-send()-method step 11.8: the request
    // body is handed to the connection whole, so a response means it was
    // sent: the upload is complete, before the response is processed.
    if (self._upload_pending) {
        self._upload_pending = false;
        const sent = self._request_body.?.len;
        const progress: XMLHttpRequestEventTarget.Progress = .{ .loaded = sent, .total = sent, .length_computable = sent != 0 };
        const upload = self._upload.?._proto;
        try upload.dispatch(.progress, progress, exec);
        try upload.dispatch(.load, progress, exec);
        try upload.dispatch(.load_end, progress, exec);
        if (transfer.isAborted()) {
            // An upload handler called abort() or open().
            return .proceed;
        }
    }

    if (transfer.contentType()) |ct| {
        try self.applyContentType(ct);
    }

    try self.applyResponseHeaders(transfer.responseHeaders(), transfer._cors_cross_origin, !transfer.req.credentialsAllowed());

    self._response_status = transfer.responseStatus().?;
    exec.page.status.noteResponse(.xhr, transfer);
    if (transfer.statusText()) |st| {
        self._response_status_text = try self._arena.dupe(u8, st);
    }
    self._response_url = try self._arena.dupeSentinel(u8, transfer.req.url, 0);

    try self.stateChanged(.headers_received, exec);
    if (transfer.isAborted()) {
        // A readystatechange handler called abort() or open().
        return .proceed;
    }
    try self.stateChanged(.loading, exec);

    return .proceed;
}

fn httpDoneCallback(transfer: *Transfer) !void {
    const self: *XMLHttpRequest = @ptrCast(@alignCast(transfer.req.ctx));

    const exec = self._exec.get() orelse {
        self._http_transfer = null;
        self.releaseSelfRef();
        return;
    };

    self.freeResponseData();
    self._response_data = transfer.takeBody();
    if (self._response_data.len() > 0) {
        try self._proto.dispatch(.progress, .{
            .total = transfer.getContentLength() orelse 0,
            .loaded = self._response_data.len(),
        }, exec);

        if (transfer.isAborted()) {
            // The progress handler called abort()/open() or tore the page
            // down. No other callback follows, so the ref is ours to drop.
            if (self._http_transfer == transfer) {
                self._http_transfer = null;
            }
            self.releaseSelfRef();
            return;
        }
    }

    log.info(.http, "request complete", .{
        .source = "xhr",
        .url = self._url,
        .status = self._response_status,
        .len = self._response_data.len(),
    });

    // Not that the request is done, the http/client will free the transfer
    // object. It isn't safe to keep it around.
    self._http_transfer = null;

    try self.stateChanged(.done, exec);
    if (self._ready_state != .done) {
        // A readystatechange handler called abort() or open().
        self.releaseSelfRef();
        return;
    }

    const loaded = self._response_data.len();
    try self._proto.dispatch(.load, .{
        .total = loaded,
        .loaded = loaded,
    }, exec);
    try self._proto.dispatch(.load_end, .{
        .total = loaded,
        .loaded = loaded,
    }, exec);

    self.releaseSelfRef();
}

fn httpErrorCallback(ctx: *anyopaque, err: anyerror) void {
    const self: *XMLHttpRequest = @ptrCast(@alignCast(ctx));
    if (self._response_status == 0) {
        if (self._exec.page()) |page| {
            page.status.noteError(.xhr, err);
        }
    }
    // handleError can execute JS, which could .send() again: clear this now.
    self._http_transfer = null;
    if (self._send_flag) {
        self.handleError(err);
    }
    self.releaseSelfRef();
}

fn httpShutdownCallback(ctx: *anyopaque) void {
    const self: *XMLHttpRequest = @ptrCast(@alignCast(ctx));
    self._http_transfer = null;
    self.releaseSelfRef();
}

// https://xhr.spec.whatwg.org/#the-abort()-method
pub fn abort(self: *XMLHttpRequest) void {
    const in_flight = switch (self._ready_state) {
        .opened => self._send_flag,
        .headers_received, .loading => true,
        .unsent, .done => false,
    };
    // With the send flag unset, the transfer's error callback leaves the
    // events to us.
    self._send_flag = false;
    if (self._http_transfer) |transfer| {
        self._http_transfer = null;
        transfer.cancel();
    }
    if (in_flight) {
        self.handleError(error.TransferCanceled);
    }
    if (self._ready_state == .done) {
        // Without a readystatechange event.
        self._ready_state = .unsent;
        self.resetResponse(self._exec.pageGroup());
    }
}

fn handleError(self: *XMLHttpRequest, err: anyerror) void {
    self._handleError(err) catch |inner| {
        log.debug(.http, "handle error error", .{
            .original = err,
            .err = inner,
        });
    };
}
fn _handleError(self: *XMLHttpRequest, err: anyerror) !void {
    const is_abort = err == error.TransferCanceled;
    const is_timeout = err == error.OperationTimedout;

    // https://xhr.spec.whatwg.org/#request-error-steps
    self._send_flag = false;
    self.resetResponse(self._exec.pageGroup());
    // No events once the request's realm is gone.
    const live = if (self._ready_state != .done) self._exec.get() else null;
    if (live) |exec| {
        try self.stateChanged(.done, exec);
        // https://xhr.spec.whatwg.org/#request-error-steps: an unfinished
        // upload gets the error first.
        if (self._upload_pending) {
            self._upload_pending = false;
            try dispatchError(self._upload.?._proto, is_abort, is_timeout, exec);
        }
        try dispatchError(self._proto, is_abort, is_timeout, exec);
    }

    log.debug(.http, "error", .{
        .url = self._url,
        .err = err,
        .source = "xhr.handleError",
    });
}

fn dispatchError(target: *XMLHttpRequestEventTarget, is_abort: bool, is_timeout: bool, exec: *const Execution) !void {
    if (is_abort) {
        try target.dispatch(.abort, null, exec);
    } else if (is_timeout) {
        try target.dispatch(.timeout, null, exec);
    } else {
        try target.dispatch(.err, null, exec);
    }
    try target.dispatch(.load_end, null, exec);
}

fn stateChanged(self: *XMLHttpRequest, state: ReadyState, exec: *const Execution) !void {
    if (state == self._ready_state) {
        return;
    }

    self._ready_state = state;

    const target = self.asEventTarget();
    if (exec.hasDirectListeners(target, "readystatechange")) {
        const event = try Event.initTrusted(.wrap("readystatechange"), .{}, exec.page);
        try exec.dispatch(target, event, .{ .context = "XHR state change" });
    }
}

fn parseMethod(method: []const u8) !http.Method {
    if (std.ascii.eqlIgnoreCase(method, "get")) return .GET;
    if (std.ascii.eqlIgnoreCase(method, "put")) return .PUT;
    if (std.ascii.eqlIgnoreCase(method, "post")) return .POST;
    if (std.ascii.eqlIgnoreCase(method, "delete")) return .DELETE;
    if (std.ascii.eqlIgnoreCase(method, "head")) return .HEAD;
    if (std.ascii.eqlIgnoreCase(method, "options")) return .OPTIONS;
    if (std.ascii.eqlIgnoreCase(method, "patch")) return .PATCH;
    if (std.ascii.eqlIgnoreCase(method, "propfind")) return .PROPFIND;
    if (std.ascii.eqlIgnoreCase(method, "query")) return .QUERY;
    return error.InvalidMethod;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(XMLHttpRequest);

    pub const Meta = struct {
        pub const name = "XMLHttpRequest";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(XMLHttpRequest.init, .{});
    pub const UNSENT = bridge.property(@backingInt(XMLHttpRequest.ReadyState.unsent), .{ .template = true });
    pub const OPENED = bridge.property(@backingInt(XMLHttpRequest.ReadyState.opened), .{ .template = true });
    pub const HEADERS_RECEIVED = bridge.property(@backingInt(XMLHttpRequest.ReadyState.headers_received), .{ .template = true });
    pub const LOADING = bridge.property(@backingInt(XMLHttpRequest.ReadyState.loading), .{ .template = true });
    pub const DONE = bridge.property(@backingInt(XMLHttpRequest.ReadyState.done), .{ .template = true });

    pub const onreadystatechange = EventTarget.handlerAccessor(XMLHttpRequest, "readystatechange");
    pub const upload = bridge.accessor(XMLHttpRequest.getUpload, null, .{ .cache = .{ .internal = 1 } });
    pub const timeout = bridge.fastAccessor("_timeout", XMLHttpRequest.setTimeout);
    pub const withCredentials = bridge.fastAccessor("_with_credentials", XMLHttpRequest.setWithCredentials);
    pub const open = bridge.function(XMLHttpRequest.open, .{});
    pub const send = bridge.function(XMLHttpRequest.send, .{});
    pub const responseType = bridge.accessor(XMLHttpRequest.getResponseType, XMLHttpRequest.setResponseType, .{});
    pub const status = bridge.accessor(XMLHttpRequest.getStatus, null, .{});
    pub const statusText = bridge.accessor(XMLHttpRequest.getStatusText, null, .{});
    pub const readyState = bridge.accessor(XMLHttpRequest.getReadyState, null, .{});
    pub const response = bridge.accessor(XMLHttpRequest.getResponse, null, .{});
    pub const responseText = bridge.accessor(XMLHttpRequest.getResponseText, null, .{});
    pub const responseXML = bridge.accessor(XMLHttpRequest.getResponseXML, null, .{});
    pub const responseURL = bridge.accessor(XMLHttpRequest.getResponseURL, null, .{});
    pub const setRequestHeader = bridge.function(XMLHttpRequest.setRequestHeader, .{});
    pub const overrideMimeType = bridge.function(XMLHttpRequest.overrideMimeType, .{});
    pub const getResponseHeader = bridge.function(XMLHttpRequest.getResponseHeader, .{});
    pub const getAllResponseHeaders = bridge.function(XMLHttpRequest.getAllResponseHeaders, .{});
    pub const abort = bridge.function(XMLHttpRequest.abort, .{});
};

const testing = @import("../../../testing.zig");

test "parseMethod: accepts known methods case-insensitively" {
    try testing.expectEqual(.GET, try parseMethod("GET"));
    try testing.expectEqual(.GET, try parseMethod("get"));
    try testing.expectEqual(.HEAD, try parseMethod("Head"));
    try testing.expectEqual(.POST, try parseMethod("post"));
    try testing.expectEqual(.PUT, try parseMethod("put"));
    try testing.expectEqual(.DELETE, try parseMethod("delete"));
    try testing.expectEqual(.OPTIONS, try parseMethod("options"));
    try testing.expectEqual(.PATCH, try parseMethod("patch"));
    try testing.expectEqual(.PROPFIND, try parseMethod("propfind"));
    try testing.expectEqual(.QUERY, try parseMethod("QUERY"));
    try testing.expectEqual(.QUERY, try parseMethod("query"));
}

test "WebApi: XHR" {
    try testing.htmlRunner("net/xhr.html", .{});
}

test "WebApi: XHR in worker" {
    try testing.htmlRunner("net/xhr_worker.html", .{});
}

test "WebApi: XHR reports its response body to V8 and gives it back" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    try frame.navigate("http://localhost:9582/", .{});
    try testing.waitForFrame();

    const browser = frame.page.session.browser;

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    browser.flushArenaMemory();
    try testing.expectEqual(0, browser.arena_account.pending);

    const len = try (try ls.local.exec(
        \\globalThis.req = new XMLHttpRequest();
        \\req.open('GET', 'http://localhost:9582/xhr', false);
        \\req.send();
        \\req.responseText.length;
    , null)).toF64();
    try testing.expect(len > 0);

    // The arena is reported too, so at least the body.
    const reported = browser.arena_account.pending;
    try testing.expect(reported >= @as(i64, @intFromFloat(len)));

    // open() frees the body and takes back what was reported for it: its
    // capacity, so at least its length.
    _ = try ls.local.exec("req.open('GET', 'http://localhost:9582/xhr', false);", null);
    try testing.expect(reported - browser.arena_account.pending >= @as(i64, @intFromFloat(len)));
}

test "WebApi: XHR reports decoded responseText to V8 and gives it back" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    try frame.navigate("http://localhost:9582/", .{});
    try testing.waitForFrame();

    const browser = frame.page.session.browser;

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.exec(
        \\globalThis.req = new XMLHttpRequest();
        \\req.open('GET', 'http://localhost:9582/xhr/latin1', false);
        \\req.send();
    , null);
    const before = browser.arena_account.pending;

    // "café": 4 bytes in latin1, 5 decoded.
    try testing.expectEqual(4, try (try ls.local.exec("req.responseText.length", null)).toF64());
    try testing.expectEqual(before + 5, browser.arena_account.pending);

    // Read from the cache, not decoded and reported again.
    _ = try ls.local.exec("req.responseText", null);
    try testing.expectEqual(before + 5, browser.arena_account.pending);

    _ = try ls.local.exec("req.open('GET', 'http://localhost:9582/xhr', false);", null);
    try testing.expect(before + 5 - browser.arena_account.pending >= 4 + 5);
}

test "WebApi: XHR listeners are dropped when the XHR is freed" {
    // A freed XHR's address gets reused by a new one, which must not inherit
    // the old one's listeners.
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec(
            \\globalThis.fired = 0;
            \\for (let i = 0; i < 200; i++) {
            \\  new XMLHttpRequest().addEventListener('foo', () => fired++);
            \\  new XMLHttpRequest().upload.addEventListener('foo', () => fired++);
            \\  new XMLHttpRequest().onload = () => fired++;
            \\  new XMLHttpRequest().upload.onload = () => fired++;
            \\}
        , null);
    }

    // Not env.memoryPressureNotification: it skips small heaps.
    const isolate = testing.test_session.browser.env.isolate;
    for (0..3) |_| {
        isolate.memoryPressureNotification(.critical);
    }

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const fired = try ls.local.exec(
        \\for (let i = 0; i < 200; i++) {
        \\  new XMLHttpRequest().dispatchEvent(new Event('foo'));
        \\  new XMLHttpRequest().upload.dispatchEvent(new Event('foo'));
        \\  new XMLHttpRequest().dispatchEvent(new Event('load'));
        \\  new XMLHttpRequest().upload.dispatchEvent(new Event('load'));
        \\}
        \\fired;
    , null);
    try testing.expectEqual(0, try fired.toF64());
}

test "WebApi: worker XHR listeners are dropped when the XHR is freed" {
    // Same as above, but in a worker, whose listeners live in its own store.
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    // Navigate the frame first to avoid CORS blocking request for the worker.
    try frame.navigate("http://localhost:9582/", .{});
    try testing.waitForFrame();

    const worker = try @import("../Worker.zig").init("http://localhost:9582/src/browser/tests/testing.js", null, frame);
    const ctx = worker._worker_scope.?._proto.js;

    {
        var ls: js.Local.Scope = undefined;
        ctx.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec(
            \\globalThis.fired = 0;
            \\for (let i = 0; i < 200; i++) {
            \\  new XMLHttpRequest().addEventListener('foo', () => fired++);
            \\  new XMLHttpRequest().upload.addEventListener('foo', () => fired++);
            \\  new XMLHttpRequest().onload = () => fired++;
            \\  new XMLHttpRequest().upload.onload = () => fired++;
            \\}
        , null);
    }

    // Not env.memoryPressureNotification: it skips small heaps.
    const isolate = testing.test_session.browser.env.isolate;
    for (0..3) |_| {
        isolate.memoryPressureNotification(.critical);
    }

    var ls: js.Local.Scope = undefined;
    ctx.localScope(&ls);
    defer ls.deinit();
    const fired = try ls.local.exec(
        \\for (let i = 0; i < 200; i++) {
        \\  new XMLHttpRequest().dispatchEvent(new Event('foo'));
        \\  new XMLHttpRequest().upload.dispatchEvent(new Event('foo'));
        \\  new XMLHttpRequest().dispatchEvent(new Event('load'));
        \\  new XMLHttpRequest().upload.dispatchEvent(new Event('load'));
        \\}
        \\fired;
    , null);
    try testing.expectEqual(0, try fired.toF64());
}

test "WebApi: a pending XHR keeps its JS object, a finished one doesn't" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    try frame.navigate("http://localhost:9582/", .{});
    try testing.waitForFrame();

    const isolate = testing.test_session.browser.env.isolate;
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec(
            \\globalThis.seen = [];
            \\for (const how of ['load', 'error', 'abort', 'resend']) {
            \\  const xhr = new XMLHttpRequest();
            \\  xhr.mine = how;
            \\  xhr.onloadend = function() {
            \\    seen.push(this.mine);
            \\    if (this.mine !== 'resend' || this.again) return;
            \\    this.again = true;
            \\    this.open('GET', '/xhr');
            \\    this.send();
            \\  };
            \\  xhr.open('GET', how === 'error' ? 'http://localhost:1/' : '/xhr');
            \\  xhr.send();
            \\  if (how === 'abort') xhr.abort();
            \\}
            \\{
            \\  const xhr = new XMLHttpRequest();
            \\  xhr.upload.mine = 'upload';
            \\  xhr.upload.onload = function() { seen.push(this.mine); };
            \\  xhr.onload = function() { seen.push(this.upload.mine); };
            \\  xhr.open('POST', '/xhr');
            \\  xhr.send('x');
            \\}
        , null);
    }

    // Not env.memoryPressureNotification: it skips small heaps.
    for (0..3) |_| {
        isolate.memoryPressureNotification(.critical);
    }
    try testing.waitForFrame();

    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        const seen = try ls.local.exec("seen.sort().join(',')", null);
        try testing.expectEqual("abort,error,load,resend,resend,upload,upload", try seen.toStringSlice());
    }

    // A WeakRef keeps its target for the rest of the job, hence not above.
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec(
            \\globalThis.refs = [];
            \\globalThis.done = 0;
            \\for (let i = 0; i < 5; i++) {
            \\  const xhr = new XMLHttpRequest();
            \\  refs.push(new WeakRef(xhr));
            \\  xhr.upload.mine = xhr;
            \\  xhr.onloadend = () => done++;
            \\  xhr.open('GET', '/xhr');
            \\  xhr.send();
            \\}
        , null);
    }
    try testing.waitForFrame();

    for (0..3) |_| {
        isolate.memoryPressureNotification(.critical);
    }

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const result = try ls.local.exec("done + ' done, ' + refs.filter((ref) => ref.deref()).length + ' alive'", null);
    try testing.expectEqual("5 done, 0 alive", try result.toStringSlice());
}
