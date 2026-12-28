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

const CDP = @import("../CDP.zig");
const URL = @import("../../../browser/URL.zig");
const Cookie = @import("../../../browser/webapi/storage/storage.zig").Cookie;

const log = lp.log;
const Allocator = std.mem.Allocator;
const CookieJar = Cookie.Jar;
pub const PreparedUri = Cookie.PreparedUri;

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        clearCookies,
        setCookies,
        getCookies,
        clearDataForOrigin,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .clearCookies => return clearCookies(cmd),
        .getCookies => return getCookies(cmd),
        .setCookies => return setCookies(cmd),
        .clearDataForOrigin => return clearDataForOrigin(cmd),
    }
}

const BrowserContextParam = struct { browserContextId: ?[]const u8 = null };

// Without a browserContextId, Storage commands act on the default context
// (Playwright's browser.contexts()[0], Puppeteer's browser.setCookie), which
// clients use before creating any page. Until something creates it, it has
// no cookies to get or clear.
fn clearCookies(cmd: *CDP.Command) !void {
    const params = (try cmd.params(BrowserContextParam)) orelse BrowserContextParam{};
    const bc = cmd.browser_context orelse {
        if (params.browserContextId != null) return error.BrowserContextNotLoaded;
        return cmd.sendResult(null, .{});
    };

    if (params.browserContextId) |browser_context_id| {
        if (std.mem.eql(u8, browser_context_id, bc.id) == false) {
            return error.UnknownBrowserContextId;
        }
    }

    bc.session.cookie_jar.clearRetainingCapacity();

    return cmd.sendResult(null, .{});
}

fn getCookies(cmd: *CDP.Command) !void {
    const params = (try cmd.params(BrowserContextParam)) orelse BrowserContextParam{};
    const bc = cmd.browser_context orelse {
        if (params.browserContextId != null) return error.BrowserContextNotLoaded;
        return cmd.sendResult(.{ .cookies = [_]ResCookie{} }, .{});
    };

    if (params.browserContextId) |browser_context_id| {
        if (std.mem.eql(u8, browser_context_id, bc.id) == false) {
            return error.UnknownBrowserContextId;
        }
    }
    bc.session.cookie_jar.removeExpired(null);
    const writer = CookieWriter{ .jar = &bc.session.cookie_jar };
    try cmd.sendResult(.{ .cookies = writer }, .{});
}

fn setCookies(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        cookies: []const CdpCookie,
        browserContextId: ?[]const u8 = null,
    })) orelse return error.InvalidParams;

    // Cookies set on the default context before any page create it, as
    // Target.createTarget does.
    const bc = cmd.browser_context orelse blk: {
        if (params.browserContextId != null) return error.BrowserContextNotLoaded;
        break :blk try cmd.createBrowserContext();
    };

    if (params.browserContextId) |browser_context_id| {
        if (std.mem.eql(u8, browser_context_id, bc.id) == false) {
            return error.UnknownBrowserContextId;
        }
    }

    _ = setCdpCookies(&bc.session.cookie_jar, params.cookies) catch |err| {
        _ = refusal(err) orelse return err;
        return cmd.sendError(-32602, "Invalid cookie fields", .{});
    };

    try cmd.sendResult(null, .{});
}

// The types Chrome's clearDataForOrigin accepts. Any other, including the rest
// of the protocol's StorageType, is ignored.
const StorageType = enum {
    all,
    cookies,
    local_storage,
    indexeddb,
    cache_storage,
    // Nothing is stored for these.
    file_systems,
    shader_cache,
    service_workers,
};

