// Copyright (C) 2023-2025    Lightpanda (Selecy SAS)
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
const Notification = @import("../../../Notification.zig");
const HttpClient = @import("../../../network/HttpClient.zig");

const id = @import("../id.zig");
const CDP = @import("../CDP.zig");
const SafeString = @import("../SafeString.zig");

const network = @import("network.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        disable,
        enable,
        continueRequest,
        continueResponse,
        failRequest,
        fulfillRequest,
        continueWithAuth,
        getResponseBody,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .disable => return disable(cmd),
        .enable => return enable(cmd),
        .continueRequest => return continueRequest(cmd),
        .continueResponse => return continueResponse(cmd),
        .getResponseBody => return getResponseBody(cmd),
        .continueWithAuth => return continueWithAuth(cmd),
        .failRequest => return failRequest(cmd),
        .fulfillRequest => return fulfillRequest(cmd),
    }
}

pub const RequestPattern = struct {
    // Wildcards ('*' -> zero or more, '?' -> exactly one) are allowed.
    // Escape character is backslash. Omitting is equivalent to "*".
    urlPattern: []const u8 = "*",
    resourceType: ?ResourceType = null,
    requestStage: RequestStage = .Request,
};
const ResourceType = enum {
    Document,
    Stylesheet,
    Image,
    Media,
    Font,
    Script,
    TextTrack,
    XHR,
    Fetch,
    Prefetch,
    EventSource,
    WebSocket,
    Manifest,
    SignedExchange,
    Ping,
    CSPViolationReport,
    Preflight,
    FedCM,
    Other,
};
const RequestStage = enum {
    Request,
    Response,
};

const EnableParam = struct {
    // null (omitted) means every request; an explicit empty list means none.
    patterns: ?[]RequestPattern = null,
    handleAuthRequests: bool = false,
};

fn commandSessionId(cmd: *CDP.Command, target: *CDP.Target) ![]const u8 {
    if (cmd.routing_session_id) |session_id| {
        return cmd.cdp.resolveSessionId(session_id) orelse error.UnknownSessionId;
    }
    return target.session_id orelse error.UnknownSessionId;
}

fn disable(cmd: *CDP.Command) !void {
    if (browserRoute(cmd)) |route| {
        cmd.cdp.browser_fetch.disableForSession(route.session_id);
        return cmd.sendResult(null, .{});
    }
    const target = try cmd.target();
    target.fetchDisableForSession(try commandSessionId(cmd, target));
    return cmd.sendResult(null, .{});
}

fn enable(cmd: *CDP.Command) !void {
    const params = (try cmd.params(EnableParam)) orelse EnableParam{};
    if (params.patterns) |patterns| {
        if (patterns.len == 0 and params.handleAuthRequests) {
            return cmd.sendError(-32602, "Can't specify empty patterns with handleAuth set", .{});
        }
    }
    if (browserRoute(cmd)) |route| {
        try cmd.cdp.browser_fetch.enable(params.patterns, params.handleAuthRequests, route.session_id);
        return cmd.sendResult(null, .{});
    }
    const target = try cmd.target();
    try target.fetchEnable(params.patterns, params.handleAuthRequests, try commandSessionId(cmd, target));
    return cmd.sendResult(null, .{});
}

// A Fetch command for the browser layer: sent with no session (as in Chrome,
// the connection is itself the browser's session) or through a browser
// session (Target.attachToBrowserTarget). Null for a page session's.
const BrowserRoute = struct {
    // null for the connection's own
    session_id: ?[]const u8,
};

fn browserRoute(cmd: *const CDP.Command) ?BrowserRoute {
    const session_id = cmd.routing_session_id orelse return .{ .session_id = null };
    return .{ .session_id = cmd.cdp.browser_sessions.getKey(session_id) orelse return null };
}

// The layer whose request ids a command answers
fn commandOwner(cmd: *CDP.Command) !?*CDP.Target {
    if (browserRoute(cmd) != null) {
        // the browser's session
        return null;
    }
    return try cmd.target();
}

fn interceptState(cdp: *CDP, owner: ?*CDP.Target) *InterceptState {
    const target = owner orelse return &cdp.browser_fetch.intercept_state;
    return &target.intercept_state;
}

// A browser session's Fetch.enable (or one sent with no session) pauses the requests of every target,
// popups included, and sends its events to that session. This actually nests
// outsid eof each Target's own fetch, so that a request will pause on its page
// session first and then on the browser session (and a response does that the
// other way around).
pub const BrowserFetch = struct {
    enabled: bool = false,
    // Where its events go: null for the connection's own session.
    session_id: ?[]const u8 = null,
    handle_auth: bool = false,
    intercept_state: InterceptState,

    pub fn deinit(self: *BrowserFetch) void {
        self.intercept_state.deinit();
    }

    fn cdp(self: *BrowserFetch) *CDP {
        return @fieldParentPtr("browser_fetch", self);
    }

    fn enable(self: *BrowserFetch, patterns: ?[]const RequestPattern, handle_auth: bool, session_id: ?[]const u8) !void {
        self.disable(); // in case of multiple calls
        errdefer self.disable();
        try self.intercept_state.setPatterns(patterns);
        self.enabled = true;
        self.session_id = session_id;
        self.handle_auth = handle_auth;
        if (self.cdp().browser_context) |*bc| {
            try self.register(bc.notification);
        }
    }

    // On Fetch.enable, and for a browser context created after it.
    pub fn register(self: *BrowserFetch, notification: *Notification) !void {
        if (!self.enabled) {
            return;
        }
        try notification.register(.http_request_intercept, self, onRequestIntercept);
        try notification.register(.http_response_intercept, self, onResponseIntercept);
        if (self.handle_auth) {
            try notification.register(.http_request_auth_required, self, onAuthRequired);
        }
    }

    pub fn contextClosing(self: *BrowserFetch, notification: *Notification) void {
        const client = &self.cdp().browser.http_client;
        while (self.intercept_state.waiting.pop()) |entry| {
            const transfer = pausedTransfer(client, entry.value) orelse continue;
            transfer.abortParked(error.ClientDisconnect);
        }
        notification.unregisterAll(self);
    }

    // `session_id` null: the connection's own session.
    pub fn disableForSession(self: *BrowserFetch, session_id: ?[]const u8) void {
        if (!self.enabled) {
            return;
        }
        const same = if (self.session_id) |active| (if (session_id) |sid| std.mem.eql(u8, active, sid) else false) else session_id == null;
        if (same) {
            self.disable();
            releaseIntercepts(self.cdp(), null);
        }
    }

    fn disable(self: *BrowserFetch) void {
        if (self.cdp().browser_context) |*bc| {
            bc.notification.unregister(.http_request_intercept, self);
            bc.notification.unregister(.http_response_intercept, self);
            bc.notification.unregister(.http_request_auth_required, self);
        }
        self.intercept_state.clearPatterns();
        self.enabled = false;
        self.session_id = null;
        self.handle_auth = false;
    }

    fn onRequestIntercept(ctx: *anyopaque, intercept: *const Notification.RequestIntercept) !void {
        const self: *BrowserFetch = @ptrCast(@alignCast(ctx));
        const c = self.cdp();
        const layer = Layer.ofBrowser(c) orelse return;
        const transfer = intercept.transfer;
        if (!layer.pausesRequest(transfer)) {
            return;
        }
        // The target's own Fetch pauses it first, and hands it on.
        if (ownerLayer(c, transfer)) |inner| {
            if (inner.pausesRequest(transfer)) {
                return;
            }
        }
        const bc = &c.browser_context.?;
        const arena = bc.acquireNotificationArena();
        defer bc.releaseNotificationArena();
        try pauseRequest(arena, c, layer, transfer);
        intercept.wait_for_interception.* = true;
    }

    fn onResponseIntercept(ctx: *anyopaque, intercept: *const Notification.ResponseIntercept) !void {
        const self: *BrowserFetch = @ptrCast(@alignCast(ctx));
        const c = self.cdp();
        const layer = Layer.ofBrowser(c) orelse return;
        if (!layer.pausesResponse(intercept.transfer)) {
            return;
        }
        const bc = &c.browser_context.?;
        const arena = bc.acquireNotificationArena();
        defer bc.releaseNotificationArena();
        try pauseResponse(arena, c, layer, intercept.transfer);
        intercept.wait_for_interception.* = true;
    }

    // Answered by one layer: the target's when it handles auth, else this one.
    fn onAuthRequired(ctx: *anyopaque, intercept: *const Notification.RequestAuthRequired) !void {
        const self: *BrowserFetch = @ptrCast(@alignCast(ctx));
        const c = self.cdp();
        const layer = Layer.ofBrowser(c) orelse return;
        const transfer = intercept.transfer;
        if (!layer.pausesRequest(transfer)) {
            return;
        }
        if (ownerLayer(c, transfer)) |inner| {
            if (inner.target.?.fetch_handle_auth and inner.pausesRequest(transfer)) {
                return;
            }
        }
        const bc = &c.browser_context.?;
        const arena = bc.acquireNotificationArena();
        defer bc.releaseNotificationArena();
        try pauseAuth(arena, c, layer, transfer);
        intercept.wait_for_interception.* = true;
    }
};

// A Fetch.enable a request can pause on, and the session its events go to.
const Layer = struct {
    // null for the connection's own (the browser layer's only)
    session_id: ?[]const u8,
    state: *InterceptState,
    // null for the browser session's
    target: ?*CDP.Target,

    fn ofTarget(target: *CDP.Target) ?Layer {
        return .{
            .session_id = target.fetch_session_id orelse return null,
            .state = &target.intercept_state,
            .target = target,
        };
    }

    fn ofBrowser(cdp: *CDP) ?Layer {
        if (!cdp.browser_fetch.enabled) {
            return null;
        }
        return .{
            .session_id = cdp.browser_fetch.session_id,
            .state = &cdp.browser_fetch.intercept_state,
            .target = null,
        };
    }

    fn pausesRequest(self: Layer, transfer: *const HttpClient.Transfer) bool {
        return self.state.matches(.Request, transfer.req.url, transfer.req.resource_type);
    }

    fn pausesResponse(self: Layer, transfer: *const HttpClient.Transfer) bool {
        // continueRequest's interceptResponse overrides the patterns for this
        // hop. Only a page session sets it (see continueRequest).
        if (self.target != null) {
            if (transfer._intercept_response) |pause| {
                return pause;
            }
        }
        return self.state.matches(.Response, transfer.req.url, transfer.req.resource_type);
    }

    fn postDataLimit(self: Layer) usize {
        const target = self.target orelse return (network.BufferLimits{}).post_data;
        return target.network_limits.post_data;
    }
};

// The Fetch layer of the target the transfer belongs to, if it enabled one.
fn ownerLayer(cdp: *CDP, transfer: *const HttpClient.Transfer) ?Layer {
    const bc = &(cdp.browser_context orelse return null);
    for (bc.targets.items) |target| {
        if (target.ownsTransfer(transfer)) {
            return Layer.ofTarget(target);
        }
    }
    return null;
}

// The layer `from` is done with a paused request: the browser session's
// pauses it next, else it goes out.
fn passRequest(arena: Allocator, cdp: *CDP, from: ?*CDP.Target, transfer: *HttpClient.Transfer) !void {
    if (from != null) {
        if (Layer.ofBrowser(cdp)) |outer| {
            if (outer.pausesRequest(transfer)) {
                return pauseRequest(arena, cdp, outer, transfer);
            }
        }
    }
    return cdp.browser.http_client.continueIntercepted(transfer);
}

// The layer `from` is done with a paused response: the target's pauses it
// next, else it's delivered.
fn passResponse(arena: Allocator, cdp: *CDP, from: ?*CDP.Target, transfer: *HttpClient.Transfer) !void {
    if (from == null) {
        if (ownerLayer(cdp, transfer)) |inner| {
            if (inner.pausesResponse(transfer)) {
                return pauseResponse(arena, cdp, inner, transfer);
            }
        }
    }
    return cdp.browser.http_client.continueInterceptedResponse(transfer);
}

pub fn requestIntercept(arena: Allocator, target: *CDP.Target, intercept: *const Notification.RequestIntercept) !void {
    // The session that enabled Fetch owns its interception events.
    const layer = Layer.ofTarget(target) orelse return;
    if (!layer.pausesRequest(intercept.transfer)) {
        // Leaves wait_for_interception false: the request proceeds untouched.
        return;
    }
    try pauseRequest(arena, target.cdp, layer, intercept.transfer);
    intercept.wait_for_interception.* = true;
}

// We keep it around to wait for modifications to the request.
// TODO: What to do when receiving replies for a previous frame's requests?
fn pauseRequest(arena: Allocator, cdp: *CDP, layer: Layer, transfer: *HttpClient.Transfer) !void {
    const intercept_id = try layer.state.put(transfer.id);
    errdefer _ = layer.state.remove(intercept_id);

    try cdp.sendEvent("Fetch.requestPaused", .{
        .requestId = &id.toInterceptId(intercept_id),
        .frameId = &id.toFrameId(transfer.req.frame_id),
        .request = network.RequestWriter.init(arena, transfer, layer.postDataLimit()),
        .resourceType = fetchResourceType(transfer.req.resource_type),
        .networkId = &id.toRequestId(transfer), // matches the Network REQ-ID
    }, .{ .session_id = layer.session_id });

    log.debug(.cdp, "request intercept", .{
        .state = "paused",
        .id = transfer.id,
        .url = transfer.req.url,
        .browser = layer.target == null,
    });
    // Await either continueRequest, failRequest or fulfillRequest
}

pub fn responseIntercept(arena: Allocator, target: *CDP.Target, intercept: *const Notification.ResponseIntercept) !void {
    const layer = Layer.ofTarget(target) orelse return;
    const transfer = intercept.transfer;
    if (!layer.pausesResponse(transfer)) {
        // Leaves wait_for_interception false: the response is delivered untouched.
        return;
    }
    // The browser session's Fetch pauses it first, and hands it on.
    if (Layer.ofBrowser(target.cdp)) |outer| {
        if (outer.pausesResponse(transfer)) {
            return;
        }
    }
    try pauseResponse(arena, target.cdp, layer, transfer);
    intercept.wait_for_interception.* = true;
}

