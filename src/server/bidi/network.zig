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

// The network module: events about the requests a page makes.
// https://w3c.github.io/webdriver-bidi/#module-network

const std = @import("std");
const lp = @import("lightpanda");

const Notification = @import("../../Notification.zig");
const HttpClient = @import("../../network/HttpClient.zig");
const Cookie = @import("../../browser/webapi/storage/Cookie.zig");
const Mime = @import("../../browser/Mime.zig");
const URL = @import("../../browser/URL.zig");
const http = @import("../../network/http.zig");

const BiDi = @import("BiDi.zig");
const storage = @import("storage.zig");
const browsing_context = @import("browsing_context.zig");
const UrlPattern = @import("UrlPattern.zig");
const uuidv4 = @import("../../id.zig").uuidv4;
const net_error = @import("../net_error.zig");

const Transfer = HttpClient.Transfer;

pub fn processMessage(cmd: *BiDi.Command, action: []const u8) !void {
    const command = std.meta.stringToEnum(enum {
        addIntercept,
        removeIntercept,
        continueRequest,
        continueResponse,
        continueWithAuth,
        failRequest,
        provideResponse,
    }, action) orelse return error.UnknownCommand;

    switch (command) {
        .addIntercept => return addIntercept(cmd),
        .removeIntercept => return removeIntercept(cmd),
        .continueRequest => return continueRequest(cmd),
        .continueResponse => return continueResponse(cmd),
        .continueWithAuth => return continueWithAuth(cmd),
        .failRequest => return failRequest(cmd),
        .provideResponse => return provideResponse(cmd),
    }
}

// network.InterceptPhase
pub const InterceptPhase = enum {
    beforeRequestSent,
    responseStarted,
    authRequired,
};

// A network.addIntercept registration: the requests it blocks, and in which
// phases.
pub const Intercept = struct {
    id: [36]u8,
    phases: std.EnumSet(InterceptPhase),
    // The navigable whose requests it blocks, null for every navigable.
    // There's only one navigable, so a list of contexts is that one.
    context: ?[36]u8,
    // Empty matches every url.
    url_patterns: []const UrlPattern,

    // The spec's "get the network intercepts", for one intercept.
    // `context` is the request's top-level context, `url` its url, split
    // once for all the intercepts.
    fn matches(self: *const Intercept, phase: InterceptPhase, context: ?[]const u8, url: *const UrlPattern.Components) bool {
        if (self.context) |*id| {
            const c = context orelse return false;
            if (!std.mem.eql(u8, id, c)) return false;
        }
        if (!self.phases.contains(phase)) {
            return false;
        }
        if (self.url_patterns.len == 0) {
            return true;
        }
        for (self.url_patterns) |*pattern| {
            if (pattern.matches(url)) return true;
        }
        return false;
    }
};

fn addIntercept(cmd: *BiDi.Command) !void {
    const p = try cmd.params(struct {
        phases: []const InterceptPhase,
        contexts: ?[]const []const u8 = null,
        urlPatterns: []const UrlPattern.Input = &.{},
    });

    if (p.phases.len == 0) {
        return cmd.sendError("invalid argument", "phases is empty");
    }

    var context: ?[36]u8 = null;
    if (p.contexts) |contexts| {
        if (contexts.len == 0) {
            return cmd.sendError("invalid argument", "contexts is empty");
        }
        // There's only one navigable, and it's top-level.
        for (contexts) |id| {
            const ctx = (try browsing_context.requireContext(cmd, id)) orelse return;
            context = ctx.id;
        }
    }

    // Parsed in the message arena: parsing leaves temporary buffers, and a
    // pattern can still be invalid. Only the result goes to the session.
    const parsed = try cmd.arena.alloc(UrlPattern, p.urlPatterns.len);
    for (p.urlPatterns, parsed) |input, *pattern| {
        pattern.* = UrlPattern.parse(cmd.arena, input) catch |err| switch (err) {
            error.InvalidArgument => return cmd.sendError("invalid argument", "invalid url pattern"),
            else => return err,
        };
    }

    // In the session arena, so a removed intercept isn't freed until the
    // session ends.
    const bidi = cmd.bidi;
    const allocator = bidi.session_arena.allocator();

    const url_patterns = try allocator.alloc(UrlPattern, parsed.len);
    for (parsed, url_patterns) |*src, *dest| {
        dest.* = try src.dupe(allocator);
    }

    var intercept: Intercept = .{
        .id = undefined,
        .phases = .initMany(p.phases),
        .context = context,
        .url_patterns = url_patterns,
    };
    uuidv4(&intercept.id);
    try bidi.intercepts.append(allocator, intercept);

    return cmd.sendResult(.{ .intercept = &intercept.id });
}

fn removeIntercept(cmd: *BiDi.Command) !void {
    const p = try cmd.params(struct {
        intercept: []const u8,
    });

    // Requests it already blocks stay blocked: only later ones are affected.
    const bidi = cmd.bidi;
    for (bidi.intercepts.items, 0..) |*intercept, i| {
        if (std.mem.eql(u8, &intercept.id, p.intercept)) {
            _ = bidi.intercepts.orderedRemove(i);
            return cmd.sendResult(struct {}{});
        }
    }
    return cmd.sendError("no such intercept", "unknown intercept");
}

// The spec's "get the network intercepts": the ids of the intercepts that
// block the request in `phase`, in the order they were added. They point
// into bidi.intercepts: send them before an intercept can be added or
// removed.
fn getIntercepts(bidi: *const BiDi, phase: InterceptPhase, transfer: *Transfer) ![]const []const u8 {
    if (bidi.intercepts.items.len == 0) {
        return &.{};
    }
    const ctx = topLevelContext(bidi, transfer);
    const context: ?[]const u8 = if (ctx) |c| &c.id else null;
    const url: UrlPattern.Components = .init(transfer.req.url);

    var ids: std.ArrayList([]const u8) = .empty;
    for (bidi.intercepts.items) |*intercept| {
        if (intercept.matches(phase, context, &url)) {
            try ids.append(transfer.arena.allocator(), &intercept.id);
        }
    }
    return ids.items;
}

// A request in the spec's blocked request map, and the phase it's blocked
// in.
const Blocked = struct {
    transfer: *Transfer,
    phase: InterceptPhase,
};

// The blocked request `request_id` names. Answers `no such request` and
// returns null when it isn't blocked, or no longer is: a blocked transfer
// can be aborted from elsewhere (the page navigates away, the session
// ends).
fn blockedRequest(cmd: *BiDi.Command, request_id: []const u8) !?Blocked {
    const bidi = cmd.bidi;
    const id = std.fmt.parseInt(u32, request_id, 10) catch {
        try cmd.sendError("no such request", "unknown request");
        return null;
    };
    const phase = bidi.blocked_requests.get(id) orelse {
        try cmd.sendError("no such request", "unknown request");
        return null;
    };

    const transfer = bidi.browser.http_client.findTransfer(id) orelse {
        _ = bidi.blocked_requests.remove(id);
        try cmd.sendError("no such request", "unknown request");
        return null;
    };
    const still_blocked = transfer.state == .parked and switch (phase) {
        .beforeRequestSent => transfer.state.parked == .intercept_request,
        // A 401 or 407 is blocked in responseStarted while the transfer
        // waits on its challenge (see onHttpRequestAuthRequired).
        .responseStarted => transfer.state.parked == .intercept_response or transfer.state.parked == .intercept_auth,
        .authRequired => transfer.state.parked == .intercept_auth,
    };
    if (!still_blocked) {
        _ = bidi.blocked_requests.remove(id);
        try cmd.sendError("no such request", "unknown request");
        return null;
    }
    return .{ .transfer = transfer, .phase = phase };
}

// network.Header, as the client sends it.
const HeaderInput = struct {
    name: []const u8,
    value: storage.BytesValue,
};

// network.CookieHeader: the same fields as network.Header.
const CookieHeader = HeaderInput;

// The spec's "deserialize header". Null when it isn't a valid header, bad
// base64 included.
fn deserializeHeader(arena: std.mem.Allocator, input: HeaderInput) !?http.Header {
    const value = input.value.decode(arena) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    if (!Mime.isHttpToken(input.name)) {
        return null;
    }
    // The Fetch spec's header value: no leading or trailing whitespace, and
    // no NUL, CR or LF. curl sends a header as given: a CR or LF would start
    // another header.
    if (!Mime.isHttpHeaderValue(value) or std.mem.trim(u8, value, &Mime.HTTP_WHITESPACE).len != value.len) {
        return null;
    }
    return .{ .name = input.name, .value = value };
}

// The spec's "create a headers list", with room for `extra` more headers.
// Answers the command and returns null when a header is invalid.
fn createHeadersList(cmd: *BiDi.Command, arena: std.mem.Allocator, inputs: []const HeaderInput, extra: usize) !?std.ArrayList(http.Header) {
    var list: std.ArrayList(http.Header) = try .initCapacity(arena, inputs.len + extra);
    for (inputs) |input| {
        const header = (try deserializeHeader(arena, input)) orelse {
            try cmd.sendError("invalid argument", "invalid header");
            return null;
        };
        list.appendAssumeCapacity(header);
    }
    return list;
}

fn continueRequest(cmd: *BiDi.Command) !void {
    const p = try cmd.params(struct {
        request: []const u8,
        body: ?storage.BytesValue = null,
        cookies: ?[]const CookieHeader = null,
        headers: ?[]const HeaderInput = null,
        method: ?[]const u8 = null,
        url: ?[]const u8 = null,
    });

    const blocked = (try blockedRequest(cmd, p.request)) orelse return;
    if (blocked.phase != .beforeRequestSent) {
        return cmd.sendError("invalid argument", "request is not blocked in beforeRequestSent");
    }
    const transfer = blocked.transfer;
    // The url and the body live as long as the request: they can be sent
    // long after the command, and sent again by a 307 or 308. The headers
    // are copied into the transfer by setHeader, so what builds them only
    // lives for the command.
    const transfer_arena = transfer.arena.allocator();
    const arena = cmd.arena;

    // Everything is checked before the request changes: on an error, it
    // stays blocked as it was.

    // Lightpanda only knows the methods of http.Method: any other valid
    // method is refused too.
    var method: ?http.Method = null;
    if (p.method) |m| {
        method = std.meta.stringToEnum(http.Method, m) orelse {
            return cmd.sendError("invalid argument", "unsupported method");
        };
    }

    var url: ?[:0]const u8 = null;
    if (p.url) |u| {
        url = URL.resolve(transfer_arena, "", u, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return cmd.sendError("invalid argument", "invalid url"),
        };
    }

    // The spec replaces the whole header list with `headers`, then the
    // Cookie header with `cookies`.
    // We use plain http.Header here, source is set to .cdp by using
    // transfer.replaceRequestHeaders when modifying the transfer itself.
    var headers: ?std.ArrayList(http.Header) = null;
    if (p.headers) |inputs| {
        headers = (try createHeadersList(cmd, arena, inputs, 1)) orelse return;
    }

    var cookie_header: ?[]const u8 = null;
    if (p.cookies) |cookies| {
        var writer: std.Io.Writer.Allocating = .init(arena);
        for (cookies, 0..) |cookie, i| {
            const cookie_value = cookie.value.decode(arena) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return cmd.sendError("invalid argument", "invalid cookie"),
            };
            // The spec doesn't check the cookies, but they go out in a
            // header: a CR or LF would inject another header, a ";" another
            // cookie. Chrome's cookie name and value rules refuse both.
            if (!Cookie.isValidName(cookie.name) or !Cookie.isValidValue(cookie_value)) {
                return cmd.sendError("invalid argument", "invalid cookie");
            }
            if (i > 0) try writer.writer.writeAll("; ");
            try writer.writer.print("{s}={s}", .{ cookie.name, cookie_value });
        }
        cookie_header = writer.written();
    }

    // With `headers`, the cookies go into the new list. Without, only the
    // request's Cookie header is replaced below.
    if (headers) |*list| if (cookie_header) |value| {
        var found = false;
        for (list.items) |*hdr| {
            if (std.ascii.eqlIgnoreCase(hdr.name, "Cookie")) {
                hdr.value = value;
                found = true;
                break;
            }
        }
        if (!found) {
            try list.append(arena, .{ .name = "Cookie", .value = value });
        }
    };

    // In the transfer arena: a string value is a slice of the message, freed
    // after the command.
    var body: ?[]const u8 = null;
    if (p.body) |b| {
        const decoded = b.decode(transfer_arena) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return cmd.sendError("invalid argument", "invalid body"),
        };
        body = switch (b.type) {
            .string => try transfer_arena.dupe(u8, decoded),
            .base64 => decoded,
        };
    }

    const req = &transfer.req;
    if (method) |m| req.method = m;
    if (url) |u| req.url = u;
    if (body) |b| req.body = b;
    // Puts the request's headers back if it's redirected, as for CDP.
    // Like Chrome, the jar's cookies are still added when the client sends
    // no Cookie header.
    if (headers) |list| {
        try transfer.replaceRequestHeaders(list.items);
    } else if (cookie_header) |value| {
        // The other headers keep their sources: an author header still
        // makes a CORS preflight.
        try transfer.replaceRequestHeader("Cookie", value);
    }

    _ = cmd.bidi.blocked_requests.remove(transfer.id);
    try cmd.bidi.browser.http_client.continueIntercepted(transfer);
    return cmd.sendResult(struct {}{});
}

// network.AuthCredentials
const AuthCredentials = struct {
    type: enum { password },
    username: []const u8,
    password: []const u8,
};

fn continueResponse(cmd: *BiDi.Command) !void {
    const p = try cmd.params(struct {
        request: []const u8,
        cookies: ?[]const SetCookieHeader = null,
        credentials: ?AuthCredentials = null,
        headers: ?[]const HeaderInput = null,
        reasonPhrase: ?[]const u8 = null,
        statusCode: ?u16 = null,
    });

    const blocked = (try blockedRequest(cmd, p.request)) orelse return;
    switch (blocked.phase) {
        .responseStarted => {},
        // The spec's "update the response": there's no response to continue
        // yet.
        .beforeRequestSent => {
            return cmd.sendError("invalid argument", "request is blocked in beforeRequestSent");
        },
        // Answers the challenge: with the credentials when given, else as
        // continueWithAuth's "default".
        .authRequired => {
            if (p.cookies != null or p.headers != null or p.reasonPhrase != null or p.statusCode != null) {
                return cmd.sendError("unsupported operation", "continueResponse can only give credentials in authRequired");
            }
            return answerAuthChallenge(cmd, blocked.transfer, p.credentials);
        },
    }
    const transfer = blocked.transfer;
    if (p.cookies != null or p.headers != null or p.reasonPhrase != null or p.statusCode != null) {
        // A 401 or 407 changed here is delivered as it is: its challenge is
        // dropped, and it gets no authRequired.
        //
        // TODO: the spec gives the changed response to the auth step: a
        // 401 or 407 that keeps its challenge still gets an authRequired.
        return updateResponse(cmd, transfer, .responseStarted, .{
            .statusCode = p.statusCode,
            .reasonPhrase = p.reasonPhrase,
            .headers = p.headers,
            .cookies = p.cookies,
        });
    }
    if (transfer.state.parked == .intercept_auth) {
        return continueToAuthRequired(cmd, transfer, p.credentials);
    }
    // The spec sets credentials on the response whatever the phase, but
    // they're only used to answer an auth challenge, and a response that
    // isn't a 401 or 407 won't get one: they're ignored.

    // Delivers the response unchanged, follows the redirect.
    _ = cmd.bidi.blocked_requests.remove(transfer.id);
    try cmd.bidi.browser.http_client.continueInterceptedResponse(transfer);
    return cmd.sendResult(struct {}{});
}