fn clearDataForOrigin(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        origin: []const u8,
        storageTypes: []const u8, // comma separated
    })) orelse return error.InvalidParams;

    var types: std.EnumSet(StorageType) = .empty;
    var it = std.mem.splitScalar(u8, params.storageTypes, ',');
    while (it.next()) |name| {
        const trimmed = std.mem.trim(u8, name, &std.ascii.whitespace);
        types.insert(std.meta.stringToEnum(StorageType, trimmed) orelse continue);
    }
    if (types.count() == 0) {
        return cmd.sendError(-32602, "No valid storage type specified", .{});
    }
    const all = types.contains(.all);

    // Any url of the origin will do. Chrome clears the data of every origin when
    // this isn't one; we'd rather refuse than wipe what wasn't asked for.
    const origin = try parseOrigin(cmd.arena, params.origin) orelse {
        return cmd.sendError(-32602, "Invalid origin", .{});
    };

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const session = bc.session;

    if (all or types.contains(.cookies)) {
        session.cookie_jar.removeWhere(URL.getOriginHostname(origin), isHostCookieOf);
    }
    if (all or types.contains(.local_storage)) {
        if (session.storage_shed.get(origin)) |bucket| {
            // Chrome's local_storage covers both.
            bucket.local.clear();
            bucket.session.clear();
        }
    }
    if (all or types.contains(.cache_storage)) {
        try session.cache_store.clearOrigin(origin);
    }
    if (all or types.contains(.indexeddb)) {
        try session.idb.clearOrigin(origin);
    }

    return cmd.sendResult(null, .{});
}

fn parseOrigin(arena: Allocator, raw: []const u8) !?[]const u8 {
    const url = URL.resolve(arena, "", raw, .{}) catch |err| switch (err) {
        error.TypeError => return null,
        else => return err,
    };
    return URL.getOrigin(arena, url);
}

// As in Chrome, an origin only owns the host-only cookies of its host, whatever
// the scheme and port. One with a Domain attribute (a leading dot here) stays,
// even when the domain is that host.
fn isHostCookieOf(host: []const u8, cookie: *const Cookie) bool {
    return std.mem.eql(u8, cookie.domain, host);
}

pub const CookieSourceScheme = enum {
    Unset,
    NonSecure,
    Secure,
};

pub const CookiePartitionKey = struct {
    topLevelSite: []const u8,
    hasCrossSiteAncestor: bool,
};

pub const CdpCookie = struct {
    name: []const u8,
    value: []const u8,
    url: ?[:0]const u8 = null,
    domain: ?[]const u8 = null,
    path: ?[:0]const u8 = null,
    secure: ?bool = null, // default: https://www.rfc-editor.org/rfc/rfc6265#section-5.3
    httpOnly: bool = false, // default: https://www.rfc-editor.org/rfc/rfc6265#section-5.3
    sameSite: ?[]const u8 = null, // Strict, Lax or None; anything else is unspecified, see parseSameSite
    expires: ?f64 = null, // -1? says google
    // Accepted and ignored, like Chrome's sameParty: the jar keeps no
    // priority, source scheme or port.
    priority: ?[]const u8 = null,
    sourceScheme: ?CookieSourceScheme = null,
    sourcePort: ?i32 = null,
    partitionKey: ?CookiePartitionKey = null,
};

/// The message of Chrome's -32602 for a cookie Network.setCookie refuses;
/// Network.setCookies and Storage.setCookies only say "Invalid cookie fields".
pub fn refusal(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.InvalidCookie => "Sanitizing cookie failed",
        error.MissingUrlOrDomain => "At least one of the url or domain needs to be specified",
        error.InsecureSourceScheme => "Secure attribute cannot be set for a cookie with an insecure source scheme",
        error.InvalidSourcePort => "Invalid source port",
        else => null,
    };
}