fn pauseResponse(arena: Allocator, cdp: *CDP, layer: Layer, transfer: *HttpClient.Transfer) !void {
    const intercept_id = try layer.state.put(transfer.id);
    errdefer _ = layer.state.remove(intercept_id);

    // The stage is told by the fields present: a network failure carries
    // responseErrorReason, a response (final or redirect) its status and headers.
    switch (transfer._response_pause) {
        .failed => |failure| try cdp.sendEvent("Fetch.requestPaused", .{
            .requestId = &id.toInterceptId(intercept_id),
            .frameId = &id.toFrameId(transfer.req.frame_id),
            .request = network.RequestWriter.init(arena, transfer, layer.postDataLimit()),
            .resourceType = fetchResourceType(transfer.req.resource_type),
            .responseErrorReason = cdpErrorReason(failure.err),
            .networkId = &id.toRequestId(transfer), // matches the Network REQ-ID
        }, .{ .session_id = layer.session_id }),
        .final, .cached, .redirect => {
            const head = transfer.res.header orelse return error.MissingResponseHead;
            try cdp.sendEvent("Fetch.requestPaused", .{
                .requestId = &id.toInterceptId(intercept_id),
                .frameId = &id.toFrameId(transfer.req.frame_id),
                .request = network.RequestWriter.init(arena, transfer, layer.postDataLimit()),
                .resourceType = fetchResourceType(transfer.req.resource_type),
                .responseStatusCode = head.status,
                .responseStatusText = SafeString.wrap(transfer.statusText() orelse ""),
                .responseHeaders = HeaderEntriesWriter{ .headers = transfer.responseHeaders() },
                .networkId = &id.toRequestId(transfer), // matches the Network REQ-ID
            }, .{ .session_id = layer.session_id });
        },
    }

    log.debug(.cdp, "response intercept", .{
        .state = "paused",
        .id = transfer.id,
        .url = transfer.req.url,
        .pause = std.meta.activeTag(transfer._response_pause),
        .browser = layer.target == null,
    });
    // Await continueResponse, continueRequest, fulfillRequest or failRequest
}

// A Fetch.HeaderEntry array. Names and values are the server's octets, which
// need not be UTF-8: SafeString keeps them strings.
const HeaderEntriesWriter = struct {
    headers: []const http.Header,

    pub fn jsonStringify(self: *const HeaderEntriesWriter, jws: anytype) !void {
        try jws.beginArray();
        for (self.headers) |hdr| {
            try jws.beginObject();
            try jws.objectField("name");
            try jws.write(SafeString.wrap(hdr.name));
            try jws.objectField("value");
            try jws.write(SafeString.wrap(hdr.value));
            try jws.endObject();
        }
        try jws.endArray();
    }
};

// The transfer a response-stage intercept id holds, left in the intercept
// state. Null when the id is unknown, the transfer is gone, or the pause is
// not at the response stage.
fn pausedResponse(cdp: *CDP, intercept_state: *const InterceptState, request_id: []const u8) !?*HttpClient.Transfer {
    const intercept_id = try idFromRequestId(request_id);
    const transfer_id = intercept_state.get(intercept_id) orelse return null;
    const transfer = cdp.browser.http_client.findTransfer(transfer_id) orelse return null;
    if (transfer.state != .parked or transfer.state.parked != .intercept_response) {
        return null;
    }
    return transfer;
}

// The transfer behind an interception pause, or null once it's no longer paused.
fn pausedTransfer(client: *HttpClient, transfer_id: u32) ?*HttpClient.Transfer {
    const transfer = client.findTransfer(transfer_id) orelse return null;
    if (transfer.state != .parked) {
        // the transfer can be aborted and still findable.
        return null;
    }
    return switch (transfer.state.parked) {
        .intercept_request, .intercept_auth, .intercept_response => transfer,
        .cors, .robots => {
            if (comptime lp.IS_DEBUG) {
                // should not be reachable: every resume removes the id first,
                // and these gates come after interception
                unreachable;
            }
            // safer fallback in release
            return null;
        },
    };
}

// The session that enabled Fetch (`owner`'s, null for the browser session's)
// detached or disabled it. Like Chrome, each request it paused goes on as if
// that layer had never intercepted it: the other layer can still pause it.
// This one's Fetch is already off, so none of them pauses here again.
pub fn releaseIntercepts(cdp: *CDP, owner: ?*CDP.Target) void {
    const state = interceptState(cdp, owner);
    const bc = &(cdp.browser_context orelse {
        // no context, no transfers left to release
        state.waiting.clearRetainingCapacity();
        return;
    });
    const arena = bc.acquireNotificationArena();
    defer bc.releaseNotificationArena();

    const client = &cdp.browser.http_client;
    while (state.waiting.pop()) |entry| {
        const transfer = pausedTransfer(client, entry.value) orelse continue;
        const released = switch (transfer.state.parked) {
            .intercept_request => passRequest(arena, cdp, owner, transfer),
            .intercept_response => passResponse(arena, cdp, owner, transfer),
            .intercept_auth => client.cancelAuthChallenge(transfer),
            .cors, .robots => unreachable,
        };
        released catch |err| log.err(.cdp, "release intercept", .{ .id = entry.value, .err = err });
    }
}

fn continueResponse(cmd: *CDP.Command) !void {
    const owner = try commandOwner(cmd);
    const intercept_state = interceptState(cmd.cdp, owner);
    const params = (try cmd.params(struct {
        requestId: []const u8, // "INT-{d}"
        responseCode: ?u16 = null,
        responsePhrase: ?[]const u8 = null,
        responseHeaders: ?[]const http.Header = null,
        binaryResponseHeaders: ?[]const u8 = null,
    })) orelse return error.InvalidParams;

    if (params.responseCode != null or params.responsePhrase != null or params.responseHeaders != null or params.binaryResponseHeaders != null) {
        log.debug(.not_implemented, "Fetch.continueResponse", .{ .params = "response overrides" });
        return error.NotImplemented;
    }

    const transfer = (try pausedResponse(cmd.cdp, intercept_state, params.requestId)) orelse {
        return cmd.sendError(-32000, "Invalid InterceptionId.", .{});
    };
    _ = intercept_state.remove(try idFromRequestId(params.requestId));

    log.debug(.cdp, "response intercept", .{
        .state = "continue",
        .id = transfer.id,
        .url = transfer.req.url,
    });

    try passResponse(cmd.arena, cmd.cdp, owner, transfer);
    return cmd.sendResult(null, .{});
}

fn getResponseBody(cmd: *CDP.Command) !void {
    const intercept_state = interceptState(cmd.cdp, try commandOwner(cmd));
    const params = (try cmd.params(struct {
        requestId: []const u8, // "INT-{d}"
    })) orelse return error.InvalidParams;

    const no_body = "Can only get response body on requests captured after headers received.";
    const transfer = (try pausedResponse(cmd.cdp, intercept_state, params.requestId)) orelse {
        return cmd.sendError(-32000, no_body, .{});
    };
    const body = switch (transfer._response_pause) {
        .final, .cached => transfer.res.buffer.items(),
        .redirect, .failed => return cmd.sendError(-32000, no_body, .{}),
    };
    // Like Chrome, always base64, whatever the body is.
    return cmd.sendResult(.{
        .body = network.Base64Body{ .data = body },
        .base64Encoded = true,
    }, .{ .size_hint = std.base64.standard.Encoder.calcSize(body.len) });
}

fn continueRequest(cmd: *CDP.Command) !void {
    const owner = try commandOwner(cmd);
    const intercept_state = interceptState(cmd.cdp, owner);
    const params = (try cmd.params(struct {
        requestId: []const u8, // INT-{d}"
        url: ?[]const u8 = null,
        method: ?[]const u8 = null,
        postData: ?[]const u8 = null,
        headers: ?[]const http.Header = null,
        interceptResponse: ?bool = null,
    })) orelse return error.InvalidParams;

    if (owner == null and params.interceptResponse != null) {
        // A transfer has one interceptResponse override, the page session's.
        log.debug(.not_implemented, "Fetch.continueRequest", .{ .param = "interceptResponse on a browser session" });
        return error.NotImplemented;
    }

    if (try pausedResponse(cmd.cdp, intercept_state, params.requestId)) |transfer| {
        // The request has already been sent: like Chrome, its overrides are
        // ignored, except that a url on a redirect replaces its Location.
        if (params.url) |url| switch (transfer._response_pause) {
            .redirect => transfer._response_pause = .{ .redirect = try transfer.arena.dupe(u8, url) },
            else => {},
        };
        _ = intercept_state.remove(try idFromRequestId(params.requestId));
        try passResponse(cmd.arena, cmd.cdp, owner, transfer);
        return cmd.sendResult(null, .{});
    }

    const client = &cmd.cdp.browser.http_client;
    const intercept_id = try idFromRequestId(params.requestId);

    const transfer_id = intercept_state.remove(intercept_id) orelse return error.RequestNotFound;
    // Transfer may have been destroyed out-of-band between pause and now
    // (e.g. frame shutdown). Treat as a no-op rather than an error — the CDP
    // client's view of "this request still exists" is just stale.
    const transfer = pausedTransfer(client, transfer_id) orelse {
        log.debug(.cdp, "intercept lookup miss", .{ .id = transfer_id, .op = "continue" });
        return cmd.sendResult(null, .{});
    };

    log.debug(.cdp, "request intercept", .{
        .state = "continue",
        .id = transfer.id,
        .url = transfer.req.url,
        .new_url = params.url,
    });

    const arena = transfer.arena;
    const request = &transfer.req;
    // Update the request with the new parameters
    if (params.url) |url| {
        request.url = try arena.dupeSentinel(u8, url, 0);
    }
    if (params.method) |method| {
        request.method = std.meta.stringToEnum(http.Method, method) orelse return error.InvalidParams;
    }

    if (params.headers) |headers| {
        try transfer.replaceRequestHeaders(headers);
    }

    if (params.postData) |b| {
        const decoder = std.base64.standard.Decoder;
        const body = try arena.alloc(u8, try decoder.calcSizeForSlice(b));
        try decoder.decode(body, b);
        request.body = body;
    }

    if (params.interceptResponse) |intercept_response| {
        transfer._intercept_response = intercept_response;
    }

    try passRequest(cmd.arena, cmd.cdp, owner, transfer);
    return cmd.sendResult(null, .{});
}

// https://chromedevtools.github.io/devtools-protocol/tot/Fetch/#type-AuthChallengeResponse
const AuthChallengeResponse = enum {
    Default,
    CancelAuth,
    ProvideCredentials,
};

fn continueWithAuth(cmd: *CDP.Command) !void {
    const intercept_state = interceptState(cmd.cdp, try commandOwner(cmd));
    const params = (try cmd.params(struct {
        requestId: []const u8, // "INT-{d}"
        authChallengeResponse: struct {
            response: AuthChallengeResponse,
            username: []const u8 = "",
            password: []const u8 = "",
        },
    })) orelse return error.InvalidParams;

    const client = &cmd.cdp.browser.http_client;
    const intercept_id = try idFromRequestId(params.requestId);

    const transfer_id = intercept_state.get(intercept_id) orelse return error.RequestNotFound;
    const transfer = client.findTransfer(transfer_id) orelse {
        _ = intercept_state.remove(intercept_id);
        log.debug(.cdp, "intercept lookup miss", .{ .id = transfer_id, .op = "auth" });
        return cmd.sendResult(null, .{});
    };
    // Only an authRequired pause can be answered with continueWithAuth: a
    // request- or response-stage pause stays paused, as in Chrome.
    if (transfer.state != .parked or transfer.state.parked != .intercept_auth) {
        return cmd.sendError(-32000, "Invalid InterceptionId.", .{});
    }
    _ = intercept_state.remove(intercept_id);

    log.debug(.cdp, "request intercept", .{
        .state = "continue with auth",
        .id = transfer.id,
        .response = params.authChallengeResponse.response,
    });

    // Like Chrome, Default and CancelAuth give up on the challenge and let
    // the page see the 401/407 that raised it.
    const response = params.authChallengeResponse;
    const credentials: ?http.AuthCredentials = if (response.response == .ProvideCredentials)
        .{ .username = response.username, .password = response.password }
    else
        null;
    try client.answerAuthChallenge(transfer, credentials);
    return cmd.sendResult(null, .{});
}

fn fulfillRequest(cmd: *CDP.Command) !void {
    const intercept_state = interceptState(cmd.cdp, try commandOwner(cmd));

    const params = (try cmd.params(struct {
        requestId: []const u8, // "INT-{d}"
        responseCode: u16,
        responseHeaders: ?[]const http.Header = null,
        binaryResponseHeaders: ?[]const u8 = null,
        body: ?[]const u8 = null,
        responsePhrase: ?[]const u8 = null,
    })) orelse return error.InvalidParams;

    if (params.binaryResponseHeaders != null) {
        log.debug(.not_implemented, "Fetch.fulfillRequest", .{ .param = "binaryResponseHeaders" });
        return error.NotImplemented;
    }

    const client = &cmd.cdp.browser.http_client;
    const intercept_id = try idFromRequestId(params.requestId);

    const transfer_id = intercept_state.remove(intercept_id) orelse return error.RequestNotFound;
    const transfer = pausedTransfer(client, transfer_id) orelse {
        log.debug(.cdp, "intercept lookup miss", .{ .id = transfer_id, .op = "fulfill" });
        return cmd.sendResult(null, .{});
    };

    log.debug(.cdp, "request intercept", .{
        .state = "fulfilled",
        .id = transfer.id,
        .url = transfer.req.url,
        .status = params.responseCode,
        .body = params.body != null,
    });

    var body: ?[]const u8 = null;
    if (params.body) |b| {
        const decoder = std.base64.standard.Decoder;
        const buf = try transfer.arena.alloc(u8, try decoder.calcSizeForSlice(b));
        try decoder.decode(buf, b);
        body = buf;
    }

    try client.fulfillIntercepted(transfer, params.responseCode, params.responseHeaders orelse &.{}, body);
    return cmd.sendResult(null, .{});
}

