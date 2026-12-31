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

const js = @import("../../js/js.zig");
const HttpClient = @import("../../../network/HttpClient.zig");

const AbortSignal = @import("../AbortSignal.zig");

const Request = @import("Request.zig");
const Response = @import("Response.zig");
const Headers = @import("Headers.zig");

const log = lp.log;
const Execution = js.Execution;
const Transfer = HttpClient.Transfer;

const referrer = @import("../../referrer.zig");

const Fetch = @This();

_exec: js.ExecutionHandle,
_url: []const u8,
_response: *Response,
_owns_response: bool,
_signal: ?*AbortSignal,
_abort_reason: ?AbortSignal.Reason = null,
_manual_redirect: bool,
_no_cors: bool,
_null_body: bool,
_headers_done: bool = false,
_sink: Sink,

pub const Input = Request.Input;
pub const InitOpts = Request.InitOpts;

const Sink = union(enum) {
    promise: js.PromiseResolver.Global,
    completion: Completion,
};

// For a fetch made by Zig code (Cache.add), in place of fetch()'s promise.
// Once `start` has returned without an error, `callback` fires exactly once.
pub const Completion = struct {
    ctx: *anyopaque,
    callback: *const fn (ctx: *anyopaque, result: Result) void,

    pub const Result = union(enum) {
        // Only valid for the duration of the callback.
        done: *Response,
        err,
        // The owner is being torn down: no JS.
        shutdown,
    };
};

// `local` is a scope of `exec`'s realm, which isn't the running realm when
// fetch() was borrowed from another window.
pub fn init(input: Input, options: ?InitOpts, local: *const js.Local, exec: *const Execution) !js.Promise {
    // Errors returned from here reject the promise (see Caller.handleError).
    const request = try Request.init(input, options, exec);

    // This Request is never exposed to JS. makeRequest dupes the url/body
    // into the transfer, so nothing references it once we return.
    request.acquireRef();
    defer request.releaseRef(exec.page.group);

    if (request._mode == .navigate) {
        return exec.js.typeError("Fetch can't be navigate");
    }

    const resolver = local.createPromiseResolver();
    if (request._signal) |signal| {
        if (signal._aborted) {
            resolver.reject("fetch aborted", try AbortSignal.reasonJsValue(signal._reason, local));
            return resolver.promise();
        }
    }

    const body = request.bodyBytes(.uint8array) catch |err| switch (err) {
        error.TypeError => return exec.js.typeError("Failed to read ReadableStream body"),
        else => return err,
    };

    try submit(request, body, .{ .promise = try resolver.persist() }, exec);
    return resolver.promise();
}

pub fn start(request: *Request, completion: Completion, exec: *const Execution) !void {
    const body = try request.bodyBytes(.uint8array);
    return submit(request, body, .{ .completion = completion }, exec);
}

fn submit(request: *Request, body: ?[]const u8, sink: Sink, exec: *const Execution) !void {
    const response = try Response.initPending(exec);
    errdefer response.deinit(exec.page.group);

    const fetch = try response._arena.create(Fetch);
    fetch.* = .{
        ._exec = exec.handle(),
        ._url = try response._arena.dupe(u8, request._url),
        ._sink = sink,
        ._response = response,
        ._owns_response = true,
        ._signal = request._signal,
        ._manual_redirect = request._redirect == .manual,
        ._no_cors = request._mode == .@"no-cors",
        ._null_body = request._method == .HEAD,
    };

    if (comptime lp.IS_DEBUG) {
        log.debug(.http, "fetch", .{ .url = request._url });
    }

    const transfer = try exec.newRequest(.{
        .ctx = fetch,
        .url = request._url,
        .method = request._method,
        .body = body,
        .resource_type = .fetch,
        .credentials_mode = switch (request._credentials) {
            .omit => .omit,
            .@"same-origin" => .same_origin,
            .include => .include,
        },
        .request_mode = switch (request._mode) {
            .cors => .cors,
            .@"no-cors" => .no_cors,
            .@"same-origin" => .same_origin,
            .navigate => @panic("fetch can't be navigate mode"),
        },
        .origin = exec.origin(),
        .redirect = switch (request._redirect) {
            .follow => .follow,
            .manual => .manual,
            .@"error" => .@"error",
        },
        .header_before_body_error = true,
        .header_callback = httpHeaderDoneCallback,
        .done_callback = httpDoneCallback,
        .error_callback = httpErrorCallback,
        .shutdown_callback = httpShutdownCallback,
    });

    {
        errdefer transfer.deinit();
        if (request._headers) |h| {
            try h.populateRequestHeaders(transfer);
        }

        // fetch() computes its own Referer below, from request._referrer /
        // request._referrer_policy, so skip the default one here.
        try exec.headersForRequest(transfer, .{ .referer = false });

        const source: ?[:0]const u8 = switch (request._referrer) {
            .none => null,
            .client => exec.referrerSource(),
            .url => |u| u,
        };

        if (source) |s| {
            const policy = request._referrer_policy orelse exec.referrerPolicy();
            if (try referrer.compute(transfer.arena.allocator(), policy, s, transfer.req.url)) |ref| {
                try transfer.setHeader("Referer", ref, .{});
            }
        }
        transfer.req.referrer_policy = request._referrer_policy orelse exec.referrerPolicy();

        if (fetch._signal) |signal| {
            try signal._dependents.append(exec.page_arena, .{ .fetch = fetch });
        }
    }

    // Held for Response.deinit's abort; the error, shutdown and done
    // callbacks clear it.
    response._http_transfer = transfer;

    // Failures inside submit are dispatched to httpErrorCallback, which
    // rejects the promise and releases response._arena. Propagating the
    // error from here would also fire the `errdefer response.deinit` above
    // and double-free the arena.
    transfer.submit() catch {};
}