/// Network.setCookie, Network.setCookies and Storage.setCookies. Every
/// cookie is built before any is added: an entry `buildCdpCookie` refuses
/// in the middle of a batch leaves the jar untouched, as Chrome's
/// SetCookies does. `Jar.add`'s own checks can still stop a batch part-way.
/// Returns how many cookies were stored.
pub fn setCdpCookies(cookie_jar: *CookieJar, params: []const CdpCookie) !usize {
    var cookies = try std.ArrayList(Cookie).initCapacity(cookie_jar.allocator, params.len);
    defer cookies.deinit(cookie_jar.allocator);

    // A cookie handed to `Jar.add` is its to free, stored or not; the ones
    // we still hold when something fails are ours.
    var added: usize = 0;
    errdefer for (cookies.items[added..]) |*cookie| cookie.deinit();

    for (params) |param| {
        cookies.appendAssumeCapacity(try buildCdpCookie(cookie_jar.allocator, param));
    }

    const now = lp.datetime.timestamp(.real);
    var stored: usize = 0;
    for (cookies.items) |cookie| {
        added += 1;
        if (cookie.same_site == .none and !cookie.secure) {
            // Chrome's store refuses SameSite=None without Secure, as
            // `Cookie.parse` does for a Set-Cookie.
            cookie.deinit();
            continue;
        }
        try cookie_jar.add(cookie, now, true);
        stored += 1;
    }
    return stored;
}

fn buildCdpCookie(allocator: Allocator, param: CdpCookie) !Cookie {
    // Silently ignore partitionKey since we don't support partitioned cookies (CHIPS).
    // This allows Puppeteer's frame.setCookie() to work, which may send cookies with
    // partitionKey as part of its cookie-setting workflow.
    if (param.partitionKey != null) {
        log.debug(.not_implemented, "partition key", .{ .src = "buildCdpCookie" });
    }
    // Chrome's MakeCookieFromProtocolValues: an https url makes the cookie
    // Secure whatever `secure` says, and a `domain` overrides the url's host.
    // Only a domain with a leading dot is a Domain attribute; without one,
    // the cookie is host-only on that host.
    const url = param.url orelse "";
    const domain = param.domain orelse "";
    const secure = (param.secure orelse false) or URL.isSecure(url);
    const dotted = std.mem.startsWith(u8, domain, ".");
    const host = if (domain.len > 0)
        domain[@intFromBool(dotted)..]
    else if (url.len > 0)
        URL.getHostname(url)
    else
        return error.MissingUrlOrDomain;
    if (secure and param.sourceScheme == .NonSecure) {
        return error.InsecureSourceScheme;
    }
    if (param.sourcePort) |port| {
        if (port != -1 and (port < 1 or port > 65535)) {
            return error.InvalidSourcePort;
        }
    }

    const cookie_url = try std.fmt.allocPrintSentinel(allocator, "{s}://{s}/", .{ if (secure) "https" else "http", host }, 0);
    defer allocator.free(cookie_url);

    return Cookie.fromFields(allocator, cookie_url, .{
        .name = param.name,
        .value = param.value,
        .domain = if (dotted) domain else null,
        .path = param.path,
        // As Chrome's MakeCookieFromProtocolValues, a negative expires is a session cookie.
        .expires = if (param.expires) |e| (if (e < 0) null else e) else null,
        .secure = secure,
        .http_only = param.httpOnly,
        .same_site = parseSameSite(param.sameSite),
    }) catch |err| switch (err) {
        // Chrome refuses a cookie for a bad domain like any other bad field.
        error.InvalidDomain => error.InvalidCookie,
        else => |e| e,
    };
}

// Chrome's MakeCookieFromProtocolValues takes CDP's exact Strict, Lax or
// None. Anything else, "lax" included, or no value leaves the cookie
// unspecified: Lax by default with the Lax-allowing-unsafe window, like a
// Set-Cookie without the attribute (`Cookie.parse`, which, unlike CDP, is
// case-insensitive).
fn parseSameSite(value: ?[]const u8) ?Cookie.SameSite {
    const same_site = std.meta.stringToEnum(enum { Strict, Lax, None }, value orelse return null) orelse return null;
    return switch (same_site) {
        .Strict => .strict,
        .Lax => .lax,
        .None => .none,
    };
}