fn failRequest(cmd: *CDP.Command) !void {
    const intercept_state = interceptState(cmd.cdp, try commandOwner(cmd));
    const params = (try cmd.params(struct {
        requestId: []const u8, // "INT-{d}"
        errorReason: network.ErrorReason,
    })) orelse return error.InvalidParams;

    const client = &cmd.cdp.browser.http_client;
    const intercept_id = try idFromRequestId(params.requestId);

    const transfer_id = intercept_state.remove(intercept_id) orelse return error.RequestNotFound;
    const transfer = pausedTransfer(client, transfer_id) orelse {
        log.debug(.cdp, "intercept lookup miss", .{ .id = transfer_id, .op = "fail" });
        return cmd.sendResult(null, .{});
    };

    defer transfer.abortParked(params.errorReason.toError());

    log.info(.cdp, "request intercept", .{
        .state = "fail",
        .id = transfer.id,
        .url = transfer.req.url,
        .reason = params.errorReason,
    });
    return cmd.sendResult(null, .{});
}

pub fn requestAuthRequired(arena: Allocator, target: *CDP.Target, intercept: *const Notification.RequestAuthRequired) !void {
    const layer = Layer.ofTarget(target) orelse return;
    // Auth challenges are only surfaced for requests the patterns select.
    if (!layer.pausesRequest(intercept.transfer)) {
        return;
    }
    try pauseAuth(arena, target.cdp, layer, intercept.transfer);
    intercept.wait_for_interception.* = true;
}

// We keep it around to wait for modifications to the request.
// NOTE: we assume whomever created the request created it with a lifetime of the Page.
// TODO: What to do when receiving replies for a previous frame's requests?
fn pauseAuth(arena: Allocator, cdp: *CDP, layer: Layer, transfer: *HttpClient.Transfer) !void {
    const challenge = transfer._auth_challenge orelse return error.NullAuthChallenge;
    const intercept_id = try layer.state.put(transfer.id);
    errdefer _ = layer.state.remove(intercept_id);
    const request = &transfer.req;

    try cdp.sendEvent("Fetch.authRequired", .{
        .requestId = &id.toInterceptId(intercept_id),
        .frameId = &id.toFrameId(request.frame_id),
        .request = network.RequestWriter.init(arena, transfer, layer.postDataLimit()),
        .resourceType = fetchResourceType(request.resource_type),
        .authChallenge = .{
            .origin = "", // TODO get origin, could be the proxy address for example.
            .source = if (challenge.source) |s| (if (s == .server) "Server" else "Proxy") else "",
            .scheme = if (challenge.scheme) |s| (if (s == .digest) "digest" else "basic") else "",
            .realm = challenge.realm orelse "",
        },
        .networkId = &id.toRequestId(transfer),
    }, .{ .session_id = layer.session_id });

    log.debug(.cdp, "request auth required", .{
        .state = "paused",
        .id = transfer.id,
        .url = transfer.req.url,
        .browser = layer.target == null,
    });
    // Await continueWithAuth
}

// The CDP Network.ErrorReason for a network failure paused at the response
// stage. Failed is CDP's own generic reason, for failures it has no narrower
// value for (TLS, protocol and size errors among them).
fn cdpErrorReason(err: anyerror) network.ErrorReason {
    return switch (err) {
        error.OperationTimedout => .TimedOut,
        error.CouldntResolveHost, error.CouldntResolveProxy => .NameNotResolved,
        error.CouldntConnect => .ConnectionFailed,
        error.GotNothing => .ConnectionClosed,
        error.SendError, error.RecvError => .ConnectionReset,
        else => .Failed,
    };
}

fn fetchResourceType(resource_type: HttpClient.Request.ResourceType) []const u8 {
    return @tagName(InterceptState.cdpResourceType(resource_type));
}

// Get u32 from requestId which is formatted as: "INT-{d}"
fn idFromRequestId(request_id: []const u8) !u32 {
    if (!std.mem.startsWith(u8, request_id, "INT-")) {
        return error.InvalidParams;
    }
    return std.fmt.parseInt(u32, request_id[4..], 10) catch return error.InvalidParams;
}

// Stored in a Target, and in CDP for a browser session. Holds the `Fetch.enable` patterns and maps intercept ids to
// *transfer ids* (not *Transfer pointers) of paused transfers waiting for CDP
// continueRequest/fulfillRequest/failRequest/continueWithAuth. Anyone resolving
// an entry must look the transfer up via `Client.findTransfer(id)` — if the
// transfer has been destroyed out-of-band (e.g. frame shutdown), the lookup
// returns null.
pub const InterceptState = struct {
    allocator: Allocator,
    next_id: u32 = 1,
    waiting: std.AutoArrayHashMapUnmanaged(u32, u32),
    patterns: []const Pattern = &.{},

    const Pattern = struct {
        url: []const u8,
        resource_type: ?ResourceType,
        stage: RequestStage,
    };

    pub fn init(allocator: Allocator) !InterceptState {
        return .{
            .waiting = .empty,
            .allocator = allocator,
        };
    }

    pub fn put(self: *InterceptState, transfer_id: u32) !u32 {
        const intercept_id = self.next_id;
        try self.waiting.put(self.allocator, intercept_id, transfer_id);
        self.next_id +%= 1;
        return intercept_id;
    }

    // The transfer id an intercept id holds, leaving the entry in place.
    pub fn get(self: *const InterceptState, intercept_id: u32) ?u32 {
        return self.waiting.get(intercept_id);
    }

    // Returns the transfer id if the intercept id was present and removed.
    pub fn remove(self: *InterceptState, intercept_id: u32) ?u32 {
        const entry = self.waiting.fetchSwapRemove(intercept_id) orelse return null;
        return entry.value;
    }

    pub fn deinit(self: *InterceptState) void {
        self.clearPatterns();
        self.waiting.deinit(self.allocator);
    }

    pub fn pendingIntercepts(self: *const InterceptState) []u32 {
        return self.waiting.values();
    }

    pub fn setPatterns(self: *InterceptState, patterns: ?[]const RequestPattern) !void {
        self.clearPatterns();

        const source: []const RequestPattern = patterns orelse &.{.{}};

        const owned = try self.allocator.alloc(Pattern, source.len);
        var initialized: usize = 0;
        errdefer {
            for (owned[0..initialized]) |pattern| {
                self.allocator.free(pattern.url);
            }
            self.allocator.free(owned);
        }
        for (source) |pattern| {
            owned[initialized] = .{
                .url = try self.allocator.dupe(u8, pattern.urlPattern),
                .resource_type = pattern.resourceType,
                .stage = pattern.requestStage,
            };
            initialized += 1;
        }
        self.patterns = owned;
    }

    pub fn clearPatterns(self: *InterceptState) void {
        for (self.patterns) |pattern| {
            self.allocator.free(pattern.url);
        }
        self.allocator.free(self.patterns);
        self.patterns = &.{};
    }

    pub fn matches(self: *const InterceptState, stage: RequestStage, url: []const u8, resource_type: HttpClient.Request.ResourceType) bool {
        for (self.patterns) |pattern| {
            if (pattern.stage != stage) {
                continue;
            }
            if (pattern.resource_type) |rt| {
                const wanted: ResourceType = switch (rt) {
                    .Fetch, .EventSource => .XHR,
                    else => rt,
                };
                if (wanted != cdpResourceType(resource_type)) {
                    continue;
                }
            }
            if (wildcardMatch(pattern.url, url)) {
                return true;
            }
        }
        return false;
    }

    // Unlike the Network domain, Chrome's Fetch domain doesn't tell XHR,
    // fetch() and EventSource apart (they are all Blink's kXhr): they pause as
    // XHR, and a pattern for any one of the three matches all of them.
    fn cdpResourceType(resource_type: HttpClient.Request.ResourceType) ResourceType {
        return switch (resource_type) {
            .document => .Document,
            .xhr, .fetch, .eventsource => .XHR,
            .script, .worker => .Script,
            .stylesheet => .Stylesheet,
            .image => .Image,
            .audio, .video => .Media,
            .text_track => .TextTrack,
            .beacon => .Ping,
            .download => .Other,
        };
    }

    // RequestPattern.urlPattern semantics: '*' matches zero or more characters,
    // '?' exactly one, '\' escapes the next character.
    // https://research.swtch.com/glob
    fn wildcardMatch(pattern: []const u8, value: []const u8) bool {
        var value_index: usize = 0;
        var pattern_index: usize = 0;
        // Position just past the most recent '*', and the value position it was
        // matched against; on a mismatch we retry from there with the star
        // consuming one more character.
        var star_index: ?usize = null;
        var star_value_index: usize = 0;

        while (value_index < value.len) {
            if (pattern_index < pattern.len) {
                switch (pattern[pattern_index]) {
                    '*' => {
                        pattern_index += 1;
                        star_index = pattern_index;
                        star_value_index = value_index;
                        continue;
                    },
                    '?' => {
                        pattern_index += 1;
                        value_index += 1;
                        continue;
                    },
                    else => |c| {
                        var literal = c;
                        var advance: usize = 1;
                        if (c == '\\' and pattern_index + 1 < pattern.len) {
                            literal = pattern[pattern_index + 1];
                            advance = 2;
                        }
                        if (literal == value[value_index]) {
                            pattern_index += advance;
                            value_index += 1;
                            continue;
                        }
                    },
                }
            }

            const star = star_index orelse return false;
            pattern_index = star;
            star_value_index += 1;
            value_index = star_value_index;
        }

        while (pattern_index < pattern.len and pattern[pattern_index] == '*') {
            pattern_index += 1;
        }
        return pattern_index == pattern.len;
    }
};

const testing = @import("../testing.zig");
const js = @import("../../../browser/js/js.zig");
const repeat = @import("../../../string.zig").repeat;
test "cdp.Fetch: interception events belong to the enabling session" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{
        .session_id = "SID-PRIMARY",
        .target_id = "TID-000000000B".*,
    });
    const target = try testing.firstTarget(bc);
    _ = try bc.attachSession(target, "SID-AUX", null, &bc.cdp.link);

    try ctx.processMessage(.{
        .id = 1,
        .method = "Fetch.enable",
        .sessionId = "SID-AUX",
    });
    try testing.expect(std.mem.eql(u8, "SID-AUX", target.fetch_session_id.?));
    try ctx.expectSentResult(null, .{ .id = 1, .session_id = "SID-AUX" });

    try ctx.processMessage(.{
        .id = 2,
        .method = "Fetch.disable",
        .sessionId = "SID-PRIMARY",
    });
    try testing.expect(std.mem.eql(u8, "SID-AUX", target.fetch_session_id.?));

    try ctx.processMessage(.{
        .id = 3,
        .method = "Fetch.disable",
        .sessionId = "SID-AUX",
    });
    try testing.expectEqual(null, target.fetch_session_id);
}

test "cdp.Fetch: InterceptState issues a fresh id per pause" {
    var state = try InterceptState.init(testing.allocator);
    defer state.deinit();

    const first = try state.put(7);
    const second = try state.put(7);
    try testing.expectEqual(false, first == second);
    try testing.expectEqual(2, state.pendingIntercepts().len);
    try testing.expectEqual(7, state.pendingIntercepts()[0]);

    try testing.expectEqual(7, state.remove(first).?);
    try testing.expectEqual(null, state.remove(first));
    try testing.expectEqual(7, state.remove(second).?);
    try testing.expectEqual(null, state.remove(second));
}

test "cdp.Fetch: wildcardMatch" {
    // exact, case-sensitive
    try testing.expect(InterceptState.wildcardMatch("http://h/a/b", "http://h/a/b"));
    try testing.expectEqual(false, InterceptState.wildcardMatch("http://h/a/b", "http://h/a/bc"));
    try testing.expectEqual(false, InterceptState.wildcardMatch("http://h/a/b", "http://H/a/b"));

    // '*' = zero or more
    try testing.expect(InterceptState.wildcardMatch("*", ""));
    try testing.expect(InterceptState.wildcardMatch("*", "http://h/"));
    try testing.expect(InterceptState.wildcardMatch("**a", "a"));
    try testing.expect(InterceptState.wildcardMatch("a*", "a"));
    try testing.expectEqual(false, InterceptState.wildcardMatch("a*", ""));
    try testing.expect(InterceptState.wildcardMatch("*://*/api/*", "http://127.0.0.1:18086/api/get?pageSize=1"));
    try testing.expect(InterceptState.wildcardMatch("*://*/api/*", "http://127.0.0.1:18086/api/post"));
    try testing.expectEqual(false, InterceptState.wildcardMatch("*://*/api/*", "http://127.0.0.1:18086/"));
    try testing.expectEqual(false, InterceptState.wildcardMatch("*://*/api/*", "http://127.0.0.1:18086/apiary"));
    try testing.expect(InterceptState.wildcardMatch("*api*", "http://h/api/x"));
    try testing.expectEqual(false, InterceptState.wildcardMatch("*api*", "http://h/index.html"));
    // backtracking past a greedy star
    try testing.expect(InterceptState.wildcardMatch("*a*b?c", "xxaxxbYc"));
    try testing.expectEqual(false, InterceptState.wildcardMatch("*a*b?c", "xxaxxbc"));

    // '?' = exactly one
    try testing.expect(InterceptState.wildcardMatch("http://h/?.json", "http://h/a.json"));
    try testing.expectEqual(false, InterceptState.wildcardMatch("http://h/?.json", "http://h/ab.json"));
    try testing.expectEqual(false, InterceptState.wildcardMatch("http://h/?.json", "http://h/.json"));
    try testing.expectEqual(false, InterceptState.wildcardMatch("a?", "a"));

    // '\' escapes the next character; a trailing '\' is literal
    try testing.expect(InterceptState.wildcardMatch("http://h/a\\?b=1", "http://h/a?b=1"));
    try testing.expectEqual(false, InterceptState.wildcardMatch("http://h/a\\?b=1", "http://h/aXb=1"));
    try testing.expect(InterceptState.wildcardMatch("http://h/\\*", "http://h/*"));
    try testing.expectEqual(false, InterceptState.wildcardMatch("http://h/\\*", "http://h/x"));
    try testing.expect(InterceptState.wildcardMatch("*\\\\", "a\\"));
    try testing.expect(InterceptState.wildcardMatch("abc\\", "abc\\"));
    try testing.expectEqual(false, InterceptState.wildcardMatch("abc\\", "abc"));
}