fn continueWithAuth(cmd: *BiDi.Command) !void {
    const p = try cmd.params(struct {
        request: []const u8,
        action: enum { provideCredentials, default, cancel },
        credentials: ?AuthCredentials = null,
    });

    const blocked = (try blockedRequest(cmd, p.request)) orelse return;
    if (blocked.phase != .authRequired) {
        return cmd.sendError("invalid argument", "request isn't blocked in authRequired");
    }
    const credentials: ?AuthCredentials = switch (p.action) {
        .provideCredentials => p.credentials orelse {
            return cmd.sendError("invalid argument", "provideCredentials needs credentials");
        },
        // Lightpanda has no prompt to show: "default" gives no credentials,
        // as "cancel" does.
        .default, .cancel => null,
    };
    return answerAuthChallenge(cmd, blocked.transfer, credentials);
}

// Releases a request blocked in authRequired. With credentials, a new
// challenge blocks it again.
fn answerAuthChallenge(cmd: *BiDi.Command, transfer: *Transfer, credentials: ?AuthCredentials) !void {
    _ = cmd.bidi.blocked_requests.remove(transfer.id);
    if (credentials != null) {
        // The 401 or 407 won't be delivered: the response of the retry gets
        // its own responseStarted.
        _ = cmd.bidi.response_started.remove(transfer.id);
    }
    const answer: ?http.AuthCredentials = if (credentials) |c|
        .{ .username = c.username, .password = c.password }
    else
        null;
    try cmd.bidi.browser.http_client.answerAuthChallenge(transfer, answer);
    return cmd.sendResult(struct {}{});
}

// Releases a 401 or 407 blocked in responseStarted, and moves on to the auth
// step: authRequired, which blocks it again when an intercept matches it.
// Not blocked, the page gets the 401 or 407.
//
// Credentials given to continueResponse answer the challenge without
// authRequired. The spec sets them on the response, and doesn't say how the
// auth step uses them: they're taken as the answer to the challenge.
fn continueToAuthRequired(cmd: *BiDi.Command, transfer: *Transfer, credentials: ?AuthCredentials) !void {
    if (credentials != null) {
        return answerAuthChallenge(cmd, transfer, credentials);
    }

    const bidi = cmd.bidi;
    _ = bidi.blocked_requests.remove(transfer.id);
    // As the spec says, the command answers before the request goes on.
    try cmd.sendResult(struct {}{});

    const blocked_again = sendAuthRequired(bidi, transfer) catch |err| {
        // Not blocked: don't leave the transfer parked.
        try bidi.browser.http_client.answerAuthChallenge(transfer, null);
        return err;
    };
    if (!blocked_again) {
        try bidi.browser.http_client.answerAuthChallenge(transfer, null);
    }
}

fn failRequest(cmd: *BiDi.Command) !void {
    const p = try cmd.params(struct {
        request: []const u8,
    });

    const blocked = (try blockedRequest(cmd, p.request)) orelse return;
    if (blocked.phase == .authRequired) {
        return cmd.sendError("invalid argument", "request is blocked in authRequired");
    }

    _ = cmd.bidi.blocked_requests.remove(blocked.transfer.id);
    // BiDi has no error reason: error.Failed is net::ERR_FAILED in the
    // fetchError that follows. Aborted after the answer, as for CDP.
    defer blocked.transfer.abortParked(error.Failed);
    return cmd.sendResult(struct {}{});
}

// network.SetCookieHeader
const SetCookieHeader = struct {
    name: []const u8,
    value: storage.BytesValue,
    domain: ?[]const u8 = null,
    httpOnly: ?bool = null,
    expiry: ?[]const u8 = null,
    maxAge: ?i64 = null,
    path: ?[]const u8 = null,
    sameSite: ?enum { strict, lax, none, default } = null,
    secure: ?bool = null,
};

// The spec's "serialize set-cookie header". Null when the cookie is
// invalid: the spec doesn't check it, but it goes out in a header, so as for
// continueRequest's cookies, Chrome's cookie rules refuse what would inject
// another header, attribute or cookie.
fn serializeSetCookie(arena: std.mem.Allocator, cookie: SetCookieHeader) !?[]const u8 {
    const value = cookie.value.decode(arena) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    if (!Cookie.isValidName(cookie.name) or !Cookie.isValidValue(value)) {
        return null;
    }
    for ([_]?[]const u8{ cookie.expiry, cookie.domain, cookie.path }) |attribute| {
        if (attribute) |a| {
            if (!Cookie.isValidValue(a)) return null;
        }
    }

    // The attributes in the spec's order, without a space after the ";".
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("{s}={s}", .{ cookie.name, value });
    if (cookie.expiry) |expiry| try w.print(";Expires={s}", .{expiry});
    if (cookie.maxAge) |max_age| try w.print(";Max-Age={d}", .{max_age});
    if (cookie.domain) |domain| try w.print(";Domain={s}", .{domain});
    if (cookie.path) |path| try w.print(";Path={s}", .{path});
    if (cookie.secure == true) try w.writeAll(";Secure");
    if (cookie.httpOnly == true) try w.writeAll(";HttpOnly");
    // The spec appends the value as given, "default" included.
    if (cookie.sameSite) |same_site| try w.print(";SameSite={s}", .{@tagName(same_site)});
    return aw.written();
}

fn provideResponse(cmd: *BiDi.Command) !void {
    const p = try cmd.params(struct {
        request: []const u8,
        body: ?storage.BytesValue = null,
        cookies: ?[]const SetCookieHeader = null,
        headers: ?[]const HeaderInput = null,
        reasonPhrase: ?[]const u8 = null,
        statusCode: ?u16 = null,
    });

    const blocked = (try blockedRequest(cmd, p.request)) orelse return;
    switch (blocked.phase) {
        .beforeRequestSent, .responseStarted => {},
        // Not supported yet: the 401 or 407 would be replaced, and the
        // challenge dropped.
        .authRequired => {
            return cmd.sendError("unsupported operation", "provideResponse is not supported in authRequired");
        },
    }
    return updateResponse(cmd, blocked.transfer, blocked.phase, .{
        .statusCode = p.statusCode,
        .reasonPhrase = p.reasonPhrase,
        .headers = p.headers,
        .cookies = p.cookies,
        .body = p.body,
    });
}

// The fields of the spec's "update the response".
const ResponseUpdate = struct {
    statusCode: ?u16 = null,
    reasonPhrase: ?[]const u8 = null,
    headers: ?[]const HeaderInput = null,
    cookies: ?[]const SetCookieHeader = null,
    body: ?storage.BytesValue = null,
};

// The spec's "update the response", then answers the blocked request with
// it. In beforeRequestSent, the response is new: a 200 with no header and
// no body. In responseStarted, it's the server's: what isn't given keeps the
// server's value, the body included.
//
// Everything is checked before the request is answered: on an error, it
// stays blocked as it was.
fn updateResponse(cmd: *BiDi.Command, transfer: *Transfer, phase: InterceptPhase, update: ResponseUpdate) !void {
    // fulfillIntercepted copies everything it keeps.
    // So using cmd.arena to prepare values is long enough.
    const arena = cmd.arena;
    const server = phase == .responseStarted;

    const default_status: u16 = if (server) transfer.responseStatus() orelse 200 else 200;
    const status = update.statusCode orelse default_status;
    if (status < 100 or status > 999) {
        return cmd.sendError("invalid argument", "invalid status code");
    }

    // headers replace all the response's headers. Without them, cookies
    // replace only the server's Set-Cookie headers.
    const cookies = update.cookies orelse &.{};
    var headers: std.ArrayList(http.Header) = undefined;
    if (update.headers) |inputs| {
        headers = (try createHeadersList(cmd, arena, inputs, cookies.len)) orelse return;
    } else if (server) {
        const current = transfer.responseHeaders();
        headers = try .initCapacity(arena, current.len + cookies.len);
        for (current) |header| {
            // The names are lowercase.
            if (update.cookies != null and std.mem.eql(u8, header.name, "set-cookie")) {
                continue;
            }
            headers.appendAssumeCapacity(header);
        }
    } else {
        headers = try .initCapacity(arena, cookies.len);
    }
    for (cookies) |cookie| {
        const value = (try serializeSetCookie(arena, cookie)) orelse {
            return cmd.sendError("invalid argument", "invalid cookie");
        };
        headers.appendAssumeCapacity(.{ .name = "Set-Cookie", .value = value });
    }

    // fulfillIntercepted copies the body before it frees res.buffer.
    var body: ?[]const u8 = if (server) transfer.res.buffer.items() else null;
    if (update.body) |b| {
        body = b.decode(arena) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return cmd.sendError("invalid argument", "invalid body"),
        };
    }

    if (update.reasonPhrase) |phrase| {
        transfer.res.status_text = .init(phrase);
    } else if (!server) {
        // After a redirect, the transfer still has the 3xx's phrase.
        // Without a phrase, the page gets the status code's standard one,
        // as Chrome does.
        transfer.res.status_text = .{};
    }

    _ = cmd.bidi.blocked_requests.remove(transfer.id);
    // Like a response from the network: the Set-Cookie headers go to the
    // jar, and a 3xx with a Location is followed. The server's own
    // Set-Cookie headers already went to the jar when its response came in:
    // cookies can't take them back.
    try cmd.bidi.browser.http_client.fulfillIntercepted(transfer, status, headers.items, body);
    return cmd.sendResult(struct {}{});
}

// The request's top-level browsing context. Child frames have no BiDi
// context of their own yet: their requests are reported on the top-level
// context.
fn topLevelContext(bidi: *const BiDi, transfer: *const Transfer) ?*const browsing_context.Context {
    const c = &(bidi.browsing_context orelse return null);
    const req = &transfer.req;
    const root = if (req.root_frame_id != 0) req.root_frame_id else req.document_frame_id orelse req.frame_id;
    return if (c.frame_id == root) c else null;
}

pub fn registerNotifications(bidi: *BiDi) !void {
    try bidi.notification.register(.http_request_start, bidi, onHttpRequestStart);
    try bidi.notification.register(.http_request_intercept, bidi, onHttpRequestIntercept);
    try bidi.notification.register(.http_response_intercept, bidi, onHttpResponseIntercept);
    try bidi.notification.register(.http_request_auth_required, bidi, onHttpRequestAuthRequired);
    try bidi.notification.register(.http_response_header_done, bidi, onHttpResponseHeaderDone);
    try bidi.notification.register(.http_request_done, bidi, onHttpRequestDone);
    try bidi.notification.register(.http_request_fail, bidi, onHttpRequestFail);
}

fn onHttpRequestStart(ptr: *anyopaque, msg: *const Notification.RequestStart) !void {
    const bidi: *BiDi = @ptrCast(@alignCast(ptr));
    const transfer = msg.transfer;

    // A redirect keeps the same transfer. The response of the previous hop
    // (the 3xx) is still on it, and is never delivered: report it here,
    // before the request of the next hop.
    //
    // TODO: the 3xx events report the wrong request. By now
    // applyRedirectTarget has already changed the request for the next hop:
    // the method can be GET, the body null, some headers are removed, and
    // the cookies are the ones for the new url. Only the url is fixed (see
    // Hop.redirect). Send these two events from the redirect `.follow` branch
    // of HttpClient.processOneMessage instead, after materializeResponse and
    // before followRedirect, while the request still describes the 3xx hop.
    // Make sure CDP doesn't get those events for a 3xx: it reports the
    // redirect in Network.requestWillBeSent's redirectResponse.
    if (msg.redirect_response) {
        // Already sent if an intercept blocked the 3xx.
        if (!bidi.response_started.remove(transfer.id)) {
            try sendResponseEvent(bidi, "network.responseStarted", transfer, .redirect, .started);
        }
        try sendResponseEvent(bidi, "network.responseCompleted", transfer, .redirect, .completed);
    }
    // beforeRequestSent is sent by onHttpRequestIntercept, which always
    // comes right after: it can block the request.
}

// Sends beforeRequestSent, and blocks the request when an intercept
// matches it. As the spec says, an intercept only blocks a request when the
// session is subscribed to the phase's event.
fn onHttpRequestIntercept(ptr: *anyopaque, msg: *const Notification.RequestIntercept) !void {
    const bidi: *BiDi = @ptrCast(@alignCast(ptr));
    const transfer = msg.transfer;

    const method = "network.beforeRequestSent";
    if (!bidi.subscribed(method)) {
        return;
    }

    // The spec's "get the initiator" no longer sets anything, so the event
    // has no `initiator`.
    const intercepts = try getIntercepts(bidi, .beforeRequestSent, transfer);
    if (intercepts.len == 0) {
        return bidi.sendEvent(method, BaseParameters{ .bidi = bidi, .transfer = transfer });
    }

    try bidi.blocked_requests.put(bidi.app.allocator, transfer.id, .beforeRequestSent);
    errdefer _ = bidi.blocked_requests.remove(transfer.id);
    try bidi.sendEvent(method, BaseParameters{ .bidi = bidi, .transfer = transfer, .intercepts = intercepts });

    // Waits for continueRequest, failRequest or provideResponse.
    msg.wait_for_interception.* = true;
}

// Blocks a response (a final one, a cached one, or a redirect) when an
// intercept matches it, and sends its responseStarted from here. Lightpanda
// pauses a response once its whole body is in, not right after its headers.
fn onHttpResponseIntercept(ptr: *anyopaque, msg: *const Notification.ResponseIntercept) !void {
    const bidi: *BiDi = @ptrCast(@alignCast(ptr));
    const transfer = msg.transfer;

    // A network failure has no response to block: fetchError reports it.
    if (transfer._response_pause == .failed) {
        return;
    }
    // A 401 or 407 whose challenge was declined: it already went through
    // responseStarted in onHttpRequestAuthRequired, blocked there when an
    // intercept matched it.
    if (bidi.response_started.contains(transfer.id)) {
        return;
    }

    if (!bidi.subscribed("network.responseStarted")) {
        return;
    }
    const intercepts = try getIntercepts(bidi, .responseStarted, transfer);
    if (intercepts.len == 0) {
        // responseStarted is sent when the response is delivered.
        return;
    }

    try bidi.response_started.put(bidi.app.allocator, transfer.id, {});
    errdefer _ = bidi.response_started.remove(transfer.id);
    try blockResponse(bidi, transfer, intercepts);

    // Waits for continueResponse, failRequest or provideResponse.
    msg.wait_for_interception.* = true;
}