pub const CookieWriter = struct {
    jar: *const Cookie.Jar,
    urls: ?[]const PreparedUri = null,

    pub fn jsonStringify(self: *const CookieWriter, w: anytype) !void {
        self.writeCookies(w) catch |err| {
            // The only error our jsonStringify method can return is @TypeOf(w).Error.
            log.err(.cdp, "json stringify", .{ .err = err });
            return error.WriteFailed;
        };
    }

    fn writeCookies(self: CookieWriter, w: anytype) !void {
        try w.beginArray();
        var it = self.jar.iterator();
        if (self.urls) |urls| {
            while (it.next()) |cookie| {
                for (urls) |*url| {
                    if (cookie.appliesTo(url, .{ .same_site = true, .is_http = true, .kind = .navigation })) { // TBD same_site, should we compare to the pages url?
                        try writeCookie(cookie, w);
                        break;
                    }
                }
            }
        } else {
            while (it.next()) |cookie| {
                try writeCookie(cookie, w);
            }
        }
        try w.endArray();
    }
};
fn writeCookie(cookie: *const Cookie, w: anytype) !void {
    try w.beginObject();
    {
        try w.objectField("name");
        try w.write(cookie.name);

        try w.objectField("value");
        try w.write(cookie.value);

        try w.objectField("domain");
        try w.write(cookie.domain); // Should we hide a leading dot?

        try w.objectField("path");
        try w.write(cookie.path);

        try w.objectField("expires");
        try w.write(cookie.expires orelse -1);

        try w.objectField("size");
        try w.write(cookie.name.len + cookie.value.len);

        try w.objectField("httpOnly");
        try w.write(cookie.http_only);

        try w.objectField("secure");
        try w.write(cookie.secure);

        try w.objectField("session");
        try w.write(cookie.expires == null);

        // Chrome's BuildCookie reports an explicit Strict/Lax/None only; a
        // cookie that is Lax by default has no sameSite.
        if (!cookie.same_site_default) {
            try w.objectField("sameSite");
            switch (cookie.same_site) {
                .none => try w.write("None"),
                .lax => try w.write("Lax"),
                .strict => try w.write("Strict"),
            }
        }

        // Required by Network.Cookie in CDP (and strict decoders like
        // chromiumoxide). The jar keeps no priority, source scheme or port, so
        // emit Chrome's default priority and unspecified scheme/port (Secure
        // when the cookie itself is Secure).
        try w.objectField("priority");
        try w.write("Medium");

        try w.objectField("sourceScheme");
        try w.write(if (cookie.secure) "Secure" else "Unset");

        try w.objectField("sourcePort");
        try w.write(-1);
    }
    try w.endObject();
}

const testing = @import("../testing.zig");