test "cdp.Fetch: InterceptState patterns" {
    var state = try InterceptState.init(testing.allocator);
    defer state.deinit();

    // disabled: nothing is paused
    try testing.expectEqual(false, state.matches(.Request, "http://h/", .document));

    // omitted patterns = every request
    try state.setPatterns(null);
    try testing.expect(state.matches(.Request, "http://h/", .document));
    try testing.expect(state.matches(.Request, "http://h/x.js", .script));

    // an explicit empty list = no request
    try state.setPatterns(&.{});
    try testing.expectEqual(false, state.matches(.Request, "http://h/", .document));

    try state.setPatterns(&.{
        .{ .urlPattern = "*/api/*", .resourceType = .XHR },
        .{ .urlPattern = "*.css", .requestStage = .Response },
    });
    try testing.expectEqual(2, state.patterns.len);
    try testing.expect(state.matches(.Request, "http://h/api/x", .xhr));
    // Like Chrome, XHR also covers fetch() and EventSource
    try testing.expect(state.matches(.Request, "http://h/api/x", .fetch));
    try testing.expect(state.matches(.Request, "http://h/api/x", .eventsource));
    try testing.expectEqual(false, state.matches(.Request, "http://h/api/x", .script));
    try testing.expectEqual(false, state.matches(.Request, "http://h/other", .xhr));
    // A pattern pauses only at its own stage
    try testing.expect(state.matches(.Response, "http://h/a.css", .stylesheet));
    try testing.expectEqual(false, state.matches(.Request, "http://h/a.css", .stylesheet));
    try testing.expectEqual(false, state.matches(.Response, "http://h/api/x", .xhr));

    state.clearPatterns();
    try testing.expectEqual(false, state.matches(.Request, "http://h/api/x", .xhr));
}

test "cdp.Fetch: enable compiles patterns, disable clears them" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{
        .session_id = "SID-P",
        .target_id = "TID-000000000B".*,
    });

    try ctx.processMessage(.{
        .id = 1,
        .method = "Fetch.enable",
        .params = .{ .patterns = .{
            .{ .urlPattern = "*/json/*", .resourceType = "Fetch" },
            .{ .urlPattern = "http://h/exact" },
        } },
        .sessionId = "SID-P",
    });
    try ctx.expectSentResult(null, .{ .id = 1, .session_id = "SID-P" });
    const target = try testing.firstTarget(bc);
    try testing.expectEqual(2, target.intercept_state.patterns.len);
    try testing.expect(target.intercept_state.matches(.Request, "http://h/json/a", .fetch));
    try testing.expect(target.intercept_state.matches(.Request, "http://h/json/a", .xhr));
    try testing.expectEqual(false, target.intercept_state.matches(.Request, "http://h/json/a", .script));
    try testing.expect(target.intercept_state.matches(.Request, "http://h/exact", .xhr));
    try testing.expectEqual(false, target.intercept_state.matches(.Request, "http://h/", .document));

    // re-enable without patterns = catch-all
    try ctx.processMessage(.{ .id = 2, .method = "Fetch.enable", .sessionId = "SID-P" });
    try ctx.expectSentResult(null, .{ .id = 2, .session_id = "SID-P" });
    try testing.expect(target.intercept_state.matches(.Request, "http://h/", .document));

    // explicit empty list = pause nothing; rejected when auth handling is on
    try ctx.processMessage(.{ .id = 3, .method = "Fetch.enable", .params = .{ .patterns = .{} }, .sessionId = "SID-P" });
    try ctx.expectSentResult(null, .{ .id = 3, .session_id = "SID-P" });
    try testing.expectEqual(false, target.intercept_state.matches(.Request, "http://h/", .document));
    try ctx.processMessage(.{ .id = 4, .method = "Fetch.enable", .params = .{ .patterns = .{}, .handleAuthRequests = true }, .sessionId = "SID-P" });
    try ctx.expectSentError(-32602, "Can't specify empty patterns with handleAuth set", .{ .id = 4 });

    try ctx.processMessage(.{ .id = 5, .method = "Fetch.disable", .sessionId = "SID-P" });
    try testing.expectEqual(0, target.intercept_state.patterns.len);
    try testing.expectEqual(false, target.intercept_state.matches(.Request, "http://h/", .document));
}

// Response-stage tests drive real requests against the test server and read
// the outcome through the request's own callbacks.
const ResponseStageProbe = struct {
    streaming: bool = false,
    // No page: like a CorsGate or RobotsGate fetch, no page teardown aborts it.
    ownerless: bool = false,
    status: u16 = 0,
    body: std.ArrayList(u8) = .empty,
    done: bool = false,
    err: ?anyerror = null,

    fn deinit(self: *ResponseStageProbe) void {
        self.body.deinit(testing.allocator);
    }

    fn headerCallback(transfer: *HttpClient.Transfer) !HttpClient.Transfer.HeaderResult {
        const self: *ResponseStageProbe = @ptrCast(@alignCast(transfer.req.ctx));
        self.status = transfer.responseStatus() orelse 0;
        return .proceed;
    }

    fn streamCallback(transfer: *HttpClient.Transfer, data: []const u8) !void {
        const self: *ResponseStageProbe = @ptrCast(@alignCast(transfer.req.ctx));
        try self.body.appendSlice(testing.allocator, data);
    }

    fn doneCallback(transfer: *HttpClient.Transfer) !void {
        const self: *ResponseStageProbe = @ptrCast(@alignCast(transfer.req.ctx));
        if (!self.streaming) {
            try self.body.appendSlice(testing.allocator, transfer.responseBody());
        }
        self.done = true;
    }

    fn errorCallback(raw: *anyopaque, err: anyerror) void {
        const self: *ResponseStageProbe = @ptrCast(@alignCast(raw));
        self.err = err;
    }

    fn start(self: *ResponseStageProbe, bc: *CDP.BrowserContext, url: [:0]const u8) !void {
        const frame_id = if (self.ownerless) 0 else (try bc.session.createPage()).frame_id;
        try bc.cdp.browser.http_client.request(.{
            .frame_id = frame_id,
            .loader_id = 7,
            .method = .GET,
            .url = url,
            .origin = (try testing.firstTarget(bc)).security_origin,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = .script,
            .notification = bc.session.notification,
            .ctx = self,
            .header_callback = headerCallback,
            .stream_callback = if (self.streaming) streamCallback else null,
            .done_callback = doneCallback,
            .error_callback = errorCallback,
            .shutdown_callback = HttpClient.noopShutdown,
        }, null);
    }

    // Ticks the client until `count` transfers are parked for interception.
    fn tickUntilPaused(bc: *CDP.BrowserContext, count: usize) !void {
        const client = &bc.cdp.browser.http_client;
        for (0..100) |_| {
            if (client.intercepted >= count) return;
            _ = try client.tick(20);
        }
        return error.NeverPaused;
    }

    // Ticks the client until the request's done or error callback has run.
    fn tickUntilSettled(self: *const ResponseStageProbe, bc: *CDP.BrowserContext) !void {
        const client = &bc.cdp.browser.http_client;
        for (0..100) |_| {
            if (self.done or self.err != null) return;
            _ = try client.tick(20);
        }
        return error.NeverSettled;
    }
};

// The params of the Fetch.requestPaused event carrying `request_id`.
fn sentPausedParams(ctx: anytype, request_id: []const u8) !std.json.ObjectMap {
    for (ctx.received.items) |message| {
        const method = message.object.get("method") orelse continue;
        if (!std.mem.eql(u8, method.string, "Fetch.requestPaused")) continue;
        const params = message.object.get("params").?.object;
        if (std.mem.eql(u8, params.get("requestId").?.string, request_id)) return params;
    }
    return error.PausedEventNotSent;
}

// A Fetch command with no session is the browser's: a page's goes through its
// session, here the first target's.
fn pageSessionId(ctx: anytype) []const u8 {
    return ctx.cdp().browser_context.?.targets.items[0].session_id.?;
}

fn enableResponseStage(ctx: anytype) !void {
    try ctx.processMessage(.{
        .id = 1,
        .method = "Fetch.enable",
        .sessionId = pageSessionId(ctx),
        .params = .{ .patterns = .{.{ .urlPattern = "*", .requestStage = "Response" }} },
    });
    try ctx.expectSentResult(null, .{ .id = 1 });
}

test "cdp.Fetch: response stage pauses a final response and continueResponse delivers it" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RS", .session_id = "SID-RS" });
    try enableResponseStage(&ctx);

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.expectSentEvent("Fetch.requestPaused", .{
        .requestId = "INT-0000000001",
        .request = .{ .url = "http://127.0.0.1:9582/xhr" },
        .resourceType = "Script",
        .responseStatusCode = 200,
    }, .{ .session_id = "SID-RS" });
    const paused = try sentPausedParams(&ctx, "INT-0000000001");
    try testing.expectEqual(null, paused.get("responseErrorReason"));
    var has_content_type = false;
    for (paused.get("responseHeaders").?.array.items) |header| {
        if (std.mem.eql(u8, header.object.get("name").?.string, "content-type")) {
            has_content_type = std.mem.eql(u8, header.object.get("value").?.string, "text/html; charset=utf-8");
        }
    }
    try testing.expect(has_content_type);

    // Paused means not delivered: the consumer has seen nothing yet.
    try testing.expectEqual(false, probe.done);
    try testing.expectEqual(0, probe.body.items.len);

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.getResponseBody", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000001" } });
    // repeat("1234567890", 10), base64 like Chrome even for text
    try ctx.expectSentResult(.{ .body = "MTIzNDU2Nzg5MDEyMzQ1Njc4OTAxMjM0NTY3ODkwMTIzNDU2Nzg5MDEyMzQ1Njc4OTAxMjM0NTY3ODkwMTIzNDU2Nzg5MDEyMzQ1Njc4OTAxMjM0NTY3ODkwMTIzNDU2Nzg5MA==", .base64Encoded = true }, .{ .id = 2 });

    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueResponse", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 3 });

    try probe.tickUntilSettled(bc);
    try testing.expectEqual(null, probe.err);
    try testing.expect(probe.done);
    try testing.expectEqualSlices(u8, repeat("1234567890", 10), probe.body.items);
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

test "cdp.Fetch: response stage reports a non-UTF-8 status text and headers as strings" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RS", .session_id = "SID-RS" });
    try enableResponseStage(&ctx);

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/latin1_response");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    // Latin-1 is transcoded to UTF-8, not written as an array of numbers.
    try ctx.expectSentEvent("Fetch.requestPaused", .{
        .requestId = "INT-0000000001",
        .responseStatusCode = 200,
        .responseStatusText = "Caf\xC3\xA9",
    }, .{ .session_id = "SID-RS" });
    var latin1_value: ?[]const u8 = null;
    var latin1_name = false;
    for ((try sentPausedParams(&ctx, "INT-0000000001")).get("responseHeaders").?.array.items) |header| {
        const name = header.object.get("name").?;
        const value = header.object.get("value").?;
        try testing.expect(name == .string and value == .string);
        if (std.mem.eql(u8, name.string, "x-latin1")) latin1_value = value.string;
        if (std.mem.eql(u8, name.string, "x-caf\xC3\xA9")) latin1_name = true;
    }
    try testing.expectEqualSlices(u8, "La\xC2\xA0Paz", latin1_value.?);
    try testing.expect(latin1_name);

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueResponse", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try probe.tickUntilSettled(bc);
    try testing.expectEqual(null, probe.err);
    try testing.expectEqualSlices(u8, "latin1", probe.body.items);
}

test "cdp.Fetch: response stage failRequest fails the request without delivering it" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RS", .session_id = "SID-RS" });
    try enableResponseStage(&ctx);

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.failRequest", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000001", .errorReason = "Aborted" } });
    try ctx.expectSentResult(null, .{ .id = 2 });

    try probe.tickUntilSettled(bc);
    try testing.expectEqual(error.TransferCanceled, probe.err.?);
    try testing.expectEqual(false, probe.done);
    try testing.expectEqual(0, probe.body.items.len);
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

test "cdp.Fetch: response stage fulfillRequest replaces the response" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RS", .session_id = "SID-RS" });
    try enableResponseStage(&ctx);

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.processMessage(.{
        .id = 2,
        .method = "Fetch.fulfillRequest",
        .sessionId = "SID-RS",
        .params = .{
            .requestId = "INT-0000000001",
            .responseCode = 200,
            .responseHeaders = &[_]http.Header{.{ .name = "content-type", .value = "text/plain" }},
            .body = "ZnVsZmlsbGVk", // "fulfilled"
        },
    });
    try ctx.expectSentResult(null, .{ .id = 2 });

    try probe.tickUntilSettled(bc);
    try testing.expectEqual(null, probe.err);
    try testing.expectEqualSlices(u8, "fulfilled", probe.body.items);
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