// Blocks a response in responseStarted, and sends its responseStarted.
fn blockResponse(bidi: *BiDi, transfer: *Transfer, intercepts: []const []const u8) !void {
    try bidi.blocked_requests.put(bidi.app.allocator, transfer.id, .responseStarted);
    errdefer _ = bidi.blocked_requests.remove(transfer.id);
    try bidi.sendEvent("network.responseStarted", BaseParameters{
        .bidi = bidi,
        .transfer = transfer,
        .intercepts = intercepts,
        .response = .{ .transfer = transfer, .phase = .started },
    });
}

// As the spec says, a 401 or 407 goes through responseStarted when it
// arrives, where an intercept can block it, then through authRequired.
// Not blocked in either, the request goes on as continueWithAuth's "default"
// says: the page gets the 401 or 407.
fn onHttpRequestAuthRequired(ptr: *anyopaque, msg: *const Notification.RequestAuthRequired) !void {
    const bidi: *BiDi = @ptrCast(@alignCast(ptr));
    const transfer = msg.transfer;

    // It's flagged so its responseStarted isn't sent, nor blocked, again if
    // the response is delivered. A proxy that refused the CONNECT gave no
    // response: fetchError reports it.
    if (transfer.responseStatus() != null) {
        try bidi.response_started.put(bidi.app.allocator, transfer.id, {});
        errdefer _ = bidi.response_started.remove(transfer.id);

        if (bidi.subscribed("network.responseStarted")) {
            const intercepts = try getIntercepts(bidi, .responseStarted, transfer);
            if (intercepts.len > 0) {
                try blockResponse(bidi, transfer, intercepts);
                // Waits for continueResponse (then authRequired, see
                // continueToAuthRequired), failRequest or provideResponse.
                msg.wait_for_interception.* = true;
                return;
            }
            try sendResponseEvent(bidi, "network.responseStarted", transfer, .current, .started);
        }
    }

    if (try sendAuthRequired(bidi, transfer)) {
        // Waits for continueWithAuth or continueResponse.
        msg.wait_for_interception.* = true;
    }
}

// Sends authRequired, and blocks the request when an intercept matches it.
// Returns whether it's blocked.
fn sendAuthRequired(bidi: *BiDi, transfer: *Transfer) !bool {
    const method = "network.authRequired";
    if (!bidi.subscribed(method)) {
        return false;
    }
    const intercepts = try getIntercepts(bidi, .authRequired, transfer);
    if (intercepts.len == 0) {
        try bidi.sendEvent(method, BaseParameters{
            .bidi = bidi,
            .transfer = transfer,
            .response = .{ .transfer = transfer, .phase = .started },
        });
        return false;
    }

    try bidi.blocked_requests.put(bidi.app.allocator, transfer.id, .authRequired);
    errdefer _ = bidi.blocked_requests.remove(transfer.id);
    try bidi.sendEvent(method, BaseParameters{
        .bidi = bidi,
        .transfer = transfer,
        .intercepts = intercepts,
        .response = .{ .transfer = transfer, .phase = .started },
    });
    return true;
}

// Sent when the response is delivered, unless it was sent when the response
// was blocked. Lightpanda has the whole body by then (unless the response is
// streamed), but the spec's sizes are only known at responseCompleted, so
// they are reported there.
fn onHttpResponseHeaderDone(ptr: *anyopaque, msg: *const Notification.ResponseHeaderDone) !void {
    const bidi: *BiDi = @ptrCast(@alignCast(ptr));
    if (bidi.response_started.remove(msg.transfer.id)) {
        return;
    }
    return sendResponseEvent(bidi, "network.responseStarted", msg.transfer, .current, .started);
}

fn onHttpRequestDone(ptr: *anyopaque, msg: *const Notification.RequestDone) !void {
    const bidi: *BiDi = @ptrCast(@alignCast(ptr));
    _ = bidi.response_started.remove(msg.transfer.id);
    return sendResponseEvent(bidi, "network.responseCompleted", msg.transfer, .current, .completed);
}

// Every failure is reported, the page's own aborts (net::ERR_ABORTED)
// included, as chromium-bidi does.
fn onHttpRequestFail(ptr: *anyopaque, msg: *const Notification.RequestFail) !void {
    const bidi: *BiDi = @ptrCast(@alignCast(ptr));
    // A blocked request can be aborted from elsewhere: it's no longer
    // blocked.
    _ = bidi.blocked_requests.remove(msg.transfer.id);
    _ = bidi.response_started.remove(msg.transfer.id);

    const method = "network.fetchError";
    if (!bidi.subscribed(method)) {
        return;
    }
    return bidi.sendEvent(method, BaseParameters{
        .bidi = bidi,
        .transfer = msg.transfer,
        .error_text = net_error.netError(msg.err),
    });
}

fn sendResponseEvent(bidi: *BiDi, comptime method: []const u8, transfer: *Transfer, hop: Hop, phase: ResponseData.Phase) !void {
    if (!bidi.subscribed(method)) {
        return;
    }
    return bidi.sendEvent(method, BaseParameters{
        .bidi = bidi,
        .transfer = transfer,
        .hop = hop,
        .response = .{ .transfer = transfer, .phase = phase },
    });
}

// Which hop of the transfer an event is about.
const Hop = enum {
    // The request the transfer is on now.
    current,
    // The redirect the transfer just followed. req.url is already the
    // redirect target and _redirect_count is already incremented, but the
    // 3xx response is still on the transfer.
    redirect,
};

// network.BaseParameters, the fields every network event has, plus the
// `response` of the response events and the `errorText` of fetchError.
const BaseParameters = struct {
    bidi: *const BiDi,
    transfer: *Transfer,
    // The intercepts that block the request, null when it isn't blocked.
    intercepts: ?[]const []const u8 = null,
    hop: Hop = .current,
    response: ?ResponseData = null,
    error_text: ?[]const u8 = null,

    pub fn jsonStringify(self: *const BaseParameters, jws: anytype) !void {
        const bidi = self.bidi;
        const transfer = self.transfer;
        const req = &transfer.req;

        const ctx = topLevelContext(bidi, transfer);

        try jws.beginObject();
        try jws.objectField("context");
        try jws.write(if (ctx) |c| &c.id else null);

        try jws.objectField("isBlocked");
        try jws.write(self.intercepts != null);
        if (self.intercepts) |intercepts| {
            try jws.objectField("intercepts");
            try jws.write(intercepts);
        }

        // Only the request that loads the top-level document belongs to a
        // navigation.
        try jws.objectField("navigation");
        if (ctx != null and req.resource_type == .document and req.frame_id == ctx.?.frame_id) {
            try jws.write(&ctx.?.navigation_id);
        } else {
            try jws.write(null);
        }

        try jws.objectField("redirectCount");
        try jws.write(switch (self.hop) {
            .current => transfer._redirect_count,
            .redirect => transfer._redirect_count - 1,
        });

        const url = if (transfer.res.header) |header|
            std.mem.span(header.url)
        else
            transfer.req.url;
        try jws.objectField("request");
        try jws.write(RequestData{
            .transfer = transfer,
            .url = switch (self.hop) {
                .current => null,
                .redirect => url,
            },
            // Whether to report the request's cookies, in `cookies` and in the
            // Cookie header. The response events and fetchError don't: we read
            // the jar when we send the event, and by then it can have the
            // response's Set-Cookie.
            // TODO: keep the exact Cookie header sent on the transfer and report it.
            .req_cookies = self.response == null and self.error_text == null,
        });

        if (self.response) |*response| {
            try jws.objectField("response");
            try jws.write(response);
        }

        if (self.error_text) |text| {
            try jws.objectField("errorText");
            try jws.write(text);
        }

        try jws.objectField("timestamp");
        try jws.write(lp.datetime.milliTimestamp(.real));

        try jws.objectField("userContext");
        try jws.write(if (ctx != null) bidi.user_context.id() else null);
        try jws.endObject();
    }
};

// network.RequestData
const RequestData = struct {
    transfer: *Transfer,
    // The url of a redirect hop: req.url is already the redirect target.
    url: ?[]const u8 = null,
    req_cookies: bool,

    pub fn jsonStringify(self: *const RequestData, jws: anytype) !void {
        self._jsonStringify(jws) catch return error.WriteFailed;
    }

    fn _jsonStringify(self: *const RequestData, jws: anytype) !void {
        const transfer = self.transfer;
        const req = &transfer.req;
        const arena = transfer.arena.allocator();

        try jws.beginObject();
        try jws.objectField("request");
        try jws.print("\"{d}\"", .{transfer.id});

        try jws.objectField("url");
        try jws.write(self.url orelse req.url);

        try jws.objectField("method");
        try jws.write(@tagName(req.method));

        var headers_size: usize = 0;
        try jws.objectField("headers");
        try jws.beginArray();
        for (transfer.req_headers.items) |hdr| {
            try jws.write(Header{ .name = hdr.name, .value = hdr.value });
            headers_size += Header.size(hdr.name, hdr.value);
        }

        if (self.req_cookies) {
            // The jar adds the Cookie header when the request goes out, so it
            // isn't in req_headers yet.
            const cookie_header = try transfer.getCookieString(arena);

            if (cookie_header) |value| {
                try jws.write(Header{ .name = "Cookie", .value = value });
                headers_size += Header.size("Cookie", value);
            }
        }
        try jws.endArray();

        try jws.objectField("cookies");
        try jws.beginArray();
        if (self.req_cookies) {
            try transfer.forEachCookie(jws, struct {
                fn write(w: @TypeOf(jws), cookie: *const Cookie) !void {
                    try w.write(storage.BiDiCookie{ .cookie = cookie });
                }
            }.write);
        }
        try jws.endArray();

        try jws.objectField("headersSize");
        try jws.write(headers_size);

        try jws.objectField("bodySize");
        try jws.write(if (req.body) |body| body.len else null);

        try jws.objectField("destination");
        try jws.write(destination(req.resource_type));

        try jws.objectField("initiatorType");
        try jws.write(initiatorType(req.resource_type));

        // Lightpanda doesn't keep fetch timings: every field is 0.
        try jws.objectField("timings");
        try jws.write(FetchTimingInfo{});
        try jws.endObject();
    }
};

// network.Header: the value is a network.BytesValue.
const Header = struct {
    name: []const u8,
    value: []const u8,

    // As written on the wire: "name: value\r\n".
    fn size(name: []const u8, value: []const u8) usize {
        return name.len + 2 + value.len + 2;
    }

    pub fn jsonStringify(self: Header, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("name");
        try jws.write(self.name);
        try jws.objectField("value");
        try writeBytesValue(jws, self.value);
        try jws.endObject();
    }
};

// network.ResponseData
const ResponseData = struct {
    transfer: *Transfer,
    phase: Phase,

    const Phase = enum { started, completed };

    pub fn jsonStringify(self: *const ResponseData, jws: anytype) !void {
        self._jsonStringify(jws) catch return error.WriteFailed;
    }

    fn _jsonStringify(self: *const ResponseData, jws: anytype) !void {
        const transfer = self.transfer;
        var headers_size: usize = 0;
        for (transfer.responseHeaders()) |hdr| {
            headers_size += Header.size(hdr.name, hdr.value);
        }

        const url = if (transfer.res.header) |header|
            std.mem.span(header.url)
        else
            transfer.req.url;
        try jws.beginObject();
        try jws.objectField("url");
        try jws.write(url);

        try jws.objectField("protocol");
        try writeProtocol(jws, transfer, url);

        try jws.objectField("status");
        try jws.write(transfer.responseStatus() orelse 0);

        try jws.objectField("statusText");
        try jws.write(transfer.statusText() orelse "");

        try jws.objectField("fromCache");
        try jws.write(transfer._from_cache);

        try jws.objectField("headers");
        try jws.beginArray();
        for (transfer.responseHeaders()) |hdr| {
            try jws.write(Header{ .name = hdr.name, .value = hdr.value });
        }
        try jws.endArray();

        try writeAuthChallenges(jws, transfer);

        const mime: Mime = blk: {
            if (transfer.contentType()) |ct| {
                break :blk Mime.parse(ct) catch .unknown;
            }
            break :blk .unknown;
        };
        try jws.objectField("mimeType");
        try jws.write(mime.contentTypeString());

        try jws.objectField("headersSize");
        try jws.write(headers_size);

        // The sizes are known once the body is read: at responseStarted,
        // only the headers count.
        switch (self.phase) {
            .started => {
                try jws.objectField("bytesReceived");
                try jws.write(headers_size);
                try jws.objectField("bodySize");
                try jws.write(null);
                try jws.objectField("content");
                try jws.write(.{ .size = 0 });
            },
            .completed => {
                const timing = &transfer._timing;
                try jws.objectField("bytesReceived");
                try jws.write(transfer._encoded_data_length);
                // A cached response wasn't transmitted: its encoded size is
                // its decoded size, as in the resource timing entry.
                try jws.objectField("bodySize");
                try jws.write(if (transfer._from_cache) timing.decoded_body_size else timing.encoded_body_size);
                try jws.objectField("content");
                try jws.write(.{ .size = timing.decoded_body_size });
            },
        }
        try jws.endObject();
    }
};

// The spec's "extract challenges": the challenges of a 401's
// WWW-Authenticate headers, or of a 407's Proxy-Authenticate headers.
fn writeAuthChallenges(jws: anytype, transfer: *const Transfer) !void {
    const name = switch (transfer.responseStatus() orelse 0) {
        401 => "www-authenticate",
        407 => "proxy-authenticate",
        else => return,
    };
    try jws.objectField("authChallenges");
    try jws.beginArray();
    for (transfer.responseHeaders()) |hdr| {
        // The names are lowercase.
        if (!std.mem.eql(u8, hdr.name, name)) continue;
        // network.AuthChallenge has the same fields.
        if (http.AuthChallenge.Parsed.parse(hdr.value)) |challenge| {
            try jws.write(challenge);
        }
    }
    try jws.endArray();
}

// The spec's "get the protocol": the ALPN protocol, else the url's scheme.
fn writeProtocol(jws: anytype, transfer: *const Transfer, url: []const u8) !void {
    const protocol = transfer._timing.protocol;
    if (protocol.len > 0) {
        return jws.write(protocol);
    }
    const i = std.mem.findScalar(u8, url, ':') orelse return jws.write("");
    return jws.write(url[0..i]);
}

// network.BytesValue: a string when the bytes are UTF-8, base64 otherwise.
fn writeBytesValue(jws: anytype, bytes: []const u8) !void {
    try jws.beginObject();
    if (std.unicode.utf8ValidateSlice(bytes)) {
        try jws.objectField("type");
        try jws.write("string");
        try jws.objectField("value");
        try jws.write(bytes);
    } else {
        try jws.objectField("type");
        try jws.write("base64");
        try jws.objectField("value");
        try jws.print("\"{b64}\"", .{bytes});
    }
    try jws.endObject();
}

// network.FetchTimingInfo
const FetchTimingInfo = struct {
    timeOrigin: f64 = 0,
    requestTime: f64 = 0,
    redirectStart: f64 = 0,
    redirectEnd: f64 = 0,
    fetchStart: f64 = 0,
    dnsStart: f64 = 0,
    dnsEnd: f64 = 0,
    connectStart: f64 = 0,
    connectEnd: f64 = 0,
    tlsStart: f64 = 0,
    requestStart: f64 = 0,
    responseStart: f64 = 0,
    responseEnd: f64 = 0,
};