fn httpHeaderDoneCallback(transfer: *Transfer) !Transfer.HeaderResult {
    const self: *Fetch = @ptrCast(@alignCast(transfer.req.ctx));
    const is_opaque = self._no_cors and transfer.client.obey_cors and transfer._cors_cross_origin;

    const status = transfer.responseStatus().?;
    if (self._exec.page()) |page| {
        page.status.noteResponse(.fetch, transfer);
    }
    if (is_opaque or Response.isNullBodyStatus(status) or (self._manual_redirect and HttpClient.isRedirectStatus(status))) {
        self._null_body = true;
    }

    const arena = self._response._arena;
    const res = self._response;

    if (comptime lp.IS_DEBUG) {
        log.debug(.http, "request header", .{
            .source = "fetch",
            .url = self._url,
            .status = transfer.responseStatus(),
        });
    }

    res._status = status;
    res._status_text = if (transfer.statusText()) |st|
        try arena.allocator().dupe(u8, st)
    else
        std.http.Status.phrase(@fromBackingInt(@intCast(status))) orelse "";
    res._url = try arena.dupeSentinel(u8, transfer.req.url, 0);
    res._is_redirected = transfer.redirectCount().? > 0;

    // no-cors mode: regardless of what the server returned, JS only ever sees
    // an opaque response — status 0, no headers, no body, url "".
    if (is_opaque) {
        res._status = 0;
        res._status_text = "";
        res._url = "";
        res._type = .@"opaque";
        res._is_redirected = false;
        self._headers_done = true;
        return .proceed;
    }

    // redirect: "manual" surfaces the unfollowed 3xx as an opaque-redirect
    // filtered response: status 0, no headers, no body.
    if (self._manual_redirect and HttpClient.isRedirectStatus(res._status)) {
        res._status = 0;
        res._status_text = "";
        res._type = .opaqueredirect;
        res._is_redirected = false;
        self._headers_done = true;
        return .proceed;
    }

    // The transfer belongs to the `FRame` or `Worker`, which an isolated
    // world's fetch can be left with once that world is gone.
    const exec = self._exec.get() orelse return .abort;
    if (transfer.client.obey_cors) {
        res._type = if (transfer._cors_cross_origin) .cors else .basic;
    } else {
        res._type = .basic;
    }

    if (res._type == .cors) {
        const expose_headers = HttpClient.findHeader(transfer.responseHeaders(), "access-control-expose-headers");
        const allow_wildcard = !transfer.req.credentialsAllowed();
        for (transfer.responseHeaders()) |hdr| {
            if (!Headers.isCorsExposedResponseHeaderName(hdr.name, expose_headers, allow_wildcard)) {
                continue;
            }
            try res._headers.append(hdr.name, hdr.value, exec);
        }
        res._vary = try combinedVary(arena.allocator(), transfer.responseHeaders());
    } else {
        for (transfer.responseHeaders()) |hdr| {
            try res._headers.append(hdr.name, hdr.value, exec);
        }
    }

    self._headers_done = true;
    return .proceed;
}

// All of the response's Vary values, joined, or null if it has none.
fn combinedVary(allocator: std.mem.Allocator, headers: []const HttpClient.Header) !?[]const u8 {
    var vary: std.ArrayList(u8) = .empty;
    var found = false;
    for (headers) |hdr| {
        if (std.ascii.eqlIgnoreCase(hdr.name, "vary") == false) {
            continue;
        }
        if (found) {
            try vary.appendSlice(allocator, ", ");
        }
        try vary.appendSlice(allocator, hdr.value);
        found = true;
    }
    return if (found) vary.items else null;
}