test "cdp.Fetch: fulfillRequest stores the response's cookies" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-FC", .session_id = "SID-FC", .target_id = "TID-FC-0000000".*, .url = "hi.html" });
    try ctx.processMessage(.{ .id = 1, .method = "Fetch.enable", .sessionId = "SID-FC" });
    try ctx.expectSentResult(null, .{ .id = 1 });

    {
        const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec("location.href = 'hi.html?fulfilled'", null);
    }
    try ctx.expectSentEvent("Fetch.requestPaused", .{ .requestId = "INT-0000000001" }, .{});
    try ctx.processMessage(.{
        .id = 2,
        .method = "Fetch.fulfillRequest",
        .sessionId = "SID-FC",
        .params = .{
            .requestId = "INT-0000000001",
            .responseCode = 200,
            .responseHeaders = &[_]http.Header{
                .{ .name = "Content-Type", .value = "text/html" },
                .{ .name = "Set-Cookie", .value = "a=1; Path=/" },
                .{ .name = "Set-Cookie", .value = "b=2; Path=/; HttpOnly" },
            },
            // <script>window.atParse = document.cookie</script>
            .body = "PHNjcmlwdD53aW5kb3cuYXRQYXJzZSA9IGRvY3VtZW50LmNvb2tpZTwvc2NyaXB0Pg==",
        },
    });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try testing.waitForPage(bc);

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const at_parse = try ls.local.exec("window.atParse", null);
    try testing.expectEqual("a=1", try at_parse.toStringSlice());
    try testing.expectEqual(2, bc.session.cookie_jar.len);
}

test "cdp.Fetch: response stage getResponseBody returns a binary body byte-exact" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RS", .session_id = "SID-RS" });
    try enableResponseStage(&ctx);

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/images/small.png");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    // The bytes the test server sends for /images/small.png.
    const png = @embedFile("../../../browser/tests/fixtures/images/320x240.png");
    var encoded: [std.base64.standard.Encoder.calcSize(png.len)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&encoded, png);

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.getResponseBody", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(.{ .body = &encoded, .base64Encoded = true }, .{ .id = 2 });

    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueResponse", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try probe.tickUntilSettled(bc);
    try testing.expectEqualSlices(u8, png, probe.body.items);
}

test "cdp.Fetch: response stage pauses a redirect response, then the response it leads to" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RS", .session_id = "SID-RS" });
    try enableResponseStage(&ctx);

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr/redirect");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.expectSentEvent("Fetch.requestPaused", .{
        .requestId = "INT-0000000001",
        .request = .{ .url = "http://127.0.0.1:9582/xhr/redirect" },
        .responseStatusCode = 302,
    }, .{ .session_id = "SID-RS" });
    var location: ?[]const u8 = null;
    for ((try sentPausedParams(&ctx, "INT-0000000001")).get("responseHeaders").?.array.items) |header| {
        if (std.mem.eql(u8, header.object.get("name").?.string, "location")) {
            location = header.object.get("value").?.string;
        }
    }
    try testing.expectEqualSlices(u8, "http://127.0.0.1:9582/xhr", location.?);

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.getResponseBody", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentError(-32000, "Can only get response body on requests captured after headers received.", .{ .id = 2 });

    // Releasing the redirect follows it; the redirected request's response pauses in turn.
    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueResponse", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.expectSentEvent("Fetch.requestPaused", .{
        .requestId = "INT-0000000002",
        .request = .{ .url = "http://127.0.0.1:9582/xhr" },
        .responseStatusCode = 200,
    }, .{ .session_id = "SID-RS" });

    try ctx.processMessage(.{ .id = 4, .method = "Fetch.continueResponse", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000002" } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try probe.tickUntilSettled(bc);
    try testing.expectEqual(null, probe.err);
    try testing.expectEqualSlices(u8, repeat("1234567890", 10), probe.body.items);
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

test "cdp.Fetch: response stage continueRequest ignores request overrides, but a url replaces a redirect's Location" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RS", .session_id = "SID-RS" });
    try enableResponseStage(&ctx);

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr/redirect");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "SID-RS", .params = .{
        .requestId = "INT-0000000001",
        .url = "http://127.0.0.1:9582/images/small.png",
        .method = "POST",
    } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.expectSentEvent("Fetch.requestPaused", .{
        .requestId = "INT-0000000002",
        .request = .{ .url = "http://127.0.0.1:9582/images/small.png", .method = "GET" },
    }, .{ .session_id = "SID-RS" });

    // Not a redirect: the url is ignored, like the rest.
    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueRequest", .sessionId = "SID-RS", .params = .{
        .requestId = "INT-0000000002",
        .url = "http://127.0.0.1:9582/xhr",
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try probe.tickUntilSettled(bc);
    try testing.expectEqual(null, probe.err);
    try testing.expectEqual(@embedFile("../../../browser/tests/fixtures/images/320x240.png").len, probe.body.items.len);
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

test "cdp.Fetch: continueRequest interceptResponse pauses the response without a Response pattern" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RS", .session_id = "SID-RS" });
    try ctx.processMessage(.{ .id = 1, .method = "Fetch.enable", .sessionId = "SID-RS", .params = .{ .patterns = .{.{ .urlPattern = "*" }} } });
    try ctx.expectSentResult(null, .{ .id = 1 });

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000001", .interceptResponse = true } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.expectSentEvent("Fetch.requestPaused", .{
        .requestId = "INT-0000000002",
        .request = .{ .url = "http://127.0.0.1:9582/xhr" },
        .responseStatusCode = 200,
    }, .{ .session_id = "SID-RS" });
    try testing.expectEqual(false, probe.done);

    try ctx.processMessage(.{ .id = 3, .method = "Fetch.getResponseBody", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000002" } });
    try ctx.expectSentResult(.{ .body = "MTIzNDU2Nzg5MDEyMzQ1Njc4OTAxMjM0NTY3ODkwMTIzNDU2Nzg5MDEyMzQ1Njc4OTAxMjM0NTY3ODkwMTIzNDU2Nzg5MDEyMzQ1Njc4OTAxMjM0NTY3ODkwMTIzNDU2Nzg5MA==", .base64Encoded = true }, .{ .id = 3 });

    try ctx.processMessage(.{ .id = 4, .method = "Fetch.continueResponse", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000002" } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try probe.tickUntilSettled(bc);
    try testing.expectEqual(null, probe.err);
    try testing.expectEqualSlices(u8, repeat("1234567890", 10), probe.body.items);
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

test "cdp.Fetch: continueRequest interceptResponse covers one hop, its redirect included" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RS", .session_id = "SID-RS" });
    try ctx.processMessage(.{ .id = 1, .method = "Fetch.enable", .sessionId = "SID-RS", .params = .{ .patterns = .{.{ .urlPattern = "*" }} } });
    try ctx.expectSentResult(null, .{ .id = 1 });

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr/redirect");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000001", .interceptResponse = true } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.expectSentEvent("Fetch.requestPaused", .{
        .requestId = "INT-0000000002",
        .request = .{ .url = "http://127.0.0.1:9582/xhr/redirect" },
        .responseStatusCode = 302,
    }, .{ .session_id = "SID-RS" });

    // Following the redirect starts a new hop: its request pauses, and
    // without a new interceptResponse its response does not.
    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueResponse", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000002" } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.expectSentEvent("Fetch.requestPaused", .{
        .requestId = "INT-0000000003",
        .request = .{ .url = "http://127.0.0.1:9582/xhr" },
    }, .{ .session_id = "SID-RS" });
    try testing.expectEqual(null, (try sentPausedParams(&ctx, "INT-0000000003")).get("responseStatusCode"));

    try ctx.processMessage(.{ .id = 4, .method = "Fetch.continueRequest", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000003" } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try probe.tickUntilSettled(bc);
    try testing.expectEqual(null, probe.err);
    try testing.expectEqualSlices(u8, repeat("1234567890", 10), probe.body.items);
    try testing.expectEqual(error.PausedEventNotSent, sentPausedParams(&ctx, "INT-0000000004"));
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

test "cdp.Fetch: continueRequest interceptResponse false skips a matching Response pattern" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RS", .session_id = "SID-RS" });
    try ctx.processMessage(.{ .id = 1, .method = "Fetch.enable", .sessionId = "SID-RS", .params = .{ .patterns = .{
        .{ .urlPattern = "*" },
        .{ .urlPattern = "*", .requestStage = "Response" },
    } } });
    try ctx.expectSentResult(null, .{ .id = 1 });

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000001", .interceptResponse = false } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try probe.tickUntilSettled(bc);
    try testing.expectEqual(null, probe.err);
    try testing.expectEqualSlices(u8, repeat("1234567890", 10), probe.body.items);
    try testing.expectEqual(error.PausedEventNotSent, sentPausedParams(&ctx, "INT-0000000002"));
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

test "cdp.Fetch: response stage pauses a network failure with responseErrorReason" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RS", .session_id = "SID-RS" });
    try enableResponseStage(&ctx);

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    // Nothing listens on port 65534: the connection is refused.
    try probe.start(bc, "http://127.0.0.1:65534/");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.expectSentEvent("Fetch.requestPaused", .{
        .requestId = "INT-0000000001",
        .request = .{ .url = "http://127.0.0.1:65534/" },
        .responseErrorReason = "ConnectionFailed",
    }, .{ .session_id = "SID-RS" });
    const paused = try sentPausedParams(&ctx, "INT-0000000001");
    try testing.expectEqual(null, paused.get("responseStatusCode"));
    try testing.expectEqual(null, paused.get("responseHeaders"));

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.getResponseBody", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentError(-32000, "Can only get response body on requests captured after headers received.", .{ .id = 2 });

    // Releasing it unchanged reports the original failure.
    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueResponse", .sessionId = "SID-RS", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try probe.tickUntilSettled(bc);
    try testing.expectEqual(error.CouldntConnect, probe.err.?);
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

test "cdp.Fetch: response stage does not pause a stream it already delivered" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RS", .session_id = "SID-RS" });
    try enableResponseStage(&ctx);

    var probe: ResponseStageProbe = .{ .streaming = true };
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/sse/simple");
    try probe.tickUntilSettled(bc);

    try testing.expectEqual(null, probe.err);
    try testing.expectEqual(73, probe.body.items.len);
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
    try testing.expectEqual(error.PausedEventNotSent, sentPausedParams(&ctx, "INT-0000000001"));
}

test "cdp.Fetch: closing the browser context releases a response-stage pause" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RS", .session_id = "SID-RS" });
    try enableResponseStage(&ctx);

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    // Never released by CDP: disposing the context must abort it, and the
    // testing allocator fails the test if anything it held leaks.
    ctx.cdp().disposeBrowserContext();
    try testing.expectEqual(false, probe.done);
}

// Like Chrome: once the session that enabled Fetch detaches or disables it, a
// request paused at either stage goes on as if it had never been intercepted.
fn expectPauseReleasedBy(command: anytype) !void {
    for ([_][]const u8{ "Request", "Response" }) |stage| {
        var ctx = try testing.context();
        defer ctx.deinit();
        const bc = try ctx.loadBrowserContext(.{ .id = "BID-RP", .session_id = "SID-RP" });
        try ctx.processMessage(.{
            .id = 1,
            .method = "Fetch.enable",
            .sessionId = "SID-RP",
            .params = .{ .patterns = .{.{ .urlPattern = "*", .requestStage = stage }} },
        });
        try ctx.expectSentResult(null, .{ .id = 1 });

        var probe: ResponseStageProbe = .{};
        defer probe.deinit();
        try probe.start(bc, "http://127.0.0.1:9582/xhr");
        try ResponseStageProbe.tickUntilPaused(bc, 1);
        try ctx.expectSentEvent("Fetch.requestPaused", .{ .requestId = "INT-0000000001" }, .{ .session_id = "SID-RP" });

        try ctx.processMessage(command);
        try ctx.expectSentResult(null, .{ .id = 2 });

        try probe.tickUntilSettled(bc);
        try testing.expectEqual(null, probe.err);
        try testing.expectEqualSlices(u8, repeat("1234567890", 10), probe.body.items);
        try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
    }
}

test "cdp.Fetch: detaching the session that enabled Fetch releases its paused requests" {
    try expectPauseReleasedBy(.{ .id = 2, .method = "Target.detachFromTarget", .params = .{ .sessionId = "SID-RP" } });
}

test "cdp.Fetch: Fetch.disable releases the paused requests" {
    try expectPauseReleasedBy(.{ .id = 2, .method = "Fetch.disable", .sessionId = "SID-RP" });
}

test "cdp.Fetch: Fetch.disable releases a paused synchronous request" {
    inline for ([_][]const u8{ "Request", "Response" }) |stage| {
        var ctx = try testing.context();
        defer ctx.deinit();
        const bc = try ctx.loadBrowserContext(.{ .id = "BID-SW", .session_id = "SID-SW" });
        try enablePageFetch(&ctx, stage);

        try ctx.queueMessage(.{ .id = 2, .method = "Fetch.disable", .sessionId = "SID-SW" });
        try expectSyncFetchCompletes(&ctx, bc, "SID-SW");
        try ctx.expectSentResult(null, .{ .id = 2 });
    }
}

test "cdp.Fetch: Fetch.enable and Fetch.disable keep their order during a synchronous request" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-SW", .session_id = "SID-SW" });
    try enablePageFetch(&ctx, "Request");

    try ctx.queueMessage(.{ .id = 2, .method = "Fetch.enable", .sessionId = "SID-SW" });
    try ctx.queueMessage(.{ .id = 3, .method = "Fetch.disable", .sessionId = "SID-SW" });
    try expectSyncFetchCompletes(&ctx, bc, "SID-SW");
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try testing.expectEqual(null, (try testing.firstTarget(bc)).fetch_session_id);
}

// A blocking script, a stylesheet or a sync XHR: the fetch pumps the inbox
// itself until it completes, so the commands are queued before it starts.
fn expectSyncFetchCompletes(ctx: anytype, bc: *CDP.BrowserContext, paused_on: []const u8) !void {
    const client = &bc.cdp.browser.http_client;
    // else a request that's never released hangs the test
    client.setWaitDeadline(lp.datetime.milliTimestamp(.boot) + 5000);
    defer client.setWaitDeadline(null);

    const transfer = try client.newRequest(.{
        .frame_id = (try bc.session.createPage()).frame_id,
        .loader_id = 7,
        .method = .GET,
        .url = "http://127.0.0.1:9582/xhr",
        .origin = (try testing.firstTarget(bc)).security_origin,
        .credentials_mode = .omit,
        .request_mode = .no_cors,
        .resource_type = .script,
        .notification = bc.session.notification,
        .shutdown_callback = HttpClient.noopShutdown,
    }, null);
    var response = try transfer.submitSync(.{});
    defer response.deinit();

    try testing.expectEqual(200, response.status);
    try testing.expectEqualSlices(u8, repeat("1234567890", 10), response.body.items());
    try testing.expectEqual(0, client.intercepted);
    try ctx.expectSentEvent("Fetch.requestPaused", .{ .requestId = "INT-0000000001" }, .{ .session_id = paused_on });
}

test "cdp.Fetch: a queued detach releases a paused synchronous request, then detaches" {
    // by session, by target, and by the session it's sent through
    inline for (.{
        .{ .id = 2, .method = "Target.detachFromTarget", .params = .{ .sessionId = "SID-SW" } },
        .{ .id = 2, .method = "Target.detachFromTarget", .params = .{ .targetId = "FID-000000000Z" } },
        .{ .id = 2, .method = "Target.detachFromTarget", .sessionId = "SID-SW" },
    }) |detach| {
        inline for ([_][]const u8{ "Request", "Response" }) |stage| {
            var ctx = try testing.context();
            defer ctx.deinit();
            const bc = try ctx.loadBrowserContext(.{ .id = "BID-SW", .session_id = "SID-SW", .target_id = "FID-000000000Z".* });
            try enablePageFetch(&ctx, stage);

            try ctx.queueMessage(detach);
            try expectSyncFetchCompletes(&ctx, bc, "SID-SW");
            try testing.expect(bc.attached_sessions.contains("SID-SW"));

            _ = try bc.cdp.browser.http_client.tick(0);
            try ctx.expectSentResult(null, .{ .id = 2 });
            try testing.expectEqual(false, bc.attached_sessions.contains("SID-SW"));
        }
    }
}

test "cdp.Fetch: a queued detach of a browser session releases a paused synchronous request" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-SW", .session_id = "SID-SW" });
    try enableBrowserFetch(&ctx, "Request");

    try ctx.queueMessage(.{ .id = 2, .method = "Target.detachFromTarget", .params = .{ .sessionId = "BSID-1" } });
    try expectSyncFetchCompletes(&ctx, bc, "BSID-1");
    try testing.expect(bc.cdp.browser_sessions.contains("BSID-1"));

    _ = try bc.cdp.browser.http_client.tick(0);
    try ctx.expectSentResult(null, .{ .id = 2 });
    try testing.expectEqual(false, bc.cdp.browser_sessions.contains("BSID-1"));
}