// The Fetch spec's request destination.
// https://fetch.spec.whatwg.org/#concept-request-destination
fn destination(resource_type: HttpClient.Request.ResourceType) []const u8 {
    return switch (resource_type) {
        .document => "document",
        .script => "script",
        .stylesheet => "style",
        .image => "image",
        .audio => "audio",
        .video => "video",
        .text_track => "track",
        .worker => "worker",
        .xhr, .fetch, .eventsource, .beacon, .download => "",
    };
}

// The Fetch spec's request initiator type, null for a navigation.
// https://fetch.spec.whatwg.org/#request-initiator-type
fn initiatorType(resource_type: HttpClient.Request.ResourceType) ?[]const u8 {
    return switch (resource_type) {
        .document, .download => null,
        .xhr => "xmlhttprequest",
        .fetch => "fetch",
        .beacon => "beacon",
        .script => "script",
        .stylesheet => "link",
        .image => "img",
        .audio => "audio",
        .video => "video",
        .text_track => "track",
        .worker, .eventsource => "other",
    };
}

const testing = @import("testing.zig");
test "bidi.network: beforeRequestSent" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    try ctx.processMessage(.{ .id = 1, .method = "session.subscribe", .params = .{ .events = .{"network.beforeRequestSent"} } });
    try navigate(&ctx, context_id, "bidi/network.html");
    const navigation = &ctx.bidi().browsing_context.?.navigation_id;

    // The document request belongs to the navigation.
    try ctx.expectSentEvent("network.beforeRequestSent", .{
        .context = context_id,
        .isBlocked = false,
        .navigation = navigation,
        .redirectCount = 0,
        .userContext = "default",
        .request = .{
            .url = testing.test_server ++ "bidi/network.html",
            .method = "GET",
            .destination = "document",
        },
    });
    const document_request = (try findEvent(&ctx, "network.beforeRequestSent", "bidi/network.html")).object.get("request").?.object;
    try testing.expect(document_request.get("initiatorType").? == .null);
    try testing.expect(document_request.get("bodySize").? == .null);
    try testing.expectEqual(0, document_request.get("cookies").?.array.items.len);
    try testing.expectEqual(13, document_request.get("timings").?.object.count());

    // A subresource doesn't.
    try ctx.expectSentEvent("network.beforeRequestSent", .{
        .context = context_id,
        .request = .{
            .url = testing.test_server ++ "bidi/network.js",
            .destination = "script",
            .initiatorType = "script",
        },
    });
    const script_event = try findEvent(&ctx, "network.beforeRequestSent", "bidi/network.js");
    try testing.expect(script_event.object.get("navigation").? == .null);
}

test "bidi.network: beforeRequestSent cookies and body" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    try ctx.processMessage(.{ .id = 1, .method = "session.subscribe", .params = .{ .events = .{"network"} } });
    try ctx.processMessage(.{ .id = 2, .method = "storage.setCookie", .params = .{
        .cookie = .{ .name = "c1", .value = .{ .type = "string", .value = "v1" }, .domain = "127.0.0.1" },
    } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try navigate(&ctx, context_id, "bidi/network_post.html");

    try ctx.expectSentEvent("network.beforeRequestSent", .{
        .context = context_id,
        .request = .{
            .url = "http://127.0.0.1:9582/xhr",
            .method = "POST",
            .bodySize = 5,
            .destination = "",
            .initiatorType = "fetch",
        },
    });

    const request = (try findEvent(&ctx, "network.beforeRequestSent", "/xhr")).object.get("request").?.object;
    const cookies = request.get("cookies").?.array.items;
    try testing.expectEqual(1, cookies.len);
    try testing.expectEqual(true, std.mem.eql(u8, cookies[0].object.get("name").?.string, "c1"));
    try testing.expectEqual(true, std.mem.eql(u8, cookies[0].object.get("value").?.object.get("value").?.string, "v1"));

    var found = false;
    for (request.get("headers").?.array.items) |header| {
        if (!std.mem.eql(u8, header.object.get("name").?.string, "Cookie")) continue;
        try testing.expectEqual(true, std.mem.eql(u8, header.object.get("value").?.object.get("value").?.string, "c1=v1"));
        found = true;
    }
    try testing.expect(found);
    try testing.expect(request.get("headersSize").?.integer > 0);
}

test "bidi.network: responseStarted and responseCompleted" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    try ctx.processMessage(.{ .id = 1, .method = "session.subscribe", .params = .{ .events = .{"network"} } });
    try navigate(&ctx, context_id, "bidi/network.html");
    const navigation = &ctx.bidi().browsing_context.?.navigation_id;
    const url = testing.test_server ++ "bidi/network.html";

    try ctx.expectSentEvent("network.responseStarted", .{
        .context = context_id,
        .isBlocked = false,
        .navigation = navigation,
        .redirectCount = 0,
        .request = .{ .url = url, .method = "GET" },
        .response = .{
            .url = url,
            .protocol = "http/1.1",
            .status = 200,
            .fromCache = false,
            .mimeType = "text/html",
            .content = .{ .size = 0 },
        },
    });
    try ctx.expectSentEvent("network.responseCompleted", .{
        .context = context_id,
        .navigation = navigation,
        .request = .{ .url = url },
        .response = .{ .url = url, .status = 200 },
    });

    const started = (try findEvent(&ctx, "network.responseStarted", "bidi/network.html")).object;
    try testing.expect(started.get("response").?.object.get("bodySize").? == .null);

    const completed = (try findEvent(&ctx, "network.responseCompleted", "bidi/network.html")).object;
    const response = completed.get("response").?.object;
    try testing.expect(response.get("bodySize").?.integer > 0);
    try testing.expect(response.get("bytesReceived").?.integer > response.get("bodySize").?.integer);
    try testing.expect(response.get("headersSize").?.integer > 0);
    try testing.expect(response.get("content").?.object.get("size").?.integer > 0);
    try testing.expect(response.get("headers").?.array.items.len > 0);

    // The three events of one request share its id, in order.
    const events = try networkEvents(&ctx, "bidi/network.html");
    try testing.expectEqual(3, events.len);
    try std.testing.expectEqualStrings("network.beforeRequestSent", events[0].method);
    try std.testing.expectEqualStrings("network.responseStarted", events[1].method);
    try std.testing.expectEqualStrings("network.responseCompleted", events[2].method);
    for (events[1..]) |e| {
        try std.testing.expectEqualStrings(events[0].request_id, e.request_id);
    }

    // The script's response is not tied to the navigation.
    const script = (try findEvent(&ctx, "network.responseCompleted", "bidi/network.js")).object;
    try testing.expect(script.get("navigation").? == .null);
}

test "bidi.network: redirect" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    try ctx.processMessage(.{ .id = 1, .method = "session.subscribe", .params = .{ .events = .{"network"} } });
    const from = "http://127.0.0.1:9582/redirect-no-fragment";
    const to = "http://127.0.0.1:9582/redirect-target";
    try navigateUrl(&ctx, context_id, from);

    // The 3xx hop: its request and its response, with redirectCount 0.
    try ctx.expectSentEvent("network.responseCompleted", .{
        .context = context_id,
        .redirectCount = 0,
        .request = .{ .url = from },
        .response = .{ .url = from, .status = 302 },
    });
    // The next hop: redirectCount 1.
    try ctx.expectSentEvent("network.beforeRequestSent", .{
        .context = context_id,
        .redirectCount = 1,
        .request = .{ .url = to },
    });
    try ctx.expectSentEvent("network.responseCompleted", .{
        .context = context_id,
        .redirectCount = 1,
        .request = .{ .url = to },
        .response = .{ .url = to, .status = 200, .mimeType = "text/html" },
    });

    // One request id for both hops, events in order.
    const events = try networkEvents(&ctx, "");
    const expected = [_]struct { []const u8, []const u8 }{
        .{ "network.beforeRequestSent", from },
        .{ "network.responseStarted", from },
        .{ "network.responseCompleted", from },
        .{ "network.beforeRequestSent", to },
        .{ "network.responseStarted", to },
        .{ "network.responseCompleted", to },
    };
    try testing.expectEqual(expected.len, events.len);
    for (expected, events) |exp, e| {
        try std.testing.expectEqualStrings(exp[0], e.method);
        try std.testing.expectEqualStrings(exp[1], e.url);
        try std.testing.expectEqualStrings(events[0].request_id, e.request_id);
    }
}

test "bidi.network: fetchError on a failed navigation" {
    testing.silenceLog(&.{ .http, .frame });
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    try ctx.processMessage(.{ .id = 1, .method = "session.subscribe", .params = .{ .events = .{"network"} } });
    // Nothing listens on port 2.
    const url = "http://127.0.0.1:2/";
    try navigateUrl(&ctx, context_id, url);
    const navigation = &ctx.bidi().browsing_context.?.navigation_id;

    try ctx.expectSentEvent("network.fetchError", .{
        .context = context_id,
        .isBlocked = false,
        .navigation = navigation,
        .redirectCount = 0,
        .request = .{ .url = url, .method = "GET", .destination = "document" },
        .errorText = "net::ERR_CONNECTION_REFUSED",
    });

    // The request has no response events.
    const events = try networkEvents(&ctx, url);
    try testing.expectEqual(2, events.len);
    try std.testing.expectEqualStrings("network.beforeRequestSent", events[0].method);
    try std.testing.expectEqualStrings("network.fetchError", events[1].method);
    try std.testing.expectEqualStrings(events[0].request_id, events[1].request_id);
}

test "bidi.network: fetchError on a request the page aborts" {
    testing.silenceLog(&.{ .http, .js, .frame });
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    try ctx.processMessage(.{ .id = 1, .method = "session.subscribe", .params = .{ .events = .{"network.fetchError"} } });
    try navigate(&ctx, context_id, "bidi/network_abort.html");

    try ctx.expectSentEvent("network.fetchError", .{
        .context = context_id,
        .request = .{ .url = "http://127.0.0.1:9582/xhr/slow", .initiatorType = "fetch" },
        .errorText = "net::ERR_ABORTED",
    });
    const event = (try findEvent(&ctx, "network.fetchError", "/xhr/slow")).object;
    try testing.expect(event.get("navigation").? == .null);

    // Only fetchError is subscribed: the document's other events aren't sent.
    try testing.expectError(error.EventNotFound, findEvent(&ctx, "network.beforeRequestSent", "/xhr/slow"));
}

test "bidi.network: no event without a subscription" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.createContext(.{ .url = "bidi/network.html" });
    try testing.expectError(error.EventNotFound, findEvent(&ctx, "network.beforeRequestSent", "bidi/network.html"));
}

test "bidi.network: addIntercept and removeIntercept" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    try ctx.processMessage(.{ .id = 1, .method = "network.addIntercept", .params = .{
        .phases = .{ "beforeRequestSent", "responseStarted" },
        .contexts = .{context_id},
        .urlPatterns = .{
            .{ .type = "string", .pattern = "http://127.0.0.1:9582/a" },
            .{ .type = "pattern", .hostname = "localhost" },
        },
    } });

    const intercepts = &ctx.bidi().intercepts;
    try testing.expectEqual(1, intercepts.items.len);
    const intercept = &intercepts.items[0];
    const id = try testing.arena.dupe(u8, &intercept.id);
    try ctx.expectSentResult(.{ .intercept = id }, .{ .id = 1 });

    try testing.expectEqual(true, std.mem.eql(u8, context_id, &intercept.context.?));
    try testing.expectEqual(true, intercept.phases.contains(.beforeRequestSent));
    try testing.expectEqual(true, intercept.phases.contains(.responseStarted));
    try testing.expectEqual(false, intercept.phases.contains(.authRequired));
    try testing.expectEqual(2, intercept.url_patterns.len);

    // Without contexts and urlPatterns: every navigable, every url.
    try ctx.processMessage(.{ .id = 2, .method = "network.addIntercept", .params = .{ .phases = .{"authRequired"} } });
    try testing.expectEqual(2, intercepts.items.len);
    try testing.expect(intercepts.items[1].context == null);
    try testing.expectEqual(0, intercepts.items[1].url_patterns.len);

    try ctx.processMessage(.{ .id = 3, .method = "network.removeIntercept", .params = .{ .intercept = id } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try testing.expectEqual(1, intercepts.items.len);

    // Already removed.
    try ctx.processMessage(.{ .id = 4, .method = "network.removeIntercept", .params = .{ .intercept = id } });
    try ctx.expectSentError("no such intercept", "unknown intercept", .{ .id = 4 });
}

test "bidi.network: addIntercept errors" {
    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.createContext(.{});
    const session_capacity = ctx.bidi().session_arena.queryCapacity();

    try ctx.processMessage(.{ .id = 1, .method = "network.addIntercept", .params = .{ .phases = .{} } });
    try ctx.expectSentError("invalid argument", "phases is empty", .{ .id = 1 });

    try ctx.processMessage(.{ .id = 2, .method = "network.addIntercept", .params = .{ .phases = .{"responseCompleted"} } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 2 });

    try ctx.processMessage(.{ .id = 3, .method = "network.addIntercept", .params = .{ .phases = .{"beforeRequestSent"}, .contexts = .{} } });
    try ctx.expectSentError("invalid argument", "contexts is empty", .{ .id = 3 });

    try ctx.processMessage(.{ .id = 4, .method = "network.addIntercept", .params = .{ .phases = .{"beforeRequestSent"}, .contexts = .{"nope"} } });
    try ctx.expectSentError("no such frame", "unknown context", .{ .id = 4 });

    try ctx.processMessage(.{ .id = 5, .method = "network.addIntercept", .params = .{
        .phases = .{"beforeRequestSent"},
        .urlPatterns = .{.{ .type = "pattern", .pathname = "/*" }},
    } });
    try ctx.expectSentError("invalid argument", "invalid url pattern", .{ .id = 5 });

    try ctx.processMessage(.{ .id = 6, .method = "network.addIntercept", .params = .{} });
    try ctx.expectSentError("invalid argument", null, .{ .id = 6 });

    try ctx.processMessage(.{ .id = 7, .method = "network.removeIntercept", .params = .{} });
    try ctx.expectSentError("invalid argument", null, .{ .id = 7 });

    try ctx.processMessage(.{ .id = 8, .method = "network.addIntercept", .params = .{
        .phases = .{"beforeRequestSent"},
        .urlPatterns = .{.{ .type = "nope" }},
    } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 8 });

    try ctx.processMessage(.{ .id = 9, .method = "network.addIntercept", .params = .{
        .phases = .{"beforeRequestSent"},
        .urlPatterns = .{
            .{ .type = "string", .pattern = "http://127.0.0.1:9582/a" },
            .{ .type = "pattern", .hostname = "a/b" },
        },
    } });
    try ctx.expectSentError("invalid argument", "invalid url pattern", .{ .id = 9 });

    // None of them added an intercept, or left anything in the session arena.
    try testing.expectEqual(0, ctx.bidi().intercepts.items.len);
    try testing.expectEqual(session_capacity, ctx.bidi().session_arena.queryCapacity());
}

test "bidi.network: Intercept.matches" {
    const arena = testing.arena;
    const context = "11111111-1111-4111-8111-111111111111";
    const url: UrlPattern.Components = .init("http://127.0.0.1:9582/a");

    const patterns = [_]UrlPattern{
        try UrlPattern.parse(arena, .{ .type = .pattern, .pathname = "/a" }),
        try UrlPattern.parse(arena, .{ .type = .pattern, .hostname = "localhost" }),
    };
    var intercept: Intercept = .{
        .id = undefined,
        .phases = .initOne(.beforeRequestSent),
        .context = context.*,
        .url_patterns = &patterns,
    };

    try testing.expect(intercept.matches(.beforeRequestSent, context, &url));
    // Another phase.
    try testing.expect(!intercept.matches(.responseStarted, context, &url));
    // Another context, or no context (a request with no top-level context).
    try testing.expect(!intercept.matches(.beforeRequestSent, "22222222-2222-4222-8222-222222222222", &url));
    try testing.expect(!intercept.matches(.beforeRequestSent, null, &url));
    // One pattern is enough.
    try testing.expect(intercept.matches(.beforeRequestSent, context, &.init("http://localhost:9582/b")));
    try testing.expect(!intercept.matches(.beforeRequestSent, context, &.init("http://127.0.0.1:9582/b")));

    // No context and no patterns: every request in the phase.
    intercept.context = null;
    intercept.url_patterns = &.{};
    try testing.expect(intercept.matches(.beforeRequestSent, null, &.init("http://example.com/")));
}

test "bidi.network: unknown command" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.startSession();
    try ctx.processMessage(.{ .id = 1, .method = "network.nope", .params = .{} });
    try ctx.expectSentError("unknown command", "network.nope", .{ .id = 1 });
}