fn httpDoneCallback(transfer: *Transfer) !void {
    const self: *Fetch = @ptrCast(@alignCast(transfer.req.ctx));
    var response = self._response;
    if (self._null_body) {
        response._body = .empty;
    } else {
        response.takeTransferBody(transfer);
    }

    const signal = self._signal;
    self.detachSignal();

    response._http_transfer = null;

    log.info(.http, "request complete", .{
        .source = "fetch",
        .url = self._url,
        .status = response._status,
        .len = response._transfer_body.len(),
    });

    const resolver = switch (self._sink) {
        .promise => |resolver| resolver,
        .completion => |completion| {
            self._owns_response = false;
            defer response.deinit(self._exec.pageGroup());
            return completion.callback(completion.ctx, .{ .done = response });
        },
    };

    const context = self._exec.js() orelse {
        // No realm left to hand the response to. `self` is in its arena.
        self._owns_response = false;
        return response.deinit(self._exec.pageGroup());
    };
    var ls: js.Local.Scope = undefined;
    context.localScope(&ls);
    defer ls.deinit();

    response._signal = signal;
    const js_val = try ls.local.zigValueToJs(self._response, .{});
    self._owns_response = false;
    response.report();
    return ls.toLocal(resolver).resolve("fetch done", js_val);
}

fn httpErrorCallback(ctx: *anyopaque, err: anyerror) void {
    const self: *Fetch = @ptrCast(@alignCast(ctx));
    self.detachSignal();

    log.info(.http, "request error", .{
        .source = "fetch",
        .url = self._url,
        .status = self._response._status,
        .err = err,
    });

    if (self._headers_done == false) {
        if (self._exec.page()) |page| {
            page.status.noteError(.fetch, err);
        }
    }

    var response = self._response;
    response._http_transfer = null;

    // Capture this before we reject. Rejection could trigger httpShutdownCallback
    // (via a microtask callback). But if we're here, then we'll take care of
    // cleaning up when we're done.
    var owns_response = self._owns_response;
    self._owns_response = false;

    // the response is only passed on v8 on success, if we're here, it's safe to
    // clear this. (defer since `self is in the response's arena).

    defer if (owns_response) {
        response.deinit(self._exec.pageGroup());
    };

    const resolver = switch (self._sink) {
        .promise => |resolver| resolver,
        .completion => |completion| return completion.callback(completion.ctx, .err),
    };

    const context = self._exec.js() orelse return;
    var ls: js.Local.Scope = undefined;
    context.localScope(&ls);
    defer ls.deinit();

    if (self._abort_reason) |reason| {
        if (AbortSignal.reasonJsValue(reason, &ls.local)) |js_val| {
            return ls.toLocal(resolver).reject("fetch aborted", js_val);
        } else |_| {}
    }

    if (owns_response and self._headers_done) {
        // Once we have the headers, the promise should resolve. A later error,
        // like libcurl returning a BadContentEncoding errors at the body, not
        // the fetch.
        if (self._null_body == false) {
            response._body = .errored;
        }
        if (ls.local.zigValueToJs(response, .{})) |js_val| {
            owns_response = false;
            response.report();
            return ls.toLocal(resolver).resolve("fetch done", js_val);
        } else |_| {}
    }

    // fetch() must reject with a TypeError on network errors per spec
    ls.toLocal(resolver).rejectError("fetch error", .{ .type_error = "fetch error" });
}

// Called by _signal when it aborts. Synchronously fires httpErrorCallback
// which frees self.
pub fn abort(self: *Fetch, reason: AbortSignal.Reason) void {
    // The signal already removed us from its dependents.
    self._signal = null;
    self._abort_reason = reason;
    const transfer = self._response._http_transfer orelse return;
    transfer.cancel();
}

fn detachSignal(self: *Fetch) void {
    const signal = self._signal orelse return;
    self._signal = null;
    signal.removeDependent(.{ .fetch = self });
}

fn httpShutdownCallback(ctx: *anyopaque) void {
    const self: *Fetch = @ptrCast(@alignCast(ctx));
    self.detachSignal();

    if (self._owns_response) {
        const sink = self._sink;
        var response = self._response;
        response._http_transfer = null;
        response.deinit(self._exec.pageGroup());
        // Do not access `self` after this point: the Fetch struct was
        // allocated from response._arena which has been released.
        switch (sink) {
            .promise => {},
            .completion => |completion| completion.callback(completion.ctx, .shutdown),
        }
    }
}

const testing = @import("../../../testing.zig");
test "WebApi: fetch" {
    try testing.htmlRunner("net/fetch.html", .{});
    try testing.htmlRunner("net/fetch_abort_stop.html", .{});
    try testing.htmlRunner("net/fetch_hash_route.html", .{});
    try testing.htmlRunner("net/fetch_readablestream_body.html", .{});
}

test "WebApi: fetch takes the response body from the transfer and reports it" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    try frame.navigate("http://localhost:9582/", .{});
    try testing.waitForFrame();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.exec("fetch('http://localhost:9582/xhr').then((r) => globalThis.res = r);", null);
    try testing.waitForFrame();

    const response = try ls.local.jsValueToZig(*Response, try ls.local.exec("res", null));
    const body = response._transfer_body;
    try testing.expectEqual(100, body.len());

    // Not a copy.
    try testing.expect(body.items().ptr == response._body.bytes.ptr);

    // The runner has already flushed the account to V8, so check what the
    // response told it. Response.deinit hands back this much.
    try testing.expectEqual(body.capacity(), response._transfer_body_reported);
}