test "cdp.Fetch: a queued detach keeps its order with Fetch.enable during a synchronous request" {
    {
        // the session's own Fetch.enable, ahead of its detach
        var ctx = try testing.context();
        defer ctx.deinit();
        const bc = try ctx.loadBrowserContext(.{ .id = "BID-SW", .session_id = "SID-SW" });
        try enablePageFetch(&ctx, "Request");

        try ctx.queueMessage(.{ .id = 2, .method = "Fetch.enable", .sessionId = "SID-SW" });
        try ctx.queueMessage(.{ .id = 3, .method = "Target.detachFromTarget", .params = .{ .sessionId = "SID-SW" } });
        try expectSyncFetchCompletes(&ctx, bc, "SID-SW");
    }
    {
        // another session's, behind it
        var ctx = try testing.context();
        defer ctx.deinit();
        const bc = try ctx.loadBrowserContext(.{ .id = "BID-SW", .session_id = "SID-SW" });
        _ = try bc.attachSession(try testing.firstTarget(bc), "SID-NEXT", null, &bc.cdp.link);
        try enablePageFetch(&ctx, "Request");

        try ctx.queueMessage(.{ .id = 2, .method = "Target.detachFromTarget", .params = .{ .sessionId = "SID-SW" } });
        try ctx.queueMessage(.{ .id = 3, .method = "Fetch.enable", .sessionId = "SID-NEXT" });
        try expectSyncFetchCompletes(&ctx, bc, "SID-SW");
        try testing.expectEqualSlices(u8, "SID-NEXT", (try testing.firstTarget(bc)).fetch_session_id.?);
    }
}

// An async request whose error callback pumps the inbox, like an XHR's onerror
// doing a sync XHR.
const InboxPump = struct {
    client: *HttpClient,
    errors: usize = 0,

    fn errorCallback(raw: *anyopaque, _: anyerror) void {
        const self: *InboxPump = @ptrCast(@alignCast(raw));
        self.errors += 1;
        _ = self.client._tick(0, .sync_wait) catch {};
    }

    fn start(self: *InboxPump, bc: *CDP.BrowserContext, url: [:0]const u8) !void {
        try self.client.request(.{
            .frame_id = (try bc.session.createPage()).frame_id,
            .loader_id = 7,
            .method = .GET,
            .url = url,
            .origin = (try testing.firstTarget(bc)).security_origin,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = .xhr,
            .notification = bc.session.notification,
            .ctx = self,
            .error_callback = errorCallback,
            .shutdown_callback = HttpClient.noopShutdown,
        }, null);
    }
};

test "cdp.Fetch: a queued detach whose release pumps the inbox runs once" {
    testing.expectLog(&.{.cdp});

    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-SW", .session_id = "SID-SW" });
    try enablePageFetch(&ctx, "Response");
    const client = &bc.cdp.browser.http_client;

    var pump: InboxPump = .{ .client = client };
    try pump.start(bc, "http://127.0.0.1:9582/xhr/redirect");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    // releasing the redirect fails the request inline
    client.test_fail_submit = error.TestSubmitFailure;
    defer client.test_fail_submit = null;
    try ctx.queueMessage(.{ .id = 2, .method = "Target.detachFromTarget", .params = .{ .sessionId = "SID-SW" } });
    // for the nested drain, and releases nothing itself
    try ctx.queueMessage(.{ .id = 3, .method = "Fetch.getResponseBody", .sessionId = "SID-SW", .params = .{ .requestId = "INT-0000000009" } });
    _ = try client._tick(0, .sync_wait);
    try testing.expectEqual(1, pump.errors);
    try testing.expect(bc.attached_sessions.contains("SID-SW"));

    // the next sync drain leaves it alone, else Fetch would be off again
    try enablePageFetch(&ctx, "Request");
    _ = try client._tick(0, .sync_wait);
    try testing.expect((try testing.firstTarget(bc)).fetch_session_id != null);

    _ = try client.tick(0);
    try testing.expectEqual(true, ctx.inbox.isEmpty());
    try testing.expectEqual(0, ctx.inbox.queuedBytes());
    try testing.expectEqual(false, bc.attached_sessions.contains("SID-SW"));
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ctx.expectSentError(-32000, "Can only get response body on requests captured after headers received.", .{ .id = 3 });
    try testing.expectEqual(1, sentEventCount(&ctx, "Target.detachedFromTarget"));
}

test "cdp.Fetch: a command whose error callback pumps the inbox is dispatched once" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-SW", .session_id = "SID-SW" });
    try enablePageFetch(&ctx, "Request");
    const client = &bc.cdp.browser.http_client;

    var pump: InboxPump = .{ .client = client };
    try pump.start(bc, "http://127.0.0.1:9582/xhr");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    // the redirect can't be followed, which fails the request inline
    try ctx.queueMessage(.{ .id = 2, .method = "Fetch.fulfillRequest", .sessionId = "SID-SW", .params = .{
        .requestId = "INT-0000000001",
        .responseCode = 302,
        .responseHeaders = .{.{ .name = "Location", .value = "http://[" }},
    } });
    try ctx.queueMessage(.{ .id = 3, .method = "Fetch.disable", .sessionId = "SID-SW" });
    _ = try client._tick(0, .sync_wait);

    try testing.expectEqual(1, pump.errors);
    try testing.expectEqual(true, ctx.inbox.isEmpty());
    try testing.expectEqual(0, ctx.inbox.queuedBytes());
    try ctx.expectSentResult(null, .{ .id = 3 });
    var replies: usize = 0;
    for (ctx.received.items) |message| {
        const id_ = message.object.get("id") orelse continue;
        if (id_.integer == 2) replies += 1;
    }
    try testing.expectEqual(1, replies);
}

fn enableAuthHandling(ctx: anytype) !void {
    try ctx.processMessage(.{
        .id = 1,
        .method = "Fetch.enable",
        .sessionId = pageSessionId(ctx),
        .params = .{ .patterns = .{.{ .urlPattern = "*" }}, .handleAuthRequests = true },
    });
    try ctx.expectSentResult(null, .{ .id = 1 });
}

fn sentEventCount(ctx: anytype, method: []const u8) usize {
    var count: usize = 0;
    for (ctx.received.items) |message| {
        const m = message.object.get("method") orelse continue;
        if (std.mem.eql(u8, m.string, method)) count += 1;
    }
    return count;
}

test "cdp.Fetch: a 401 without WWW-Authenticate is delivered, not an auth challenge" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-AU", .session_id = "SID-AU" });
    try enableAuthHandling(&ctx);

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/status/401");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "SID-AU", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 2 });

    try probe.tickUntilSettled(bc);
    try testing.expectEqual(null, probe.err);
    try testing.expect(probe.done);
    try testing.expectEqual(401, probe.status);
    try testing.expectEqual(0, sentEventCount(&ctx, "Fetch.authRequired"));
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

fn expectAuthDeclinedDeliversResponse(decline: anytype) !void {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-AU", .session_id = "SID-AU" });
    try enableAuthHandling(&ctx);

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr/401");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "SID-AU", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.expectSentEvent("Fetch.authRequired", .{
        .requestId = "INT-0000000002",
        .request = .{ .url = "http://127.0.0.1:9582/xhr/401" },
        .authChallenge = .{ .source = "Server", .scheme = "basic", .realm = "test" },
    }, .{ .session_id = "SID-AU" });
    try testing.expectEqual(false, probe.done);

    try ctx.processMessage(decline);
    try ctx.expectSentResult(null, .{ .id = 3 });

    // Like Chrome, declining the challenge delivers the original response.
    try probe.tickUntilSettled(bc);
    try testing.expectEqual(null, probe.err);
    try testing.expect(probe.done);
    try testing.expectEqual(401, probe.status);
    try testing.expectEqualSlices(u8, "No", probe.body.items);
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

test "cdp.Fetch: continueWithAuth Default delivers the 401" {
    try expectAuthDeclinedDeliversResponse(.{ .id = 3, .method = "Fetch.continueWithAuth", .sessionId = "SID-AU", .params = .{
        .requestId = "INT-0000000002",
        .authChallengeResponse = .{ .response = "Default" },
    } });
}

test "cdp.Fetch: continueWithAuth CancelAuth delivers the 401" {
    try expectAuthDeclinedDeliversResponse(.{ .id = 3, .method = "Fetch.continueWithAuth", .sessionId = "SID-AU", .params = .{
        .requestId = "INT-0000000002",
        .authChallengeResponse = .{ .response = "CancelAuth" },
    } });
}

test "cdp.Fetch: detaching the session that enabled Fetch declines its auth challenges" {
    try expectAuthDeclinedDeliversResponse(.{ .id = 3, .method = "Target.detachFromTarget", .params = .{ .sessionId = "SID-AU" } });
}

test "cdp.Fetch: continueWithAuth ProvideCredentials retries, a declined retry delivers the 401" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-AU", .session_id = "SID-AU" });
    try enableAuthHandling(&ctx);

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr/401");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "SID-AU", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    // The test server rejects any credentials: the retry is challenged again.
    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueWithAuth", .sessionId = "SID-AU", .params = .{
        .requestId = "INT-0000000002",
        .authChallengeResponse = .{ .response = "ProvideCredentials", .username = "u", .password = "p" },
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.expectSentEvent("Fetch.authRequired", .{ .requestId = "INT-0000000003" }, .{ .session_id = "SID-AU" });

    try ctx.processMessage(.{ .id = 4, .method = "Fetch.continueWithAuth", .sessionId = "SID-AU", .params = .{
        .requestId = "INT-0000000003",
        .authChallengeResponse = .{ .response = "CancelAuth" },
    } });
    try ctx.expectSentResult(null, .{ .id = 4 });

    try probe.tickUntilSettled(bc);
    try testing.expectEqual(null, probe.err);
    try testing.expect(probe.done);
    try testing.expectEqual(401, probe.status);
    try testing.expectEqualSlices(u8, "No", probe.body.items);
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

// Answers the challenge on `url` with u:p and expects the redirect target to
// see `expected` as its Authorization header.
fn expectAuthThenRedirect(url: [:0]const u8, source: []const u8, expected: []const u8) !void {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-AU", .session_id = "SID-AU" });
    // Only the challenged URL: the redirect hop goes straight to the network.
    try ctx.processMessage(.{
        .id = 1,
        .method = "Fetch.enable",
        .sessionId = "SID-AU",
        .params = .{ .patterns = .{.{ .urlPattern = "http://127.0.0.1:9582/auth/*" }}, .handleAuthRequests = true },
    });
    try ctx.expectSentResult(null, .{ .id = 1 });

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, url);
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "SID-AU", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.expectSentEvent("Fetch.authRequired", .{
        .requestId = "INT-0000000002",
        .authChallenge = .{ .source = source, .realm = "test" },
    }, .{ .session_id = "SID-AU" });

    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueWithAuth", .sessionId = "SID-AU", .params = .{
        .requestId = "INT-0000000002",
        .authChallengeResponse = .{ .response = "ProvideCredentials", .username = "u", .password = "p" },
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });

    try probe.tickUntilSettled(bc);
    try testing.expectEqual(null, probe.err);
    try testing.expectEqual(200, probe.status);
    try testing.expectEqualSlices(u8, expected, probe.body.items);
}