// Navigates to a fixture under testing.test_server.
test "bidi.network: beforeRequestSent blocks, continueRequest resumes" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    const intercept = try startIntercepted(&ctx, context_id, .{"network"});

    // The fetch is blocked, the document isn't.
    try ctx.expectSentEvent("network.beforeRequestSent", .{
        .context = context_id,
        .isBlocked = true,
        .intercepts = .{intercept},
        .request = .{ .url = echo_url, .method = "GET" },
    });
    try ctx.expectSentEvent("network.beforeRequestSent", .{
        .isBlocked = false,
        .request = .{ .url = testing.test_server ++ "bidi/network_intercept.html" },
    });
    const document = (try findEvent(&ctx, "network.beforeRequestSent", "bidi/network_intercept.html")).object;
    try testing.expect(document.get("intercepts") == null);
    try testing.expectEqual(1, ctx.bidi().blocked_requests.count());

    const request = try blockedRequestId(&ctx);
    try ctx.processMessage(.{ .id = 3, .method = "network.continueRequest", .params = .{ .request = request } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.wait();

    try expectResult(&ctx, context_id, "NONE");
    try ctx.expectSentEvent("network.responseCompleted", .{
        .isBlocked = false,
        .request = .{ .request = request, .url = echo_url },
        .response = .{ .status = 200 },
    });
    try testing.expectEqual(0, ctx.bidi().blocked_requests.count());

    // It's no longer blocked.
    try ctx.processMessage(.{ .id = 4, .method = "network.continueRequest", .params = .{ .request = request } });
    try ctx.expectSentError("no such request", "unknown request", .{ .id = 4 });
}

test "bidi.network: continueRequest changes the request" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    _ = try startIntercepted(&ctx, context_id, .{"network"});

    const request = try blockedRequestId(&ctx);
    const url = "http://127.0.0.1:9582/echo-authorization";
    try ctx.processMessage(.{ .id = 3, .method = "network.continueRequest", .params = .{
        .request = request,
        .url = url,
        .method = "PUT",
        .headers = .{.{ .name = "Authorization", .value = .{ .type = "string", .value = "bidi" } }},
        .cookies = .{
            .{ .name = "a", .value = .{ .type = "string", .value = "1" } },
            .{ .name = "b", .value = .{ .type = "base64", .value = "Mg==" } },
        },
        .body = .{ .type = "string", .value = "abc" },
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.wait();

    // The server got the new url and header.
    try expectResult(&ctx, context_id, "bidi");
    try ctx.expectSentEvent("network.responseCompleted", .{
        .request = .{ .request = request, .url = url, .method = "PUT", .bodySize = 3 },
        .response = .{ .url = url, .status = 200 },
    });

    const completed = (try findEvent(&ctx, "network.responseCompleted", "/echo-authorization")).object;
    var cookie: ?[]const u8 = null;
    for (completed.get("request").?.object.get("headers").?.array.items) |header| {
        if (std.mem.eql(u8, header.object.get("name").?.string, "Cookie")) {
            cookie = header.object.get("value").?.object.get("value").?.string;
        }
    }
    try std.testing.expectEqualStrings("a=1; b=2", cookie.?);
}

test "bidi.network: continueRequest cookies only replace the Cookie header" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    _ = try startIntercepted(&ctx, context_id, .{"network"});

    const request = try blockedRequestId(&ctx);
    try ctx.processMessage(.{ .id = 3, .method = "network.continueRequest", .params = .{
        .request = request,
        .cookies = .{.{ .name = "a", .value = .{ .type = "string", .value = "1" } }},
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.wait();

    try expectResult(&ctx, context_id, "NONE");
    const completed = (try findEvent(&ctx, "network.responseCompleted", "/echo-x-hop")).object;
    var cookie: ?[]const u8 = null;
    var user_agent = false;
    for (completed.get("request").?.object.get("headers").?.array.items) |header| {
        const name = header.object.get("name").?.string;
        if (std.mem.eql(u8, name, "Cookie")) {
            cookie = header.object.get("value").?.object.get("value").?.string;
        }
        if (std.mem.eql(u8, name, "User-Agent")) {
            user_agent = true;
        }
    }
    try std.testing.expectEqualStrings("a=1", cookie.?);
    try testing.expect(user_agent);
}

test "bidi.network: continueRequest cookies keep the CORS preflight" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    _ = try startInterceptedOn(&ctx, context_id, .{"network"}, "bidi/network_intercept_cors.html", "/echo_headers");

    // Only the Cookie header changes: the page's x-other is still an author
    // header, so the preflight runs, and refuses it.
    const request = try blockedRequestIdOf(&ctx, "/echo_headers");
    try ctx.processMessage(.{ .id = 3, .method = "network.continueRequest", .params = .{
        .request = request,
        .cookies = .{.{ .name = "a", .value = .{ .type = "string", .value = "1" } }},
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try runReleasingBlocked(&ctx);

    try expectResult(&ctx, context_id, "error: TypeError");
}

test "bidi.network: continueRequest body outlives the command" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    _ = try startInterceptedOn(&ctx, context_id, .{"network"}, "bidi/network_intercept_post.html", "/307-echo-body");

    // The escape makes the JSON parser decode the value into the message
    // arena, and not slice the test's message, which is never freed.
    const request = try blockedRequestIdOf(&ctx, "/307-echo-body");
    try ctx.processMessage(.{ .id = 3, .method = "network.continueRequest", .params = .{
        .request = request,
        .body = .{ .type = "string", .value = "changed\tbody" },
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    // Free the message's memory, as the end of a dispatch can.
    _ = ctx.bidi().message_arena.reset(.free_all);
    try ctx.wait();

    // The 307 sent the body again, long after the command.
    try expectResult(&ctx, context_id, "changed\tbody");
}

test "bidi.network: continueRequest headers and cookies outlive the command" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    _ = try startIntercepted(&ctx, context_id, .{"network"});

    // The escape and the base64 put the values in the message arena, not in
    // the test's message, which is never freed.
    const request = try blockedRequestId(&ctx);
    const url = "http://127.0.0.1:9582/echo-authorization";
    try ctx.processMessage(.{ .id = 3, .method = "network.continueRequest", .params = .{
        .request = request,
        .url = url,
        .headers = .{.{ .name = "Authorization", .value = .{ .type = "string", .value = "a\tb" } }},
        .cookies = .{.{ .name = "c", .value = .{ .type = "base64", .value = "Mg==" } }},
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    // Free the message's memory, as the end of a dispatch can.
    _ = ctx.bidi().message_arena.reset(.free_all);
    try ctx.wait();

    try expectResult(&ctx, context_id, "a\tb");
    const completed = (try findEvent(&ctx, "network.responseCompleted", "/echo-authorization")).object;
    var cookie: ?[]const u8 = null;
    for (completed.get("request").?.object.get("headers").?.array.items) |header| {
        if (std.mem.eql(u8, header.object.get("name").?.string, "Cookie")) {
            cookie = header.object.get("value").?.object.get("value").?.string;
        }
    }
    try std.testing.expectEqualStrings("c=2", cookie.?);
}

test "bidi.network: provideResponse answers a blocked request" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    _ = try startIntercepted(&ctx, context_id, .{"network"});

    const request = try blockedRequestId(&ctx);
    try ctx.processMessage(.{ .id = 3, .method = "network.provideResponse", .params = .{
        .request = request,
        .statusCode = 201,
        .reasonPhrase = "Made Up",
        .headers = .{
            .{ .name = "Content-Type", .value = .{ .type = "string", .value = "text/plain" } },
            .{ .name = "X-Provided", .value = .{ .type = "base64", .value = "eWVz" } },
        },
        .cookies = .{.{
            .name = "provided",
            .value = .{ .type = "string", .value = "1" },
            .path = "/",
            .maxAge = 3600,
            .sameSite = "lax",
        }},
        .body = .{ .type = "string", .value = "provided\tbody" },
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    // The body is copied: free the message's memory, as the end of a
    // dispatch can.
    _ = ctx.bidi().message_arena.reset(.free_all);
    try ctx.wait();

    // The page got the provided body and phrase, and the jar the cookie.
    try expectResult(&ctx, context_id, "provided\tbody");
    try expectStatusText(&ctx, context_id, "Made Up");
    try ctx.processMessage(.{ .id = 201, .method = "script.evaluate", .params = .{
        .expression = "document.cookie",
        .target = .{ .context = context_id },
        .awaitPromise = false,
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "provided=1" } }, .{ .id = 201 });

    try ctx.expectSentEvent("network.responseCompleted", .{
        .isBlocked = false,
        .request = .{ .request = request, .url = echo_url },
        .response = .{ .url = echo_url, .status = 201, .statusText = "Made Up", .mimeType = "text/plain" },
    });
    const completed = (try findEvent(&ctx, "network.responseCompleted", "/echo-x-hop")).object;
    const headers = completed.get("response").?.object.get("headers").?.array.items;
    var provided: ?[]const u8 = null;
    var set_cookie: ?[]const u8 = null;
    for (headers) |header| {
        const name = header.object.get("name").?.string;
        const value = header.object.get("value").?.object.get("value").?.string;
        if (std.ascii.eqlIgnoreCase(name, "x-provided")) provided = value;
        if (std.ascii.eqlIgnoreCase(name, "set-cookie")) set_cookie = value;
    }
    try std.testing.expectEqualStrings("yes", provided.?);
    try std.testing.expectEqualStrings("provided=1;Max-Age=3600;Path=/;SameSite=lax", set_cookie.?);
    try testing.expectEqual(0, ctx.bidi().blocked_requests.count());

    try ctx.processMessage(.{ .id = 4, .method = "network.provideResponse", .params = .{ .request = request } });
    try ctx.expectSentError("no such request", "unknown request", .{ .id = 4 });
}

test "bidi.network: provideResponse defaults" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    _ = try startIntercepted(&ctx, context_id, .{"network"});

    // A 200 with no header and no body.
    const request = try blockedRequestId(&ctx);
    try ctx.processMessage(.{ .id = 3, .method = "network.provideResponse", .params = .{ .request = request } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.wait();

    try expectResult(&ctx, context_id, "");
    // No phrase: the status code's standard one, as in Chrome.
    try expectStatusText(&ctx, context_id, "OK");
    try ctx.expectSentEvent("network.responseCompleted", .{
        .request = .{ .request = request },
        .response = .{ .status = 200 },
    });
}

test "bidi.network: provideResponse answers a navigation" {
    var ctx = try testing.context();
    defer ctx.deinit();

    // Nothing is served at that url.
    const context_id = try ctx.createContext(.{});
    _ = try startInterceptedOn(&ctx, context_id, .{"network"}, "bidi/provided.html", "/src/browser/tests/bidi/provided.html");

    const request = try blockedRequestIdOf(&ctx, "/provided.html");
    try ctx.processMessage(.{ .id = 3, .method = "network.provideResponse", .params = .{
        .request = request,
        .headers = .{.{ .name = "Content-Type", .value = .{ .type = "string", .value = "text/html" } }},
        .body = .{ .type = "string", .value = "<script>window.result = 'provided page'</script>" },
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.wait();

    try expectResult(&ctx, context_id, "provided page");
}

test "bidi.network: provideResponse errors" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    _ = try startIntercepted(&ctx, context_id, .{"network"});
    const request = try blockedRequestId(&ctx);

    try ctx.processMessage(.{ .id = 10, .method = "network.provideResponse", .params = .{ .request = "999999" } });
    try ctx.expectSentError("no such request", "unknown request", .{ .id = 10 });
    try ctx.processMessage(.{ .id = 11, .method = "network.provideResponse", .params = .{ .request = request, .statusCode = 42 } });
    try ctx.expectSentError("invalid argument", "invalid status code", .{ .id = 11 });
    try ctx.processMessage(.{ .id = 12, .method = "network.provideResponse", .params = .{ .request = request, .statusCode = 70000 } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 12 });
    try ctx.processMessage(.{ .id = 13, .method = "network.provideResponse", .params = .{
        .request = request,
        .headers = .{.{ .name = "a", .value = .{ .type = "string", .value = "1\r\nb: 2" } }},
    } });
    try ctx.expectSentError("invalid argument", "invalid header", .{ .id = 13 });
    try ctx.processMessage(.{ .id = 14, .method = "network.provideResponse", .params = .{
        .request = request,
        .cookies = .{.{ .name = "a", .value = .{ .type = "string", .value = "1; admin=true" } }},
    } });
    try ctx.expectSentError("invalid argument", "invalid cookie", .{ .id = 14 });
    try ctx.processMessage(.{ .id = 15, .method = "network.provideResponse", .params = .{
        .request = request,
        .cookies = .{.{ .name = "a", .value = .{ .type = "string", .value = "1" }, .path = "/;Domain=evil" }},
    } });
    try ctx.expectSentError("invalid argument", "invalid cookie", .{ .id = 15 });
    try ctx.processMessage(.{ .id = 16, .method = "network.provideResponse", .params = .{
        .request = request,
        .cookies = .{.{ .name = "a", .value = .{ .type = "base64", .value = "!!" } }},
    } });
    try ctx.expectSentError("invalid argument", "invalid cookie", .{ .id = 16 });
    try ctx.processMessage(.{ .id = 17, .method = "network.provideResponse", .params = .{
        .request = request,
        .body = .{ .type = "base64", .value = "!!" },
    } });
    try ctx.expectSentError("invalid argument", "invalid body", .{ .id = 17 });
    try ctx.processMessage(.{ .id = 18, .method = "network.provideResponse", .params = .{
        .request = request,
        .cookies = .{.{ .name = "a", .value = .{ .type = "string", .value = "1" }, .sameSite = "nope" }},
    } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 18 });

    // None of them answered it.
    try testing.expectEqual(1, ctx.bidi().blocked_requests.count());
    try ctx.processMessage(.{ .id = 19, .method = "network.continueRequest", .params = .{ .request = request } });
    try ctx.expectSentResult(null, .{ .id = 19 });
    try ctx.wait();
    try expectResult(&ctx, context_id, "NONE");
}

test "bidi.network: failRequest" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    _ = try startIntercepted(&ctx, context_id, .{"network"});

    const request = try blockedRequestId(&ctx);
    try ctx.processMessage(.{ .id = 3, .method = "network.failRequest", .params = .{ .request = request } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.wait();

    try expectResult(&ctx, context_id, "error: TypeError");
    try ctx.expectSentEvent("network.fetchError", .{
        .isBlocked = false,
        .errorText = "net::ERR_FAILED",
        .request = .{ .request = request, .url = echo_url },
    });
    try testing.expectEqual(0, ctx.bidi().blocked_requests.count());

    try ctx.processMessage(.{ .id = 4, .method = "network.failRequest", .params = .{ .request = request } });
    try ctx.expectSentError("no such request", "unknown request", .{ .id = 4 });
}

test "bidi.network: continueRequest and failRequest errors" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    _ = try startIntercepted(&ctx, context_id, .{"network"});
    const request = try blockedRequestId(&ctx);

    try ctx.processMessage(.{ .id = 10, .method = "network.continueRequest", .params = .{ .request = "999999" } });
    try ctx.expectSentError("no such request", "unknown request", .{ .id = 10 });
    try ctx.processMessage(.{ .id = 11, .method = "network.continueRequest", .params = .{ .request = "nope" } });
    try ctx.expectSentError("no such request", "unknown request", .{ .id = 11 });
    try ctx.processMessage(.{ .id = 12, .method = "network.failRequest", .params = .{ .request = "999999" } });
    try ctx.expectSentError("no such request", "unknown request", .{ .id = 12 });

    try ctx.processMessage(.{ .id = 13, .method = "network.continueRequest", .params = .{ .request = request, .method = "FOO" } });
    try ctx.expectSentError("invalid argument", "unsupported method", .{ .id = 13 });
    try ctx.processMessage(.{ .id = 14, .method = "network.continueRequest", .params = .{ .request = request, .url = "not a url" } });
    try ctx.expectSentError("invalid argument", "invalid url", .{ .id = 14 });
    try ctx.processMessage(.{ .id = 15, .method = "network.continueRequest", .params = .{
        .request = request,
        .headers = .{.{ .name = "a b", .value = .{ .type = "string", .value = "1" } }},
    } });
    try ctx.expectSentError("invalid argument", "invalid header", .{ .id = 15 });
    try ctx.processMessage(.{ .id = 16, .method = "network.continueRequest", .params = .{
        .request = request,
        .headers = .{.{ .name = "a", .value = .{ .type = "string", .value = "1\r\nb: 2" } }},
    } });
    try ctx.expectSentError("invalid argument", "invalid header", .{ .id = 16 });
    try ctx.processMessage(.{ .id = 17, .method = "network.continueRequest", .params = .{
        .request = request,
        .body = .{ .type = "base64", .value = "!!" },
    } });
    try ctx.expectSentError("invalid argument", "invalid body", .{ .id = 17 });
    try ctx.processMessage(.{ .id = 20, .method = "network.continueRequest", .params = .{
        .request = request,
        .cookies = .{.{ .name = "a", .value = .{ .type = "string", .value = "1\r\nX-Evil: injected" } }},
    } });
    try ctx.expectSentError("invalid argument", "invalid cookie", .{ .id = 20 });
    try ctx.processMessage(.{ .id = 21, .method = "network.continueRequest", .params = .{
        .request = request,
        .cookies = .{.{ .name = "a\nb", .value = .{ .type = "base64", .value = "MQ==" } }},
    } });
    try ctx.expectSentError("invalid argument", "invalid cookie", .{ .id = 21 });
    try ctx.processMessage(.{ .id = 22, .method = "network.continueRequest", .params = .{
        .request = request,
        .cookies = .{.{ .name = "a", .value = .{ .type = "string", .value = "1; admin=true" } }},
    } });
    try ctx.expectSentError("invalid argument", "invalid cookie", .{ .id = 22 });
    try ctx.processMessage(.{ .id = 23, .method = "network.continueRequest", .params = .{
        .request = request,
        .headers = .{.{ .name = "a", .value = .{ .type = "base64", .value = "!!" } }},
    } });
    try ctx.expectSentError("invalid argument", "invalid header", .{ .id = 23 });
    try ctx.processMessage(.{ .id = 24, .method = "network.continueRequest", .params = .{
        .request = request,
        .cookies = .{.{ .name = "a", .value = .{ .type = "base64", .value = "!!" } }},
    } });
    try ctx.expectSentError("invalid argument", "invalid cookie", .{ .id = 24 });
    try ctx.processMessage(.{ .id = 18, .method = "network.continueRequest", .params = .{} });
    try ctx.expectSentError("invalid argument", null, .{ .id = 18 });

    // None of them released it, or changed it.
    try testing.expectEqual(1, ctx.bidi().blocked_requests.count());
    try ctx.processMessage(.{ .id = 19, .method = "network.continueRequest", .params = .{ .request = request } });
    try ctx.expectSentResult(null, .{ .id = 19 });
    try ctx.wait();
    try expectResult(&ctx, context_id, "NONE");
}

test "bidi.network: an intercept doesn't block without a beforeRequestSent subscription" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    try ctx.processMessage(.{ .id = 1, .method = "session.subscribe", .params = .{ .events = .{"network.responseCompleted"} } });
    try ctx.processMessage(.{ .id = 2, .method = "network.addIntercept", .params = .{ .phases = .{"beforeRequestSent"} } });
    try navigate(&ctx, context_id, "bidi/network_intercept.html");

    try expectResult(&ctx, context_id, "NONE");
    try testing.expectEqual(0, ctx.bidi().blocked_requests.count());
    try ctx.expectSentEvent("network.responseCompleted", .{
        .isBlocked = false,
        .request = .{ .url = echo_url },
    });
}

test "bidi.network: responseStarted blocks, continueResponse resumes" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    const intercept = try startResponseIntercepted(&ctx, context_id, .{"network"});

    try ctx.expectSentEvent("network.responseStarted", .{
        .context = context_id,
        .isBlocked = true,
        .intercepts = .{intercept},
        .request = .{ .url = echo_url, .method = "GET" },
        .response = .{ .url = echo_url, .status = 200 },
    });
    try testing.expectEqual(1, ctx.bidi().blocked_requests.count());

    const request = try blockedResponseId(&ctx, "/echo-x-hop");
    try ctx.processMessage(.{ .id = 3, .method = "network.continueResponse", .params = .{ .request = request } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.wait();

    try expectResult(&ctx, context_id, "NONE");
    try testing.expectEqual(0, ctx.bidi().blocked_requests.count());
    try testing.expectEqual(0, ctx.bidi().response_started.count());

    // responseStarted is sent once, when the response is blocked.
    const events = try networkEvents(&ctx, "/echo-x-hop");
    try testing.expectEqual(3, events.len);
    try std.testing.expectEqualStrings("network.beforeRequestSent", events[0].method);
    try std.testing.expectEqualStrings("network.responseStarted", events[1].method);
    try std.testing.expectEqualStrings("network.responseCompleted", events[2].method);
    for (events) |e| {
        try std.testing.expectEqualStrings(request, e.request_id);
    }
    try ctx.expectSentEvent("network.responseCompleted", .{
        .isBlocked = false,
        .request = .{ .request = request, .url = echo_url },
        .response = .{ .status = 200 },
    });

    // It's no longer blocked.
    try ctx.processMessage(.{ .id = 4, .method = "network.continueResponse", .params = .{ .request = request } });
    try ctx.expectSentError("no such request", "unknown request", .{ .id = 4 });
}

test "bidi.network: failRequest in responseStarted" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    _ = try startResponseIntercepted(&ctx, context_id, .{"network"});

    const request = try blockedResponseId(&ctx, "/echo-x-hop");
    try ctx.processMessage(.{ .id = 3, .method = "network.failRequest", .params = .{ .request = request } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.wait();

    try expectResult(&ctx, context_id, "error: TypeError");
    try ctx.expectSentEvent("network.fetchError", .{
        .isBlocked = false,
        .errorText = "net::ERR_FAILED",
        .request = .{ .request = request, .url = echo_url },
    });
    try testing.expectEqual(0, ctx.bidi().blocked_requests.count());
    try testing.expectEqual(0, ctx.bidi().response_started.count());
}

test "bidi.network: responseStarted blocks a redirect" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    const from = "http://127.0.0.1:9582/redirect-no-fragment";
    const to = "http://127.0.0.1:9582/redirect-target";
    _ = try startInterceptedAt(&ctx, context_id, .{"network"}, "responseStarted", from, "/redirect-no-fragment");

    try ctx.expectSentEvent("network.responseStarted", .{
        .isBlocked = true,
        .redirectCount = 0,
        .request = .{ .url = from },
        .response = .{ .url = from, .status = 302 },
    });

    const request = try blockedResponseId(&ctx, "/redirect-no-fragment");
    try ctx.processMessage(.{ .id = 3, .method = "network.continueResponse", .params = .{ .request = request } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.wait();

    // The redirect is followed, and the 3xx gets one responseStarted.
    const events = try networkEvents(&ctx, "");
    const expected = [_]struct { []const u8, []const u8 }{
        .{ "network.beforeRequestSent", from },
        .{ "network.responseStarted", from },
        .{ "network.responseCompleted", from },
        .{ "network.beforeRequestSent", to },
        .{ "network.responseStarted", to },
        .{ "network.responseCompleted", to },
    };
    try testing.expectEqual(expected.len, events.len);
    for (expected, events) |exp, e| {
        try std.testing.expectEqualStrings(exp[0], e.method);
        try std.testing.expectEqualStrings(exp[1], e.url);
        try std.testing.expectEqualStrings(request, e.request_id);
    }
    try testing.expectEqual(0, ctx.bidi().response_started.count());
}

test "bidi.network: continueResponse errors" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    _ = try startResponseIntercepted(&ctx, context_id, .{"network"});
    const request = try blockedResponseId(&ctx, "/echo-x-hop");

    try ctx.processMessage(.{ .id = 10, .method = "network.continueResponse", .params = .{ .request = "999999" } });
    try ctx.expectSentError("no such request", "unknown request", .{ .id = 10 });
    try ctx.processMessage(.{ .id = 11, .method = "network.continueResponse", .params = .{ .request = request, .statusCode = 42 } });
    try ctx.expectSentError("invalid argument", "invalid status code", .{ .id = 11 });
    try ctx.processMessage(.{ .id = 12, .method = "network.continueResponse", .params = .{
        .request = request,
        .headers = .{.{ .name = "a", .value = .{ .type = "string", .value = "1\r\nb: 2" } }},
    } });
    try ctx.expectSentError("invalid argument", "invalid header", .{ .id = 12 });
    try ctx.processMessage(.{ .id = 13, .method = "network.continueResponse", .params = .{
        .request = request,
        .cookies = .{.{ .name = "a", .value = .{ .type = "string", .value = "1; admin=true" } }},
    } });
    try ctx.expectSentError("invalid argument", "invalid cookie", .{ .id = 13 });
    try ctx.processMessage(.{ .id = 14, .method = "network.continueRequest", .params = .{ .request = request } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 14 });
    try ctx.processMessage(.{ .id = 15, .method = "network.provideResponse", .params = .{
        .request = request,
        .body = .{ .type = "base64", .value = "!!" },
    } });
    try ctx.expectSentError("invalid argument", "invalid body", .{ .id = 15 });
    try ctx.processMessage(.{ .id = 16, .method = "network.continueResponse", .params = .{} });
    try ctx.expectSentError("invalid argument", null, .{ .id = 16 });

    // None of them released it.
    try testing.expectEqual(1, ctx.bidi().blocked_requests.count());
    try ctx.processMessage(.{ .id = 19, .method = "network.continueResponse", .params = .{ .request = request } });
    try ctx.expectSentResult(null, .{ .id = 19 });
    try ctx.wait();
    try expectResult(&ctx, context_id, "NONE");
}

test "bidi.network: continueResponse changes the response" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    _ = try startResponseIntercepted(&ctx, context_id, .{"network"});

    const request = try blockedResponseId(&ctx, "/echo-x-hop");
    try ctx.processMessage(.{ .id = 3, .method = "network.continueResponse", .params = .{
        .request = request,
        .statusCode = 203,
        .reasonPhrase = "Changed",
        .headers = .{
            .{ .name = "Content-Type", .value = .{ .type = "string", .value = "text/plain" } },
            .{ .name = "X-Changed", .value = .{ .type = "string", .value = "yes" } },
        },
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    // Everything is copied: free the message's memory, as the end of a
    // dispatch can.
    _ = ctx.bidi().message_arena.reset(.free_all);
    try ctx.wait();

    // The server's body, with the new status and headers.
    try expectResult(&ctx, context_id, "NONE");
    try expectStatusText(&ctx, context_id, "Changed");
    try ctx.expectSentEvent("network.responseCompleted", .{
        .request = .{ .request = request, .url = echo_url },
        .response = .{ .status = 203, .statusText = "Changed", .mimeType = "text/plain" },
    });
    const headers = try completedHeaders(&ctx, "/echo-x-hop");
    try std.testing.expectEqualStrings("yes", headerValue(headers, "x-changed").?);
    // headers replace all the server's headers.
    try testing.expectEqual(2, headers.len);
    try testing.expectEqual(0, ctx.bidi().blocked_requests.count());
}

test "bidi.network: continueResponse cookies replace only the Set-Cookie headers" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    const url = "http://127.0.0.1:9582/set_cookie";
    _ = try startInterceptedAt(&ctx, context_id, .{"network"}, "responseStarted", url, "/set_cookie");

    const request = try blockedResponseId(&ctx, "/set_cookie");
    try ctx.processMessage(.{ .id = 3, .method = "network.continueResponse", .params = .{
        .request = request,
        .cookies = .{.{ .name = "a", .value = .{ .type = "string", .value = "1" } }},
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.wait();

    const headers = try completedHeaders(&ctx, "/set_cookie");
    try std.testing.expectEqualStrings("yes", headerValue(headers, "x-visible").?);
    var set_cookies: usize = 0;
    for (headers) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "set-cookie")) continue;
        set_cookies += 1;
        try std.testing.expectEqualStrings("a=1", header.value);
    }
    try testing.expectEqual(1, set_cookies);
}

test "bidi.network: provideResponse in responseStarted keeps what isn't given" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    _ = try startResponseIntercepted(&ctx, context_id, .{"network"});

    const request = try blockedResponseId(&ctx, "/echo-x-hop");
    try ctx.processMessage(.{ .id = 3, .method = "network.provideResponse", .params = .{
        .request = request,
        .body = .{ .type = "string", .value = "provided" },
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    _ = ctx.bidi().message_arena.reset(.free_all);
    try ctx.wait();

    // The new body, with the server's status, phrase and headers.
    try expectResult(&ctx, context_id, "provided");
    try expectStatusText(&ctx, context_id, "OK");
    try ctx.expectSentEvent("network.responseCompleted", .{
        .request = .{ .request = request, .url = echo_url },
        .response = .{ .status = 200, .mimeType = "text/plain" },
    });
    const completed = (try findEvent(&ctx, "network.responseCompleted", "/echo-x-hop")).object;
    // bodySize stays what the server sent; content is what the page got.
    const response = completed.get("response").?.object;
    try testing.expectEqual(8, response.get("content").?.object.get("size").?.integer);
    // Only a 401 or a 407 has challenges.
    try testing.expect(response.get("authChallenges") == null);
}

test "bidi.network: continueResponse headers on every response keep the redirect events" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    try ctx.processMessage(.{ .id = 1, .method = "session.subscribe", .params = .{ .events = .{"network"} } });
    // Every url.
    try ctx.processMessage(.{ .id = 2, .method = "network.addIntercept", .params = .{ .phases = .{"responseStarted"} } });
    const from = "http://127.0.0.1:9582/redirect-no-fragment";
    const to = "http://127.0.0.1:9582/redirect-target";
    try ctx.processMessage(.{
        .id = 100,
        .method = "browsingContext.navigate",
        .params = .{ .context = context_id, .url = from, .wait = "none" },
    });

    // Adds a header to each blocked response, as it gets blocked. headers
    // replace all the server's headers: the 302 keeps its Location, and a
    // 200 ignores it.
    const bidi = ctx.bidi();
    const frame_id = bidi.browsing_context.?.frame_id;
    var runner = bidi.user_context.session.runner(.{});
    var continued: usize = 0;
    for (0..100) |_| {
        var it = bidi.blocked_requests.keyIterator();
        if (it.next()) |id| {
            continued += 1;
            try ctx.processMessage(.{ .id = 3, .method = "network.continueResponse", .params = .{
                .request = try testing.arena.print("{d}", .{id.*}),
                .headers = .{
                    .{ .name = "Location", .value = .{ .type = "string", .value = "/redirect-target" } },
                    .{ .name = "X-Added", .value = .{ .type = "string", .value = "yes" } },
                },
            } });
            try ctx.expectSentResult(null, .{ .id = 3 });
            continue;
        }
        _ = try runner.tickForFrame(frame_id, 20, .{});
    }

    // The 302 and its target were both blocked.
    try testing.expectEqual(2, continued);

    // Both hops have all their events, with one request id.
    const events = try networkEvents(&ctx, "");
    const expected = [_]struct { []const u8, []const u8 }{
        .{ "network.beforeRequestSent", from },
        .{ "network.responseStarted", from },
        .{ "network.responseCompleted", from },
        .{ "network.beforeRequestSent", to },
        .{ "network.responseStarted", to },
        .{ "network.responseCompleted", to },
    };
    try testing.expectEqual(expected.len, events.len);
    for (expected, events) |exp, e| {
        try std.testing.expectEqualStrings(exp[0], e.method);
        try std.testing.expectEqualStrings(exp[1], e.url);
        try std.testing.expectEqualStrings(events[0].request_id, e.request_id);
    }
}

test "bidi.network: continueResponse status stops a redirect" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    const from = "http://127.0.0.1:9582/redirect-no-fragment";
    _ = try startInterceptedAt(&ctx, context_id, .{"network"}, "responseStarted", from, "/redirect-no-fragment");

    const request = try blockedResponseId(&ctx, "/redirect-no-fragment");
    try ctx.processMessage(.{ .id = 3, .method = "network.continueResponse", .params = .{ .request = request, .statusCode = 200 } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.wait();

    // A 200 isn't followed: the request ends on the first hop.
    const events = try networkEvents(&ctx, "");
    try testing.expectEqual(3, events.len);
    try std.testing.expectEqualStrings("network.responseCompleted", events[2].method);
    try std.testing.expectEqualStrings(from, events[2].url);
    try ctx.expectSentEvent("network.responseCompleted", .{
        .request = .{ .url = from },
        .response = .{ .url = from, .status = 200 },
    });
}

test "bidi.network: continueResponse in beforeRequestSent" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    _ = try startIntercepted(&ctx, context_id, .{"network"});
    const request = try blockedRequestId(&ctx);

    try ctx.processMessage(.{ .id = 3, .method = "network.continueResponse", .params = .{ .request = request } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 3 });

    try testing.expectEqual(1, ctx.bidi().blocked_requests.count());
    try ctx.processMessage(.{ .id = 4, .method = "network.continueRequest", .params = .{ .request = request } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try ctx.wait();
    try expectResult(&ctx, context_id, "NONE");
}

test "bidi.network: an intercept doesn't block without a responseStarted subscription" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    try ctx.processMessage(.{ .id = 1, .method = "session.subscribe", .params = .{ .events = .{"network.responseCompleted"} } });
    try ctx.processMessage(.{ .id = 2, .method = "network.addIntercept", .params = .{ .phases = .{"responseStarted"} } });
    try navigate(&ctx, context_id, "bidi/network_intercept.html");

    try expectResult(&ctx, context_id, "NONE");
    try testing.expectEqual(0, ctx.bidi().blocked_requests.count());
    try testing.expectEqual(0, ctx.bidi().response_started.count());
    try ctx.expectSentEvent("network.responseCompleted", .{
        .isBlocked = false,
        .request = .{ .url = echo_url },
    });
}

test "bidi.network: responseStarted doesn't block a network failure" {
    testing.silenceLog(&.{ .http, .frame });
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    try ctx.processMessage(.{ .id = 1, .method = "session.subscribe", .params = .{ .events = .{"network"} } });
    try ctx.processMessage(.{ .id = 2, .method = "network.addIntercept", .params = .{ .phases = .{"responseStarted"} } });
    const url = "http://127.0.0.1:2/";
    try navigateUrl(&ctx, context_id, url);

    try testing.expectEqual(0, ctx.bidi().blocked_requests.count());
    try testing.expectEqual(0, ctx.bidi().response_started.count());
    try ctx.expectSentEvent("network.fetchError", .{
        .isBlocked = false,
        .request = .{ .url = url },
    });
    try testing.expectError(error.EventNotFound, findEvent(&ctx, "network.responseStarted", url));
}

test "bidi.network: authRequired without an intercept" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    try ctx.processMessage(.{ .id = 1, .method = "session.subscribe", .params = .{ .events = .{"network"} } });
    const url = "http://127.0.0.1:9582/xhr/401";
    try navigateUrl(&ctx, context_id, url);

    try ctx.expectSentEvent("network.authRequired", .{
        .context = context_id,
        .isBlocked = false,
        .request = .{ .url = url },
        .response = .{
            .url = url,
            .status = 401,
            .authChallenges = .{.{ .scheme = "Basic", .realm = "test" }},
        },
    });
    // Not blocked: the page gets the 401.
    try ctx.expectSentEvent("network.responseCompleted", .{
        .request = .{ .url = url },
        .response = .{ .status = 401, .authChallenges = .{.{ .scheme = "Basic", .realm = "test" }} },
    });
    try testing.expectEqual(0, ctx.bidi().blocked_requests.count());

    // As the spec says, responseStarted comes when the 401 arrives, before
    // authRequired. It isn't sent again when the 401 is delivered.
    const events = try networkEvents(&ctx, url);
    const expected = [_][]const u8{
        "network.beforeRequestSent",
        "network.responseStarted",
        "network.authRequired",
        "network.responseCompleted",
    };
    try testing.expectEqual(expected.len, events.len);
    for (expected, events) |method, e| {
        try std.testing.expectEqualStrings(method, e.method);
    }
}

test "bidi.network: continueWithAuth provideCredentials" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    const url = "http://127.0.0.1:9582/auth/server/same";
    const intercept = try startInterceptedAt(&ctx, context_id, .{"network"}, "authRequired", url, "/auth/server/same");

    try ctx.expectSentEvent("network.authRequired", .{
        .isBlocked = true,
        .intercepts = .{intercept},
        .request = .{ .url = url },
        .response = .{ .status = 401, .authChallenges = .{.{ .scheme = "Basic", .realm = "test" }} },
    });
    const request = try blockedAuthId(&ctx, "/auth/server/same");
    try ctx.processMessage(.{ .id = 3, .method = "network.continueWithAuth", .params = .{
        .request = request,
        .action = "provideCredentials",
        .credentials = .{ .type = "password", .username = "u", .password = "p" },
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    // The credentials are copied: free the message's memory, as the end of
    // a dispatch can.
    _ = ctx.bidi().message_arena.reset(.free_all);
    try ctx.wait();

    // The retry got through, and its redirect target saw the credentials.
    try ctx.expectSentEvent("network.responseCompleted", .{
        .request = .{ .request = request, .url = "http://127.0.0.1:9582/echo-authorization" },
        .response = .{ .status = 200, .content = .{ .size = "Basic dTpw".len } },
    });
    try testing.expectEqual(0, ctx.bidi().blocked_requests.count());

    // The 401 is never delivered, but it has its responseStarted, before
    // authRequired. Then the retry's 302 has its own.
    const events = try networkEvents(&ctx, "/auth/server/same");
    const expected = [_][]const u8{
        "network.beforeRequestSent",
        "network.responseStarted",
        "network.authRequired",
        "network.responseStarted",
        "network.responseCompleted",
    };
    try testing.expectEqual(expected.len, events.len);
    for (expected, events) |method, e| {
        try std.testing.expectEqualStrings(method, e.method);
    }
    const started = (try findEvent(&ctx, "network.responseStarted", "/auth/server/same")).object;
    try testing.expectEqual(401, started.get("response").?.object.get("status").?.integer);

    try ctx.processMessage(.{ .id = 4, .method = "network.continueWithAuth", .params = .{ .request = request, .action = "cancel" } });
    try ctx.expectSentError("no such request", "unknown request", .{ .id = 4 });
}

test "bidi.network: continueWithAuth default and cancel deliver the 401" {
    for ([_][]const u8{ "default", "cancel" }) |action| {
        var ctx = try testing.context();
        defer ctx.deinit();

        const context_id = try ctx.createContext(.{});
        const url = "http://127.0.0.1:9582/xhr/401";
        _ = try startInterceptedAt(&ctx, context_id, .{"network"}, "authRequired", url, "/xhr/401");

        const request = try blockedAuthId(&ctx, "/xhr/401");
        try ctx.processMessage(.{ .id = 3, .method = "network.continueWithAuth", .params = .{ .request = request, .action = action } });
        try ctx.expectSentResult(null, .{ .id = 3 });
        try ctx.wait();

        try ctx.expectSentEvent("network.responseCompleted", .{
            .request = .{ .request = request, .url = url },
            .response = .{ .status = 401, .content = .{ .size = "No".len } },
        });
        try testing.expectEqual(0, ctx.bidi().blocked_requests.count());
    }
}

test "bidi.network: responseStarted blocks a 401 before authRequired" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    const url = "http://127.0.0.1:9582/xhr/401";
    // Only a responseStarted intercept, and no authRequired one.
    const intercept = try startInterceptedAt(&ctx, context_id, .{"network"}, "responseStarted", url, "/xhr/401");

    // Blocked in responseStarted: authRequired isn't sent yet.
    try ctx.expectSentEvent("network.responseStarted", .{
        .isBlocked = true,
        .intercepts = .{intercept},
        .request = .{ .url = url },
        .response = .{ .status = 401, .authChallenges = .{.{ .scheme = "Basic", .realm = "test" }} },
    });
    const request = try blockedResponseId(&ctx, "/xhr/401");
    try expectEventOrder(&ctx, url, &.{ "network.beforeRequestSent", "network.responseStarted" });

    // It's not blocked in authRequired.
    try ctx.processMessage(.{ .id = 3, .method = "network.continueWithAuth", .params = .{ .request = request, .action = "cancel" } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 3 });

    // Continued, it goes on to authRequired, which doesn't block it: the
    // page gets the 401, and its responseStarted isn't sent again.
    try ctx.processMessage(.{ .id = 4, .method = "network.continueResponse", .params = .{ .request = request } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try ctx.wait();
    try ctx.expectSentEvent("network.authRequired", .{ .isBlocked = false, .request = .{ .request = request } });
    try ctx.expectSentEvent("network.responseCompleted", .{
        .request = .{ .request = request, .url = url },
        .response = .{ .status = 401, .content = .{ .size = "No".len } },
    });
    try testing.expectEqual(0, ctx.bidi().blocked_requests.count());
    try testing.expectEqual(0, ctx.bidi().response_started.count());
    try expectEventOrder(&ctx, url, &.{
        "network.beforeRequestSent",
        "network.responseStarted",
        "network.authRequired",
        "network.responseCompleted",
    });
}

test "bidi.network: a 401 blocked in responseStarted, then in authRequired" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    const url = "http://127.0.0.1:9582/xhr/401";
    _ = try startInterceptedAt(&ctx, context_id, .{"network"}, "responseStarted", url, "/xhr/401");
    try ctx.processMessage(.{ .id = 3, .method = "network.addIntercept", .params = .{
        .phases = .{"authRequired"},
        .urlPatterns = .{.{ .type = "pattern", .pathname = "/xhr/401" }},
    } });

    const request = try blockedResponseId(&ctx, "/xhr/401");
    try ctx.processMessage(.{ .id = 4, .method = "network.continueResponse", .params = .{ .request = request } });
    try ctx.expectSentResult(null, .{ .id = 4 });

    // Blocked again, in authRequired.
    try testing.expectEqual(.authRequired, ctx.bidi().blocked_requests.get(try std.fmt.parseInt(u32, request, 10)).?);
    try std.testing.expectEqualStrings(request, try blockedAuthId(&ctx, "/xhr/401"));

    // Declined: the 401 is delivered, and isn't blocked in responseStarted
    // again.
    try ctx.processMessage(.{ .id = 5, .method = "network.continueWithAuth", .params = .{ .request = request, .action = "cancel" } });
    try ctx.expectSentResult(null, .{ .id = 5 });
    try ctx.wait();
    try testing.expectEqual(0, ctx.bidi().blocked_requests.count());
    try expectEventOrder(&ctx, url, &.{
        "network.beforeRequestSent",
        "network.responseStarted",
        "network.authRequired",
        "network.responseCompleted",
    });
}

test "bidi.network: provideResponse replaces a 401 in responseStarted" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    const url = "http://127.0.0.1:9582/xhr/401";
    _ = try startInterceptedAt(&ctx, context_id, .{"network"}, "responseStarted", url, "/xhr/401");

    const request = try blockedResponseId(&ctx, "/xhr/401");
    try ctx.processMessage(.{ .id = 3, .method = "network.provideResponse", .params = .{
        .request = request,
        .statusCode = 200,
        .headers = .{.{ .name = "Content-Type", .value = .{ .type = "string", .value = "text/plain" } }},
        .body = .{ .type = "string", .value = "Yes!" },
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.wait();

    // The challenge is dropped: no authRequired.
    try ctx.expectSentEvent("network.responseCompleted", .{
        .request = .{ .request = request, .url = url },
        .response = .{ .status = 200, .content = .{ .size = "Yes!".len } },
    });
    try testing.expectEqual(0, ctx.bidi().blocked_requests.count());
    try testing.expectEqual(0, ctx.bidi().response_started.count());
    try expectEventOrder(&ctx, url, &.{
        "network.beforeRequestSent",
        "network.responseStarted",
        "network.responseCompleted",
    });
}

test "bidi.network: continueResponse credentials answer a 401 blocked in responseStarted" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    const url = "http://127.0.0.1:9582/auth/server/same";
    _ = try startInterceptedAt(&ctx, context_id, .{"network"}, "responseStarted", url, "/auth/server/same");

    const request = try blockedResponseId(&ctx, "/auth/server/same");
    try ctx.processMessage(.{ .id = 3, .method = "network.continueResponse", .params = .{
        .request = request,
        .credentials = .{ .type = "password", .username = "u", .password = "p" },
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });

    // The retry's 302 is blocked in responseStarted too.
    const bidi = ctx.bidi();
    const frame_id = bidi.browsing_context.?.frame_id;
    var runner = bidi.user_context.session.runner(.{});
    for (0..100) |_| {
        if (bidi.blocked_requests.count() > 0) break;
        _ = try runner.tickForFrame(frame_id, 20, .{});
    } else return error.NeverBlocked;
    try ctx.processMessage(.{ .id = 4, .method = "network.continueResponse", .params = .{ .request = request } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try ctx.wait();

    // The retry got through without authRequired, and its redirect target
    // saw the credentials.
    try ctx.expectSentEvent("network.responseCompleted", .{
        .request = .{ .request = request, .url = "http://127.0.0.1:9582/echo-authorization" },
        .response = .{ .status = 200, .content = .{ .size = "Basic dTpw".len } },
    });
    try expectEventOrder(&ctx, "/auth/server/same", &.{
        "network.beforeRequestSent",
        "network.responseStarted",
        "network.responseStarted",
        "network.responseCompleted",
    });
}

test "bidi.network: failRequest on a 401 blocked in responseStarted" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    const url = "http://127.0.0.1:9582/xhr/401";
    _ = try startInterceptedAt(&ctx, context_id, .{"network"}, "responseStarted", url, "/xhr/401");

    const request = try blockedResponseId(&ctx, "/xhr/401");
    try ctx.processMessage(.{ .id = 3, .method = "network.failRequest", .params = .{ .request = request } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.wait();

    try ctx.expectSentEvent("network.fetchError", .{
        .isBlocked = false,
        .errorText = "net::ERR_FAILED",
        .request = .{ .request = request, .url = url },
    });
    try testing.expectEqual(0, ctx.bidi().blocked_requests.count());
    try testing.expectEqual(0, ctx.bidi().response_started.count());
    try expectEventOrder(&ctx, url, &.{
        "network.beforeRequestSent",
        "network.responseStarted",
        "network.fetchError",
    });
}

test "bidi.network: a refused retry is blocked again" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    // The server refuses every credential.
    const url = "http://127.0.0.1:9582/xhr/401";
    _ = try startInterceptedAt(&ctx, context_id, .{"network"}, "authRequired", url, "/xhr/401");
    const request = try blockedAuthId(&ctx, "/xhr/401");

    // continueResponse answers the challenge too.
    try ctx.processMessage(.{ .id = 3, .method = "network.continueResponse", .params = .{
        .request = request,
        .credentials = .{ .type = "password", .username = "u", .password = "p" },
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });

    const bidi = ctx.bidi();
    const frame_id = bidi.browsing_context.?.frame_id;
    var runner = bidi.user_context.session.runner(.{});
    for (0..100) |_| {
        if (bidi.blocked_requests.count() > 0) break;
        _ = try runner.tickForFrame(frame_id, 20, .{});
    } else return error.NeverBlocked;

    // The same request, blocked again.
    var auth_required: usize = 0;
    for (try networkEvents(&ctx, url)) |e| {
        if (std.mem.eql(u8, e.method, "network.authRequired")) auth_required += 1;
        try std.testing.expectEqualStrings(request, e.request_id);
    }
    try testing.expectEqual(2, auth_required);

    try ctx.processMessage(.{ .id = 4, .method = "network.continueResponse", .params = .{ .request = request } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try ctx.wait();
    try ctx.expectSentEvent("network.responseCompleted", .{
        .request = .{ .request = request, .url = url },
        .response = .{ .status = 401 },
    });
}

test "bidi.network: continueWithAuth errors" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    const url = "http://127.0.0.1:9582/xhr/401";
    _ = try startInterceptedAt(&ctx, context_id, .{"network"}, "authRequired", url, "/xhr/401");
    const request = try blockedAuthId(&ctx, "/xhr/401");

    try ctx.processMessage(.{ .id = 10, .method = "network.continueWithAuth", .params = .{ .request = "999999", .action = "cancel" } });
    try ctx.expectSentError("no such request", "unknown request", .{ .id = 10 });
    try ctx.processMessage(.{ .id = 11, .method = "network.continueWithAuth", .params = .{ .request = request, .action = "provideCredentials" } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 11 });
    try ctx.processMessage(.{ .id = 12, .method = "network.continueWithAuth", .params = .{ .request = request, .action = "nope" } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 12 });
    try ctx.processMessage(.{ .id = 13, .method = "network.continueWithAuth", .params = .{
        .request = request,
        .action = "provideCredentials",
        .credentials = .{ .type = "token", .username = "u", .password = "p" },
    } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 13 });
    try ctx.processMessage(.{ .id = 14, .method = "network.failRequest", .params = .{ .request = request } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 14 });
    try ctx.processMessage(.{ .id = 15, .method = "network.provideResponse", .params = .{ .request = request } });
    try ctx.expectSentError("unsupported operation", null, .{ .id = 15 });
    try ctx.processMessage(.{ .id = 16, .method = "network.continueResponse", .params = .{ .request = request, .statusCode = 200 } });
    try ctx.expectSentError("unsupported operation", null, .{ .id = 16 });
    try ctx.processMessage(.{ .id = 17, .method = "network.continueRequest", .params = .{ .request = request } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 17 });

    // None of them released it.
    try testing.expectEqual(1, ctx.bidi().blocked_requests.count());
    try ctx.processMessage(.{ .id = 19, .method = "network.continueWithAuth", .params = .{ .request = request, .action = "cancel" } });
    try ctx.expectSentResult(null, .{ .id = 19 });
    try ctx.wait();
}

test "bidi.network: continueWithAuth in beforeRequestSent" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const context_id = try ctx.createContext(.{});
    _ = try startIntercepted(&ctx, context_id, .{"network"});
    const request = try blockedRequestId(&ctx);

    try ctx.processMessage(.{ .id = 3, .method = "network.continueWithAuth", .params = .{ .request = request, .action = "cancel" } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 3 });

    try testing.expectEqual(1, ctx.bidi().blocked_requests.count());
    try ctx.processMessage(.{ .id = 4, .method = "network.continueRequest", .params = .{ .request = request } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try ctx.wait();
    try expectResult(&ctx, context_id, "NONE");
}

const echo_url = "http://127.0.0.1:9582/echo-x-hop";

// The request id of the first blocked authRequired event.
fn blockedAuthId(ctx: *testing.TestContext, suffix: []const u8) ![]const u8 {
    const event = (try findEvent(ctx, "network.authRequired", suffix)).object;
    try testing.expect(event.get("isBlocked").?.bool);
    return event.get("request").?.object.get("request").?.string;
}

// startIntercepted, with the intercept in responseStarted.
fn startResponseIntercepted(ctx: *testing.TestContext, context_id: []const u8, events: anytype) ![]const u8 {
    return startInterceptedAt(ctx, context_id, events, "responseStarted", testing.test_server ++ "bidi/network_intercept.html", "/echo-x-hop");
}

// The response headers of the responseCompleted event whose request url
// ends with `suffix`.
fn completedHeaders(ctx: *testing.TestContext, suffix: []const u8) ![]const http.Header {
    const completed = (try findEvent(ctx, "network.responseCompleted", suffix)).object;
    const items = completed.get("response").?.object.get("headers").?.array.items;
    const headers = try testing.arena.alloc(http.Header, items.len);
    for (items, headers) |item, *header| {
        header.* = .{
            .name = item.object.get("name").?.string,
            .value = item.object.get("value").?.object.get("value").?.string,
        };
    }
    return headers;
}

fn headerValue(headers: []const http.Header, name: []const u8) ?[]const u8 {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

// The request id of the blocked responseStarted event.
fn blockedResponseId(ctx: *testing.TestContext, suffix: []const u8) ![]const u8 {
    const event = (try findEvent(ctx, "network.responseStarted", suffix)).object;
    try testing.expect(event.get("isBlocked").?.bool);
    return event.get("request").?.object.get("request").?.string;
}

// Subscribes to `events`, adds an intercept for echo_url, and loads the
// network_intercept.html fixture until its fetch is blocked. Returns the
// intercept id.
fn startIntercepted(ctx: *testing.TestContext, context_id: []const u8, events: anytype) ![]const u8 {
    return startInterceptedOn(ctx, context_id, events, "bidi/network_intercept.html", "/echo-x-hop");
}

// startIntercepted, for the request to `pathname` that `fixture` makes.
fn startInterceptedOn(ctx: *testing.TestContext, context_id: []const u8, events: anytype, comptime fixture: []const u8, pathname: []const u8) ![]const u8 {
    return startInterceptedAt(ctx, context_id, events, "beforeRequestSent", testing.test_server ++ fixture, pathname);
}

// Subscribes to `events`, adds an intercept in `phase` for `pathname`, and
// loads `url` until a request is blocked. Returns the intercept id.
fn startInterceptedAt(ctx: *testing.TestContext, context_id: []const u8, events: anytype, phase: []const u8, url: []const u8, pathname: []const u8) ![]const u8 {
    try ctx.processMessage(.{ .id = 1, .method = "session.subscribe", .params = .{ .events = events } });
    try ctx.processMessage(.{ .id = 2, .method = "network.addIntercept", .params = .{
        .phases = .{phase},
        .urlPatterns = .{.{ .type = "pattern", .pathname = pathname }},
    } });
    const bidi = ctx.bidi();
    const intercept = try testing.arena.dupe(u8, &bidi.intercepts.items[0].id);
    try ctx.expectSentResult(.{ .intercept = intercept }, .{ .id = 2 });

    try ctx.processMessage(.{
        .id = 100,
        .method = "browsingContext.navigate",
        .params = .{
            .context = context_id,
            .url = url,
            .wait = "none",
        },
    });

    // Runs the page until a request is blocked.
    const frame_id = bidi.browsing_context.?.frame_id;
    var runner = bidi.user_context.session.runner(.{});
    for (0..100) |_| {
        if (bidi.blocked_requests.count() > 0) return intercept;
        _ = try runner.tickForFrame(frame_id, 20, .{});
    }
    return error.NeverBlocked;
}

// Runs the page, continuing any request that gets blocked (the preflight
// matches the intercept too).
fn runReleasingBlocked(ctx: *testing.TestContext) !void {
    const bidi = ctx.bidi();
    const frame_id = bidi.browsing_context.?.frame_id;
    var runner = bidi.user_context.session.runner(.{});
    for (0..50) |_| {
        var it = bidi.blocked_requests.keyIterator();
        if (it.next()) |id| {
            const request = try testing.arena.print("{d}", .{id.*});
            try ctx.processMessage(.{ .id = 4, .method = "network.continueRequest", .params = .{ .request = request } });
            continue;
        }
        _ = try runner.tickForFrame(frame_id, 20, .{});
    }
}

// The request id of the blocked beforeRequestSent event.
fn blockedRequestId(ctx: *testing.TestContext) ![]const u8 {
    return blockedRequestIdOf(ctx, "/echo-x-hop");
}

fn blockedRequestIdOf(ctx: *testing.TestContext, suffix: []const u8) ![]const u8 {
    const event = (try findEvent(ctx, "network.beforeRequestSent", suffix)).object;
    try testing.expect(event.get("isBlocked").?.bool);
    return event.get("request").?.object.get("request").?.string;
}

// The fixture's window.result.
fn expectResult(ctx: *testing.TestContext, context_id: []const u8, expected: []const u8) !void {
    try ctx.processMessage(.{ .id = 200, .method = "script.evaluate", .params = .{
        .expression = "window.result",
        .target = .{ .context = context_id },
        .awaitPromise = false,
    } });
    try ctx.expectSentResult(.{
        .type = "success",
        .result = .{ .type = "string", .value = expected },
    }, .{ .id = 200 });
}

// The statusText of the fixture's fetch response.
fn expectStatusText(ctx: *testing.TestContext, context_id: []const u8, expected: []const u8) !void {
    try ctx.processMessage(.{ .id = 202, .method = "script.evaluate", .params = .{
        .expression = "window.statusText",
        .target = .{ .context = context_id },
        .awaitPromise = false,
    } });
    try ctx.expectSentResult(.{
        .type = "success",
        .result = .{ .type = "string", .value = expected },
    }, .{ .id = 202 });
}

fn navigate(ctx: *testing.TestContext, context_id: []const u8, path: []const u8) !void {
    return navigateUrl(ctx, context_id, try testing.arena.print(testing.test_server ++ "{s}", .{path}));
}

fn navigateUrl(ctx: *testing.TestContext, context_id: []const u8, url: []const u8) !void {
    try ctx.processMessage(.{
        .id = 100,
        .method = "browsingContext.navigate",
        .params = .{ .context = context_id, .url = url, .wait = "none" },
    });
    try ctx.wait();
}

const NetworkEvent = struct {
    method: []const u8,
    url: []const u8,
    request_id: []const u8,
};

// The network events whose request url ends with `suffix`, in the order they
// were sent.
fn networkEvents(ctx: *testing.TestContext, suffix: []const u8) ![]const NetworkEvent {
    try ctx.read();
    var events: std.ArrayList(NetworkEvent) = .empty;
    for (ctx.received.items) |msg| {
        const m = msg.object.get("method") orelse continue;
        if (!std.mem.startsWith(u8, m.string, "network.")) continue;
        const request = msg.object.get("params").?.object.get("request").?.object;
        const url = request.get("url").?.string;
        if (!std.mem.endsWith(u8, url, suffix)) continue;
        try events.append(testing.arena, .{
            .method = m.string,
            .url = url,
            .request_id = request.get("request").?.string,
        });
    }
    return events.items;
}

// The methods of networkEvents, which must be `expected`.
fn expectEventOrder(ctx: *testing.TestContext, suffix: []const u8, expected: []const []const u8) !void {
    const events = try networkEvents(ctx, suffix);
    try testing.expectEqual(expected.len, events.len);
    for (expected, events) |method, e| {
        try std.testing.expectEqualStrings(method, e.method);
    }
}

// The params of the first `method` event whose request url ends with `suffix`.
fn findEvent(ctx: *testing.TestContext, method: []const u8, suffix: []const u8) !std.json.Value {
    try ctx.read();
    for (ctx.received.items) |msg| {
        const m = msg.object.get("method") orelse continue;
        if (!std.mem.eql(u8, m.string, method)) continue;
        const params = msg.object.get("params").?;
        const url = params.object.get("request").?.object.get("url").?.string;
        if (std.mem.endsWith(u8, url, suffix)) return params;
    }
    return error.EventNotFound;
}