test "cdp.Storage: setCookies takes back the cookies getCookies gave" {
    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.loadBrowserContext(.{ .id = "BID-DEL" });

    // Puppeteer's deleteCookie re-sends a cookie from getCookies with
    // expires: 1, sameParty: false and, from Chrome, priority, sourceScheme
    // and sourcePort.
    const cookie: CdpCookie = .{ .name = "a", .value = "v", .domain = "example.com", .secure = true, .priority = "High", .sourceScheme = .Secure, .sourcePort = 443 };
    try ctx.processMessage(.{ .id = 1, .method = "Storage.setCookies", .params = .{ .cookies = &[_]CdpCookie{cookie} } });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try testing.expectEqual(1, ctx.cdp().browser_context.?.session.cookie_jar.len);

    var expired = cookie;
    expired.expires = 1;
    try ctx.processMessage(.{ .id = 2, .method = "Storage.setCookies", .params = .{ .cookies = &[_]CdpCookie{expired} } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try testing.expectEqual(0, ctx.cdp().browser_context.?.session.cookie_jar.len);

    // getCookies reports a session cookie with expires: -1 and unspecified
    // sourcePort: -1 (plus sourceScheme: "Unset" for non-Secure cookies).
    var session = cookie;
    session.expires = -1;
    session.priority = "Medium";
    session.sourcePort = -1;
    const plain: CdpCookie = .{ .name = "b", .value = "w", .domain = "example.com", .priority = "Medium", .sourceScheme = .Unset, .sourcePort = -1 };
    try ctx.processMessage(.{ .id = 5, .method = "Storage.setCookies", .params = .{ .cookies = &[_]CdpCookie{ session, plain } } });
    try ctx.expectSentResult(null, .{ .id = 5 });
    const jar = &ctx.cdp().browser_context.?.session.cookie_jar;
    try testing.expectEqual(2, jar.len);
    var it = jar.iterator();
    while (it.next()) |c| {
        try testing.expectEqual(null, c.expires);
    }

    // What Chrome refuses among those fields.
    var bad_port = cookie;
    bad_port.sourcePort = 0;
    try ctx.processMessage(.{ .id = 3, .method = "Network.setCookie", .params = bad_port });
    try ctx.expectSentError(-32602, "Invalid source port", .{ .id = 3 });
    var insecure_scheme = cookie;
    insecure_scheme.sourceScheme = .NonSecure;
    try ctx.processMessage(.{ .id = 4, .method = "Network.setCookie", .params = insecure_scheme });
    try ctx.expectSentError(-32602, "Secure attribute cannot be set for a cookie with an insecure source scheme", .{ .id = 4 });
}

test "cdp.Storage: cookies" {
    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.loadBrowserContext(.{ .id = "BID-S" });

    // Initially empty
    try ctx.processMessage(.{
        .id = 3,
        .method = "Storage.getCookies",
        .params = .{ .browserContextId = "BID-S" },
    });
    try ctx.expectSentResult(.{ .cookies = &[_]ResCookie{} }, .{ .id = 3 });

    // Has cookies after setting them
    try ctx.processMessage(.{
        .id = 4,
        .method = "Storage.setCookies",
        .params = .{
            .cookies = &[_]CdpCookie{
                .{ .name = "test", .value = "value", .domain = "example.com", .path = "/mango" },
                .{ .name = "test2", .value = "value2", .url = "https://car.example.com/pancakes" },
                .{ .name = "test3", .value = "value3", .domain = "gov.uk" },
            },
            .browserContextId = "BID-S",
        },
    });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try ctx.processMessage(.{
        .id = 5,
        .method = "Storage.getCookies",
        .params = .{ .browserContextId = "BID-S" },
    });
    try ctx.expectSentResult(.{
        .cookies = &[_]ResCookie{
            .{ .name = "test", .value = "value", .domain = "example.com", .path = "/mango", .size = 9 },
            .{ .name = "test2", .value = "value2", .domain = "car.example.com", .path = "/", .size = 11, .secure = true, .sourceScheme = .Secure }, // No Pancakes!
            .{ .name = "test3", .value = "value3", .domain = "gov.uk", .path = "/", .size = 11 },
        },
    }, .{ .id = 5 });

    // Empty after clearing cookies
    try ctx.processMessage(.{
        .id = 6,
        .method = "Storage.clearCookies",
        .params = .{ .browserContextId = "BID-S" },
    });
    try ctx.expectSentResult(null, .{ .id = 6 });
    try ctx.processMessage(.{
        .id = 7,
        .method = "Storage.getCookies",
        .params = .{ .browserContextId = "BID-S" },
    });
    try ctx.expectSentResult(.{ .cookies = &[_]ResCookie{} }, .{ .id = 7 });
}

test "cdp.Storage: cookies of the default context before any target" {
    var ctx = try testing.context();
    defer ctx.deinit();

    // Playwright's browser.contexts()[0].cookies() and clearCookies().
    try ctx.processMessage(.{ .id = 1, .method = "Storage.getCookies" });
    try ctx.expectSentResult(.{ .cookies = &[_]ResCookie{} }, .{ .id = 1 });
    try ctx.processMessage(.{ .id = 2, .method = "Storage.clearCookies" });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try testing.expectEqual(null, ctx.cdp().browser_context);

    // A context the client names must exist.
    try ctx.processMessage(.{ .id = 3, .method = "Storage.getCookies", .params = .{ .browserContextId = "BID-X" } });
    try ctx.expectSentError(-31998, "BrowserContextNotLoaded", .{ .id = 3 });
    try ctx.processMessage(.{
        .id = 4,
        .method = "Storage.setCookies",
        .params = .{ .cookies = &[_]CdpCookie{.{ .name = "a", .value = "b", .domain = "example.com" }}, .browserContextId = "BID-X" },
    });
    try ctx.expectSentError(-31998, "BrowserContextNotLoaded", .{ .id = 4 });
    try testing.expectEqual(null, ctx.cdp().browser_context);

    // Playwright's addCookies(): setting cookies creates the default context,
    // and the first target lands in it with its cookies.
    try ctx.processMessage(.{
        .id = 5,
        .method = "Storage.setCookies",
        .params = .{ .cookies = &[_]CdpCookie{.{ .name = "a", .value = "b", .domain = "example.com" }} },
    });
    try ctx.expectSentResult(null, .{ .id = 5 });
    try testing.expectEqual(1, ctx.cdp().browser_context.?.session.cookie_jar.len);

    try ctx.processMessage(.{ .id = 6, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    try testing.expectEqual(1, bc.targets.items.len);
    try testing.expectEqual(1, bc.session.cookie_jar.len);

    try ctx.processMessage(.{ .id = 7, .method = "Storage.getCookies" });
    try ctx.expectSentResult(.{
        .cookies = &[_]ResCookie{.{ .name = "a", .value = "b", .domain = "example.com", .path = "/", .size = 2 }},
    }, .{ .id = 7 });
}

const js = @import("../../../browser/js/js.zig");
const Frame = @import("../../../browser/Frame.zig");

const test_origin = "http://127.0.0.1:9582";

fn evalJs(frame: *Frame, script: [:0]const u8) !bool {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    return (try ls.local.compileAndRun(script, null)).isTrue();
}

// Runs the page's tasks until `script` is true.
fn waitJs(bc: *CDP.BrowserContext, frame: *Frame, script: [:0]const u8) !void {
    const frame_id = (try testing.firstTarget(bc)).frame_id.?;
    var runner = bc.session.runner(.{});
    const deadline = lp.datetime.milliTimestamp(.awake) + 5000;
    while (lp.datetime.milliTimestamp(.awake) < deadline) {
        if (try evalJs(frame, script)) return;
        _ = try runner.tickForFrame(frame_id, 10, .{ .until = .done });
    }
    return error.Timeout;
}

fn expectCookies(bc: *CDP.BrowserContext, expected: []const []const u8) !void {
    const jar = &bc.session.cookie_jar;
    try testing.expectEqual(expected.len, jar.len);
    for (expected) |name| {
        var it = jar.iterator();
        while (it.next()) |cookie| {
            if (std.mem.eql(u8, cookie.name, name)) break;
        } else {
            std.debug.print("missing cookie: {s}\n", .{name});
            return error.MissingCookie;
        }
    }
}

test "cdp.Storage: clearDataForOrigin clears what the origin stored" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom_storage.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    const child = frame.child_frames.items[0]; // http://localhost:9582

    const seed = "localStorage.setItem('k', 'v'); sessionStorage.setItem('k', 'v'); document.cookie = 'c=1'; true";
    const cleared = "localStorage.length === 0 && sessionStorage.length === 0 && document.cookie === ''";
    try testing.expect(try evalJs(frame, seed));
    const caches = try bc.session.cache_store.forOrigin(test_origin);
    _ = try caches.open("v1");
    _ = try caches.open("v2");
    const other_caches = try bc.session.cache_store.forOrigin("http://localhost:9582");
    _ = try other_caches.open("v1");
    try testing.expect(try evalJs(child, "localStorage.setItem('k', 'child'); true"));

    // Only the types asked for. Unknown ones are ignored.
    try ctx.processMessage(.{ .id = 1, .method = "Storage.clearDataForOrigin", .params = .{ .origin = test_origin, .storageTypes = "nope, cookies" } });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try testing.expect(try evalJs(frame, "document.cookie === '' && localStorage.length === 1 && sessionStorage.length === 1"));
    try testing.expectEqual(2, caches.buckets.count());

    try testing.expect(try evalJs(frame, seed));
    try ctx.processMessage(.{ .id = 2, .method = "Storage.clearDataForOrigin", .params = .{ .origin = test_origin, .storageTypes = "local_storage,cache_storage" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try testing.expect(try evalJs(frame, "document.cookie === 'c=1' && localStorage.length === 0 && sessionStorage.length === 0"));
    try testing.expectEqual(0, caches.buckets.count());

    // Any url of the origin names it.
    try testing.expect(try evalJs(frame, seed));
    _ = try caches.open("v1");
    try ctx.processMessage(.{ .id = 3, .method = "Storage.clearDataForOrigin", .params = .{ .origin = "HTTP://127.0.0.1:9582/a?b", .storageTypes = "all" } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try testing.expect(try evalJs(frame, cleared));
    try testing.expectEqual(0, caches.buckets.count());

    try testing.expect(try evalJs(child, "localStorage.getItem('k') === 'child'"));
    try testing.expectEqual(1, other_caches.buckets.count());

    // An origin that stored nothing.
    try ctx.processMessage(.{ .id = 4, .method = "Storage.clearDataForOrigin", .params = .{ .origin = "https://example.com", .storageTypes = "all" } });
    try ctx.expectSentResult(null, .{ .id = 4 });
}

test "cdp.Storage: clearDataForOrigin only deletes the host's own cookies" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-S" });

    try ctx.processMessage(.{ .id = 1, .method = "Storage.setCookies", .params = .{ .cookies = &[_]CdpCookie{
        .{ .name = "host", .value = "1", .domain = "www.example.com" },
        .{ .name = "path", .value = "1", .domain = "www.example.com", .path = "/a" },
        .{ .name = "httponly", .value = "1", .domain = "www.example.com", .httpOnly = true },
        .{ .name = "secure", .value = "1", .domain = "www.example.com", .secure = true },
        .{ .name = "domain-self", .value = "1", .domain = ".www.example.com" },
        .{ .name = "domain-parent", .value = "1", .domain = ".example.com" },
        .{ .name = "parent", .value = "1", .domain = "example.com" },
        .{ .name = "sub", .value = "1", .domain = "a.www.example.com" },
    } } });
    try ctx.expectSentResult(null, .{ .id = 1 });

    // Cookies ignore the scheme and the port. Checked against Chrome.
    try ctx.processMessage(.{ .id = 2, .method = "Storage.clearDataForOrigin", .params = .{ .origin = "http://www.example.com:81", .storageTypes = "all" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try expectCookies(bc, &.{ "domain-self", "domain-parent", "parent", "sub" });
}

test "cdp.Storage: clearDataForOrigin invalid params" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-S" });
    try ctx.processMessage(.{ .id = 1, .method = "Storage.setCookies", .params = .{ .cookies = &[_]CdpCookie{.{ .name = "a", .value = "1", .domain = "example.com" }} } });

    for ([_][]const u8{ "", "nope", "All", "websql" }) |types| {
        try ctx.processMessage(.{ .id = 2, .method = "Storage.clearDataForOrigin", .params = .{ .origin = "https://example.com", .storageTypes = types } });
        try ctx.expectSentError(-32602, "No valid storage type specified", .{ .id = 2 });
    }
    for ([_][]const u8{ "", "null", "example.com", "about:blank" }) |origin| {
        try ctx.processMessage(.{ .id = 3, .method = "Storage.clearDataForOrigin", .params = .{ .origin = origin, .storageTypes = "all" } });
        try ctx.expectSentError(-32602, "Invalid origin", .{ .id = 3 });
    }
    try expectCookies(bc, &.{"a"});
}

test "cdp.Storage: clearDataForOrigin aborts IndexedDB transactions" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom_storage.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    try testing.expect(try evalJs(frame,
        \\window.log = [];
        \\function openDb(done) {
        \\  const req = indexedDB.open('db');
        \\  req.onupgradeneeded = () => req.result.createObjectStore('s');
        \\  req.onsuccess = () => done(req.result);
        \\}
        \\// A transaction kept open by a new request from each request's event.
        \\function start(name) {
        \\  const tx = db.transaction('s', 'readwrite');
        \\  tx.oncomplete = () => log.push(name + ' complete');
        \\  tx.onabort = () => log.push(name + ' abort ' + tx.error.name);
        \\  const next = () => { window[name] = (window[name] || 0) + 1; tx.objectStore('s').put(1, name).onsuccess = next; };
        \\  next();
        \\}
        \\openDb((d) => { window.db = d; start('owner'); start('parked'); });
        \\true
    ));
    try waitJs(bc, frame, "window.owner > 3");

    // `fresh` hasn't run yet when its database is deleted.
    try testing.expect(try evalJs(frame, "start('fresh'); true"));
    try ctx.processMessage(.{ .id = 1, .method = "Storage.clearDataForOrigin", .params = .{ .origin = test_origin, .storageTypes = "indexeddb" } });
    try ctx.expectSentResult(null, .{ .id = 1 });

    // The page's connection is dead, even once the name exists again.
    try testing.expect(try evalJs(frame,
        \\window.isDead = () => { try { db.transaction('s'); return false } catch (e) { return e.name === 'InvalidStateError' } };
        \\openDb((d) => {
        \\  const req = d.transaction('s').objectStore('s').count();
        \\  req.onsuccess = () => { window.count = req.result };
        \\});
        \\isDead()
    ));
    try waitJs(bc, frame, "window.count !== undefined && log.length === 3");
    try testing.expect(try evalJs(frame,
        \\count === 0 && isDead() &&
        \\log.sort().join() === 'fresh abort UnknownError,owner abort UnknownError,parked abort UnknownError'
    ));
}

test "cdp.Storage: clearDataForOrigin aborts an IndexedDB upgrade" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom_storage.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    try testing.expect(try evalJs(frame,
        \\window.turns = 0;
        \\const req = indexedDB.open('db', 1);
        \\req.onupgradeneeded = () => {
        \\  const store = req.result.createObjectStore('s');
        \\  const next = () => { turns++; store.put(1, 1).onsuccess = next; };
        \\  next();
        \\};
        \\req.onsuccess = () => { window.outcome = 'success' };
        \\req.onerror = () => { window.outcome = req.error.name };
        \\true
    ));
    try waitJs(bc, frame, "turns > 3");

    try ctx.processMessage(.{ .id = 1, .method = "Storage.clearDataForOrigin", .params = .{ .origin = test_origin, .storageTypes = "all" } });
    try ctx.expectSentResult(null, .{ .id = 1 });

    try waitJs(bc, frame, "window.outcome !== undefined");
    try testing.expect(try evalJs(frame, "indexedDB.databases().then((dbs) => { window.dbs = dbs.length }); outcome === 'AbortError'"));
    try waitJs(bc, frame, "window.dbs === 0");
}

pub const ResCookie = struct {
    name: []const u8,
    value: []const u8,
    domain: []const u8,
    path: []const u8 = "/",
    expires: f64 = -1,
    size: usize = 0,
    httpOnly: bool = false,
    secure: bool = false,
    sameSite: ?[]const u8 = null,
    priority: []const u8 = "Medium",
    sourceScheme: CookieSourceScheme = .Unset,
    sourcePort: i32 = -1,
};