fn expectConnectAuthRequired(ctx: anytype, probe: *ResponseStageProbe) !*CDP.BrowserContext {
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-AU", .session_id = "SID-AU" });
    var proxy_buf: [32]u8 = undefined;
    const proxy = try std.mem.printSentinel(&proxy_buf, "http://127.0.0.1:{d}", .{testing.base.testHttpPort()}, 0);
    try bc.cdp.browser.http_client.changeProxy(proxy);
    bc.http_proxy_changed = true;
    try enableAuthHandling(ctx);

    try probe.start(bc, "https://127.0.0.1:9582/");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "SID-AU", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.expectSentEvent("Fetch.authRequired", .{
        .requestId = "INT-0000000002",
        .authChallenge = .{ .source = "Proxy", .realm = "test" },
    }, .{ .session_id = "SID-AU" });
    return bc;
}

test "cdp.Fetch: a proxy refusing the CONNECT raises authRequired, CancelAuth fails the request" {
    var ctx = try testing.context();
    defer ctx.deinit();
    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    const bc = try expectConnectAuthRequired(&ctx, &probe);

    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueWithAuth", .sessionId = "SID-AU", .params = .{
        .requestId = "INT-0000000002",
        .authChallengeResponse = .{ .response = "CancelAuth" },
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try probe.tickUntilSettled(bc);
    try testing.expect(probe.err.? == error.CouldntConnect);
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

test "cdp.Fetch: continueWithAuth ProvideCredentials sends proxy credentials on the CONNECT" {
    var ctx = try testing.context();
    defer ctx.deinit();
    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    const bc = try expectConnectAuthRequired(&ctx, &probe);

    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueWithAuth", .sessionId = "SID-AU", .params = .{
        .requestId = "INT-0000000002",
        .authChallengeResponse = .{ .response = "ProvideCredentials", .username = "u", .password = "p" },
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try probe.tickUntilSettled(bc);
    try testing.expect(probe.err.? == error.CouldntConnect);
    try testing.expectEqual(1, sentEventCount(&ctx, "Fetch.authRequired"));
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

test "cdp.Fetch: continueWithAuth proxy credentials never reach a server" {
    try expectAuthThenRedirect("http://127.0.0.1:9582/auth/proxy/same", "Proxy", "NONE");
}

test "cdp.Fetch: continueWithAuth server credentials follow a same-origin redirect only" {
    // "dTpw" = base64("u:p"). Credentials are scoped to the origin; Chrome
    // narrows Basic to the challenged directory and wouldn't send them to
    // /echo-authorization up front.
    try expectAuthThenRedirect("http://127.0.0.1:9582/auth/server/same", "Server", "Basic dTpw");
    try expectAuthThenRedirect("http://127.0.0.1:9582/auth/server/cross", "Server", "NONE");
}

test "cdp.Fetch: continueRequest headers don't change the CORS preflight" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-CP", .session_id = "SID-CP" });
    const client = &bc.cdp.browser.http_client;
    const page = try bc.session.createPage();

    try ctx.processMessage(.{ .id = 1, .method = "Fetch.enable", .sessionId = "SID-CP" });
    try ctx.expectSentResult(null, .{ .id = 1 });

    // The preflight of /echo_headers only allows x-hop. Each case has its own
    // origin, so a preflight cached by one isn't used by another.
    const Case = struct {
        origin: []const u8,
        author: ?[:0]const u8,
        client: []const http.Header,
        preflight: bool,
        allowed: bool,
    };
    const cases = [_]Case{
        // resent by the client
        .{ .origin = "http://resent.test", .author = "x-other", .client = &.{.{ .name = "x-other", .value = "1" }}, .preflight = true, .allowed = false },
        .{ .origin = "http://resent-allowed.test", .author = "x-hop", .client = &.{.{ .name = "x-hop", .value = "1" }}, .preflight = true, .allowed = true },
        // removed by the client
        .{ .origin = "http://removed.test", .author = "x-other", .client = &.{}, .preflight = true, .allowed = false },
        // added by the client
        .{ .origin = "http://added.test", .author = null, .client = &.{.{ .name = "x-client", .value = "1" }}, .preflight = false, .allowed = true },
        .{ .origin = "http://both.test", .author = "x-hop", .client = &.{ .{ .name = "x-hop", .value = "1" }, .{ .name = "x-client", .value = "1" } }, .preflight = true, .allowed = true },
    };

    var pauses: u32 = 0;
    var buf: [14]u8 = undefined;
    for (cases) |case| {
        var probe: ResponseStageProbe = .{};
        defer probe.deinit();

        const transfer = try client.newRequest(.{
            .frame_id = page.frame_id,
            .loader_id = 7,
            .method = .GET,
            .url = "http://localhost:9582/echo_headers",
            .origin = case.origin,
            .credentials_mode = .omit,
            .request_mode = .cors,
            .resource_type = .fetch,
            .notification = bc.session.notification,
            .ctx = &probe,
            .header_callback = ResponseStageProbe.headerCallback,
            .done_callback = ResponseStageProbe.doneCallback,
            .error_callback = ResponseStageProbe.errorCallback,
            .shutdown_callback = HttpClient.noopShutdown,
        }, null);
        {
            errdefer transfer.deinit();
            if (case.author) |name| {
                try transfer.setHeader(name, "1", .{ .source = .author });
            }
        }
        try transfer.submit();
        try ResponseStageProbe.tickUntilPaused(bc, 1);

        pauses += 1;
        try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "SID-CP", .params = .{
            .requestId = try std.mem.print(&buf, "INT-{d:0>10}", .{pauses}),
            .headers = case.client,
        } });

        // The preflight is paused too. An unexpected one would stay paused,
        // and the request would never settle.
        if (case.preflight) {
            try ResponseStageProbe.tickUntilPaused(bc, 1);
            pauses += 1;
            try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueRequest", .sessionId = "SID-CP", .params = .{
                .requestId = try std.mem.print(&buf, "INT-{d:0>10}", .{pauses}),
            } });
        }
        try probe.tickUntilSettled(bc);

        if (!case.allowed) {
            try testing.expectEqual(error.CorsBlocked, probe.err.?);
            continue;
        }
        // The request still goes out with the client's headers.
        try testing.expectEqual(null, probe.err);
        try testing.expectEqual(200, probe.status);
        for (case.client) |hdr| {
            try testing.expect(std.mem.find(u8, probe.body.items, hdr.name) != null);
        }
    }
}

test "cdp.Fetch: continueWithAuth on a request-stage pause is rejected and keeps the pause" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-AU", .session_id = "SID-AU" });
    try enableAuthHandling(&ctx);

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr/401");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    for ([_][]const u8{ "CancelAuth", "ProvideCredentials" }, 2..) |response, cmd_id| {
        try ctx.processMessage(.{ .id = cmd_id, .method = "Fetch.continueWithAuth", .sessionId = "SID-AU", .params = .{
            .requestId = "INT-0000000001",
            .authChallengeResponse = .{ .response = response },
        } });
        try ctx.expectSentError(-32000, "Invalid InterceptionId.", .{ .id = cmd_id });
    }
    try testing.expectEqual(false, probe.done);
    try testing.expectEqual(null, probe.err);
    try testing.expectEqual(1, bc.cdp.browser.http_client.intercepted);

    // Still paused at the request stage: continueRequest resumes it.
    try ctx.processMessage(.{ .id = 4, .method = "Fetch.continueRequest", .sessionId = "SID-AU", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.expectSentEvent("Fetch.authRequired", .{ .requestId = "INT-0000000002" }, .{ .session_id = "SID-AU" });

    try ctx.processMessage(.{ .id = 5, .method = "Fetch.continueWithAuth", .sessionId = "SID-AU", .params = .{
        .requestId = "INT-0000000002",
        .authChallengeResponse = .{ .response = "Default" },
    } });
    try ctx.expectSentResult(null, .{ .id = 5 });
    try probe.tickUntilSettled(bc);
    try testing.expect(probe.done);
    try testing.expectEqual(401, probe.status);
}

test "cdp.Fetch: cdpErrorReason" {
    try testing.expectEqual(network.ErrorReason.TimedOut, cdpErrorReason(error.OperationTimedout));
    try testing.expectEqual(network.ErrorReason.NameNotResolved, cdpErrorReason(error.CouldntResolveHost));
    try testing.expectEqual(network.ErrorReason.NameNotResolved, cdpErrorReason(error.CouldntResolveProxy));
    try testing.expectEqual(network.ErrorReason.ConnectionFailed, cdpErrorReason(error.CouldntConnect));
    try testing.expectEqual(network.ErrorReason.ConnectionClosed, cdpErrorReason(error.GotNothing));
    try testing.expectEqual(network.ErrorReason.ConnectionReset, cdpErrorReason(error.RecvError));
    try testing.expectEqual(network.ErrorReason.ConnectionReset, cdpErrorReason(error.SendError));
    try testing.expectEqual(network.ErrorReason.Failed, cdpErrorReason(error.SslConnectError));
}

// Page.stopLoading cancels a paused request, and the XHR's onabort runs a sync
// XHR. That nested wait dispatches the Fetch command the client had already
// sent for the request: the transfer is still findable, but it's being
// aborted, not paused. The command must not resume or fail it again.
fn expectCommandOnStoppedPauseIsNoop(command: anytype) !void {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-SP", .session_id = "SID-SP", .target_id = "TID-SP-0000000".*, .url = "hi.html" });

    try ctx.processMessage(.{ .id = 1, .method = "Fetch.enable", .sessionId = "SID-SP", .params = .{ .patterns = .{.{ .urlPattern = "*/xhr" }} } });
    try ctx.expectSentResult(null, .{ .id = 1 });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.exec(
        \\ window.sync_status = 0;
        \\ const x = new XMLHttpRequest();
        \\ x.open('GET', 'http://127.0.0.1:9582/xhr');
        \\ x.onabort = () => {
        \\   const s = new XMLHttpRequest();
        \\   s.open('GET', 'http://127.0.0.1:9582/xhr/json', false);
        \\   s.send();
        \\   window.sync_status = s.status;
        \\ };
        \\ x.send();
    , null);
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.queueMessage(command);
    try ctx.processMessage(.{ .id = 3, .method = "Page.stopLoading" });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ctx.expectSentResult(null, .{ .id = 3 });

    const v = try ls.local.exec("window.sync_status", null);
    try testing.expectEqual(200, try v.toI32());
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

test "cdp.Fetch: continueRequest on a pause stopLoading is aborting is a no-op" {
    try expectCommandOnStoppedPauseIsNoop(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "SID-SP", .params = .{ .requestId = "INT-0000000001" } });
}

test "cdp.Fetch: failRequest on a pause stopLoading is aborting is a no-op" {
    try expectCommandOnStoppedPauseIsNoop(.{ .id = 2, .method = "Fetch.failRequest", .sessionId = "SID-SP", .params = .{ .requestId = "INT-0000000001", .errorReason = "Failed" } });
}

test "cdp.Fetch: fulfillRequest on a pause stopLoading is aborting is a no-op" {
    try expectCommandOnStoppedPauseIsNoop(.{ .id = 2, .method = "Fetch.fulfillRequest", .sessionId = "SID-SP", .params = .{ .requestId = "INT-0000000001", .responseCode = 200 } });
}

// A Fetch command dispatched during a sync wait runs inside the command that's
// waiting: it must not reset the arena that one is still using.
test "cdp.Fetch: a command during a sync wait keeps the waiting command's arena" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-SA", .session_id = "SID-SA", .target_id = "TID-SA-0000000".*, .url = "hi.html" });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.exec(
        \\ window.sync_status = 0;
        \\ const input = document.createElement('input');
        \\ document.body.appendChild(input);
        \\ input.addEventListener('beforeinput', () => {
        \\   const x = new XMLHttpRequest();
        \\   x.open('GET', 'http://127.0.0.1:9582/xhr/json', false);
        \\   x.send();
        \\   window.sync_status = x.status;
        \\ });
        \\ input.focus();
    , null);

    // The quotes are escaped in the JSON, so the strings are unescaped into the
    // arena. If the first command reset it, the second would write over them.
    const pattern = comptime repeat("\"", 512);
    try ctx.queueMessage(.{ .id = 1, .method = "Fetch.enable", .sessionId = "SID-SA", .params = .{ .patterns = .{.{ .urlPattern = pattern }} } });
    try ctx.queueMessage(.{ .id = 2, .method = "Fetch.enable", .sessionId = "SID-SA", .params = .{ .patterns = .{.{ .urlPattern = pattern }} } });
    try ctx.processMessage(.{ .id = 3, .method = "Input.insertText", .sessionId = "SID-SA", .params = .{ .text = "say \"hello\"" } });

    // both ran during the wait
    try testing.expect(ctx.inbox.peekAfter(null) == null);
    try ctx.expectSentResult(null, .{ .id = 1, .session_id = "SID-SA" });
    try ctx.expectSentResult(null, .{ .id = 2, .session_id = "SID-SA" });
    try ctx.expectSentResult(null, .{ .id = 3, .session_id = "SID-SA" });

    try testing.expectEqual(200, try (try ls.local.exec("window.sync_status", null)).toI32());
    try testing.expectEqualSlices(u8, "say \"hello\"", try (try ls.local.exec("input.value", null)).toStringSlice());
}

// Attaches a browser session (BSID-1) and enables Fetch on it for `stage`.
fn enableBrowserFetch(ctx: anytype, comptime stage: []const u8) !void {
    return enableBrowserFetchWith(ctx, stage, false);
}

fn enableBrowserFetchWith(ctx: anytype, comptime stage: []const u8, handle_auth: bool) !void {
    try ctx.processMessage(.{ .id = 50, .method = "Target.attachToBrowserTarget" });
    try ctx.expectSentResult(.{ .sessionId = "BSID-1" }, .{ .id = 50 });
    try ctx.processMessage(.{
        .id = 51,
        .method = "Fetch.enable",
        .sessionId = "BSID-1",
        .params = .{ .patterns = .{.{ .urlPattern = "*", .requestStage = stage }}, .handleAuthRequests = handle_auth },
    });
    try ctx.expectSentResult(null, .{ .id = 51, .session_id = "BSID-1" });
}

fn enablePageFetch(ctx: anytype, comptime stage: []const u8) !void {
    try ctx.processMessage(.{
        .id = 52,
        .method = "Fetch.enable",
        .sessionId = pageSessionId(ctx),
        .params = .{ .patterns = .{.{ .urlPattern = "*", .requestStage = stage }} },
    });
    try ctx.expectSentResult(null, .{ .id = 52 });
}

fn expectProbeLoaded(bc: *CDP.BrowserContext, probe: *const ResponseStageProbe) !void {
    try probe.tickUntilSettled(bc);
    try testing.expectEqual(null, probe.err);
    try testing.expectEqualSlices(u8, repeat("1234567890", 10), probe.body.items);
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

test "cdp.Fetch: a browser session's Fetch pauses a page's request, before any context exists" {
    var ctx = try testing.context();
    defer ctx.deinit();
    try enableBrowserFetch(&ctx, "Request");
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-BF", .session_id = "SID-BF" });

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr");
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.expectSentEvent("Fetch.requestPaused", .{
        .requestId = "INT-0000000001",
        .request = .{ .url = "http://127.0.0.1:9582/xhr" },
    }, .{ .session_id = "BSID-1" });

    // Its ids are its own: the page session doesn't know this one.
    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "SID-BF", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentError(-31998, "RequestNotFound", .{ .id = 2 });

    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueRequest", .sessionId = "BSID-1", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 3, .session_id = "BSID-1" });
    try expectProbeLoaded(bc, &probe);
}

// As in Chrome, a request pauses on its page session, then, as the page
// session changed it, on the browser session.
test "cdp.Fetch: a request pauses on the page session, then on the browser session" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-BF", .session_id = "SID-BF" });
    try enablePageFetch(&ctx, "Request");
    try enableBrowserFetch(&ctx, "Request");

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr");
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.expectSentEvent("Fetch.requestPaused", .{ .requestId = "INT-0000000001" }, .{ .session_id = "SID-BF" });
    try testing.expectEqual(1, sentEventCount(&ctx, "Fetch.requestPaused"));

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "SID-BF", .params = .{
        .requestId = "INT-0000000001",
        .headers = .{.{ .name = "X-Page", .value = "yes" }},
    } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ctx.expectSentEvent("Fetch.requestPaused", .{
        .requestId = "INT-0000000001",
        .request = .{ .url = "http://127.0.0.1:9582/xhr", .headers = .{ .@"X-Page" = "yes" } },
    }, .{ .session_id = "BSID-1" });
    try testing.expectEqual(1, bc.cdp.browser.http_client.intercepted);

    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueRequest", .sessionId = "BSID-1", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 3, .session_id = "BSID-1" });
    try expectProbeLoaded(bc, &probe);
}

test "cdp.Fetch: a page session's fulfillRequest skips the browser session" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-BF", .session_id = "SID-BF" });
    try enablePageFetch(&ctx, "Request");
    try enableBrowserFetch(&ctx, "Request");

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.fulfillRequest", .sessionId = "SID-BF", .params = .{ .requestId = "INT-0000000001", .responseCode = 200, .body = "b2s=" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try probe.tickUntilSettled(bc);
    try testing.expectEqualSlices(u8, "ok", probe.body.items);
    try testing.expectEqual(1, sentEventCount(&ctx, "Fetch.requestPaused"));
}

// The other way around for a response: the browser session first.
test "cdp.Fetch: a response pauses on the browser session, then on the page session" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-BF", .session_id = "SID-BF" });
    try enablePageFetch(&ctx, "Response");
    try enableBrowserFetch(&ctx, "Response");

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr");
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.expectSentEvent("Fetch.requestPaused", .{ .requestId = "INT-0000000001", .responseStatusCode = 200 }, .{ .session_id = "BSID-1" });
    try testing.expectEqual(1, sentEventCount(&ctx, "Fetch.requestPaused"));

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueResponse", .sessionId = "BSID-1", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 2, .session_id = "BSID-1" });
    try ctx.expectSentEvent("Fetch.requestPaused", .{ .requestId = "INT-0000000001", .responseStatusCode = 200 }, .{ .session_id = "SID-BF" });
    try testing.expectEqual(false, probe.done);

    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueResponse", .sessionId = "SID-BF", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try expectProbeLoaded(bc, &probe);
}

// Detaching the browser session releases its pause to the next layer: here
// the page session, which pauses the response in turn.
test "cdp.Fetch: detaching the browser session hands its paused response to the page session" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-BF", .session_id = "SID-BF" });
    try enablePageFetch(&ctx, "Response");
    try enableBrowserFetch(&ctx, "Response");

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr");
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.expectSentEvent("Fetch.requestPaused", .{ .requestId = "INT-0000000001" }, .{ .session_id = "BSID-1" });

    try ctx.processMessage(.{ .id = 2, .method = "Target.detachFromTarget", .params = .{ .sessionId = "BSID-1" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try testing.expectEqual(false, bc.cdp.browser_fetch.enabled);
    try ctx.expectSentEvent("Fetch.requestPaused", .{ .requestId = "INT-0000000001" }, .{ .session_id = "SID-BF" });

    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueResponse", .sessionId = "SID-BF", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try expectProbeLoaded(bc, &probe);
}

test "cdp.Fetch: a browser session's Fetch.disable releases its paused requests" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-BF", .session_id = "SID-BF" });
    try enableBrowserFetch(&ctx, "Request");

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr");
    try ResponseStageProbe.tickUntilPaused(bc, 1);

    try ctx.processMessage(.{ .id = 2, .method = "Fetch.disable", .sessionId = "BSID-1" });
    try ctx.expectSentResult(null, .{ .id = 2, .session_id = "BSID-1" });
    try expectProbeLoaded(bc, &probe);
}

// #5209: a popup is a target of its own, which its opener's Fetch doesn't
// cover. The browser session's does, from the popup's first request.
test "cdp.Fetch: a browser session's Fetch pauses a popup's first request" {
    var ctx = try testing.context();
    defer ctx.deinit();
    try enableBrowserFetch(&ctx, "Request");
    try ctx.processMessage(.{ .id = 1, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const opener = bc.targets.items[0];
    try ctx.processMessage(.{ .id = 2, .method = "Target.attachToTarget", .params = .{ .targetId = &opener.target_id.?, .flatten = true } });
    const session_id = opener.session_id.?;

    try ctx.processMessage(.{ .id = 3, .method = "Runtime.evaluate", .sessionId = session_id, .params = .{ .expression = "window.open('http://127.0.0.1:9582/src/browser/tests/cdp/dom2.html'); 1" } });
    try ctx.expectSentResult(.{ .result = .{ .value = 1 } }, .{ .id = 3 });
    try ctx.expectSentEvent("Fetch.requestPaused", .{
        .requestId = "INT-0000000001",
        .request = .{ .url = "http://127.0.0.1:9582/src/browser/tests/cdp/dom2.html" },
        .resourceType = "Document",
    }, .{ .session_id = "BSID-1" });

    try ctx.processMessage(.{ .id = 4, .method = "Fetch.continueRequest", .sessionId = "BSID-1", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 4, .session_id = "BSID-1" });
    const popup = bc.targets.items[1];
    var runner = popup.session.runner(.{});
    try runner.waitForFrame(popup.frame_id.?, 2000, .{ .until = .done });
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

// No page teardown reaches an ownerless transfer: the context's own does.
test "cdp.Fetch: closing the browser context aborts a browser session's ownerless pause" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-BF", .session_id = "SID-BF" });
    try enableBrowserFetch(&ctx, "Request");

    var probe: ResponseStageProbe = .{ .ownerless = true };
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr");
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.expectSentEvent("Fetch.requestPaused", .{ .requestId = "INT-0000000001" }, .{ .session_id = "BSID-1" });

    const cdp = ctx.cdp();
    cdp.disposeBrowserContext();
    try testing.expectEqual(0, cdp.browser.http_client.intercepted);
    try testing.expectEqual(0, cdp.browser_fetch.intercept_state.pendingIntercepts().len);
    // failed, and on a later tick (abortParked fails it async)
    for (0..100) |_| {
        if (probe.err != null) break;
        _ = try cdp.browser.http_client.tick(20);
    }
    try testing.expectEqual(error.ClientDisconnect, probe.err.?);
    try testing.expectEqual(false, probe.done);

    // Its Fetch stays on, for the next context.
    try testing.expectEqualSlices(u8, "BSID-1", cdp.browser_fetch.session_id.?);
    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "BSID-1", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentError(-31998, "RequestNotFound", .{ .id = 2 });
}

test "cdp.Fetch: a browser session that handles auth answers the challenge" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-BF", .session_id = "SID-BF" });
    try enableBrowserFetchWith(&ctx, "Request", true);

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr/401");
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "BSID-1", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 2, .session_id = "BSID-1" });
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.expectSentEvent("Fetch.authRequired", .{
        .requestId = "INT-0000000002",
        .authChallenge = .{ .source = "Server", .realm = "test" },
    }, .{ .session_id = "BSID-1" });

    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueWithAuth", .sessionId = "BSID-1", .params = .{
        .requestId = "INT-0000000002",
        .authChallengeResponse = .{ .response = "CancelAuth" },
    } });
    try ctx.expectSentResult(null, .{ .id = 3, .session_id = "BSID-1" });
    try probe.tickUntilSettled(bc);
    try testing.expectEqual(401, probe.status);
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

// One layer answers a challenge: the page session when it handles auth.
test "cdp.Fetch: an auth challenge goes to the page session when both handle auth" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-BF", .session_id = "SID-BF" });
    try enableAuthHandling(&ctx);
    try enableBrowserFetchWith(&ctx, "Request", true);

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr/401");
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "SID-BF", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ctx.expectSentEvent("Fetch.requestPaused", .{ .requestId = "INT-0000000001" }, .{ .session_id = "BSID-1" });
    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueRequest", .sessionId = "BSID-1", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 3, .session_id = "BSID-1" });
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.expectSentEvent("Fetch.authRequired", .{ .requestId = "INT-0000000002" }, .{ .session_id = "SID-BF" });
    try testing.expectEqual(1, sentEventCount(&ctx, "Fetch.authRequired"));

    try ctx.processMessage(.{ .id = 4, .method = "Fetch.continueWithAuth", .sessionId = "SID-BF", .params = .{
        .requestId = "INT-0000000002",
        .authChallengeResponse = .{ .response = "CancelAuth" },
    } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try probe.tickUntilSettled(bc);
    try testing.expectEqual(401, probe.status);
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);
}

// The requestPaused events sent, in order, one "<sessionId or ROOT> <url>" a line.
fn pausedEvents(ctx: anytype, arena: Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (ctx.received.items) |message| {
        const m = message.object.get("method") orelse continue;
        if (!std.mem.eql(u8, m.string, "Fetch.requestPaused")) continue;
        const session = if (message.object.get("sessionId")) |sid| sid.string else "ROOT";
        const url = message.object.get("params").?.object.get("request").?.object.get("url").?.string;
        try out.print(arena, "{s} {s}\n", .{ session, url });
    }
    return out.items;
}

// As in Chrome, the connection is itself a browser session: a Fetch.enable
// with no session covers every target, the popup's first request included,
// and its events carry no session.
test "cdp.Fetch: Fetch.enable with no session pauses a popup's first request" {
    var ctx = try testing.context();
    defer ctx.deinit();
    try ctx.processMessage(.{ .id = 1, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const opener = bc.targets.items[0];
    try ctx.processMessage(.{ .id = 2, .method = "Target.attachToTarget", .params = .{ .targetId = &opener.target_id.?, .flatten = true } });
    try ctx.processMessage(.{ .id = 3, .method = "Fetch.enable", .params = .{ .patterns = .{.{ .urlPattern = "*" }} } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try testing.expectEqual(null, opener.fetch_session_id);

    try ctx.processMessage(.{ .id = 4, .method = "Runtime.evaluate", .sessionId = opener.session_id.?, .params = .{ .expression = "window.open('http://127.0.0.1:9582/src/browser/tests/cdp/dom2.html'); 1" } });
    try ctx.expectSentResult(.{ .result = .{ .value = 1 } }, .{ .id = 4 });
    try ctx.expectSentEvent("Fetch.requestPaused", .{ .requestId = "INT-0000000001" }, .{});
    try testing.expectEqualSlices(u8, "ROOT http://127.0.0.1:9582/src/browser/tests/cdp/dom2.html\n", try pausedEvents(&ctx, testing.arena_allocator));

    try ctx.processMessage(.{ .id = 5, .method = "Fetch.continueRequest", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 5 });
    const popup = bc.targets.items[1];
    var runner = popup.session.runner(.{});
    try runner.waitForFrame(popup.frame_id.?, 2000, .{ .until = .done });
    try testing.expectEqual(0, bc.cdp.browser.http_client.intercepted);

    try ctx.processMessage(.{ .id = 6, .method = "Fetch.disable" });
    try ctx.expectSentResult(null, .{ .id = 6 });
    try testing.expectEqual(false, bc.cdp.browser_fetch.enabled);
}

// With Fetch on both the connection and the page session, the page's request
// pauses on the page session, then on the connection's.
test "cdp.Fetch: Fetch.enable with no session nests outside the page session's" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-BF", .session_id = "SID-BF" });
    try ctx.processMessage(.{ .id = 1, .method = "Fetch.enable" });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try enablePageFetch(&ctx, "Request");

    var probe: ResponseStageProbe = .{};
    defer probe.deinit();
    try probe.start(bc, "http://127.0.0.1:9582/xhr");
    try ResponseStageProbe.tickUntilPaused(bc, 1);
    try ctx.processMessage(.{ .id = 2, .method = "Fetch.continueRequest", .sessionId = "SID-BF", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ctx.processMessage(.{ .id = 3, .method = "Fetch.continueRequest", .params = .{ .requestId = "INT-0000000001" } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try expectProbeLoaded(bc, &probe);
    try testing.expectEqualSlices(u8, "SID-BF http://127.0.0.1:9582/xhr\nROOT http://127.0.0.1:9582/xhr\n", try pausedEvents(&ctx, testing.arena_allocator));
}
