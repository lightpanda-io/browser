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

const Inbox = @import("../Inbox.zig");
const Watchdog = @import("../Watchdog.zig");
const ArenaFactory = @import("../ArenaFactory.zig");
const Notification = @import("../Notification.zig");
const Driver = @import("../server/Driver.zig");

const URL = @import("../browser/URL.zig");
const referrer = @import("../browser/referrer.zig");
const WebSocket = @import("../browser/webapi/net/WebSocket.zig");
const Cookie = @import("../browser/webapi/storage/Cookie.zig");
const Performance = @import("../browser/webapi/Performance.zig");
const GlobalScope = @import("../browser/global_scope.zig").GlobalScope;
const Attribution = @import("../browser/js/Attribution.zig");

const http = @import("http.zig");
const Network = @import("Network.zig");
const Cache = @import("cache/Cache.zig");
const RobotsGate = @import("RobotsGate.zig");
const CorsGate = @import("CorsGate.zig");
const UrlBlocklist = @import("UrlBlocklist.zig");
const repeat = @import("../string.zig").repeat;

pub const BlockPattern = UrlBlocklist.Pattern;

const log = lp.log;
const CookieJar = Cookie.Jar;
const Allocator = std.mem.Allocator;

pub const Method = http.Method;
pub const Header = http.Header;

// This is loosely tied to a browser Frame. Loading all the <scripts>, doing
// XHR requests, and loading imports all happens through here. Sine the app
// currently supports 1 browser and 1 frame at-a-time, we only have 1 Client and
// re-use it from frame to frame. This allows us better re-use of the various
// buffers/caches (including keepalive connections) that libcurl has.
//
// The app has other secondary http needs, like telemetry. While we want to
// share some things (namely the ca blob, and maybe some configuration
// (TODO: ??? should proxy settings be global ???)), we're able to call
// client.abortList() to abort the transfers being made by a frame, without
// impacting those other http requests.
pub const Client = @This();

// Count of active ws requests
ws_active: usize = 0,

// Count of active http requests
http_active: usize = 0,

// Since when http activity has been 0 / at most 2, backing networkidle and
// networkalmostidle. Sampled each tick and cleared when a transfer is created,
// so one that starts and finishes between two samples still breaks the hold.
idle_since: ?u64 = null,
almost_idle_since: ?u64 = null,

// Our curl multi handle.
handles: http.Handles,

// Watchdog instrumentation for this client's worker thread. Wraps the poll
// in perform (and the background-task wait in Runner) so the watchdog can
// tell "parked, waiting for work" from "stuck between waits". Registered
// with App.watchdog by Browser.init.
heartbeat: Watchdog.Heartbeat = .{},

// Absolute `.boot` millisecond deadline bounding any in-flight synchronous
// fetch (parser-blocking script/stylesheet, sync XHR, worker import) on this
// client, or null when no enclosing wait bounds them. A navigation waiter
// (Runner._wait, the script Runtime's driveAsync) sets it before each tick so
// a hung subresource can't stretch the wait past the caller's timeout: those
// sync fetches spin inside `submitSync` on the same stack as the tick, and
// without this bound they only end at curl's per-request wall clock.
wait_deadline_ms: ?u64 = null,

// Use to generate the next request ID
next_request_id: u32 = 0,

// Every currently-alive Transfer indexed by its id. Maintained so cross-
// component code (CDP intercept state, future scheduling/debugging) can
// look up a transfer by id without holding a *Transfer that might dangle.
// Inserted in Client.request, removed in Transfer.deinit. The pointer is
// only valid for the lifetime of the entry.
transfers: std.AutoHashMapUnmanaged(u32, *Transfer) = .empty,

// Connections currently in this client's curl_multi.
in_use: std.DoublyLinkedList = .{},

// Queue for request that are waiting an available connection (aka, easy)
pending_queue: std.DoublyLinkedList = .{},

hosts: std.StringHashMapUnmanaged(*Host) = .empty,
host_waiting_count: usize = 0,

// Transfers waiting out the per-host navigation throttle, ordered by _run_at.
delayed_queue: std.DoublyLinkedList = .{},
delayed_count: usize = 0,

// Queue for completed transfers that haven't had their callbacks executed yet
dispatch_queue: std.DoublyLinkedList = .{},

// WebSockets with buffered incoming events awaiting delivery. Separate from
// dispatch_queue because the entries aren't Transfers and the gating rule is
// simpler: WS events only deliver at tick(.all).
ws_dispatch_queue: std.DoublyLinkedList = .{},
ws_dispatch_count: usize = 0,

// Completed transfers held back by a frame's blocking request. dispatch()
// parks them here on first sight so the gate is evaluated once per transfer
// per blocking window, not once per tick; releaseBlocking splices them
// back. Blocking requests are common (every bare <script src> is one), so
// this keeps dispatch O(new work) during page load.
gated_queue: std.DoublyLinkedList = .{},

// Undelivered transfers across dispatch_queue + gated_queue.
dispatch_count: usize = 0,

// Transfers retired by Transfer.deinit. This is a safety measure incase
// something tries to use the transfer after it's freed.
graveyard: std.DoublyLinkedList = .{},

// The main app allocator
allocator: Allocator,

network: *Network,

arena_factory: *ArenaFactory,

// The current proxy. Callers can change it, changeProxy(null) restores
// from config. May point either at `http_proxy_owned` (a caller-supplied
// dupe) or at the config string (which we must not free).
http_proxy: ?[:0]const u8 = null,

// When a caller (e.g. CDP) supplies a proxy, we have to dupe it to take ownership
// which we'll be responsible for freeing.
http_proxy_owned: ?[:0]const u8 = null,

// track if the client use a proxy for connections.
// We can't use http_proxy because we want also to track proxy configured via
// CDP.
use_proxy: bool,

// Current TLS verification state, applied per-connection in makeRequest.
tls_verify: bool = true,

// Test-only fault injection: makes the next submit() fail synchronously from
// inside the pipeline, the shape where error_callback fires AND the error is
// returned to the caller (see Transfer.submit).
test_fail_submit: if (lp.IS_TEST) ?anyerror else void = if (lp.IS_TEST) null else {},

// User agent override set via CDP Emulation.setUserAgentOverride.
// When set, takes precedence over the config's http_headers value.
// Allocated from self.allocator when set, null otherwise.
user_agent_override: ?[:0]const u8 = null,

// Accept-Language override set via CDP Emulation.setUserAgentOverride.
// Drives both the request header and navigator.languages.
accept_language_override: ?lp.Config.HttpHeaders.AcceptLanguage = null,

// The driver (CDP / BiDi) attached to us. If there's a driver, then there's
// an inbox for us to process (and there's someone to wake us up from a poll)
driver: ?Driver = null,

// If there's a driver, it can tell us to disconnect and that has to stick
// until _tick is called and picks it up.
disconnected: bool = false,

// Test-only: an inbox for a client with no driver (the shared test browser),
// so the pending-teardown checks can be exercised without a CDP connection.
test_inbox: if (lp.IS_TEST) ?*Inbox else void = if (lp.IS_TEST) null else {},

max_response_size: usize,

// While a frame has a blocking (synchronous) request in flight, or waits for
// a module import, dispatch holds back every other transfer for that frame so
// their callbacks can't run JS while the parser is on the stack.
// frame_id -> blocking transfer id.
blocking_requests: std.AutoHashMapUnmanaged(u32, u32) = .empty,

// Count of transfers parked for CDP interception (request or auth phase).
// They're off every other activity counter while parked; the network-idle
// heuristics add this in.
intercepted: usize = 0,

cache: *Cache,

// Cached config decisions, resolved once at init.
serve_mode: bool,
obey_robots: bool,
obey_cors: bool,

// Applied to every transfer at configureConn, so a CDP change takes effect
// on the next request, not on in-flight ones.
http_version: lp.Config.HttpVersion,

robots: RobotsGate,
cors: CorsGate,
url_blocklist: ?UrlBlocklist,

// Force every page request to fail as if there were no network
offline: bool = false,

pub fn init(self: *Client, app: *lp.App) !void {
    const config = app.config;
    const allocator = app.allocator;

    var handles = try http.Handles.init(config);
    errdefer handles.deinit();

    const http_proxy = config.httpProxy();

    var url_blocklist = try configUrlBlocklist(allocator, config);
    errdefer if (url_blocklist) |*blocklist| blocklist.deinit();

    const network = &app.network;

    self.* = Client{
        .handles = handles,
        .network = network,
        .allocator = app.allocator,
        .cache = &network.cache,

        .use_proxy = http_proxy != null,
        .http_proxy = http_proxy,
        .tls_verify = network.config.tlsVerifyHost(),
        .max_response_size = network.config.httpMaxResponseSize() orelse 1 * 1024 * 1024 * 1024, // 1 GiB

        .serve_mode = config.mode == .serve,
        .obey_robots = config.obeyRobots(),
        .http_version = config.httpVersion(),
        .obey_cors = config.obeyCors(),
        .robots = .{
            .network = network,
            .single_flight = .init(allocator),
        },
        .cors = .{
            .network = network,
            .single_flight = .init(allocator),
        },
        .url_blocklist = url_blocklist,
        .arena_factory = &app.arena_factory,
    };
}

pub fn deinit(self: *Client) void {
    self.abort();
    self.processGraveyard();

    if (comptime lp.IS_DEBUG) {
        lp.assert(
            self.dispatch_count == 0,
            "dispatch_count must be 0",
            .{ .value = self.dispatch_count },
        );
        lp.assert(
            self.ws_dispatch_count == 0,
            "ws_dispatch_count must be 0",
            .{ .value = self.ws_dispatch_count },
        );
    }

    self.handles.deinit();

    self.clearUserAgentOverride();
    self.clearAcceptLanguageOverride();
    if (self.http_proxy_owned) |owned| {
        self.allocator.free(owned);
    }

    self.clearUrlBlocklist();
    self.robots.deinit();
    self.cors.deinit();
    self.blocking_requests.deinit(self.allocator);
    self.transfers.deinit(self.allocator);
    var hosts = self.hosts.valueIterator();
    while (hosts.next()) |host| {
        self.allocator.free(host.*.key);
        self.allocator.destroy(host.*);
    }
    self.hosts.deinit(self.allocator);
    self.cache.maintenance(lp.datetime.timestamp(.real));
}

// Look up a live transfer by its id. Returns null if the transfer has been
// destroyed. Use this — rather than holding *Transfer across yields — for
// any code path that's interleaved with the request lifecycle (CDP
// continueRequest/fulfill/abort, async cleanups).
pub fn findTransfer(self: *Client, id: u32) ?*Transfer {
    return self.transfers.get(id);
}

pub fn incrReqId(self: *Client) u32 {
    const id = self.next_request_id +% 1;
    self.next_request_id = id;
    return id;
}

// Set a user agent override, allocated from self.allocator.
pub fn setUserAgentOverride(self: *Client, ua: []const u8) !void {
    self.clearUserAgentOverride();
    self.user_agent_override = try self.allocator.dupeSentinel(u8, ua, 0);
}

// Clear any user agent override, restoring the default from config.
pub fn clearUserAgentOverride(self: *Client) void {
    if (self.user_agent_override) |ua| {
        self.allocator.free(ua);
        self.user_agent_override = null;
    }
}

// Set an Accept-Language override, allocated from self.allocator.
pub fn setAcceptLanguageOverride(self: *Client, value: []const u8) !void {
    self.clearAcceptLanguageOverride();
    self.accept_language_override = try .init(self.allocator, value);
}

pub fn clearAcceptLanguageOverride(self: *Client) void {
    if (self.accept_language_override) |override| {
        override.deinit(self.allocator);
        self.accept_language_override = null;
    }
}

// Enable TLS verification on all connections.
pub fn setTlsVerify(self: *Client, verify: bool) !void {
    // Remove inflight connections check on enable TLS b/c chromiumoxide calls
    // the command during navigate and Curl seems to accept it...

    var it = self.in_use.first;
    while (it) |node| : (it = node.next) {
        const conn: *http.Connection = @fieldParentPtr("node", node);
        try conn.setTlsVerify(verify, self.use_proxy);
    }

    self.tls_verify = verify;
}

pub fn obeyRobots(self: *Client, enable: bool) !void {
    if (self.obey_robots == enable) return;
    try self.ensureNoActiveConnection();
    self.obey_robots = enable;
}

pub fn setHttpVersion(self: *Client, version: lp.Config.HttpVersion) void {
    self.http_version = version;
}

pub fn disableCache(self: *Client, disable: bool) void {
    if (disable) {
        self.cache = &Cache.noop;
    } else {
        self.cache = &self.network.cache;
    }
}

// Restrictive since it'll only work if there are no inflight requests. In some
// cases, the libcurl documentation is clear that changing settings while a
// connection is inflight is undefined. It doesn't say anything about CURLOPT_PROXY,
// but better to be safe than sorry.
// For now, this restriction is ok, since it's only called by CDP on
// createBrowserContext, at which point, if we do have an active connection,
// that's probably a bug (a previous abort failed?). But if we need to call this
// at any point in time, it could be worth digging into libcurl to see if this
// can be changed at any point in the easy's lifecycle.
pub fn changeProxy(self: *Client, proxy: ?[:0]const u8) !void {
    try self.ensureNoActiveConnection();

    // Free any previously-duped proxy before we overwrite http_proxy.
    if (self.http_proxy_owned) |owned| {
        self.allocator.free(owned);
        self.http_proxy_owned = null;
    }

    // Reset to the config default; if dupeSentinel below fails, http_proxy is
    // left pointing at this rather than at the freed dup.
    self.http_proxy = self.network.config.httpProxy();

    if (proxy) |p| {
        const owned = try self.allocator.dupeSentinel(u8, p, 0);
        self.http_proxy_owned = owned;
        self.http_proxy = owned;
    }
    self.use_proxy = self.http_proxy != null;
}

/// Replace the current URL blocklist. The caller retains ownership of
/// `patterns`; compiled copies remain valid after the CDP command arena is
/// released.
pub fn setBlockedUrls(self: *Client, patterns: []const []const u8) !void {
    const replacement: ?UrlBlocklist = if (patterns.len == 0)
        null
    else
        try UrlBlocklist.init(self.allocator, patterns);

    self.clearUrlBlocklist();
    self.url_blocklist = replacement;
}

pub fn setBlockedUrlPatterns(self: *Client, patterns: []const BlockPattern) !void {
    const replacement: ?UrlBlocklist = if (patterns.len == 0)
        null
    else
        try UrlBlocklist.initPatterns(self.allocator, patterns);

    self.clearUrlBlocklist();
    self.url_blocklist = replacement;
}

/// Back to the `--block-urls` patterns, dropping any set over CDP.
pub fn resetBlockedUrls(self: *Client) !void {
    const replacement = try configUrlBlocklist(self.allocator, self.network.config);
    self.clearUrlBlocklist();
    self.url_blocklist = replacement;
}

fn configUrlBlocklist(allocator: Allocator, config: *const lp.Config) !?UrlBlocklist {
    var it = config.blockedUrlPatterns() orelse return null;
    var patterns: std.ArrayList([]const u8) = .empty;
    defer patterns.deinit(allocator);

    while (it.next()) |pattern| {
        if (pattern.len > 0) try patterns.append(allocator, pattern);
    }
    if (patterns.items.len == 0) return null;
    return try UrlBlocklist.init(allocator, patterns.items);
}

fn clearUrlBlocklist(self: *Client) void {
    if (self.url_blocklist) |*blocklist| {
        blocklist.deinit();
        self.url_blocklist = null;
    }
}

/// Whether a `--block-urls` pattern (or CDP `Network.setBlockedURLs`)
/// matches `url`. The search tool uses it to drop results the browser would
/// refuse to open anyway.
pub fn blocksUrl(self: *const Client, url: []const u8) bool {
    return if (self.url_blocklist) |*blocklist| blocklist.isBlocked(url) else false;
}

/// Every reason a request is refused before it reaches the network:
/// `--block-urls` patterns and the `--adblock-lists` filters both land here
/// so that no call site can apply one without the other.
fn isUrlBlocked(self: *const Client, transfer: *const Transfer) bool {
    const req = &transfer.req;
    if (req.internal) {
        return false;
    }

    if (transfer.owner) |owner| {
        if (owner.block_all) {
            return true;
        }
    }

    if (self.url_blocklist) |*blocklist| {
        if (blocklist.isBlocked(req.url)) {
            return true;
        }
    }
    return if (self.network.adblocker) |*blocker| blocker.isBlocked(transfer) else false;
}

fn adblockSourceUrl(transfer: *const Transfer) ?[]const u8 {
    var owner: *const Owner = transfer.owner orelse return null;
    if (transfer.req.resource_type == .document) {
        owner = owner.parent orelse return null;
    }
    return owner.documentUrl();
}

fn isCrossOriginModeAllowed(transfer: *const Transfer) bool {
    const req = &transfer.req;
    if (req.request_mode != .same_origin) {
        return true;
    }
    const origin = req.origin orelse return false;
    return URL.isSameOrigin(req.url, origin);
}

pub fn getUserAgent(self: *const Client) [:0]const u8 {
    return self.user_agent_override orelse self.network.config.http_headers.user_agent;
}

pub fn getAcceptLanguage(self: *const Client) [:0]const u8 {
    return (self.accept_language_override orelse self.network.config.http_headers.accept_language).header;
}

pub fn getLanguages(self: *const Client) []const []const u8 {
    return (self.accept_language_override orelse self.network.config.http_headers.accept_language).languages;
}

// Headers _all_ requests include.
pub fn baselineHeaders(self: *const Client) [4]Transfer.RequestHeader {
    return .{
        .{ .name = "User-Agent", .value = self.getUserAgent() },
        .{ .name = "Sec-Ch-Ua", .value = lp.Config.HttpHeaders.sec_ch_ua, .source = .fixed },
        .{ .name = "Sec-Ch-Ua-Full-Version-List", .value = lp.Config.HttpHeaders.sec_ch_ua_full_version_list, .source = .fixed },
        // Omitting Accept-Language triggers bot-protection on some CDNs
        // (Akamai) when Accept-Encoding is present.
        .{ .name = "Accept-Language", .value = self.getAcceptLanguage() },
    };
}

pub fn abort(self: *Client) void {
    // Snapshot before killing: kill() -> deinit removes entries from
    // self.transfers, which would invalidate a live iterator.
    var snapshot = std.ArrayList(*Transfer).initCapacity(self.allocator, self.transfers.count()) catch @panic("OOM");
    defer snapshot.deinit(self.allocator);
    var it = self.transfers.valueIterator();
    while (it.next()) |t| {
        snapshot.appendAssumeCapacity(t.*);
    }

    for (snapshot.items) |t| {
        t.kill();
    }

    // After the kill loop, every internal list should drain itself via
    // each transfer's deinit:
    //   - self.transfers : transfers.remove(self.id)
    //   - self.pending_queue     : unlinked if _queued is set
    //   - self.in_use    : via removeConn
    // Any non-empty list means a transfer escaped cleanup — assert so we
    // catch the regression rather than silently leaking on next use.
    // ws_dispatch_queue drains through owner teardown (abortOwner -> kill),
    // which precedes Client.deinit.
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(self.transfers.size == 0);
        std.debug.assert(self.pending_queue.first == null);
        std.debug.assert(self.host_waiting_count == 0);
        std.debug.assert(self.delayed_queue.first == null);
        std.debug.assert(self.dispatch_queue.first == null);
        std.debug.assert(self.gated_queue.first == null);
        std.debug.assert(self.in_use.first == null);
        var hosts = self.hosts.valueIterator();
        while (hosts.next()) |host| {
            std.debug.assert(host.*.active == 0);
        }
        std.debug.assert(self.ws_dispatch_queue.first == null);
        // - self.robots.pending : each robots fetch's shutdown_callback
        //   drops its entry; parked waiters unlink in their own deinit.
        std.debug.assert(self.robots.single_flight.count() == 0);
        std.debug.assert(self.cors.single_flight.count() == 0);
    }
}

// Release the arenas of retired transfers. Must only run at a safe point, e.g.
// tick(.all)
fn processGraveyard(self: *Client) void {
    while (self.graveyard.popFirst()) |node| {
        const transfer: *Transfer = @fieldParentPtr("_node", node);
        transfer.res.buffer.deinit();
        transfer.res.stream.spare.deinit();
        const arena = transfer.arena;
        arena.release();
    }
}

// Kill every transfer + websocket owned by `owner`. Used when the owner
// (Frame / WorkerGlobalScope) is being torn down. After this returns,
// every WebSocket is fully gone; a transfer whose callbacks are being
// delivered right now may still be on `owner.transfers` (Transfer.kill
// defers its deinit), but it's been unlinked from the owner list via
// kill()'s deferred branch so the owner is free to die.
pub fn abortOwner(self: *Client, owner: *Owner) void {
    self.abortRequests(owner);
    var n = owner.websockets.first;
    while (n) |node| {
        n = node.next;
        const ws: *WebSocket = @fieldParentPtr("_owner_node", node);
        ws.kill();
    }
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(owner.websockets.first == null);
    }
}

// HTTP-only variant. WebSockets survive (they're cross-document by
// design). Used by the navigation path that aborts in-flight resource
// loads for a frame but lets its WebSockets keep running.
pub fn abortRequests(_: *Client, owner: *Owner) void {
    var n = owner.transfers.first;
    while (n) |node| {
        n = node.next;
        const t: *Transfer = @fieldParentPtr("owner_node", node);
        t.kill();
    }
    // owner.transfers may still have entries: Transfer.kill defers
    // (flags `aborted` + noops callbacks) when called from inside a
    // deliver() and only fully deinits when its loop exits. The deferred
    // branch unlinks the node and clears Transfer.owner, so by the time
    // the owner itself is freed, no orphan transfer points at it.
}

// Unlike abortOwner, the owner intends to stay alive (e.g. window.stop()). Our
// shutdown has to be a little nicer, i.e. firing error callbacks.
pub fn cancelRequests(self: *Client, owner: *Owner) void {
    const last_id = self.next_request_id;
    while (true) {
        // Don't walk the linked list "normally", instead keep poping the head...
        // cancel() can run JS which can mutate / invalidate nodes
        var n = owner.transfers.first;

        const target = while (n) |node| : (n = node.next) {
            const t: *Transfer = @fieldParentPtr("owner_node", node);
            if (t.id <= last_id and !t._outcome_delivered and !t.isCompleteAwaitingDispatch()) {
                break t;
            }
        } else return;
        target.cancel();
    }
}

// Point-in-time snapshot of the client's outstanding work
const Activity = struct {
    // in-flight + buffered-awaiting-dispatch + parked-for-CDP-interception
    http: usize,

    // WebSockets with undelivered events. Unlike ws_conns which only captures
    // a connected websocket, this actually indicates that there's some activity
    // on i
    ws_events: usize,

    // Live WebSocket connections.
    ws_conns: usize,

    // transfers waiting on a free connection
    pending: bool,

    pub fn total(self: Activity) usize {
        return self.http + self.ws_events;
    }

    pub fn idle(self: Activity) bool {
        return self.total() == 0 and !self.pending;
    }
};

pub fn activity(self: *const Client) Activity {
    return .{
        .http = self.http_active + self.dispatch_count + self.intercepted + self.delayed_count,
        .ws_events = self.ws_dispatch_count,
        .ws_conns = self.ws_active,
        .pending = self.pending_queue.first != null or self.host_waiting_count > 0,
    };
}

// How long http activity has held at 0 and at most 2, each 0 if it doesn't
// now. WebSockets don't count: an open socket would never let a page go idle.
pub fn idleMs(self: *Client) struct { u64, u64 } {
    const now = lp.datetime.milliTimestamp(.boot);
    self.sampleIdle(now);

    return .{
        now - (self.idle_since orelse now),
        now - (self.almost_idle_since orelse now),
    };
}

fn sampleIdle(self: *Client, now: u64) void {
    const a = self.activity();
    if (a.pending or a.http > 2) {
        self.idle_since = null;
        self.almost_idle_since = null;
        return;
    }
    if (self.almost_idle_since == null) {
        self.almost_idle_since = now;
    }
    if (a.http > 0) {
        self.idle_since = null;
    } else if (self.idle_since == null) {
        self.idle_since = now;
    }
}

// What client messages drainInbox is allowed to dispatch this tick.
//   .all       — outer event loop (Runner.tick). Safe to dispatch
//                everything; the JS stack is empty.
//   .sync_wait — reachable from inside a JS callback (syncRequest,
//                waitForImport). The JS callstack above us holds
//                refs to page / session / V8 state; dispatching a
//                command that frees that state would UAF on unwind.
//                Cherry-pick only Fetch interception responses
// .terminal    - pops only close/disconnect: the connection is going away and
//                nothing else may be dispatched, but the peer still gets its
//                close reason.
const DrainMode = enum { all, sync_wait, terminal };

// One-shot convenience: create and submit in a single call.
pub fn request(self: *Client, req: Request, owner: ?*Owner) anyerror!void {
    const transfer = try self.newRequest(req, owner);
    return transfer.submit();
}

// Create a request without submitting it. The caller owns the returned
// transfer until transfer.submit() consumes it (or until syncRequest, which
// consumes it the same way): it can add headers and mutate transfer.req,
// scoped as:
//
//   const transfer = try client.newRequest(.{...}, owner);
//   {
//       errdefer transfer.deinit();
//       try transfer.setHeader("Blah", "x", .{});
//   }
//   try transfer.submit();
//
// The errdefer must cover the mutation only, never submit itself.
pub fn newRequest(self: *Client, req: Request, owner: ?*Owner) anyerror!*Transfer {
    const arena = try self.arena_factory.acquire("Request.arena");

    const transfer = blk: {
        var owned = req;
        errdefer arena.release();

        // Most of the time, the req data will outlive the transfer. But not
        // always. The most problematic case is with a QueuedNavigation which
        // is freed quite quickly and would definetly not survive a queued
        // request.
        //
        // These are all small, so duping them into the transfer's arena is
        // cheap and can solve some nasty UAF.
        owned.url = try arena.dupeSentinel(u8, req.url, 0);

        var cookie_jar: ?*CookieJar = null;
        if (owner) |o| {
            if (owned.frame_id == 0) owned.frame_id = o.frame_id;
            if (owned.loader_id == 0) owned.loader_id = o.loader_id;
            if (owned.document_frame_id == null) owned.document_frame_id = o.document_frame_id;
            if (owned.root_frame_id == 0) owned.root_frame_id = o.root_frame_id;
            if (owned.notification == null) owned.notification = o.scope.notification();
            cookie_jar = o.scope.cookieJar();
        }
        // Resolved onto the transfer; the request's copy is left null so
        // nothing reads the caller's (possibly short-lived) url through it.
        const cookie_origin: Cookie.SiteForCookies = switch (req.cookie_origin orelse if (owner) |o| o.siteForCookies() else .none) {
            .none => .none,
            .url => |url| .{ .url = try arena.dupeSentinel(u8, url, 0) },
        };
        owned.cookie_origin = null;

        const raw_origin: ?[]const u8 = req.origin orelse if (owner) |o| o.scope.origin() else null;
        owned.origin = if (raw_origin) |origin| try arena.dupe(u8, origin) else null;
        if (req.initiator_origin) |origin| {
            owned.initiator_origin = try arena.dupe(u8, origin);
        }

        // The body can be larger, so callers can signal, via the
        // `body_outlives_request` flag that they guarantee that the body
        // will outlive the transfer (and thus doesn't need to be duped)
        if (req.body) |b| {
            if (req.body_outlives_request == false) {
                owned.body = try arena.dupe(u8, b);
            }
        }

        const t = try arena.create(Transfer);
        t.* = .{
            .req = owned,
            .cookie_jar = cookie_jar,
            .cookie_origin = cookie_origin,
            .client = self,
            .arena = arena,
            .res = .{
                .buffer = .init(self.allocator),
                .stream = .{ .spare = .init(self.allocator) },
            },
            .id = self.incrReqId(),
            .start_time = lp.datetime.timestamp(.boot),
            // owner is set AFTER we've actually appended to the owner list,
            // so transfer.deinit's `if (self.owner)` branch only fires when
            // we're truly linked. Otherwise we'd try to remove a node from
            // a list it was never in.
            .owner = null,
            .owner_node = .{},
        };
        try t.seedHeaders();
        break :blk t;
    };

    // From here the transfer owns `req` and `arena`
    self.transfers.putNoClobber(self.allocator, transfer.id, transfer) catch |err| {
        transfer.deinit();
        return err;
    };

    self.idle_since = null;
    if (self.activity().http >= 2) {
        self.almost_idle_since = null;
    }

    if (owner) |o| {
        o.addTransfer(transfer);
        transfer.owner = o;
        const task = o.scope.beginRequestTask(transfer.req.url, transfer.req.resource_type);
        transfer._task = task;

        switch (transfer.req.resource_type) {
            .eventsource, .download => {}, // Open-ended: they'd hold settled forever.
            else => transfer._settle_hold = o.scope.settle().hold(task),
        }
    }

    return transfer;
}

pub fn tick(self: *Client, timeout_ms: u32) !bool {
    self.processGraveyard();
    return self._tick(timeout_ms, .all);
}

pub fn tickSync(self: *Client, timeout_ms: u32) !void {
    if (self.hasPendingTeardown()) {
        return error.SyncWaitInterrupted;
    }

    var remaining = timeout_ms;
    if (self.wait_deadline_ms) |deadline| {
        // A sync wait runs inside the waiter's tick (parser-blocking fetch,
        // preload, import), so the waiter can't enforce its own timeout until
        // we return: stop at its deadline.
        const now = lp.datetime.milliTimestamp(.boot);
        remaining = @intCast(deadline -| now);
        if (remaining == 0) {
            return error.WaitDeadlineExceeded;
        }
        remaining = @min(timeout_ms, remaining);
    }
    _ = try self._tick(remaining, .sync_wait);
}

fn hasPendingTeardown(self: *Client) bool {
    const inbox = blk: {
        if (comptime lp.IS_TEST) {
            if (self.test_inbox) |test_inbox| break :blk test_inbox;
        }
        const driver = &(self.driver orelse return false);
        break :blk driver.inbox;
    };
    return inbox.contains(isSyncWaitInterrupt);
}

// Returns false iff the tick was a no-op. When false is returned, immediately
// calling this again will almost [instantly] return false again, potentially
// causing a spin.
pub fn _tick(self: *Client, timeout_ms: u32, mode: DrainMode) !bool {
    if (self.disconnected) {
        return error.ClientDisconnected;
    }

    defer self.sampleIdle(lp.datetime.milliTimestamp(.boot));

    var waited = true;
    const dispatched = self.dispatchCompleted(mode);

    try self.startPending();

    const running = try self.handles.perform();

    const processed = try self.processMessages();
    if (dispatched == false and processed == false and self.dispatch_queue.first == null and self.ws_dispatch_queue.first == null) {
        // Nothing was dispatched, no messages were processed and nothing is
        // waiting for dispatch. We need to wait for I/O.
        if (running > 0 or self.driver != null or self.delayed_queue.first != null) {
            {
                self.heartbeat.enterWait();
                defer self.heartbeat.exitWait();
                // The network layer will wake this up if there's acticity.
                try self.handles.poll(&.{}, @intCast(self.clampToDelayed(timeout_ms)));
            }
            // poll only waits, so we do the perform -> process dance again
            _ = try self.handles.perform();
            _ = try self.processMessages();
        } else {
            // There's nothing inflight. Polling will always wait until
            // timeout_ms. Rather than do that, let's signal our caller (by
            // returning false) and letting it decide what to do.
            waited = false;
        }
    } else {
        // If we DID dispatch or process messages, we don't wan to wait / poll.
        // We want to proceses completions and return to the caller ASAP so that
        // it can check progress, e.g. maybe the message we processed cause
        // "load" to fire, and that's what it was waiting for.
    }

    try self.startPending();

    _ = self.dispatchCompleted(mode);

    // dispatch CDP commands
    try self.drainInbox(mode);

    if (comptime lp.IS_DEBUG) {
        if (waited == false) {
            // we're about to tell our caller not to call us again without it
            // doing some work (e.g. running tasks). Let's assert that we were
            // right in doing that, else we'll likely introduce latency.
            std.debug.assert(self.delayed_queue.first == null);
            std.debug.assert(self.dispatch_queue.first == null);
            std.debug.assert(self.ws_dispatch_queue.first == null);
        }
    }

    return waited;
}

// Never sleep past the next delayed transfer's start time.
fn clampToDelayed(self: *const Client, timeout_ms: u32) u32 {
    const node = self.delayed_queue.first orelse return timeout_ms;
    const transfer: *const Transfer = @fieldParentPtr("_node", node);
    const now = lp.datetime.milliTimestamp(.boot);
    if (transfer._run_at <= now) {
        return 0;
    }
    return @intCast(@min(timeout_ms, transfer._run_at - now));
}

/// Bounds every in-flight synchronous fetch until cleared. Called by a
/// navigation waiter before each of its ticks; null ends the bound.
pub fn setWaitDeadline(self: *Client, deadline_ms: ?u64) void {
    self.wait_deadline_ms = deadline_ms;
}

// Deliver completed response. This is the ONLY place user callbacks run,
// so a callback is free to start new requests, abort transfers, or tear down
// its frame. The client is never inside libcurl here.
//
// This should be as simple as: iterate the `dispatch_queue` and dispatch each
// transfer...EXCEPT...a frame can have a blocking request. So, as we iterate
// we find out if a transfer is gated behind a blocking request and move it
// from the `dispatch_queue` to the `gated_queue`. That way, every call to
// `dispatchCompleted` doesn't keep checking the same gated transfers over and
// over.
fn dispatchCompleted(self: *Client, mode: DrainMode) bool {
    if (mode == .all) {
        if (comptime lp.IS_DEBUG) {
            // .all never inside a syncRequest, so nothing can be gating requests.
            std.debug.assert(self.blocking_requests.count() == 0);
        }
    }

    // blocking_requests.count() is always true on tick(.all) but can also
    // happen mid .sync_wait. This is important to do. During blocking, we gated
    // every request. When the blocking requested completed, it only unblocked
    // it's frames request.
    if (self.blocking_requests.count() == 0) {
        var node = self.gated_queue.last;
        while (node) |n| {
            node = n.prev;
            const transfer: *Transfer = @fieldParentPtr("_queue_node", n);
            if (mode == .sync_wait and self.isGated(transfer)) {
                // still gated: a document is never delivered on a sync pump
                continue;
            }
            transfer._gated = false;
            self.gated_queue.remove(n);
            self.dispatch_queue.prepend(n);
        }
    }

    var dispatched = false;

    // pop is safest as it allows anything to manipulate the queue as necessary
    // (e.g. a frame could be aborted)s
    while (self.dispatch_queue.popFirst()) |n| {
        const transfer: *Transfer = @fieldParentPtr("_queue_node", n);
        if (mode == .sync_wait and self.isGated(transfer)) {
            transfer._gated = true;
            self.gated_queue.append(n);
            continue;
        }
        self.dispatch_count -= 1;
        transfer._dispatch_queued = false;
        transfer.deliver();
        dispatched = true;
    }

    if (mode == .all) {
        while (self.ws_dispatch_queue.popFirst()) |n| {
            const ws: *WebSocket = @fieldParentPtr("_dispatch_node", n);
            self.ws_dispatch_count -= 1;
            ws._dispatch_queued = false;
            ws.deliverEvents();
            dispatched = true;
        }
    }

    return dispatched;
}

// wsEnqueue and wsDequeue are the only places ws_dispatch_queue is mutated.
pub fn wsEnqueue(self: *Client, node: *std.DoublyLinkedList.Node) void {
    self.ws_dispatch_queue.append(node);
    self.ws_dispatch_count += 1;
}

pub fn wsDequeue(self: *Client, node: *std.DoublyLinkedList.Node) void {
    self.ws_dispatch_queue.remove(node);
    self.ws_dispatch_count -= 1;
}

// Is this transfer gated behind a blocking request
fn isGated(self: *const Client, transfer: *const Transfer) bool {
    if (transfer.req.internal) {
        // internal transfers are never blocked (e.g. robots.txt)
        return false;
    }
    if (transfer.req.resource_type == .document) {
        // isGated is only ever called during a syncRequest, so if we're here,
        // we know we're trying to load a blocking request. We don't want to
        // deliver a document here, even on a different frame, because that
        // will start the parser, which can trigger more sync blocks. That
        // sounds fine, but we're on the stack of the sync request, and this
        // can easily end up overflowing v8's stack if we have a lot of nested
        // or even sibling blocking scripts to fetch.
        return true;
    }
    if (self.blocking_requests.count() == 0) {
        // O(1) quick check.
        return false;
    }
    // The gate is global, not per-frame: delivering another frame's
    // JS-running callback (script eval, XHR onload) here still executes on
    // the blocking request's stack and can nest parse -> syncRequest ->
    // parse until v8's stack overflows — same hazard as the .document case
    // above. Only the blocking transfer itself gets through.
    const blocking_id = self.blocking_requests.get(transfer.req.frame_id) orelse return true;
    return transfer.id != blocking_id;
}

fn startPending(self: *Client) !void {
    try self.startDelayed();
    while (self.pending_queue.first) |queue_node| {
        const transfer: *Transfer = @fieldParentPtr("_node", queue_node);
        if (self.fullHost(transfer)) |host| {
            self.pending_queue.remove(queue_node);
            self.waitForHost(host, transfer, .front);
            continue;
        }
        const conn = self.network.getConnection() orelse return;
        self.pending_queue.remove(queue_node);
        // Bridge state to .created so a failure inside makeRequest before
        // any commit cleans up via the failAsync below. makeRequest flips to
        // .inflight on a successful trackConn.
        transfer.state = .created;
        self.makeRequest(conn, transfer) catch |err| {
            if (transfer.state == .created) {
                // Fail through the dispatcher: this can run from a
                // tick(.sync_wait), and error_callback JS must not fire
                // on a blocking request's stack.
                transfer.failAsync(err);
            }
            return err;
        };
    }
}

// Enter the pipeline for every delayed transfer whose time has come.
fn startDelayed(self: *Client) !void {
    if (self.delayed_queue.first == null) {
        return;
    }
    const now = lp.datetime.milliTimestamp(.boot);
    while (self.delayed_queue.first) |node| {
        const transfer: *Transfer = @fieldParentPtr("_node", node);
        if (transfer._run_at > now) {
            // these are added to the queue in order, so we can exit as soon as
            // we hit the first future _run_at.
            return;
        }
        self.delayed_count -= 1;
        self.delayed_queue.remove(node);

        transfer.state = .created;
        // The throttle is the last step before the network, resume there.
        self.pipeline(transfer, .network) catch |err| {
            // Same as startPending: this can run from a tick(.sync_wait), and
            // error_callback JS must not fire on a blocking request's stack.
            if (transfer.state == .created) {
                transfer.failAsync(err);
            }
            return err;
        };
    }
}

// Hold the transfer out of the pipeline until `run_at` (ms, boot clock).
fn delay(self: *Client, transfer: *Transfer, run_at: u64) void {
    transfer._run_at = run_at;
    transfer.state = .delayed;
    self.delayed_count += 1;

    // Ordered insert; reservations for one host are monotonic, so this is
    // usually an append.
    var node = self.delayed_queue.last;
    while (node) |n| {
        const other: *const Transfer = @fieldParentPtr("_node", n);
        if (other._run_at <= run_at) {
            break;
        }
        node = n.prev;
    }
    if (node) |n| {
        self.delayed_queue.insertAfter(n, &transfer._node);
    } else {
        self.delayed_queue.prepend(&transfer._node);
    }
}

const SubmitFrom = enum {
    start, // Transfer.submit — a brand new request.
    redirect, // Followed 3xx. Same as .start, but a distinct name (e.g. for CDP)
    after_intercept, // Released by CDP
    after_cors, // cors allowed the request.
    throttle, // the robots gate allowed the request.
    network, // released by throttle
};

// Process a transfer, passing it through our pipeline. A transfer an move off
// the pipeline(e.g. while parked waiting for a robots.txt check) and then
// pushed back onto it, which is what `from` helps us achieve.
fn pipeline(self: *Client, transfer: *Transfer, from: SubmitFrom) !void {
    sw: switch (from) {
        .start, .redirect => {
            if (comptime lp.IS_TEST) {
                if (self.test_fail_submit) |err| {
                    return err;
                }
            }

            if (self.network.web_bot_auth) |wba| {
                const authority = URL.getHost(transfer.req.url);
                try wba.signRequest(transfer, authority);
            }

            if (self.serve_mode) {
                transfer._notify_cdp = true;
                transfer.notify(.http_request_start, &.{
                    .transfer = transfer,
                    .redirect_response = from == .redirect,
                });

                var wait_for_interception = false;
                transfer.notify(.http_request_intercept, &.{
                    .transfer = transfer,
                    .wait_for_interception = &wait_for_interception,
                });
                if (wait_for_interception) {
                    // The CDP listener stashed the transfer id and will
                    // resolve it via continueIntercepted / fulfillIntercepted
                    // / abortParked.
                    self.intercepted += 1;
                    transfer.park(.intercept_request);
                    if (comptime lp.IS_DEBUG) {
                        log.debug(.http, "wait for interception", .{ .intercepted = self.intercepted });
                    }
                    return;
                }
            }
            continue :sw SubmitFrom.after_intercept;
        },
        .after_intercept => {
            if (self.isUrlBlocked(transfer)) {
                log.info(.http, "blocked url", .{ .url = transfer.req.url });
                return transfer.failAsync(error.UrlBlocked);
            }

            if (self.offline and transfer.req.internal == false) {
                return transfer.failAsync(error.InternetDisconnected);
            }

            // Internal transfers (robots.txt, the CORS preflight fetch) are
            // browser bookkeeping, not a page-chosen destination.
            if (transfer.req.internal == false and http.isBadPortUrl(transfer.req.url)) {
                log.info(.http, "blocked unsafe port", .{ .url = transfer.req.url });
                return transfer.failAsync(error.UnsafePort);
            }

            if (transfer.req.internal == false) {
                try setOriginHeader(transfer);
                try setFetchMetadataHeaders(transfer, transfer.destination());
                try setClientHintHeaders(transfer);
                try setPriorityHeader(transfer);
                if (transfer.req.request_mode == .navigate) {
                    try transfer.setHeader("Upgrade-Insecure-Requests", "1", .{});
                }
            }

            if (self.obey_cors and !transfer.req.internal) {
                if (!isCrossOriginModeAllowed(transfer)) {
                    log.debug(.http, "blocked by mode", .{
                        .url = transfer.req.url,
                        .mode = @tagName(transfer.req.request_mode),
                    });
                    return transfer.failAsync(error.ModeBlocked);
                }

                switch (try self.cors.check(transfer)) {
                    .allowed => {},
                    .pending => return,
                }
            }
            continue :sw SubmitFrom.after_cors;
        },
        .after_cors => {
            if (try self.cacheLookup(transfer)) {
                return;
            }

            if (self.obey_robots and !transfer.req.internal) {
                switch (try self.robots.check(transfer)) {
                    .allowed => {
                        lp.metrics.robots_access.incr(.allow);
                    },
                    .blocked => {
                        lp.metrics.robots_access.incr(.deny);
                        return transfer.failAsync(error.RobotsBlocked);
                    },
                    .robots_unreachable => {
                        lp.metrics.robots_access.incr(.deny);
                        return transfer.failAsync(error.RobotsUnreachable);
                    },
                    .pending => return,
                }
            }
            continue :sw SubmitFrom.throttle;
        },
        .throttle => {
            // Last because we only want to reserve a slot for a request we
            // intend to actually send out (e.g. not cached, not blocked by
            // robots, not answered by request intercetion)
            if (transfer.req.throttle) {
                if (self.network.rate_limiter) |*rl| {
                    const now = lp.datetime.milliTimestamp(.boot);
                    const run_at = try rl.reserve(URL.getHostname(transfer.req.url), now);
                    if (run_at > now) {
                        const d = run_at - now;
                        lp.metrics.http_navigation_delay_ms.observe(@intCast(d));
                        log.debug(.http, "navigation delayed", .{ .url = transfer.req.url, .ms = d });
                        return self.delay(transfer, run_at);
                    }
                }
            }
            continue :sw SubmitFrom.network;
        },
        .network => try self.processTransfer(transfer),
    }
}

// A cors request always carries an Origin. Everything else only carries one
// for an unsafe method - same origin or not. Can't go in CorsGate since it can
// be disabled.
fn setOriginHeader(transfer: *Transfer) !void {
    const req = &transfer.req;

    const cross_origin = transfer._cors_origin_tainted or blk: {
        const origin = req.origin orelse break :blk true;
        break :blk URL.isSameOrigin(req.url, origin) == false;
    };

    const cors_tainted = cross_origin and switch (req.request_mode) {
        .cors, .same_origin => true,
        // A navigation is never cors-tainted. Chrome only sends an Origin on
        // an unsafe one (a form POST), which the method check below covers.
        .no_cors, .navigate => false,
    };

    const unsafe_method = req.method != .GET and req.method != .HEAD;
    if (cors_tainted == false and unsafe_method == false) {
        // A 301/302/303 rewrites the method to GET, leaving the previous hop's
        // Origin behind. Only drop one we put there ourselves.
        for (transfer.req_headers.items, 0..) |hdr, i| {
            if (hdr.source == .user_agent and std.ascii.eqlIgnoreCase(hdr.name, "origin")) {
                _ = transfer.req_headers.orderedRemove(i);
                break;
            }
        }
        return;
    }

    try transfer.setHeader("Origin", transfer.effectiveOrigin(), .{});
}

pub fn setFetchMetadataHeaders(transfer: *Transfer, dest: []const u8) !void {
    const req = &transfer.req;

    const site: Transfer.FetchSite = if (transfer._fetch_site) |previous|
        previous.next(req)
    else if (req.request_mode == .navigate and req.initiator_origin == null)
        .none
    else
        .forRequest(req);
    transfer._fetch_site = site;

    if (URL.isPotentiallyTrustworthy(req.url) == false) {
        return transfer.removeOwnHeaders("sec-fetch-");
    }

    try transfer.setHeader("Sec-Fetch-Site", @tagName(site), .{});
    try transfer.setHeader("Sec-Fetch-Mode", switch (req.request_mode) {
        .cors => "cors",
        .no_cors => "no-cors",
        .same_origin => "same-origin",
        .navigate => "navigate",
    }, .{});
    // Only a navigation the user started (address bar, CDP) has an activation
    // to report; we don't track the transient kind a click gives a script.
    if (req.request_mode == .navigate and req.initiator_origin == null) {
        try transfer.setHeader("Sec-Fetch-User", "?1", .{});
    }
    try transfer.setHeader("Sec-Fetch-Dest", dest, .{});
}

// Not in the baseline because a WebSocket upgrade and a CORS preflight don't
// have them.
fn setClientHintHeaders(transfer: *Transfer) !void {
    if (URL.isPotentiallyTrustworthy(transfer.req.url) == false) {
        transfer.removeOwnHeaders("sec-ch-ua-mobile");
        transfer.removeOwnHeaders("sec-ch-ua-platform");
        return;
    }
    try transfer.setHeader("Sec-Ch-Ua-Mobile", "?0", .{});
    try transfer.setHeader("Sec-Ch-Ua-Platform", lp.Config.HttpHeaders.sec_ch_ua_platform, .{});
}

pub fn setPriorityHeader(transfer: *Transfer) !void {
    const value = if (URL.isSecure(transfer.req.url)) transfer.priority() else null;
    if (value) |v| {
        try transfer.setHeader("Priority", v, .{});
    } else {
        transfer.removeOwnHeaders("priority");
    }
}

// RobotsGate resumption.
pub fn resumeAfterRobots(self: *Client, transfer: *Transfer) !void {
    return self.pipeline(transfer, .throttle);
}

// CorsGate resumption after a preflight resolves as allowed. Re-enters
// right after the CORS step (not .after_intercept)
pub fn resumeAfterCors(self: *Client, transfer: *Transfer) !void {
    return self.pipeline(transfer, .after_cors);
}

// `headers` are response headers (lowercased names); `name` must be lowercase.
pub fn findHeader(headers: []const http.Header, name: []const u8) ?[]const u8 {
    if (comptime lp.IS_DEBUG) {
        for (name) |c| {
            if (std.ascii.isUpper(c)) {
                log.fatal(.bug, "non-lowercase header", .{ .name = name });
                @panic("non-lowercase-header");
            }
        }
    }
    for (headers) |hdr| {
        if (std.mem.eql(u8, hdr.name, name)) {
            return hdr.value;
        }
    }
    return null;
}

// Returns true if the request was served from the cache (response buffered
// for dispatch). On a miss the transfer is tagged so completion can store
// the response; on an expired-with-validators entry the request becomes a
// conditional revalidation.
fn cacheLookup(self: *Client, transfer: *Transfer) !bool {
    transfer.script_cache = null;
    const cache = self.cache.active() orelse return false;

    const req = &transfer.req;
    if (req.method != .GET or req.isStreaming() or req.skip_cache) {
        return false;
    }

    // A request already carrying its own validators (e.g. a script-set
    // If-None-Match) should reach the server as-is. The script may be doing its
    // own caching, and if we inject our own headers and our own interpretation,
    // we can cause issues for the script (e.g. we respond with a 200 from our
    // cache, the server repaints the page because it didn't get the correct 304
    // that the upstream would have returned).
    if (transfer.findRequestHeader("If-None-Match") != null or
        transfer.findRequestHeader("If-Modified-Since") != null or
        transfer.findRequestHeader("If-Unmodified-Since") != null or
        transfer.findRequestHeader("If-Match") != null or
        transfer.findRequestHeader("If-Range") != null)
    {
        return false;
    }

    // A stored 200 is not the part of the body a Range asks for, and the key
    // of a URL with userinfo (which curl sends as Basic auth) would write the
    // credentials into the cache.
    if (transfer.findRequestHeader("Range") != null or
        URL.getUsername(req.url).len > 0 or URL.getPassword(req.url).len > 0)
    {
        return false;
    }

    const arena = transfer.arena;
    transfer._cache_cookie = try transfer.getCookieString(arena.allocator());

    // Redirects rewrite req.url; the entry must be stored/renewed under the
    // URL this lookup ran against, not the final hop. req.url is arena-owned,
    // so the captured slice outlives any redirect rewrite.
    const key: [:0]const u8 = if (req.partial != null)
        try arena.allocator().printSentinel("partial:{s}", .{req.url}, 0)
    else
        req.url;
    transfer._cache_key = key;

    const cache_result = cache.get(arena.allocator(), self.allocator, .{
        .url = key,
        .timestamp = lp.datetime.timestamp(.real),
        .request_headers = try transfer.cacheRequestHeaders(),
    }) catch |e| blk: {
        log.err(.cache, "failed to get", .{ .url = req.url, .err = e });
        break :blk .miss;
    };

    switch (cache_result) {
        .hit => |cached| {
            lp.metrics.http_cache.incr(.hit);
            try self.serveCached(transfer, cached, .local);
            return true;
        },
        .revalidate => |cached| {
            log.debug(.cache, "revalidate cache entry", .{
                .url = key,
                .etag = cached.etag,
                .last_modified = cached.last_modified,
            });
            // set this early, so if anything fails, it'll be freed in deinit
            transfer._cache_intent = .{ .revalidate = cached };
            if (cached.etag) |etag| {
                try transfer.setHeader("If-None-Match", etag, .{});
            }
            if (cached.last_modified) |lm| {
                try transfer.setHeader("If-Modified-Since", lm, .{});
            }
            return false;
        },
        .miss => {
            lp.metrics.http_cache.incr(.miss);
            transfer._cache_intent = .store;
            return false;
        },
        .stale => {
            lp.metrics.http_cache.incr(.miss);
            cache.evict(key);
            transfer._cache_intent = .store;
            return false;
        },
    }
}

// 304 on a revalidation: renew the stored entry from the fresh headers and
// serve the stale copy. Returns true if the stale entry became the response.
fn cacheRevalidated(self: *Client, transfer: *Transfer) !bool {
    if (transfer._cache_intent != .revalidate) {
        return false;
    }
    const rh = transfer.res.header orelse return false;
    if (rh.status != 304) {
        return false;
    }
    // could have been disabled in-between
    const cache = self.cache.active() orelse return false;

    const request_headers = try transfer.cacheRequestHeaders();

    // We can safely take the intent here because nothing fails from this point
    // serveCached taking the body.
    const stale = transfer._cache_intent.revalidate;
    transfer._cache_intent = .none;

    cache.renew(transfer.arena.allocator(), .{
        .url = transfer._cache_key,
        .timestamp = lp.datetime.timestamp(.real),
        .headers = transfer.res.headers,
        .request_headers = request_headers,
    }) catch |err| {
        log.warn(.cache, "renew failed", .{ .err = err });
    };

    lp.metrics.http_cache.incr(.revalidated);
    try self.serveCached(transfer, stale, .validated);
    return true;
}

fn serveCached(self: *Client, transfer: *Transfer, cached: Cache.CachedResponse, cache_state: ResourceTiming.CacheState) !void {
    transfer.setCachedResponse(cached, cache_state);

    CorsGate.validateIfNeeded(transfer) catch |err| {
        return transfer.failAsync(err);
    };

    if (self.interceptResponse(transfer, .cached)) {
        return;
    }
    try transfer.bufferEvents();
}

// Store a cacheable response at completion, from the materialized response
// headers and the buffered body. Failures are logged, never fatal — the
// consumer gets its response either way.
fn cacheStore(self: *Client, transfer: *Transfer) void {
    switch (transfer._cache_intent) {
        .none => return,
        .store => {},
        .revalidate => |stale| {
            // Not a 304: the stored entry is out of date. Drop it and store
            // the fresh response below.
            stale.data.deinit(self.allocator);
        },
    }
    // Cleared with the release above: deinit must not release the stale
    // entry a second time on any early return below.
    transfer._cache_intent = .none;

    // could have been disabled while waiting of the response
    const cache = self.cache.active() orelse return;

    const rh = &(transfer.res.header orelse return);

    const stored = storeResponse(cache, transfer, rh) catch |err| {
        log.warn(.http, "cache put failed", .{ .err = err });
        return;
    };
    if (stored) {
        transfer.script_cache = .{ .key = transfer._cache_key, .bytes = null };
    }
}

fn storeResponse(cache: *Cache, transfer: *Transfer, rh: *http.ResponseHead) !bool {
    const arena = transfer.arena.allocator();
    return cache.put(arena, .{
        .timestamp = lp.datetime.timestamp(.real),
        .url = transfer._cache_key,
        .status = rh.status,
        .content_type = rh.contentType(),
        .headers = transfer.res.headers,
        .request_headers = try transfer.cacheRequestHeaders(),
    }, transfer.res.buffer.items());
}

pub const SyncOptions = struct {
    // Whether to copy the response headers into SyncResponse.headers.
    copy_headers: bool = false,
    // Write the body here instead of buffering it into SyncResponse.body.
    body_writer: ?*std.Io.Writer = null,
};

const SyncContext = struct {
    client: *Client,
    completion: union(enum) {
        in_progress: void,
        done: void,
        err: anyerror,
        shutdown: void,
    } = .in_progress,

    options: SyncOptions = .{},

    status: u16 = 0,
    status_text: http.StatusText = .{},
    body: Body,
    headers: std.ArrayList(http.Header) = .empty,
    content_type: ?[]const u8 = null,
    script_cache: ?ScriptCache = null,
    cross_origin: bool = false,

    // Holds everything but the body (content type, headers, script cache).
    // Acquired on first use. Ownership moves to the SyncResponse.
    arena: ?*lp.Arena = null,

    fn headerCallback(transfer: *Transfer) anyerror!Transfer.HeaderResult {
        const self: *SyncContext = @ptrCast(@alignCast(transfer.req.ctx));
        lp.assert(transfer.responseStatus() != null, "HttpClient.SyncRequest.headerCallback", .{ .value = transfer.responseStatus() });
        self.status = transfer.responseStatus().?;
        self.status_text = transfer.res.status_text;
        self.cross_origin = transfer._cors_cross_origin;

        // A streamed body's length is 0 here, but its content type is still wanted.
        const body_len = transfer.bodyLen();
        if (body_len == 0 and self.options.body_writer == null and self.options.copy_headers == false) {
            return .proceed;
        }

        const script_cache = if (transfer.req.resource_type == .script) transfer.script_cache else null;
        const allocator = try self.arenaAllocator();

        if (transfer.contentType()) |content_type| {
            self.content_type = try allocator.dupe(u8, content_type);
        }

        if (script_cache) |sc| {
            self.script_cache = .{
                .key = try allocator.dupe(u8, sc.key),
                .bytes = if (sc.bytes) |b| try allocator.dupe(u8, b) else null,
                .muted = sc.muted,
            };
        }

        if (self.options.copy_headers) {
            for (transfer.responseHeaders()) |hdr| {
                try self.headers.append(allocator, .{
                    .name = try allocator.dupe(u8, hdr.name),
                    .value = try allocator.dupe(u8, hdr.value),
                });
            }
        }
        return .proceed;
    }

    fn arenaAllocator(self: *SyncContext) !Allocator {
        if (self.arena) |arena| {
            return arena.allocator();
        }
        const arena = try self.client.arena_factory.acquire("syncRequest");
        self.arena = arena;
        return arena.allocator();
    }

    fn streamCallback(transfer: *Transfer, data: []const u8) anyerror!void {
        const self: *SyncContext = @ptrCast(@alignCast(transfer.req.ctx));
        return self.options.body_writer.?.writeAll(data);
    }

    fn doneCallback(transfer: *Transfer) anyerror!void {
        const self: *SyncContext = @ptrCast(@alignCast(transfer.req.ctx));
        if (self.options.body_writer == null) {
            self.body = transfer.takeBody();
        }
        self.completion = .done;
    }

    fn errorCallback(ctx: *anyopaque, err: anyerror) void {
        const self: *SyncContext = @ptrCast(@alignCast(ctx));
        self.completion = .{ .err = err };
    }

    fn shutdownCallback(ctx: *anyopaque) void {
        const self: *SyncContext = @ptrCast(@alignCast(ctx));
        self.completion = .shutdown;
    }
};

fn processTransfer(self: *Client, transfer: *Transfer) !void {
    if (self.fullHost(transfer)) |host| {
        return self.waitForHost(host, transfer, .back);
    }

    if (self.network.getConnection()) |conn| {
        return self.makeRequest(conn, transfer);
    }

    self.pending_queue.append(&transfer._node);
    transfer.state = .queued;
}

pub const Host = struct {
    key: []const u8,
    active: u32 = 0,
    waiting: std.DoublyLinkedList = .{},
    multiplexed: bool = false,
};

const MULTIPLEXED_STREAMS = 100;
const MAX_IDLE_HOSTS = 256;
const MAX_HOST_KEY = 512;

fn hostKey(buf: []u8, url: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}//{s}", .{ URL.getProtocol(url), URL.getHost(url) }) catch null;
}

fn hostLimit(self: *const Client, host: *const Host) u32 {
    const max: u32 = self.network.config.httpMaxHostOpen();
    if (max == 0) {
        return std.math.maxInt(u32);
    }
    return if (host.multiplexed) max * MULTIPLEXED_STREAMS else max;
}

fn fullHost(self: *Client, transfer: *const Transfer) ?*Host {
    var buf: [MAX_HOST_KEY]u8 = undefined;
    const key = hostKey(&buf, transfer.req.url) orelse return null;
    const host = self.hosts.get(key) orelse return null;
    return if (host.active >= self.hostLimit(host)) host else null;
}

fn waitForHost(self: *Client, host: *Host, transfer: *Transfer, at: enum { front, back }) void {
    switch (at) {
        .front => host.waiting.prepend(&transfer._node),
        .back => host.waiting.append(&transfer._node),
    }
    transfer._waiting_on = host;
    transfer.state = .queued;
    self.host_waiting_count += 1;
}

fn stopWaitingForHost(self: *Client, transfer: *Transfer) void {
    const host = transfer._waiting_on.?;
    host.waiting.remove(&transfer._node);
    transfer._waiting_on = null;
    self.host_waiting_count -= 1;
    self.dropIdleHost(host);
}

fn claimHost(self: *Client, transfer: *Transfer) !void {
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(transfer._host == null);
    }
    var buf: [MAX_HOST_KEY]u8 = undefined;
    const key = hostKey(&buf, transfer.req.url) orelse return;
    const gop = try self.hosts.getOrPut(self.allocator, key);
    if (gop.found_existing == false) {
        errdefer self.hosts.removeByPtr(gop.key_ptr);
        const host = try self.allocator.create(Host);
        errdefer self.allocator.destroy(host);
        const owned = try self.allocator.dupe(u8, key);
        host.* = .{ .key = owned };
        gop.key_ptr.* = owned;
        gop.value_ptr.* = host;
    }
    const host = gop.value_ptr.*;
    host.active += 1;
    transfer._host = host;
}

fn releaseHost(self: *Client, transfer: *Transfer) void {
    const host = transfer._host orelse return;
    transfer._host = null;
    host.active -= 1;
    self.promote(host, 1);
    self.dropIdleHost(host);
}

fn markMultiplexed(self: *Client, transfer: *const Transfer) void {
    const host = transfer._host orelse return;
    if (host.multiplexed) {
        return;
    }
    host.multiplexed = true;
    self.promote(host, self.hostLimit(host) -| host.active);
}

fn promote(self: *Client, host: *Host, count: u32) void {
    var remaining = count;
    while (remaining > 0) : (remaining -= 1) {
        const node = host.waiting.popFirst() orelse return;
        const transfer: *Transfer = @fieldParentPtr("_node", node);
        transfer._waiting_on = null;
        self.host_waiting_count -= 1;
        self.pending_queue.append(node);
    }
}

fn dropIdleHost(self: *Client, host: *Host) void {
    if (host.active > 0 or host.waiting.first != null) {
        return;
    }
    if (host.multiplexed and self.hosts.count() <= MAX_IDLE_HOSTS) {
        return;
    }
    _ = self.hosts.remove(host.key);
    self.allocator.free(host.key);
    self.allocator.destroy(host);
}

// Until released, a sync tick delivers only `transfer_id`
pub fn blockOn(self: *Client, frame_id: u32, transfer_id: u32) !void {
    try self.blocking_requests.putNoClobber(self.allocator, frame_id, transfer_id);

    // maybe the transfer was already gated
    var node = self.gated_queue.first;
    while (node) |n| : (node = n.next) {
        const transfer: *Transfer = @fieldParentPtr("_queue_node", n);
        if (transfer.id == transfer_id) {
            transfer._gated = false;
            self.gated_queue.remove(n);
            self.dispatch_queue.append(n);
            return;
        }
    }
}

// A blocking request is complete. Any completed transfer that was placed in the
// gated_queue because of it can now be placed back in the dispatch queue.
pub fn releaseBlocking(self: *Client, frame_id: u32) void {
    _ = self.blocking_requests.remove(frame_id);
    // items were added to the gate in order, so walking backwards restores that
    // order. (Order might not matter, but preserving it costs nothing)

    // No callback is executed here. Nothing mutates our queues, so iterating
    // it this way is safe.
    var node = self.gated_queue.last;
    while (node) |n| {
        node = n.prev;
        const transfer: *Transfer = @fieldParentPtr("_queue_node", n);
        if (transfer.req.frame_id != frame_id) {
            continue;
        }
        transfer._gated = false;
        self.gated_queue.remove(n);
        self.dispatch_queue.prepend(n);
    }
}

fn makeRequest(self: *Client, conn: *http.Connection, transfer: *Transfer) anyerror!void {
    {
        // Reset per-response state for retries (auth challenge, queue).
        const auth = transfer._auth_challenge;
        transfer.reset();
        transfer._auth_challenge = auth;

        // conn is locally held during configure; we don't write it to
        // `transfer._conn` until trackConn commits it to the multi
        // handle. If configureConn fails, release the conn back to the
        // pool — `transfer.state` stays `.created`, and the caller
        // (Client.request's errdefer or drainQueue's catch) aborts
        // the transfer.
        errdefer self.releaseConn(conn);

        try transfer.configureConn(conn);
        try self.claimHost(transfer);
    }

    // As soon as trackConn succeeds, the multi handle owns the transfer's
    // lifecycle. perform/processMessages will eventually invoke completion
    // callbacks and call transfer.deinit.
    self.trackConn(conn) catch |err| {
        self.releaseHost(transfer);
        self.releaseConn(conn);
        return err;
    };
    transfer._conn = conn;
    transfer.state = .inflight;
    transfer._timing.hop_start = lp.datetime.microTimestamp(.boot);

    // Start the request (and move along any other request).
    _ = try self.handles.perform();
}

pub fn drainTerminal(self: *Client) !void {
    return self.drainInbox(.terminal);
}

// Drain any client messages the Network thread pushed into our inbox
// and dispatch them via the driver callbacks. Returns
// error.ClientDisconnected if the inbox surfaced a disconnect message,
// so the worker loop can tear down the connection. Called from tick
// only — NOT from perform, because perform recurses through
// processOneMessage's redirect path.
fn drainInbox(self: *Client, mode: DrainMode) !void {
    const driver = &(self.driver orelse return);
    const inbox = driver.inbox;
    while (true) {
        const msg = switch (mode) {
            .all => inbox.pop(),
            .sync_wait => inbox.popIf(allowDuringSyncWait),
            .terminal => inbox.popIf(isTerminal),
        } orelse return;

        defer msg.deinit();

        const done = switch (msg.payload) {
            .cdp, .bidi => blk: {
                driver.onMessage(msg) catch |err| {
                    // A single malformed/failed dispatch shouldn't poison
                    // the rest of the batch — log and continue.
                    log.err(.app, "client dispatch", .{ .err = err });
                };
                break :blk false;
            },
            .ping => |ping| blk: {
                driver.onPing(ping);
                break :blk false;
            },
            .link => |link| blk: {
                driver.onLink(link);
                break :blk false;
            },
            .bidi_http => |command| blk: {
                driver.onHttp(command);
                break :blk false;
            },
            .guest_gone => |gone| blk: {
                driver.onGuestGone(gone);
                break :blk false;
            },
            .quit => blk: {
                driver.onQuit();
                break :blk true; // quit always shutsdown
            },
            .close => driver.onClose(), // close is up to the driver if it shutsdown
            .disconnect => |err| driver.onDisconnect(err), // same with disconnect
        };
        if (done) {
            self.disconnected = true;
            return error.ClientDisconnected;
        }
    }
}

// Predicate for Inbox.popIf during sync_wait drains. Always allows
// ping/close/disconnect (control frames must be observed). CDP and BiDi
// data messages are filtered: only the Fetch interception methods, and
// BiDi's network.continueRequest / continueResponse / failRequest /
// provideResponse, are safe to
// dispatch from inside a JS callback (they mutate transfer state via the
// interception gate; they don't touch page / session / V8 state). The
// check is exact on the parsed `method` field — no substring matching
// against raw JSON.
//
// Every method listed here must be safe to dispatch with
// JS on the stack — meaning it must NO reach any other code
// path that frees Page/Session/Frame/Worker state the unwinding
// eval frame above us will dereference.
fn allowDuringSyncWait(msg: *Inbox.Message) bool {
    return switch (msg.payload) {
        .ping, .close, .disconnect, .quit, .link => true,
        .cdp => |c| isFetchInterceptionMethod(c.input.method),
        .bidi => |b| isBidiInterceptionMethod(if (b.input) |input| input.method else null),
        // HTTP WebDriver has no request interception.
        .bidi_http => false,
        // detaches the guest's sessions, which JS on the stack may be using
        .guest_gone => false,
    };
}

fn isTerminal(msg: *Inbox.Message) bool {
    return switch (msg.payload) {
        .close, .disconnect, .quit => true,
        .ping, .cdp, .bidi, .link, .bidi_http, .guest_gone => false,
    };
}

fn isFetchInterceptionMethod(method: []const u8) bool {
    return std.mem.eql(u8, method, "Fetch.continueRequest") or
        std.mem.eql(u8, method, "Fetch.continueResponse") or
        std.mem.eql(u8, method, "Fetch.getResponseBody") or
        std.mem.eql(u8, method, "Fetch.failRequest") or
        std.mem.eql(u8, method, "Fetch.fulfillRequest") or
        std.mem.eql(u8, method, "Fetch.continueWithAuth");
}

// The BiDi network commands that release a blocked request.
fn isBidiInterceptionMethod(method_: ?[]const u8) bool {
    const method = method_ orelse return false;
    return std.mem.eql(u8, method, "network.continueRequest") or
        std.mem.eql(u8, method, "network.failRequest") or
        std.mem.eql(u8, method, "network.provideResponse") or
        std.mem.eql(u8, method, "network.continueResponse") or
        std.mem.eql(u8, method, "network.continueWithAuth");
}

// True for inbox messages that mean "this page/connection is going away".
// syncRequest uses this to bail out of a blocking-script wait promptly
// rather than holding the worker for the per-request timeout while a
// teardown command sits undispatched behind the sync_wait allowlist.
fn isSyncWaitInterrupt(msg: *Inbox.Message) bool {
    return switch (msg.payload) {
        .close, .disconnect, .quit => true,
        .ping, .link, .guest_gone => false,
        // a guest's is refused (CDP.guest_commands): it mustn't cut a fetch short
        .cdp => |c| isTeardownMethod(c.input.method) and c.link.guest == false,
        .bidi => |b| isBidiTeardownMethod(if (b.input) |input| input.method else null),
        // DELETE /session arrives as .quit.
        .bidi_http => |command| command == .close_window,
    };
}

// The BiDi commands that close the page: a sync wait (which a BiDi
// intercept can block) must not hold them for the whole request timeout.
fn isBidiTeardownMethod(method_: ?[]const u8) bool {
    const method = method_ orelse return false;
    return std.mem.eql(u8, method, "browsingContext.close") or
        std.mem.eql(u8, method, "session.end") or
        std.mem.eql(u8, method, "browser.close") or
        std.mem.eql(u8, method, "browser.removeUserContext");
}

fn isTeardownMethod(method: []const u8) bool {
    return std.mem.eql(u8, method, "Target.closeTarget") or
        std.mem.eql(u8, method, "Target.disposeBrowserContext") or
        std.mem.eql(u8, method, "Page.close");
}

pub fn isRedirectStatus(status: u16) bool {
    return switch (status) {
        301, 302, 303, 307, 308 => true,
        else => false,
    };
}

fn processMessages(self: *Client) !bool {
    var processed = false;
    while (try self.handles.readMessage()) |msg| {
        switch (msg.conn.transport) {
            .http => |transfer| {
                // On success, processOneMessage owns the transfer's fate: it
                // either buffered it for dispatch, parked it, or deinit'd it.
                // Only the throw path cleans up here.
                const done = self.processOneMessage(msg, transfer) catch |err| blk: {
                    log.debug(.http, "process_messages", .{ .err = err, .req = transfer });
                    if (transfer._conn) |c| {
                        self.removeConn(c);
                        transfer._conn = null;
                    }
                    // Fail through the dispatcher — error_callback must not
                    // run user code from the pump; it would bypass the
                    // blocking gate (see dispatchCompleted).
                    transfer.failAsync(err);
                    break :blk true;
                };
                if (done) {
                    processed = true;
                }
            },
            .websocket => |ws| {
                // Releases the conn now (decrementing ws_active); the JS
                // close/error events are buffered for dispatchCompleted.
                if (msg.err) |err| switch (err) {
                    error.GotNothing => ws.transportClosed(null),
                    else => ws.transportClosed(err),
                } else {
                    // Clean close - no error
                    ws.transportClosed(null);
                }

                processed = true;
            },
            .none => unreachable,
        }
    }
    return processed;
}

fn enforceCorsResponse(self: *Client, msg: http.Handles.MultiMessage, transfer: *Transfer) bool {
    CorsGate.validateIfNeeded(transfer) catch |err| {
        self.removeConn(msg.conn);
        transfer._conn = null;
        transfer.failAsync(err);
        return true;
    };
    return false;
}

fn processOneMessage(self: *Client, msg: http.Handles.MultiMessage, transfer: *Transfer) !bool {
    // Workaround for libcurl Brotli trailing-byte rejection.
    //
    // Some CDNs (e.g. CloudFront serving Brave Search) emit a Brotli stream
    // whose compressed payload has 1+ trailing bytes after the logical end.
    // The Brotli decoder reports BROTLI_DECODER_RESULT_SUCCESS, but libcurl's
    // brotli_do_write() (content_encoding.c:439) treats any unconsumed input
    // bytes as CURLE_WRITE_ERROR. All decompressed body data has already been
    // delivered to our write callback successfully.
    //
    // Browsers accept such responses (the decompressed content is valid), so
    // we match that behavior: when CURLE_WRITE_ERROR arrives but our callback
    // never errored and bytes were received, treat it as success.
    const effective_err: ?anyerror = if (msg.err) |err| blk: {
        // Our own partial abort, not a failure: fall through so the
        // response is materialized and delivered with the kept prefix.
        if (err == error.WriteError and transfer.res.partial_abort) {
            break :blk null;
        }
        if (err == error.WriteError and transfer.res.callback_error == null and transfer.res.bytes_received > 0) {
            log.debug(.http, "WriteError downgraded", .{ .url = transfer.req.url, .bytes = transfer.res.bytes_received });
            break :blk null;
        }
        break :blk err;
    } else null;

    if (transfer.state == .aborted) {
        // A streaming transfer's callback aborted it mid-deliver and a
        // nested pump saw the completion; there is nothing to deliver and
        // nobody else owns the transfer anymore.
        self.removeConn(msg.conn);
        transfer._conn = null;
        transfer.deinit();
        return true;
    }

    // A streaming response that has emitted events is committed: its header
    // (and data) already reached the consumer, so it can't be transparently
    // retried as an auth challenge — don't even offer it to CDP, parking it
    // would strand the already-queued events.
    if (!transfer.res.stream.started and (effective_err == null or effective_err.? == error.RecvError or effective_err.? == error.CouldntConnect)) {
        transfer.detectAuthChallenge(msg.conn);
    }

    // In case of auth challenge
    // TODO give a way to configure the number of auth retries.
    if (transfer._auth_challenge != null and transfer._tries < 10) {
        // The conn is released if CDP parks the transfer: keep what
        // cancelAuthChallenge will deliver. Done before notifying, so a
        // failure here never leaves CDP holding a transfer that isn't parked.
        if (try msg.conn.getResponseCode() == 0) {
            // A proxy refused the CONNECT: there is no response from the
            // origin. Like Chrome (ERR_TUNNEL_CONNECTION_FAILED), declining
            // the challenge fails the request instead of showing the proxy's
            // 407 as the origin's response.
            transfer._auth_declined_err = effective_err orelse error.CouldntConnect;
        } else {
            transfer._auth_declined_err = null;
            try transfer.materializeResponse(msg.conn, .{ .check_content_length = false });
        }

        var wait_for_interception = false;
        transfer.notify(
            .http_request_auth_required,
            &.{ .transfer = transfer, .wait_for_interception = &wait_for_interception },
        );
        if (wait_for_interception) {
            self.intercepted += 1;
            if (comptime lp.IS_DEBUG) {
                log.debug(.http, "wait for auth interception", .{ .intercepted = self.intercepted });
            }

            // Whether or not this is a blocking request, we're not going
            // to process it now. We can end the transfer, which will
            // release the easy handle back into the pool. The transfer
            // is still valid/alive (just has no handle); park it for
            // continueWithAuth.
            self.removeConn(transfer._conn.?);
            transfer._conn = null;
            transfer.state = .{ .parked = .intercept_auth };
            return false;
        }
    }

    // Handle redirects: reuse the same connection to preserve TCP state.
    // A redirect status without a Location header is not a redirect, it's a
    // final response and falls through so its body is delivered.
    // When the server closes the TLS connection without a close_notify alert,
    // BoringSSL reports RecvError. If we already received valid HTTP headers,
    // this is a normal end-of-body (the connection closure signals the end
    // of the response per HTTP/1.1 when there is no Content-Length).
    // We must check this before endTransfer, which may reset the easy handle.
    // A body framed by Content-Length or chunked encoding has its own end,
    // so a connection lost before that end is a truncated response.
    const is_conn_close_recv = blk: {
        const err = effective_err orelse break :blk false;
        if (err != error.RecvError) break :blk false;
        if (msg.conn.getResponseHeader("content-length", 0) != null) break :blk false;
        if (msg.conn.getResponseHeader("transfer-encoding", 0)) |te| {
            if (std.ascii.findIgnoreCase(te.value, "chunked") != null) break :blk false;
        }
        const hdr = msg.conn.getResponseHeader("connection", 0) orelse break :blk true;
        break :blk std.ascii.eqlIgnoreCase(hdr.value, "close");
    };

    if (effective_err == null or is_conn_close_recv) {
        const status = try msg.conn.getResponseCode();
        if (isRedirectStatus(status)) {
            if (msg.conn.getResponseHeader("location", 0)) |location| switch (transfer.req.redirect) {
                .follow => {
                    transfer.restoreInterceptHeaders();
                    // Preserve the completed 3xx response until the redirected
                    // requestWillBeSent event has been serialized. Will be
                    // reset() in makeRequest.
                    try transfer.materializeResponse(msg.conn, .{ .check_content_length = false });
                    if (self.enforceCorsResponse(msg, transfer)) return true;

                    // location.value is curl-owned and dies with the conn.
                    const owned_location = try transfer.arena.dupe(u8, location.value);

                    // The multi should keep this alive. Releasing it now makes
                    // it so we can re-enter the pipeline and keeps the code
                    // streamlined. Everything the redirect needs is
                    // materialized on the transfer.
                    self.removeConn(msg.conn);
                    transfer._conn = null;

                    if (self.interceptResponse(transfer, .{ .redirect = owned_location })) {
                        return false;
                    }

                    transfer.state = .created;
                    try self.followRedirect(transfer, owned_location);
                    return true;
                },
                // error_callback surfaces this as a TypeError.
                .@"error" => {
                    self.removeConn(msg.conn);
                    transfer._conn = null;
                    transfer.failAsync(error.RedirectNotAllowed);
                    return true;
                },
                // Don't follow; fall through to deliver the 3xx as the final
                // response, which the fetch layer turns into an opaque redirect.
                .manual => {},
            };
        }
    }

    // Transfer is done (success or error). Materialize the response into the
    // transfer's arena, release the conn, and buffer the events — user
    // callbacks run later, from dispatch(), never from here.

    if (effective_err != null and !is_conn_close_recv) {
        const err = transfer.res.callback_error orelse effective_err.?;
        // A failure the consumer caused (abort, cancel) is not a network
        // failure to offer for interception.
        const offer = http.errorReason(err) != .aborted;
        if (try transfer.deliversHeaderBeforeError(msg.conn)) {
            try transfer.materializeResponse(msg.conn, .{ .check_content_length = false });
            if (self.enforceCorsResponse(msg, transfer)) {
                return true;
            }
            self.removeConn(msg.conn);
            transfer._conn = null;
            if (offer and self.interceptResponse(transfer, .{ .failed = .{ .err = err, .header_first = true } })) {
                return false;
            }
            try transfer.bufferHeaderThenError(err);
            return true;
        }
        self.removeConn(msg.conn);
        transfer._conn = null;
        if (offer and self.interceptResponse(transfer, .{ .failed = .{ .err = err, .header_first = false } })) {
            return false;
        }
        transfer.failAsync(err);
        return true;
    }

    try transfer.materializeResponse(msg.conn, .{});
    transfer.captureEncodedDataLength(msg.conn);
    if (self.enforceCorsResponse(msg, transfer)) return true;

    // Latency is only meaningful for responses that hit the network (cache
    // and synthetic responses never reach processOneMessage).
    if (!transfer.req.internal) {
        if (msg.conn.getTotalTimeMicros()) |micros| {
            lp.metrics.http_duration_ms.observe(@intCast(@max(0, @divTrunc(micros, 1000))));
        } else |_| {}
    }

    // Release the conn before any of this response's callbacks can run —
    // they'll want it for the next resource.
    self.removeConn(msg.conn);
    transfer._conn = null;

    // A revalidation (304) is not offered directly: what it delivers is the
    // cached body
    const not_modified = transfer._cache_intent == .revalidate and transfer.res.header.?.status == 304;
    if (not_modified == false and self.interceptResponse(transfer, .final)) {
        return false;
    }

    try self.deliverResponse(transfer);
    return true;
}

// CDP Fetch response-stage interception: offer a completed transfer (its conn
// already released) to CDP. True when CDP took it: the transfer is parked
// until continueInterceptedResponse, fulfillIntercepted or abortParked.
fn interceptResponse(self: *Client, transfer: *Transfer, pause: Transfer.ResponsePause) bool {
    if (transfer.res.stream.started) {
        // A stream (EventSource) has already delivered its header and data.
        return false;
    }
    transfer._response_pause = pause;
    var wait_for_interception = false;
    transfer.notify(
        .http_response_intercept,
        &.{ .transfer = transfer, .wait_for_interception = &wait_for_interception },
    );
    if (!wait_for_interception) {
        return false;
    }
    self.intercepted += 1;
    transfer.state = .{ .parked = .intercept_response };
    return true;
}

// Follow a materialized redirect response: point the transfer at the
// redirect target and restart the whole pipeline (.redirect == .start),
// rechecking the cache/robot/ratelimit/...
fn followRedirect(self: *Client, transfer: *Transfer, location: []const u8) !void {
    try transfer.handleRedirect(location);

    if (!transfer.req.internal) {
        lp.metrics.http_redirects.incr();
    }

    try self.pipeline(transfer, .redirect);
}

// The tail of a completed, materialized response: settle the cache and buffer
// the events for dispatch. Runs straight from processOneMessage, or from
// continueInterceptedResponse once CDP releases a response-stage pause.
fn deliverResponse(self: *Client, transfer: *Transfer) !void {
    if (try self.cacheRevalidated(transfer)) {
        return;
    }
    self.cacheStore(transfer);

    transfer._content_length = transfer.getContentLength() orelse 0;
    try transfer.bufferEvents();
}

// Commit a configured conn to the multi handle. On error the conn is left
// with the caller (makeRequest's catch and WebSocket.init's errdefer
// release it).
pub fn trackConn(self: *Client, conn: *http.Connection) !void {
    // Set private pointer so readMessage can find the Connection.
    // Must be done each time since curl_easy_reset clears it when
    // connections are returned to pool.
    try conn.setPrivate(conn);
    try self.handles.add(conn);

    self.in_use.append(&conn.node);
    switch (conn.transport) {
        .http => self.http_active += 1,
        .websocket => {
            self.ws_active += 1;
            self.updateMaxHostOpen();
        },
        else => unreachable,
    }
}

pub fn removeConn(self: *Client, conn: *http.Connection) void {
    self.in_use.remove(&conn.node);
    switch (conn.transport) {
        .http => |transfer| {
            self.http_active -= 1;
            self.releaseHost(transfer);
        },
        .websocket => {
            self.ws_active -= 1;
            self.updateMaxHostOpen();
        },
        else => unreachable,
    }
    // User code never runs inside perform anymore, so this can't be a
    // mid-perform removal; a failure here is a usage bug.
    self.handles.remove(conn) catch |err| {
        lp.assert(false, "multi_remove_handle", .{ .err = err });
    };
    self.releaseConn(conn);
}

// libcurl has  single max connections per host setting, which includes HTTP
// and websocket connections. We don't want websocket connections to block /
// limit HTTP connections, we we adjust the max based on the # of websocket
// connections we have.
fn updateMaxHostOpen(self: *Client) void {
    const max = self.network.config.httpMaxHostOpen() + self.ws_active;
    self.handles.setMaxHostOpen(max) catch |err| {
        log.warn(.http, "max host open", .{ .err = err });
    };
}

fn releaseConn(self: *Client, conn: *http.Connection) void {
    self.network.releaseConnection(conn);
}

fn ensureNoActiveConnection(self: *const Client) !void {
    if (self.http_active > 0 or self.ws_active > 0) {
        return error.InflightConnection;
    }
}

pub const Request = struct {
    const StartCallback = *const fn (transfer: *Transfer) anyerror!void;
    const HeaderCallback = *const fn (transfer: *Transfer) anyerror!Transfer.HeaderResult;
    const StreamCallback = *const fn (transfer: *Transfer, data: []const u8) anyerror!void;
    const DoneCallback = *const fn (transfer: *Transfer) anyerror!void;
    const ErrorCallback = *const fn (ctx: *anyopaque, err: anyerror) void;
    pub const ShutdownCallback = *const fn (ctx: *anyopaque) void;

    pub const ResourceType = enum {
        document,
        xhr,
        script,
        fetch,
        stylesheet,
        eventsource,
        image,
        // <audio> and <video> sources
        audio,
        video,
        text_track,
        worker,
        // navigator.sendBeacon
        beacon,
        // An <a download> fetch. The owner is the frame that started it, and
        // that frame keeps its document.
        download,

        // Allowed Values: Document, Stylesheet, Image, Media, Font, Script,
        // TextTrack, XHR, Fetch, Prefetch, EventSource, WebSocket, Manifest,
        // SignedExchange, Ping, CSPViolationReport, Preflight, FedCM, Other
        // https://chromedevtools.github.io/devtools-protocol/tot/Network/#type-ResourceType
        pub fn string(self: ResourceType) []const u8 {
            return switch (self) {
                .document => "Document",
                .xhr => "XHR",
                .script => "Script",
                .fetch => "Fetch",
                .stylesheet => "Stylesheet",
                .eventsource => "EventSource",
                .image => "Image",
                .audio, .video => "Media",
                .text_track => "TextTrack",
                .worker => "Script",
                .beacon => "Ping",
                .download => "Other",
            };
        }
    };

    // Fetch request redirect mode. `.follow` keeps navigations, XHR and
    // internal requests transparently following redirects.
    const RedirectMode = enum { follow, manual, @"error" };

    // How much of a partial body we'll read rather than abort. Draining
    // costs bandwidth but keeps the connection poolable; aborting saves
    // bandwidth but forces a reconnect. 16 KiB is the rough break-even: about
    // ten segments, versus a TCP handshake plus a TLS one.
    const PARTIAL_DRAIN_MAX: usize = 16 * 1024;

    pub const CredentialsMode = enum {
        // Never send credentials, even same-origin.
        omit,
        // Send credentials only for same-origin requests.
        same_origin,
        // Always send credentials, including cross-origin.
        include,
    };

    pub const RequestMode = enum {
        cors,
        no_cors,
        same_origin,
        navigate,
    };

    method: Method,
    url: [:0]const u8,
    body: ?[]const u8 = null,
    resource_type: ResourceType,
    redirect: RedirectMode = .follow,
    referrer_policy: ?referrer.Policy = null,
    credentials_mode: CredentialsMode,
    request_mode: RequestMode,
    timeout_ms: u32 = 0,
    skip_cache: bool = false,

    // The caller wants the status, the response headers and at most this
    // many leading body bytes (0 for none), not the whole body. Unlike a
    // HEAD, the request itself is byte-for-byte a normal GET, so origins and
    // CDNs see (and answer) exactly what a real browser sends; the rest of
    // the body is discarded, and torn off the wire if it doesn't fit in
    // PARTIAL_DRAIN_MAX, which also caps the prefix. The consumer gets the
    // usual start/header/data/done sequence with the prefix as the body. CDP
    // never sees the prefix: it isn't the response body.
    partial: ?u32 = null,

    // Should only be set when they need to differ from the owner's.
    frame_id: u32 = 0,
    loader_id: u32 = 0,
    // The document frame this request belongs to. Differs from frame_id for
    // Workers.
    document_frame_id: ?u32 = null,
    // The root frame of the Page the request belongs to (a popup's or worker's
    // is its page's). Unlike frame_id, it still names the page once the frame
    // is gone, so a late event reaches it (CDP routes by it). 0 for none.
    root_frame_id: u32 = 0,
    notification: ?*Notification = null,

    // The site for SameSite checks. null = the owner's (Owner.siteForCookies).
    // Frame.navigate is the one caller with a reason to override it: the
    // initiator of a top-level navigation isn't the frame being navigated.
    cookie_origin: ?Cookie.SiteForCookies = null,

    // The Origin of the Request.
    origin: ?[]const u8,

    // The origin of the document that started a navigation. null for a
    // navigation the user started (address bar, CDP).
    initiator_origin: ?[]const u8 = null,

    // Requests that are internal to the browser and skip various layers,
    // these do not need to be deferred and do not obey robots.txt.
    internal: bool = false,

    // Whether this request should (possibly) be throttled based on the RateLimiter
    throttle: bool = false,

    // A classic script which doesn't block the parser (async, defer or
    // inserted by a script). Only used for the Priority header.
    deferred_script: bool = false,

    // Set by syncRequest. Labels the http_requests metric and raises the
    // Priority header.
    sync: bool = false,

    // When false, the caller does not guarantee that the body outlives the
    // transfer, and thus we'll need to dupe it.
    body_outlives_request: bool = false,

    // Should an error after the header arives still call the header_callback.
    // Most cases just want the error. But fetch() is considered resolved once
    // we get the header, so where the error happens (before or after headers
    // is important)
    header_before_body_error: bool = false,

    // arbitrary data that can be associated with this request
    ctx: *anyopaque = undefined,

    start_callback: ?StartCallback = null,
    header_callback: HeaderCallback = Noop.headerCallback,

    // Set to deliver the response body progressively: it fires once per
    // received batch and the body is never buffered, so takeBody is
    // unavailable. Streaming requests always bypass the cache.
    // When not set, the body is buffered and available in done_callback.
    stream_callback: ?StreamCallback = null,

    done_callback: DoneCallback = Noop.doneCallback,
    error_callback: ErrorCallback = Noop.errorCallback,

    // Fired exactly once if the transfer is torn down by its owner (frame /
    // worker teardown, a superseding navigation) before completing. It must
    // drop any stored *Transfer and must not run JS. Deliberately has no
    // default: anyone holding a *Transfer forgets this at their peril, so
    // every caller decides — pass `HttpClient.noopShutdown` to opt out,
    // knowingly.
    shutdown_callback: ShutdownCallback,

    pub fn isStreaming(req: *const Request) bool {
        return req.stream_callback != null;
    }

    // What Sec-Fetch-Site is measured against: a navigation's initiator,
    // everything else's own origin.
    fn initiatorOrigin(req: *const Request) []const u8 {
        const origin = if (req.request_mode == .navigate) req.initiator_origin else req.origin;
        return origin orelse "null";
    }

    pub fn credentialsAllowed(req: *const Request) bool {
        return switch (req.credentials_mode) {
            .omit => false,
            .include => true,
            .same_origin => blk: {
                const origin = req.origin orelse break :blk false;
                break :blk URL.isSameOrigin(req.url, origin);
            },
        };
    }
};

pub const SyncResponse = struct {
    status: u16,
    body: Body,
    status_text: http.StatusText,
    headers: []const http.Header, // only captured when copy_headers = true
    content_type: ?[]const u8, // always captured (most callers need it)
    script_cache: ?ScriptCache, // see Transfer.script_cache
    arena: ?*lp.Arena, // see SyncContext.arena
    cross_origin: bool, // snapshot of Transfer._cors_cross_origin, captured before the transfer may be freed

    pub fn deinit(self: *SyncResponse) void {
        self.body.deinit();
        if (self.arena) |arena| {
            arena.release();
        }
    }
};

// Answers the auth challenge a transfer is parked on (CDP's
// Fetch.continueWithAuth, BiDi's network.continueWithAuth). With
// credentials, the request is sent again with them, and a new challenge
// parks it again. Without, the 401 or 407 response that raised the
// challenge is delivered.
pub fn answerAuthChallenge(self: *Client, transfer: *Transfer, credentials: ?http.AuthCredentials) !void {
    const c = credentials orelse return self.cancelAuthChallenge(transfer);
    {
        // The transfer is still parked: if the credentials can't be built,
        // release it. Scoped so the errdefer doesn't cover
        // continueTransfer, which handles its own failures.
        errdefer transfer.abortAuthChallenge();
        // curl splits the pair at the first ":". A ":" in the username
        // would move it: Basic auth doesn't allow one there anyway.
        transfer.updateCredentials(try transfer.arena.allocator().printSentinel("{s}:{s}", .{ c.username, c.password }, 0));
    }
    return self.continueTransfer(transfer);
}

// Resumes a transfer parked on an auth challenge, with its new
// credentials. The auth retry goes straight back to the network — it
// already passed the request-side pipeline on its first attempt.
fn continueTransfer(self: *Client, transfer: *Transfer) !void {
    if (comptime lp.IS_DEBUG) {
        log.debug(.http, "continue transfer", .{ .intercepted = self.intercepted });
    }

    // The retry goes out with credentials the lookup/revalidation above
    // didn't know about, so the first attempt's cache intent no longer
    // applies, as with a redirect.
    transfer.dropCacheIntent();

    transfer.unpark();
    self.processTransfer(transfer) catch |err| {
        transfer.abortPipelineError(err);
        return err;
    };
}

// Drops the challenge a transfer is parked on, and delivers the 401/407
// response that raised it, materialized before the transfer was parked. A
// refused CONNECT has no such response and fails.
pub fn cancelAuthChallenge(self: *Client, transfer: *Transfer) !void {
    if (comptime lp.IS_DEBUG) {
        log.debug(.http, "cancel auth challenge", .{ .intercepted = self.intercepted });
    }

    transfer.unpark();
    transfer._auth_challenge = null;

    if (transfer._auth_declined_err) |err| {
        if (self.interceptResponse(transfer, .{ .failed = .{ .err = err, .header_first = false } })) {
            return;
        }
        return transfer.failAsync(err);
    }

    if (!transfer.req.isStreaming()) {
        if (transfer.getContentLength()) |cl| {
            if (cl > self.max_response_size) {
                return transfer.failAsync(error.ResponseTooLarge);
            }
        }
    }

    CorsGate.validateIfNeeded(transfer) catch |err| {
        return transfer.failAsync(err);
    };

    if (self.interceptResponse(transfer, .final)) {
        return;
    }

    self.deliverResponse(transfer) catch |err| {
        transfer.abortPipelineError(err);
        return err;
    };
}

// CDP Fetch.continueResponse (or continueRequest on a response-stage pause):
// release what the transfer is holding, unchanged — deliver the response,
// follow the redirect, or report the network failure.
pub fn continueInterceptedResponse(self: *Client, transfer: *Transfer) !void {
    if (comptime lp.IS_DEBUG) {
        lp.assert(self.intercepted > 0, "Client.continueInterceptedResponse", .{ .value = self.intercepted });
    }

    transfer.unpark();
    switch (transfer._response_pause) {
        .final => self.deliverResponse(transfer) catch |err| {
            transfer.abortPipelineError(err);
            return err;
        },
        .cached => transfer.bufferEvents() catch |err| {
            transfer.abortPipelineError(err);
            return err;
        },
        .redirect => |location| self.followRedirect(transfer, location) catch |err| {
            transfer.abortPipelineError(err);
            return err;
        },
        .failed => |failure| {
            if (!failure.header_first) {
                return transfer.failAsync(failure.err);
            }
            transfer.bufferHeaderThenError(failure.err) catch |err| {
                transfer.abortPipelineError(err);
                return err;
            };
        },
    }
}

// CDP Fetch.continueRequest: resume a transfer parked at the interception
// gate, re-entering the pipeline at the step after interception. The CDP
// command may have mutated req (url / method / headers / body) first.
pub fn continueIntercepted(self: *Client, transfer: *Transfer) !void {
    if (comptime lp.IS_DEBUG) {
        lp.assert(self.intercepted > 0, "Client.continueIntercepted", .{ .value = self.intercepted });
    }

    transfer.unpark();
    self.pipeline(transfer, .after_intercept) catch |err| {
        transfer.abortPipelineError(err);
        return err;
    };
}

// CDP Fetch.fulfillRequest: resolve a parked transfer with an interceptor-
// supplied response. A redirect status with a Location header is followed
// like a real network redirect; anything else is buffered for dispatch —
// the consumer's callbacks never run from the CDP command itself.
pub fn fulfillIntercepted(
    self: *Client,
    transfer: *Transfer,
    status: u16,
    headers: []const http.Header,
    body: ?[]const u8,
) !void {
    if (comptime lp.IS_DEBUG) {
        lp.assert(self.intercepted > 0, "Client.fulfillIntercepted", .{ .value = self.intercepted });
    }

    transfer.unpark();

    // Copied into the transfer arena with lowercased names, like headers
    // materialized from curl.
    const owned = transfer.dupeHeadersLower(headers) catch |err| {
        transfer.abortPipelineError(err);
        return err;
    };

    const followed = blk: {
        if (isRedirectStatus(status) == false) {
            break :blk false;
        }
        const location = findHeader(owned, "location") orelse break :blk false;
        try self.fulfillRedirect(transfer, status, owned, location);
        break :blk true;
    };

    if (followed) {
        return;
    }

    transfer.bufferFulfilled(status, owned, body) catch |err| {
        transfer.abortPipelineError(err);
        return err;
    };
}

fn fulfillRedirect(
    self: *Client,
    transfer: *Transfer,
    status: u16,
    headers: []const http.Header,
    location: []const u8,
) !void {
    self.fulfillRedirectInner(transfer, status, headers, location) catch |err| {
        transfer.abortPipelineError(err);
        return err;
    };
}

fn fulfillRedirectInner(
    self: *Client,
    transfer: *Transfer,
    status: u16,
    headers: []const http.Header,
    location: []const u8,
) !void {
    // The fulfilled response replaces the one the transfer holds, if any: the
    // redirect notifications report it. Set before applyRedirectTarget
    // changes the url and the redirect count.
    transfer.setResponseHead(status, findHeader(headers, "content-type"));
    transfer.setResponseHeaders(headers);

    // retrieve cookies from the fulfilled response's headers.
    try transfer.applySetCookies(headers);

    transfer.redirectTiming(headers);
    try transfer.applyRedirectTarget(transfer.req.url, location, status);
    // Like a redirect from the network: the next hop is reported, and can be
    // intercepted.
    try self.pipeline(transfer, .redirect);
}

// The explicit opt-out for Request.shutdown_callback, for callers that hold
// no reference to the transfer (or whose cleanup runs through other paths).
pub fn noopShutdown(_: *anyopaque) void {}

const Noop = struct {
    fn headerCallback(_: *Transfer) !Transfer.HeaderResult {
        return .proceed;
    }
    fn streamCallback(_: *Transfer, _: []const u8) !void {}
    fn doneCallback(_: *Transfer) !void {}
    fn errorCallback(_: *anyopaque, _: anyerror) void {}
};

// Debug-only stubs installed on retirement. Unlike detachInDelivery's Noop
// set (which curl legitimately drains through), nothing may ever invoke a
// callback on a retired transfer.
const Poison = struct {
    fn headerCallback(_: *Transfer) anyerror!Transfer.HeaderResult {
        @panic("callback on retired transfer");
    }
    fn streamCallback(_: *Transfer, _: []const u8) anyerror!void {
        @panic("callback on retired transfer");
    }
    fn doneCallback(_: *Transfer) anyerror!void {
        @panic("callback on retired transfer");
    }
    fn errorCallback(_: *anyopaque, _: anyerror) void {
        @panic("callback on retired transfer");
    }
    fn shutdownCallback(_: *anyopaque) void {
        @panic("callback on retired transfer");
    }
};

// An opaque-from-the-outside handle that Frame / WorkerGlobalScope embed
// to track the HTTP transfers + WebSockets they own.
pub const Owner = struct {
    transfers: std.DoublyLinkedList = .{},
    websockets: std.DoublyLinkedList = .{},

    // The global these requests are made on behalf of.
    scope: GlobalScope,

    // The owning Frame's URL slot. A pointer because it changes during
    // navigation; a worker has none, its site for cookies is its creating
    // document's. (We don't use scope beause unit tests fake this, `testOwner`)
    url: ?*const [:0]const u8,

    // The parent frame's Owner; for a worker, its creating frame's. Outlives
    // this Owner: child frames are torn down before their parent, a worker
    // before its frame. A `.document` request's owner is the frame it
    // navigates, so a parent here is what makes that load a nested frame's;
    // the adblocker tells $document from $subdocument by it.
    parent: ?*const Owner,

    // Copied onto every request made through this owner, see Request.
    frame_id: u32,
    document_frame_id: u32,
    root_frame_id: u32,
    loader_id: u32,

    // Entered around delivery, so the consumer's callbacks log as its page.
    log_page: ?*log.PageContext = null,

    // Refuse every request made through this owner. Weird, right? Currently
    // only used when `--load-resources iframe` isn't on.  Let's the iframe
    // window load, but doesn't let the iframe make requests.
    block_all: bool = false,

    fn logScope(self: *const Owner) log.PageScope {
        return log.enterPage(self.log_page);
    }

    const Blob = @import("../browser/webapi/Blob.zig");

    /// The URL of the document this owner's requests belong to.
    /// Handles `about:` case also.
    pub fn documentUrl(self: *const Owner) ?[:0]const u8 {
        var source = self;
        while (true) {
            if (source.url) |url| {
                if (!std.mem.startsWith(u8, url.*, "about:")) return url.*;
            }
            source = source.parent orelse return null;
        }
    }

    // RFC 6265bis "site for cookies"
    pub fn siteForCookies(self: *const Owner) Cookie.SiteForCookies {
        var source = self;
        while (source.parent) |parent| : (source = parent) {
            const url = source.url orelse continue;
            if (!std.mem.startsWith(u8, url.*, "about:")) break;
        }
        // Only a worker has no url, and a worker always hangs off a Frame.
        const own_url = source.url.?.*;
        const own_host = URL.getHostname(own_url);

        var owner = source;
        while (owner.parent) |parent| : (owner = parent) {
            const parent_url = parent.url orelse continue;
            const parent_host = URL.getHostname(parent_url.*);
            if (parent_host.len == 0) {
                continue;
            }
            if (Cookie.areHostsSameSite(parent_host, own_host) == false) {
                return .none;
            }
        }
        return .{ .url = own_url };
    }

    fn addTransfer(self: *Owner, t: *Transfer) void {
        self.transfers.append(&t.owner_node);
    }

    fn removeTransfer(self: *Owner, t: *Transfer) void {
        t._settle_hold.release();
        self.transfers.remove(&t.owner_node);
    }

    pub fn addWS(self: *Owner, ws: *WebSocket) void {
        self.websockets.append(&ws._owner_node);
    }

    pub fn removeWS(self: *Owner, ws: *WebSocket) void {
        self.websockets.remove(&ws._owner_node);
    }
};

pub const Transfer = struct {
    id: u32 = 0,
    arena: *lp.Arena,

    owner: ?*Owner,
    owner_node: std.DoublyLinkedList.Node = .{},

    // The transfer's lifecycle position. Source of truth for
    // "is this committed?" and "can we deinit synchronously?".
    // The conn the transfer holds (if any) is tracked separately
    // in `_conn` — orthogonal to state. See `State` below.
    state: State = .created,

    // Conn the transfer currently holds. Set when makeRequest commits
    // the conn to the multi handle; cleared by the "release ASAP" step
    // inside processOneMessage, by the auth-parking path, and by deinit.
    // Lifetime is decoupled from `state` on purpose: a single transition
    // shouldn't have to thread the conn pointer, and aborts in mid-flight
    // can let `deinit` find the conn via this field instead of carrying
    // it on every state variant.
    _conn: ?*http.Connection = null,

    req: Request,
    res: Response = .{},
    client: *Client,

    // The owner's jar, unless the request opted out of cookies.
    cookie_jar: ?*CookieJar = null,
    // The site for SameSite checks: Request.cookie_origin, else the owner's.
    cookie_origin: Cookie.SiteForCookies = .none,

    req_headers: std.ArrayList(RequestHeader) = .empty,

    start_time: u64,

    // Earliest start time (ms, boot clock) while .delayed.
    _run_at: u64 = 0,

    _notified_fail: bool = false,

    // guard to ensure only one of done/error/shutdown is ever called
    _outcome_delivered: bool = false,

    _auth_challenge: ?http.AuthChallenge = null,

    // "user:password" from Fetch.continueWithAuth. Proxy credentials must
    // never reach a server. Server ones are dropped on a cross-origin redirect
    _server_credentials: ?[:0]const u8 = null,
    _proxy_credentials: ?[:0]const u8 = null,

    // What declining _auth_challenge fails with (a refused CONNECT), instead
    // of delivering the response. Set when the challenge is offered to CDP.
    _auth_declined_err: ?anyerror = null,

    // number of times the transfer has been tried.
    // incremented by reset func.
    _tries: u8 = 0,
    _redirect_count: u8 = 0,

    // Fetch.continueRequest header overrides apply to a single network hop. We
    // need to restore (and hence capture) the original headers. CorsGate also
    // uses them for the preflight.
    _intercept_original_headers: ?[]const RequestHeader = null,

    // Fetch.continueRequest's interceptResponse override.
    _intercept_response: ?bool = null,

    // Linked into client.pending_queue while .queued and client.delayed_queue
    // while .delayed; reused to link the retired transfer into
    // client.graveyard (deinit unlinks it from those queues first, so the
    // node is always free by then).
    _node: std.DoublyLinkedList.Node = .{},

    _waiting_on: ?*Client.Host = null,
    _host: ?*Client.Host = null,

    // Buffered response ordered events awaiting dispatch.
    _events: std.ArrayList(Event) = .empty,

    // controls if _queue_node is in client.dispatch_queue (false) or
    // client.gated_queue (true)
    _gated: bool = false,

    // True while _queue_node is linked into dispatch_queue/gated_queue.
    // A streaming transfer can be queued while still .inflight (in the multi)
    _dispatch_queued: bool = false,

    _queue_node: std.DoublyLinkedList.Node = .{},

    // Mirror this transfer's lifecycle as CDP Network.* events (serve mode).
    _notify_cdp: bool = false,

    // Response came from the http cache; drives the served-from-cache
    // notification at delivery.
    _from_cache: bool = false,

    // Work started by the callback of this request are attributed to it
    _task: ?Attribution.Tag = null,

    // The hold to release for settling the load
    _settle_hold: Attribution.Hold = .{},

    // What the cache wants from this transfer's response.
    _cache_intent: CacheIntent = .none,

    // Set when the response body is the http cache entry under `key`, so a
    // script consumer can use, and store, V8's compiled code for it.
    script_cache: ?ScriptCache = null,

    // What a response-stage CDP pause (.intercept_response) is holding, and so
    // what releasing it unchanged does: deliver the response, follow the
    // redirect, or fail with the network error.
    _response_pause: ResponsePause = .final,

    // Cache key captured at lookup time (req.url before any redirect
    // rewrote it). Only meaningful while _cache_intent != .none.
    _cache_key: [:0]const u8 = "",

    // The jar's cookies for the request, read by cacheLookup: what a response
    // varying on Cookie is matched against at lookup and at store.
    _cache_cookie: ?[]const u8 = null,

    // Content length reported on the CDP responseReceived event, and the
    // resource-timing size of a partial fetch.
    _content_length: usize = 0,

    // encodedDataLength of the CDP loadingFinished event: the header and body
    // bytes received, the body still compressed.
    _encoded_data_length: usize = 0,

    // Length of the body done_callback will take. Can be different than
    // Content-Length if the content was compressed
    _body_len: usize = 0,

    _conn_id: i64 = 0,
    _conn_reused: bool = false,
    _timing: ResourceTiming = .{},

    // Set by the first deinit. A retired transfer is unlinked from
    // everything and sits on client.graveyard
    _retired: bool = false,

    _cors_cross_origin: bool = false,
    // Set once a redirect target origin differs from origin of the URL
    // that redirected to it.
    _cors_origin_tainted: bool = false,

    // Sec-Fetch-Site so far. null until the first hop is evaluated.
    _fetch_site: ?FetchSite = null,

    // Ordered matters, from closest to furthest
    const FetchSite = enum {
        @"same-origin",
        @"same-site",
        @"cross-site",
        none,

        fn forRequest(req: *const Request) FetchSite {
            const origin = req.initiatorOrigin();
            if (URL.isSameOrigin(req.url, origin)) {
                return .@"same-origin";
            }
            const same_scheme = std.mem.eql(u8, URL.getProtocol(req.url), URL.getProtocol(origin));
            if (same_scheme and Cookie.areHostsSameSite(URL.getHostname(req.url), URL.getHostname(origin))) {
                return .@"same-site";
            }
            return .@"cross-site";
        }

        fn next(self: FetchSite, req: *const Request) FetchSite {
            if (self == .none) {
                return .none;
            }
            // it can only get further, so redirect a -> b -> a doesn't appear as a -> a
            return @fromBackingInt(@max(@backingInt(self), @backingInt(forRequest(req))));
        }
    };

    // The Priority header's value. null for no header.
    fn priority(self: *const Transfer) ?[]const u8 {
        const req = &self.req;
        return switch (req.resource_type) {
            .document => "u=0, i",
            .stylesheet => "u=0",
            .script => if (req.deferred_script) null else "u=1",
            .image => "u=2, i",
            .xhr => if (req.sync) "u=0, i" else "u=1, i",
            .fetch, .eventsource => "u=1, i",
            // sync is importScripts
            .worker => if (req.sync) "u=0, i" else "u=4, i",
            .beacon => "u=4, i",
            .audio, .video, .text_track => "i",
            .download => null,
        };
    }

    // Fetch's request destination, as Sec-Fetch-Dest spells it.
    pub fn destination(self: *const Transfer) []const u8 {
        return switch (self.req.resource_type) {
            // The owner of a document request is the frame being navigated.
            .document => if (self.owner != null and self.owner.?.parent != null) "iframe" else "document",
            .xhr, .fetch, .eventsource, .beacon, .download => "empty",
            .script => "script",
            .stylesheet => "style",
            .image => "image",
            .audio => "audio",
            .video => "video",
            .text_track => "track",
            .worker => "worker",
        };
    }

    pub const State = union(enum) {
        // Pre-commit. Only valid inside the request flow (Client.request
        // or a re-entry like continueTransfer / unpark) before any commit
        // point hands the transfer to an external owner. Client.request's
        // errdefer uses `.created` to decide whether to abort.
        created,

        // On client.queue, waiting for a libcurl handle. `_node` is
        // linked into client.queue.
        queued,

        // On client.delayed_queue, waiting for its per-host navigation slot
        // (`_run_at`) before entering the pipeline. `_node` is linked into
        // client.delayed_queue.
        delayed,

        // Response events are buffered on `_events`, waiting for dispatch
        // to deliver them. `_queue_node` is linked into
        // client.dispatch_queue. No conn is held.
        buffered,

        // Conn (in `_conn`) is in the multi handle; libcurl owns the
        // lifecycle. processOneMessage will eventually fire callbacks
        // for us.
        inflight,

        // deliver() is running user callbacks (abort() also latches this
        // to defer re-entrant teardown). For a buffered transfer no conn
        // is held; a streaming transfer's conn is still in the multi and
        // the state returns to .inflight after the batch.
        delivering,

        // External owner is holding the transfer paused. The owner is
        // responsible for resuming or terminating it.
        parked: ParkedBy,

        // detachInDelivery ran; delivery callbacks are noop'd, owner link
        // is cleared, deliver() will finishDelivery when its loop exits.
        // `_conn` (if any) is what `deinit` will release.
        aborted,
    };

    pub const ParkedBy = enum {
        // CDP Fetch interception, request phase.
        intercept_request,

        // CDP auth challenge — processOneMessage stashed the transfer
        // waiting for continueWithAuth.
        intercept_auth,

        // CDP Fetch interception, response phase: processOneMessage completed
        // the transfer (headers and body are materialized, the conn is
        // released) and holds it before delivery, waiting for
        // continueResponse / continueRequest / fulfillRequest / failRequest.
        intercept_response,

        // RobotsGate holds the transfer pending a robots.txt fetch.
        robots,

        // CorsGate holds the tranfer pending a CORS preflight.
        cors,
    };

    const ResponsePause = union(enum) {
        // A final response, delivered to the consumer on continue.
        final,
        // A response served from the HTTP cache (a hit, or the stored copy a
        // 304 renewed), its body in res.buffer; delivered on continue.
        cached,
        // A redirect response; the arena-owned Location is followed on continue.
        redirect: []const u8,
        // A network failure; on continue it is reported exactly as it would
        // have been without the pause.
        failed: Failure,

        const Failure = struct {
            err: anyerror,
            // The consumer asked for the header before a body error
            // (Request.header_before_body_error) and the header arrived:
            // deliver it, then the error.
            header_first: bool,
        };
    };

    pub const HeaderResult = enum {
        /// Continue processing normally.
        proceed,
        /// Abort the Transfer,
        abort,
    };

    // Gate-facing: park the transfer for an external owner. The caller
    // must be holding the transfer in the request flow (state == .created).
    pub fn park(self: *Transfer, by: ParkedBy) void {
        lp.assert(self.state == .created, "Transfer.park", .{ .state = self.state });
        self.state = .{ .parked = by };
    }

    // Gate-facing: take the transfer out of .parked and return it to
    // the request flow (.created). A transfer parked before it went inflight
    // re-enters the pipeline from here. One parked after completion
    // (.intercept_auth, .intercept_response) holds no conn: its response is
    // already materialized, so resuming it only buffers events, which
    // scheduleDispatch accepts from .created.
    pub fn unpark(self: *Transfer) void {
        lp.assert(self.state == .parked, "Transfer.unpark", .{ .state = self.state });
        self.leaveIntercept();
        self.state = .created;
    }

    fn leaveGate(self: *Transfer) void {
        if (self.state != .parked) {
            return;
        }
        switch (self.state.parked) {
            .cors => self.client.cors.remove(self),
            .robots => self.client.robots.remove(self),
            .intercept_auth, .intercept_request, .intercept_response => {},
        }
    }

    // Decrement the interception counter iff this transfer is currently
    // parked for CDP interception.
    fn leaveIntercept(self: *Transfer) void {
        if (self.state != .parked) {
            return;
        }
        switch (self.state.parked) {
            .robots, .cors => {},
            .intercept_request, .intercept_auth, .intercept_response => {
                lp.assert(self.client.intercepted > 0, "Transfer.leaveIntercept", .{ .value = self.client.intercepted });
                self.client.intercepted -= 1;
            },
        }
    }

    // Submit a transfer created with Client.newRequest, entering the
    // request pipeline. Consumes the caller's ownership unconditionally:
    // on failure the transfer is already cleaned up (error_callback fired,
    // memory freed) — do not deinit it, and do not touch it after this.
    pub fn submit(self: *Transfer) anyerror!void {
        if (!self.req.internal) {
            lp.metrics.http_requests.incr(if (self.req.sync) .sync else .async);
        }
        // Synthetic schemes never touch the network — no robots, cache, or
        // interception. The response is materialized here and delivered by
        // the dispatcher like any other transfer.
        if (Synthetic.isSynthetic(self.req.url)) {
            Synthetic.buffer(self) catch |err| {
                // Buffer the failure too (blob-not-found is a normal
                // JS-visible TypeError). Delivered like any other error (e.g
                // asynchronously in deliver).
                self.failAsync(err);
            };
            return;
        }

        self._timing.start(self.req.url);
        self.client.pipeline(self, .start) catch |err| {
            self.abortPipelineError(err);
            return err;
        };
    }

    pub fn submitSync(self: *Transfer, opts: SyncOptions) !SyncResponse {
        const client = self.client;

        if (client.disconnected) {
            self.deinit();
            return error.ClientDisconnected;
        }

        // A parser can start another blocking script/style fetch while unwinding
        // a previous interrupted fetch. The first tickSync below would fail
        // anyway; bail before submitting and notifying CDP.
        if (client.hasPendingTeardown()) {
            self.deinit();
            return error.SyncWaitInterrupted;
        }

        // An enclosing navigation wait has already run past its deadline: don't
        // even start this fetch, the waiter must settle now.
        if (client.wait_deadline_ms) |deadline| {
            if (lp.datetime.milliTimestamp(.boot) >= deadline) {
                self.deinit();
                return error.WaitDeadlineExceeded;
            }
        }

        var sync_ctx = SyncContext{ .client = client, .body = .init(client.allocator), .options = opts };
        errdefer {
            sync_ctx.body.deinit();
            if (sync_ctx.arena) |arena| arena.release();
        }

        const req = &self.req;
        req.sync = true;
        if (opts.body_writer != null) req.stream_callback = SyncContext.streamCallback;
        req.ctx = &sync_ctx;
        req.header_callback = SyncContext.headerCallback;
        req.done_callback = SyncContext.doneCallback;
        req.error_callback = SyncContext.errorCallback;
        req.shutdown_callback = SyncContext.shutdownCallback;

        const frame_id = req.frame_id;
        client.blockOn(frame_id, self.id) catch |err| {
            self.deinit();
            return err;
        };
        defer client.releaseBlocking(frame_id);

        try self.submit();

        while (sync_ctx.completion == .in_progress) {
            client.tickSync(200) catch |err| {
                if (sync_ctx.completion == .in_progress) {
                    // tick failed for a reason unrelated to our transfer: OOM,
                    // client disconnect, or a queued teardown command (which
                    // sync_wait can't dispatch mid-parse — it would free the
                    // Page/Frame this stack holds). transfer.req.ctx points at
                    // &sync_ctx on this stack — abort to sever that reference
                    // before we return
                    self.abort(err);
                }
                return err;
            };
        }

        switch (sync_ctx.completion) {
            .in_progress => @panic("Impossible to be in progress here."),
            .done, .shutdown => return .{
                .status = sync_ctx.status,
                .status_text = sync_ctx.status_text,
                .body = sync_ctx.body,
                .headers = sync_ctx.headers.items,
                .content_type = sync_ctx.content_type,
                .script_cache = sync_ctx.script_cache,
                .arena = sync_ctx.arena,
                .cross_origin = sync_ctx.cross_origin,
            },
            .err => |e| return e,
        }
    }

    pub fn deinit(self: *Transfer) void {
        if (comptime lp.IS_DEBUG) {
            if (self._task) |task| {
                log.debug(.attribution, "request done", .{ .id = task });
            }
        }
        if (self._retired) {
            // transfer.deinit should be called once. But _retired and the graveyard
            // are a safety net born out of UAFs.
            if (comptime lp.IS_DEBUG) {
                lp.assert(false, "Transfer.deinit on retired transfer", .{ .id = self.id });
            }
            return;
        }
        self._retired = true;
        self.leaveIntercept();
        if (self._conn) |c| {
            self.client.removeConn(c);
            self._conn = null;
        }

        // Unlink from client.pending_queue if we were waiting for a handle,
        // or from client.delayed_queue if we were waiting for our slot.
        if (self.state == .queued) {
            if (self._waiting_on != null) {
                self.client.stopWaitingForHost(self);
            } else {
                self.client.pending_queue.remove(&self._node);
            }
        } else if (self.state == .delayed) {
            self.client.delayed_queue.remove(&self._node);
            self.client.delayed_count -= 1;
        }

        // Same for the dispatch queue: a queued transfer (buffered, or
        // streaming with a pending batch) killed out-of-band (owner
        // teardown, abort) must not be delivered.
        if (self._dispatch_queued) {
            if (self._gated) {
                self.client.gated_queue.remove(&self._queue_node);
            } else {
                self.client.dispatch_queue.remove(&self._queue_node);
            }
            self.client.dispatch_count -= 1;
            self._dispatch_queued = false;
        }

        self.leaveGate();

        // A pending revalidation entry owns cache resources (possibly an
        // open file). It's resolved at completion; if we die first, release.
        switch (self._cache_intent) {
            .revalidate => |stale| stale.data.deinit(self.client.allocator),
            .none, .store => {},
        }

        // Drop the id→*Transfer index entry before freeing the memory.
        // Any concurrent CDP lookup by id will now see this transfer as gone.
        _ = self.client.transfers.remove(self.id);

        if (self.owner) |o| {
            o.removeTransfer(self);
        }

        if (comptime lp.IS_DEBUG) {
            // Any callback on a corpse is a bug — fail loudly instead of
            // silently running user code from a retired transfer.
            self.req.start_callback = null;
            self.req.header_callback = Poison.headerCallback;
            // Keep isStreaming() as it was.
            if (self.req.stream_callback != null) {
                self.req.stream_callback = Poison.streamCallback;
            }
            self.req.done_callback = Poison.doneCallback;
            self.req.error_callback = Poison.errorCallback;
            self.req.shutdown_callback = Poison.shutdownCallback;
        }

        // Why not free the memory here? It _should_ be safe, but the flow is
        // complicated, and history tells us we'll get UAF. The above effectively
        // rendered the transfer dead,but it's memory alive, just incase
        // something uses it. We'll clean it up when it's likely to be safer.
        self.client.graveyard.append(&self._node);
    }

    // The consumer doesn't want this transfer. Reserved for things like
    // xhr.abort(), an AbortController, a worker.terminate(), i.e. mostly JS
    // driven (though, potentially indirectly).
    // HeaderResult.abort on the other hand is more internal, e.g. ScriptManager
    // getting a non-2xx response code.
    // cancel results in a `error.TransferCanceled` and abort results in an
    // error.Abort. Various places need to make the distinction between the two.
    pub fn cancel(self: *Transfer) void {
        self.abort(error.TransferCanceled);
    }

    fn logScope(self: *const Transfer) log.PageScope {
        const owner = self.owner orelse return log.enterPage(null);
        return owner.logScope();
    }

    fn taskScope(self: *const Transfer) ?GlobalScope.TaskScope {
        // Only set when newRequest had an owner (unit tests fake owner.scope).
        const task = self._task orelse return null;
        const owner = self.owner orelse return null;
        return owner.scope.enterTask(task);
    }

    // Fail this transfer with `err`. Fires error_callback once (latched
    // via _notified_fail), then either deinits synchronously or, if
    // deliver() is running our callbacks, detaches and lets deliver()
    // deinit when its loop exits.
    //
    // abort() or cancel() are the only entry points external callers should use
    // to end a transfer. Don't reach for kill() or requestFailed() directly —
    // they're internal helpers.
    pub fn abort(self: *Transfer, err: anyerror) void {
        if (self.state == .aborted) {
            // Already detached mid-delivery (e.g. the owner was torn down from
            // inside a callback); deliver() does the teardown.
            return;
        }

        if (self._outcome_delivered) {
            // Aborted from inside done_callback: that callback was the
            // outcome, no error_callback follows. isAborted() tells it.
            self.detachOrDeinit();
            return;
        }

        const page_scope = self.logScope();
        defer page_scope.exit();

        // the error_callback can run JS which could pump the network
        // and resolve whatever gate we're parked on. Leave it so the gate
        // doesn't resume a dying transfer.
        self.leaveGate();

        // error_callback can run JS that tears this transfer down again
        // (e.g. an XHR abort handler navigates -> abortRequests -> kill).
        // Hold the state at .delivering so the re-entrant teardown defers,
        // then do the single real teardown against the original state.
        const state = self.state;
        self.state = .delivering;
        self.requestFailed(err);
        self.state = state;
        self.detachOrDeinit();
    }

    // take whatever we have, and deliver it.
    pub fn finishEarly(self: *Transfer) bool {
        if (self.state != .inflight or self.req.isStreaming() or self._cache_intent == .revalidate) {
            return false;
        }
        const conn = self._conn orelse return false;
        const status = conn.getResponseCode() catch 0;
        if (status == 0 or (status >= 300 and status < 400)) {
            // we don't have a status code yet, or it's a 3xx. Nothing to deliver.
            return false;
        }

        self.materializeResponse(conn, .{}) catch return false;
        self.captureEncodedDataLength(conn);
        self.client.removeConn(conn);
        self._conn = null;
        self._content_length = self.res.buffer.items().len;
        self.bufferEvents() catch |err| {
            self.failAsync(err);
        };
        return true;
    }

    // We have our events, and the last event is .done
    fn isCompleteAwaitingDispatch(self: *const Transfer) bool {
        if (self.state != .buffered) {
            return false;
        }
        const events = self._events.items;
        return events.len > 0 and events[events.len - 1] == .done;
    }

    // A pipeline entry point failed. The pipeline still owns the transfer in
    // two states: .created and .inflight. In all other states, the owner
    // delivers the failure.
    pub fn abortPipelineError(self: *Transfer, err: anyerror) void {
        switch (self.state) {
            .created, .inflight => self.abort(err),
            else => {},
        }
    }

    // Abort a transfer that an external owner (CDP interception) is holding
    // in a .parked state.
    pub fn abortParked(self: *Transfer, err: anyerror) void {
        self.unpark();
        self.failAsync(err);
    }

    pub fn effectiveOrigin(transfer: *const Transfer) []const u8 {
        if (transfer._cors_origin_tainted) return "null";
        return transfer.req.origin orelse "null";
    }

    /// How this request reaches its target, which is what a cross-site
    /// request's SameSite=Lax cookies hang on (RFC 6265bis 5.5).
    ///
    /// `.document` alone isn't a top-level navigation, `Frame.navigate` makes
    /// a `.document` request for every frame it loads, and an iframe's src is
    /// a navigation that just isn't a top-level one. The owner of a
    /// `.document` request is the frame being navigated, so a parent on it
    /// means we're loading a sub-frame.
    ///
    /// No owner means no attribution, and no way to show the request is
    /// top-level: fail closed (such a request has no cookie jar either, so
    /// `getCookieString` has already returned).
    fn requestKind(self: *const Transfer) Cookie.RequestKind {
        const req = &self.req;
        if (req.resource_type != .document or self.owner == null) return .subresource;
        const owner = self.owner.?;
        if (owner.parent != null) return .subresource;

        return if (req.method.isSafe()) .navigation else .unsafe_navigation;
    }

    pub fn getCookieString(self: *Transfer, arena: Allocator) !?[:0]const u8 {
        const req = &self.req;
        if (!req.credentialsAllowed()) return null;

        const jar = self.cookie_jar orelse return null;
        var aw: std.Io.Writer.Allocating = .init(arena);
        try jar.forRequest(req.url, &aw.writer, .{
            .is_http = true,
            .origin_url = self.cookie_origin,
            .kind = self.requestKind(),
        });
        if (aw.written().len == 0) {
            return null;
        }
        try aw.writer.writeByte(0);
        const written = aw.written();
        return written.ptr[0 .. written.len - 1 :0];
    }

    // Calls `f` with each cookie getCookieString puts in the Cookie header.
    pub fn forEachCookie(
        self: *Transfer,
        ctx: anytype,
        comptime f: fn (@TypeOf(ctx), *const Cookie) anyerror!void,
    ) !void {
        const req = &self.req;
        if (!req.credentialsAllowed()) return;

        const jar = self.cookie_jar orelse return;
        try jar.forEachForRequest(req.url, .{
            .is_http = true,
            .origin_url = self.cookie_origin,
            .kind = self.requestKind(),
        }, ctx, f);
    }

    // Mirrors the transfer to whoever the owner reports to (CDP). A request
    // without attribution has nobody listening.
    fn notify(self: *Transfer, comptime event: Notification.EventType, data: Notification.ArgType(event)) void {
        const notification = self.req.notification orelse return;
        notification.dispatch(event, data);
    }

    // Owner-driven teardown: fires shutdown_callback (not error_callback)
    // and otherwise behaves like abort. Called by Client.abortOwner /
    // abortRequests when a Frame / WGS is being torn down. Any buffered,
    // undelivered events are dropped — the consumer is going away with us.
    fn kill(self: *Transfer) void {
        const page_scope = self.logScope();
        defer page_scope.exit();

        if (self._notify_cdp and !self._notified_fail) {
            self._notified_fail = true;
            self.notify(.http_request_fail, &.{
                .transfer = self,
                .err = error.Shutdown,
            });
        }
        switch (self.state) {
            .delivering => self.detachInDelivery(),
            .aborted => {}, // already detached
            else => {
                self.req.shutdown_callback(self.req.ctx);
                self.deinit();
            },
        }
    }

    // Decide whether to tear down now or defer.
    //
    // Only `.delivering` forces deferral — deliver() is running this
    // transfer's callbacks and will call `transfer.deinit` itself after
    // its loop exits; deiniting here would double-free.
    //
    // Otherwise (created / queued / inflight / parked / fully drained),
    // nothing else references this transfer and we can safely deinit
    // inline. User code never runs inside libcurl, so an abort can't
    // arrive mid-perform: removing an .inflight conn from the multi here
    // is always legal.
    fn detachOrDeinit(self: *Transfer) void {
        if (self.state == .delivering) {
            self.detachInDelivery();
        } else {
            self.deinit();
        }
    }

    // Deferred-cleanup path when deliver() owns the transfer.
    //
    // We:
    //   - transition state to `.aborted` so deliver()'s loop stops before
    //     the next event (and, for a streaming transfer whose conn is
    //     still in the multi, so a nested pump's completion path
    //     short-circuits),
    //   - noop every delivery callback so a nested pump draining the still-
    //     inflight response can't re-enter user code. shutdown_callback is
    //     kept: only kill() calls it.
    //   - unlink from owner.transfers and clear `owner` so the owning
    //     Frame/WGS can be freed while this transfer is still draining.
    //     transfer.deinit (called by deliver() on exit) sees
    //     `owner == null` and skips the list-remove that would otherwise
    //     UAF against a freed list.
    fn detachInDelivery(self: *Transfer) void {
        // `_conn` (if any) rides through .aborted untouched; deinit
        // releases it once libcurl is done.
        self.state = .aborted;
        self.req.start_callback = null;
        self.req.header_callback = Noop.headerCallback;
        if (self.req.stream_callback != null) {
            self.req.stream_callback = Noop.streamCallback;
        }
        self.req.done_callback = Noop.doneCallback;
        self.req.error_callback = Noop.errorCallback;
        if (self.owner) |o| {
            o.removeTransfer(self);
            self.owner = null;
        }
    }

    // Some type of failure, either internal or external, either explicit or
    // implicit. transfer.abort() is the external and explicit path. There are
    // various internal callers, but the most common is a callback error.
    fn requestFailed(self: *Transfer, err: anyerror) void {
        if (self._notified_fail) {
            return;
        }

        if (self.state == .aborted) {
            return;
        }
        self._notified_fail = true;

        if (!self.req.internal) {
            lp.metrics.http_error.incr(http.errorReason(err));
        }

        if (self._notify_cdp) {
            self.notify(.http_request_fail, &.{
                .transfer = self,
                .err = err,
                .blocked_reason = if (err == error.UrlBlocked) .inspector else null,
            });
        }

        if (err != error.TransferCanceled) {
            // A failed fetch gets recorded. A cancelled fetch, doesn't.
            // (aborted is already skipped above)
            self.recordResourceTiming();
        }

        self._outcome_delivered = true;

        const task_scope = self.taskScope();
        defer if (task_scope) |ts| ts.exit();
        self.req.error_callback(self.req.ctx, err);
    }

    // A consumer callback failed mid-delivery: latch the failure, notify,
    // free. Only called from deliver().
    fn failDelivery(self: *Transfer, err: anyerror) void {
        if (err != error.TransferCanceled) {
            log.debug(.http, "delivery callback", .{ .err = err, .req = self });
        }
        self.requestFailed(err);
        self.finishDelivery();
    }

    // Fail the transfer asynchronously: the error is buffered and
    // error_callback fires from the dispatcher, never from the caller's
    // stack.
    pub fn failAsync(self: *Transfer, err: anyerror) void {
        self._events.append(self.arena.allocator(), .{ .err = err }) catch {
            // Can't buffer (OOM): failing inline beats losing the error.
            return self.abort(err);
        };
        self.scheduleDispatch();
    }

    // Commit the transfer's buffered events for delivery. From here on the
    // dispatcher owns the transfer's fate; deinit unlinks it if it dies
    // out-of-band first.
    fn scheduleDispatch(self: *Transfer) void {
        if (self.state == .delivering) {
            return;
        }
        if (comptime lp.IS_DEBUG) {
            lp.assert(
                self.state == .created or self.state == .inflight,
                "Transfer.scheduleDispatch",
                .{ .state = self.state },
            );
        }
        self.state = .buffered;
        self.enqueueDispatch();
    }

    fn enqueueDispatch(self: *Transfer) void {
        if (self._dispatch_queued) {
            return;
        }
        self._dispatch_queued = true;
        self.client.dispatch_queue.append(&self._queue_node);
        self.client.dispatch_count += 1;
    }

    fn captureEncodedDataLength(self: *Transfer, conn: *const http.Connection) void {
        const header_size = conn.getHeaderSize() catch 0;
        const body_size = conn.getDownloadSize() catch 0;
        self._encoded_data_length = @intCast(header_size + body_size + self.res.partial_refused);
    }

    fn captureTiming(self: *Transfer, conn: *const http.Connection) void {
        const t = &self._timing;
        const ct = conn.getTiming() catch return;
        const base = t.hop_start + ct.queue;
        const tls = std.mem.startsWith(u8, self.req.url, "https://");

        if (self._conn_reused) {
            // Nothing was resolved or connected for this fetch
            t.dns_start = t.fetch_start;
            t.dns_end = t.fetch_start;
            t.connect_start = t.fetch_start;
            t.connect_end = t.fetch_start;
            t.secure_start = if (tls) t.fetch_start else 0;
        } else {
            t.dns_start = base;
            t.dns_end = base + ct.namelookup;
            t.connect_start = t.dns_end;
            t.connect_end = base + @max(ct.connect, ct.appconnect);
            t.secure_start = if (tls) base + ct.connect else 0;
        }
        t.request_start = base + ct.pretransfer;
        t.response_start = base + ct.starttransfer;
        // the stream's response_end will get captured in recordResourceTiming
        t.response_end = if (self.req.isStreaming()) 0 else base + ct.total;

        t.encoded_body_size = conn.getDownloadSize() catch 0;
        t.protocol = switch (conn.getHttpVersion() catch .none) {
            .v1_0 => "http/1.0",
            .v1_1 => "http/1.1",
            .v2 => "h2",
            .v3 => "h3",
            else => "",
        };
    }

    fn redirectTiming(self: *Transfer, headers: []const http.Header) void {
        const t = &self._timing;
        const now = lp.datetime.microTimestamp(.boot);
        if (t.redirect_start == 0) {
            t.redirect_start = t.start_time;
        }
        t.redirect_end = now;
        t.fetch_start = now;
        t.redirect_count +|= 1;
        if (t.timing_allow) {
            const target = self.timingTarget() orelse return;
            t.timing_allow = timingAllowPassed(target.origin, self.req.url, headers, t.tainted);
        }
    }

    // If A -> B -> A, we sent the tainted flag (on the B -> A transition) so
    // that we know how to apply the timing-allow-origin header.
    fn redirectTaint(self: *Transfer, url: []const u8) void {
        if (!URL.isSameOrigin(url, self.req.url)) {
            self._timing.cross_origin_redirect = true;
        }
        const target = self.timingTarget() orelse return;
        const origin = target.origin orelse "null";
        if (!URL.isSameOrigin(self.req.url, origin)) {
            self._timing.left_origin = true;
        }
        if (!URL.isSameOrigin(self.req.url, origin) and !URL.isSameOrigin(url, self.req.url)) {
            self._timing.tainted = true;
        }
    }

    const TimingTarget = struct {
        origin: ?[]const u8,
        performance: *Performance,
    };

    fn timingTarget(self: *const Transfer) ?TimingTarget {
        // A download isn't a resource of the document that started it.
        if (self.req.resource_type == .download) return null;
        const owner = self.owner orelse return null;
        const target: *const Owner = if (self.req.resource_type == .document)
            owner.parent orelse return null
        else
            owner;
        return .{ .performance = target.scope.performance(), .origin = target.scope.origin() };
    }

    // https://fetch.spec.whatwg.org/#concept-tao-check
    fn timingAllowPassed(document_origin: ?[]const u8, url: []const u8, headers: []const http.Header, tainted: bool) bool {
        const origin = document_origin orelse "null";
        if (!tainted and URL.isSameOrigin(url, origin)) {
            return true;
        }
        for (headers) |hdr| {
            if (std.mem.eql(u8, hdr.name, "timing-allow-origin") == false) {
                continue;
            }
            var it = std.mem.splitScalar(u8, hdr.value, ',');
            while (it.next()) |part| {
                const value = std.mem.trim(u8, part, " \t");
                if (std.mem.eql(u8, value, "*") or (!tainted and std.mem.eql(u8, value, origin))) {
                    return true;
                }
            }
        }
        return false;
    }

    // Timing gets passed to the owner
    fn recordResourceTiming(self: *Transfer) void {
        const t = &self._timing;
        if (t.recorded or t.start_time == 0 or self.req.internal) {
            return;
        }
        t.recorded = true;
        const target = self.timingTarget();
        // A document is also its own frame's navigation entry.
        const navigation: ?*Performance = blk: {
            if (self.req.resource_type != .document) break :blk null;
            const owner = self.owner orelse break :blk null;
            break :blk owner.scope.performance();
        };
        if (target == null and navigation == null) {
            return;
        }

        if (t.response_end == 0) {
            // Cache hit, interceptor-fulfilled, or failed: delivered now.
            t.response_end = lp.datetime.microTimestamp(.boot);
        }
        // Force phases that never happened to fetch_start
        inline for (.{ "dns_start", "dns_end", "connect_start", "connect_end", "request_start", "response_start" }) |phase| {
            if (@field(t, phase) == 0) {
                @field(t, phase) = t.fetch_start;
            }
        }

        var status: u16 = 0;
        var content_type: []const u8 = "";
        if (self.res.header) |*rh| {
            status = rh.status;
            content_type = rh.contentType() orelse "";
        }

        // A cached body is stored decoded; its wire size is long gone. A
        // partial fetch (images) tears the body off the wire: the
        // Content-Length, else whatever arrived before the abort, is the
        // best size we have for both.
        var decoded_body_size = t.decoded_body_size;
        var encoded_body_size = if (t.cache == .none) t.encoded_body_size else decoded_body_size;
        if (self.req.partial != null) {
            const known = if (self._content_length > 0) self._content_length else t.encoded_body_size;
            decoded_body_size = known;
            encoded_body_size = known;
        }

        var info: Performance.ResourceInfo = .{
            .name = t.url,
            .initiator = switch (self.req.resource_type) {
                // A document fetch only makes the timeline as a child frame.
                .document => "iframe",
                .xhr => "xmlhttprequest",
                .script => "script",
                .fetch => "fetch",
                .stylesheet => "link",
                .eventsource, .worker => "other",
                .image => "img",
                .audio => "audio",
                .video => "video",
                .text_track => "track",
                .beacon => "beacon",
                .download => unreachable, // timingTarget skips downloads
            },
            .protocol = t.protocol,
            .start = t.start_time,
            .redirect_start = t.redirect_start,
            .redirect_end = t.redirect_end,
            .fetch_start = t.fetch_start,
            .dns_start = t.dns_start,
            .dns_end = t.dns_end,
            .connect_start = t.connect_start,
            .connect_end = t.connect_end,
            .secure_start = t.secure_start,
            .request_start = t.request_start,
            .response_start = t.response_start,
            .response_end = t.response_end,
            .transfer_size = switch (t.cache) {
                .none => encoded_body_size + 300, // +300 is per spec
                .validated => 300,
                .local => 0,
            },
            .encoded_body_size = encoded_body_size,
            .decoded_body_size = decoded_body_size,
            .status = status,
            .content_type = content_type,
            .content_encoding = self.responseHeader("content-encoding") orelse "",
            .from_cache = t.cache != .none,
            .timing_allow = false,
            .redirect_count = t.redirect_count,
        };

        if (target) |tt| {
            info.timing_allow = self.res.header != null and t.timing_allow and timingAllowPassed(tt.origin, self.req.url, self.res.headers, t.tainted);
            // The page gets an opaque response: Timing-Allow-Origin exposes
            // the timings, not the status or headers.
            // https://fetch.spec.whatwg.org/#concept-response-tainting
            if (self.req.request_mode == .no_cors and (t.left_origin or !URL.isSameOrigin(self.req.url, tt.origin orelse "null"))) {
                info.status = 0;
                info.content_type = "";
                info.content_encoding = "";
            }
            tt.performance.addResource(info) catch |err| {
                log.err(.http, "resource timing", .{ .err = err, .req = self });
            };
        }

        if (navigation) |perf| {
            // Named after the final URL, as document.URL is. The document
            // times its own fetch, so no Timing-Allow-Origin applies.
            info.name = self.req.url;
            info.timing_allow = self.res.header != null;
            if (t.cross_origin_redirect) {
                info.redirect_start = 0;
                info.redirect_end = 0;
                info.redirect_count = 0;
            }
            perf.addNavigation(info) catch |err| {
                log.err(.http, "navigation timing", .{ .err = err, .req = self });
            };
        }
    }

    fn deliversHeaderBeforeError(self: *const Transfer, conn: *const http.Connection) !bool {
        if (self.req.header_before_body_error == false or self.res.headers_complete == false) {
            return false;
        }
        if (self.res.stream.started) {
            // The header was already delivered.
            return false;
        }
        const status = try conn.getResponseCode();
        if (isRedirectStatus(status) and self.req.redirect != .manual and conn.getResponseHeader("location", 0) != null) {
            // this isn't the final response.
            return false;
        }
        return true;
    }

    // The header made it, the body didn't. Some cases (header_before_body_error = true)
    // want the header delivered first. (By default though, we just deliver the
    // error)
    fn bufferHeaderThenError(self: *Transfer, err: anyerror) !void {
        try self._events.ensureUnusedCapacity(self.arena.allocator(), 3);
        self._events.appendAssumeCapacity(.start);
        self._events.appendAssumeCapacity(.header);
        self._events.appendAssumeCapacity(.{ .err = err });
        self.scheduleDispatch();
    }

    // Buffer the standard success event sequence. Every source (network,
    // cache, fulfill, synthetic) puts its body in res.buffer first, so a
    // done_callback can always takeBody.
    fn bufferEvents(self: *Transfer) !void {
        // Single delivery point for every successful response — network,
        // cache, and synthetic, on both the sync and async paths. Redirect
        // hops never reach here (they loop back in processOneMessage), so
        // http_status reflects the final response only. Internal requests
        // (robots.txt) are tracked by the robots_* metrics instead.
        if (self.res.stream.started) {
            try self._events.append(self.arena.allocator(), .done);
            self.scheduleDispatch();
            return;
        }

        const body = self.res.buffer.items();
        if (!self.req.internal) {
            const status = if (self.res.header) |h| h.status else 0;
            lp.metrics.http_status.incr(http.statusCategory(status));
            lp.metrics.http_response_size_bytes.observe(body.len);
        }

        self._body_len = body.len;
        try self._events.ensureUnusedCapacity(self.arena.allocator(), 4);
        self._events.appendAssumeCapacity(.start);
        self._events.appendAssumeCapacity(.header);
        if (body.len > 0 and self.req.isStreaming()) {
            // A streaming consumer whose body arrived in one piece (fulfill,
            // synthetic) gets it as a single batch.
            self.res.stream.data_queued = true;
            self._events.appendAssumeCapacity(.stream_data);
        }
        self._events.appendAssumeCapacity(.done);
        self.scheduleDispatch();
    }

    // Response header names are lowercase, so lookups use std.mem.eql.
    fn setResponseHeaders(self: *Transfer, headers: []const http.Header) void {
        if (comptime lp.IS_DEBUG) {
            for (headers) |hdr| {
                for (hdr.name) |c| {
                    std.debug.assert(std.ascii.isUpper(c) == false);
                }
            }
        }
        self.res.headers = headers;
    }

    fn setResponseHead(self: *Transfer, status: u16, content_type: ?[]const u8) void {
        self.res.header = .{
            .url = self.req.url.ptr,
            .status = status,
            .redirect_count = self._redirect_count,
        };
        if (content_type) |ct| {
            var hdr = &self.res.header.?;
            const len = @min(ct.len, http.ResponseHead.MAX_CONTENT_TYPE_LEN);
            hdr._content_type_len = len;
            @memcpy(hdr._content_type[0..len], ct[0..len]);
        }
    }

    // Applies the response's Set-Cookie headers to the jar.
    fn applySetCookies(self: *const Transfer, headers: []const http.Header) !void {
        if (self.req.credentialsAllowed() == false) {
            return;
        }
        const jar = self.cookie_jar orelse return;
        var same_site: ?bool = null;
        for (headers) |hdr| {
            if (!std.mem.eql(u8, hdr.name, "set-cookie")) {
                continue;
            }
            if (same_site == null) {
                same_site = self.requestKind() != .subresource or Cookie.areSameSite(self.cookie_origin, URL.getHostname(self.req.url));
            }
            try jar.populateFromResponseInContext(self.req.url, hdr.value, same_site.?);
        }
    }

    // Make a cache entry this transfer's response. Takes ownership of
    // `cached`: its body becomes res.buffer.
    fn setCachedResponse(self: *Transfer, cached: Cache.CachedResponse, cache_state: ResourceTiming.CacheState) void {
        const body: []u8 = switch (cached.data) {
            .buffer => |b| b,
        };
        // Empty unless a 304 carried a body.
        self.res.buffer.deinit();
        self.res.buffer = .fromOwnedSlice(self.client.allocator, body);

        self.setResponseHead(cached.status, cached.content_type);
        self.setResponseHeaders(cached.headers);
        self._from_cache = true;
        self.script_cache = .{ .key = self._cache_key, .bytes = cached.script_cache, .muted = cached.script_cache_muted };
        self._timing.cache = cache_state;
        self._content_length = body.len;
        // A revalidated entry keeps the size of the 304 that crossed the wire.
        if (cache_state == .local) {
            self._encoded_data_length = body.len;
        }
    }

    // Materialize an interceptor-supplied response (CDP fulfillRequest).
    fn dupeHeadersLower(self: *Transfer, headers: []const http.Header) ![]const http.Header {
        const allocator = self.arena.allocator();
        const owned = try allocator.alloc(http.Header, headers.len);
        for (headers, owned) |hdr, *o| {
            o.* = try hdr.normalize(allocator);
        }
        return owned;
    }

    // Our arena already owns `headers`; `body` is copied into res.buffer.
    fn bufferFulfilled(self: *Transfer, status: u16, headers: []const http.Header, body: ?[]const u8) !void {
        var content_type: ?[]const u8 = null;
        for (headers) |hdr| {
            if (std.mem.eql(u8, hdr.name, "content-type")) {
                content_type = hdr.value;
            }
        }

        // Replaces whatever body the paused response had.
        const owned_body: Body = try .dupe(self.client.allocator, body orelse "");
        self.res.buffer.deinit();
        self.res.buffer = owned_body;

        self.setResponseHead(status, content_type);
        self.setResponseHeaders(headers);
        try self.applySetCookies(headers);
        // It may replace a cached response paused at the response stage.
        self._from_cache = false;
        self.script_cache = null;
        self._content_length = owned_body.items().len;
        self._encoded_data_length = owned_body.items().len;
        try self.bufferEvents();
    }

    // Copy everything the response needs out of the conn and into the
    // transfer arena. After this, delivery never touches libcurl state —
    // the conn can be released and reused before the consumer sees a byte.
    const MaterializeResponseOpts = struct {
        check_content_length: bool = true,
    };

    fn materializeResponse(self: *Transfer, conn: *http.Connection, opts: MaterializeResponseOpts) !void {
        if (self.res.stream.started) {
            // Streaming: already materialized at the first delivered chunk.
            return;
        }

        // libcurl returns -1 if the connection wasn't used. We want to avoid
        // negative, so -1 -> 0 and everything else += 1;
        // An auth challenge materializes the response before it is offered
        // to CDP; when it isn't parked, the regular path gets here again.
        if (!self.res.materialized) {
            try self.materializeFromConn(conn);
        }

        // A partial fetch is exempt: the cap exists to bound how much body we
        // buffer, and this transfer buffers at most PARTIAL_DRAIN_MAX of it. Failing a 4 MB image
        // we were never going to read would turn the size limit into a
        // spurious `error` event on a perfectly good response. A stream's
        // batch is capped in dataCallback instead.
        if (opts.check_content_length and self.req.partial == null and !self.req.isStreaming()) {
            if (self.getContentLength()) |cl| {
                if (cl > self.client.max_response_size) {
                    return error.ResponseTooLarge;
                }
            }
        }
    }

    fn materializeFromConn(self: *Transfer, conn: *http.Connection) !void {
        // libcurl returns -1 if the connection wasn't used. We want to avoid
        // negative, so -1 -> 0 and everything else += 1;
        const conn_id = conn.getConnId() catch -1;
        self._conn_id = if (conn_id < 0) 0 else conn_id + 1;
        self._conn_reused = conn.isConnReused() catch false;
        self.captureTiming(conn);

        const arena = self.arena;

        if (self.res.header == null) {
            try self.buildResponseHeader(conn);
        }
        // buildResponseHeader stores a curl-owned url pointer; re-anchor it
        // in the arena so it survives the conn release.
        self.res.header.?.url = (try arena.dupeSentinel(u8, std.mem.span(self.res.header.?.url), 0)).ptr;

        self.setResponseHeaders(try conn.collectResponseHeaders(arena.allocator()));

        self.applySetCookies(self.res.headers) catch |err| {
            log.err(.http, "set cookie", .{ .err = err, .req = self });
            return err;
        };
        self.res.materialized = true;
    }

    fn configureConn(self: *Transfer, conn: *http.Connection) anyerror!void {
        const client = self.client;
        const req = &self.req;

        // Set callbacks and per-client settings on the pooled connection.
        try conn.setWriteCallback(Transfer.dataCallback);
        try conn.setHeaderCallback(Transfer.headerCallback);
        try conn.setFollowLocation(false);
        try conn.setProxy(client.http_proxy);
        try conn.setTlsVerify(client.tls_verify, client.use_proxy);
        try conn.setHttpVersion(client.http_version);

        try conn.setURL(req.url);
        try conn.setMethod(req.method);
        if (req.body) |b| {
            try conn.setBody(b);
        } else if (req.method == .HEAD) {
            try conn.setNoBody();
        } else {
            try conn.setGetMode();
        }

        // Build the conn's curl_slist from req_headers, fresh on every
        // attempt so redirect/auth retries pick up mutations and never
        // accumulate duplicates.
        conn.clearHeaders();
        const arena = self.arena.allocator();
        for (self.req_headers.items) |hdr| {
            try conn.addHeader(arena, hdr.name, hdr.value);
        }
        if (req.body != null and self.findRequestHeader("content-type") == null) {
            // Prevent libcurl from always setting application/x-www-form-urlencoded
            try conn.addRawHeader("Content-Type:");
        }
        if (req.body == null and (req.method == .POST or req.method == .PUT) and
            self.findRequestHeader("content-length") == null)
        {
            // https://fetch.spec.whatwg.org/#http-network-or-cache-fetch step 10
            try conn.addRawHeader("Content-Length: 0");
        }
        if (req.body != null) {
            // Browsers never send Expect: 100-continue; libcurl generates it
            // for HTTP/1.1 requests whose body exceeds 1MB
            // (EXPECT_100_THRESHOLD), which stalls the request ~1s against
            // servers/proxies that never answer the interim response. An
            // empty value ("Expect:") suppresses the generated header. Only
            // requests with a body can trigger it, and over HTTP/2 curl never
            // generates it, so the entry is inert there.
            try conn.addRawHeader("Expect:");
        }
        try conn.secretHeaders(&client.network.config.http_headers, client.use_proxy);
        try conn.commitHeaders();

        // Add cookies from cookie jar.
        if (try self.getCookieString(self.arena.allocator())) |cookies| {
            try conn.setCookies(@ptrCast(cookies.ptr));
        }

        conn.transport = .{ .http = self };

        // Per-request timeout override (e.g. XHR timeout)
        if (req.timeout_ms > 0) {
            try conn.setTimeout(req.timeout_ms);
        } else if (req.isStreaming()) {
            try conn.setTimeout(0);
        }

        if (self._proxy_credentials) |creds| {
            try conn.setProxyCredentials(creds);
        }
        if (self._server_credentials) |creds| {
            try conn.setCredentials(creds);
        }
    }

    pub fn reset(self: *Transfer) void {
        // Note: do NOT reset _auth_challenge or _redirect_count here. They
        // span retries: _auth_challenge tells updateCredentials which slot
        // the answer goes in; _redirect_count caps the total hops. The rest
        // of the response state is per-attempt.
        self._notified_fail = false;
        self._tries += 1;
        self.res.buffer.clearRetainingCapacity();
        self.res = .{
            .buffer = self.res.buffer,
            .stream = .{ .spare = self.res.stream.spare },
        };
    }

    fn buildResponseHeader(self: *Transfer, conn: *const http.Connection) !void {
        if (comptime lp.IS_DEBUG) {
            std.debug.assert(self.res.header == null);
        }

        const url = try conn.getEffectiveUrl();

        var status = try conn.getResponseCode();
        if (status == 0 and self._auth_challenge != null) {
            // A proxy that refuses the CONNECT gives us no status code
            status = try conn.getConnectCode();
        }

        self.res.header = .{
            .url = url,
            .status = status,
            .redirect_count = self._redirect_count,
        };

        if (conn.getResponseHeader("content-type", 0)) |first| {
            // last one wins
            const ct = if (first.amount < 2) first else conn.getResponseHeader("content-type", first.amount - 1) orelse first;
            var hdr = &self.res.header.?;
            const value = ct.value;
            const len = @min(value.len, http.ResponseHead.MAX_CONTENT_TYPE_LEN);
            hdr._content_type_len = len;
            @memcpy(hdr._content_type[0..len], value[0..len]);
        }
    }

    pub fn format(self: *Transfer, writer: *std.Io.Writer) !void {
        const req = self.req;
        return writer.print("{s} {s}", .{ @tagName(req.method), req.url });
    }

    // `url` must have transfer-arena lifetime: it's stored as-is, not duped.
    fn updateURL(self: *Transfer, url: [:0]const u8) !void {
        self.req.url = url;
    }

    // Reads only the materialized redirect response (res.header, res.headers),
    // never the conn, so it runs the same whether the conn was just released
    // or the transfer sat parked for a CDP response-stage interception.
    fn handleRedirect(transfer: *Transfer, location: []const u8) !void {
        const req = &transfer.req;
        const head = transfer.res.header orelse return error.MissingResponseHead;

        // Cookies were applied while materializing the redirect response.

        // A Referrer-Policy header on a redirect response applies to the
        // remaining hops.
        if (req.referrer_policy != null) {
            // referrer-policy is re-applied on every hop.
            for (transfer.res.headers) |hdr| {
                if (!std.mem.eql(u8, hdr.name, "referrer-policy")) {
                    continue;
                }
                if (referrer.parseHeader(hdr.value)) |policy| {
                    req.referrer_policy = policy;
                }
            }
        }

        // applyRedirectTarget resolves a fresh arena-owned copy of the target
        // that gets stored in transfer.req.url.
        transfer.redirectTiming(transfer.res.headers);
        try transfer.applyRedirectTarget(std.mem.span(head.url), location, head.status);
    }

    // Called above (in handleRedirect) and by a CDP fulfill request which redirects
    fn applyRedirectTarget(transfer: *Transfer, base: [:0]const u8, location: []const u8, status: u16) !void {
        const req = &transfer.req;
        const arena = transfer.arena;

        transfer._redirect_count += 1;
        transfer._intercept_response = null;
        if (transfer._redirect_count > transfer.client.network.config.httpMaxRedirects()) {
            return error.TooManyRedirects;
        }

        transfer.dropCacheIntent();

        // resolve the redirect target.
        const url: [:0]const u8 = blk: {
            if (location.len == 0) {
                // Might seem silly, but URL.resovle will return location as-is
                // if empty, and location may be memory owned by libcurl.
                break :blk "";
            }

            const resolved = try URL.resolve(arena.allocator(), base, location, .{});

            // RFC 7231 §7.1.2: if the Location value has no fragment, the redirect
            // inherits the fragment from the URI used to generate the request.
            // URL.resolve follows RFC 3986 §5.3, which drops the base fragment when
            // the relative ref has none, so we re-attach it here.
            if (URL.getHash(resolved).len == 0) {
                const original_hash = URL.getHash(transfer.req.url);
                if (original_hash.len != 0) {
                    break :blk try std.mem.joinZ(arena.allocator(), "", &.{ resolved, original_hash });
                }
            }
            break :blk resolved;
        };

        if (req.request_mode == .cors and (URL.getUsername(url).len > 0 or URL.getPassword(url).len > 0)) {
            const origin = req.origin orelse return error.RedirectWithCredentials;
            if (transfer._cors_cross_origin or !URL.isSameOrigin(base, origin) or !URL.isSameOrigin(url, origin)) {
                // Can only follow a redirect to a URL with credentials when
                // we're staying on the same origin
                return error.RedirectWithCredentials;
            }
        }

        // When the redirect target is not same-origin with the current URL,
        // the server's credentials (header or continueWithAuth) must not
        // follow the request to the new origin.
        // _auth_challenge is always cleared thanks to detectAuthChallenge.
        if (!URL.isSameOrigin(url, req.url)) {
            transfer.removeHeader("Authorization");
            transfer._server_credentials = null;
        }

        transfer.redirectTaint(url);

        if (transfer.req.request_mode == .cors and !transfer._cors_origin_tainted) {
            const already_cross_origin = if (req.origin) |o| !URL.isSameOrigin(base, o) else true;
            if (already_cross_origin and !URL.isSameOrigin(url, base)) {
                transfer._cors_origin_tainted = true;
            }
        }

        try transfer.updateURL(url);
        const rewrite_to_get = ((status == 301 or status == 302) and req.method == .POST) or
            (status == 303 and req.method != .GET and req.method != .HEAD);
        if (rewrite_to_get) {
            req.method = .GET;
            req.body = null;
            // Fetch's request-body headers must not outlive the body.
            inline for (.{ "Content-Encoding", "Content-Language", "Content-Location", "Content-Type" }) |name| {
                transfer.removeHeader(name);
            }
        }

        if (req.referrer_policy) |policy| {
            // Referer header was applied based on the original target. It
            // needs to be updated based on the redirect target. A redirect can
            // only strip it (full -> origin -> none), so we can use whatever
            // value we have now as the base
            if (transfer.findRequestHeader("referer")) |current| {
                const alloc = arena.allocator();
                if (try referrer.compute(alloc, policy, try alloc.dupeSentinel(u8, current, 0), req.url)) |value| {
                    try transfer.setHeader("Referer", value, .{});
                } else {
                    transfer.removeHeader("Referer");
                }
            }
        }
    }

    fn detectAuthChallenge(transfer: *Transfer, conn: *const http.Connection) void {
        const status = conn.getResponseCode() catch return;
        const connect_status = conn.getConnectCode() catch return;

        if (status != 401 and status != 407 and connect_status != 401 and connect_status != 407) {
            transfer._auth_challenge = null;
            return;
        }

        if (conn.getResponseHeader("WWW-Authenticate", 0)) |hdr| {
            transfer._auth_challenge = http.AuthChallenge.parse(status, .server, hdr.value) catch null;
        } else if (conn.getConnectHeader("WWW-Authenticate", 0)) |hdr| {
            transfer._auth_challenge = http.AuthChallenge.parse(connect_status, .server, hdr.value) catch null;
        } else if (conn.getResponseHeader("Proxy-Authenticate", 0)) |hdr| {
            transfer._auth_challenge = http.AuthChallenge.parse(status, .proxy, hdr.value) catch null;
        } else if (conn.getConnectHeader("Proxy-Authenticate", 0)) |hdr| {
            transfer._auth_challenge = http.AuthChallenge.parse(connect_status, .proxy, hdr.value) catch null;
        } else {
            // A 401/407 without a challenge header is a plain response, not
            // an auth challenge (e.g. a JSON API with session auth).
            transfer._auth_challenge = null;
        }

        // The realm points into the connection's headers, and the connection
        // goes back to the pool when the transfer is parked: keep a copy.
        if (transfer._auth_challenge) |*challenge| {
            if (challenge.realm) |realm| {
                challenge.realm = transfer.arena.allocator().dupe(u8, realm) catch null;
            }
        }
    }

    fn updateCredentials(self: *Transfer, userpwd: [:0]const u8) void {
        // Only an auth-stage pause takes credentials, and it always has a
        // challenge. Without one there's no telling which slot is safe, so
        // keep nothing.
        std.debug.assert(self._auth_challenge != null);
        const challenge = self._auth_challenge orelse return;
        if (challenge.source == .proxy) {
            self._proxy_credentials = userpwd;
        } else {
            self._server_credentials = userpwd;
        }
    }

    pub const RequestHeader = struct {
        name: []const u8,
        value: []const u8,
        source: HeaderSource = .user_agent,
    };

    // Who put the header on the request, ordered lowest priority first:
    // setHeader/appendHeader let a source overwrite headers from its own or
    // a lower layer, never a higher one. .fixed is hardcoded and can't be
    // changed (Sec-Ch-Ua). For CORS, only script-set headers cause a preflight.
    const HeaderSource = enum { user_agent, author, cdp, cli, fixed };

    const HeaderOpts = struct {
        source: HeaderSource = .user_agent,
    };

    fn addHeader(self: *Transfer, name: []const u8, value: []const u8, opts: HeaderOpts) !void {
        const arena = self.arena.allocator();
        try self.req_headers.append(arena, .{
            .name = try arena.dupe(u8, name),
            .value = try arena.dupe(u8, value),
            .source = opts.source,
        });
    }

    pub fn findRequestHeader(self: *const Transfer, name: []const u8) ?[]const u8 {
        for (self.req_headers.items) |hdr| {
            if (std.ascii.eqlIgnoreCase(hdr.name, name)) {
                return hdr.value;
            }
        }
        return null;
    }

    // The cache works in plain headers; req_headers carry a `source` alongside
    // them that it has no use for. The jar's cookies reach libcurl apart from
    // the request headers, so Cookie is what cacheLookup read from the jar,
    // joined to any Cookie header.
    fn cacheRequestHeaders(self: *const Transfer) ![]http.Header {
        const arena = self.arena.allocator();
        var headers: std.ArrayList(http.Header) = try .initCapacity(arena, self.req_headers.items.len + 1);
        var cookie = self._cache_cookie;
        for (self.req_headers.items) |hdr| {
            if (std.ascii.eqlIgnoreCase(hdr.name, "cookie")) {
                cookie = if (cookie) |c| try std.fmt.allocPrint(arena, "{s}; {s}", .{ c, hdr.value }) else hdr.value;
            } else {
                headers.appendAssumeCapacity(.{ .name = hdr.name, .value = hdr.value });
            }
        }
        if (cookie) |c| {
            headers.appendAssumeCapacity(.{ .name = "cookie", .value = c });
        }
        return headers.items;
    }

    fn dropCacheIntent(self: *Transfer) void {
        if (self._cache_intent == .revalidate) {
            self._cache_intent.revalidate.data.deinit(self.client.allocator);
            self.removeHeader("If-None-Match");
            self.removeHeader("If-Modified-Since");
        }
        self._cache_intent = .none;
    }

    fn removeHeader(self: *Transfer, name: []const u8) void {
        var i: usize = 0;
        while (i < self.req_headers.items.len) {
            if (std.ascii.eqlIgnoreCase(self.req_headers.items[i].name, name)) {
                _ = self.req_headers.orderedRemove(i);
                continue;
            }
            i += 1;
        }
    }

    // Removes the headers we added ourselves whose name starts with prefix.
    fn removeOwnHeaders(self: *Transfer, prefix: []const u8) void {
        var i: usize = 0;
        while (i < self.req_headers.items.len) {
            const hdr = self.req_headers.items[i];
            if (hdr.source == .user_agent and std.ascii.startsWithIgnoreCase(hdr.name, prefix)) {
                _ = self.req_headers.orderedRemove(i);
            } else {
                i += 1;
            }
        }
    }

    // Add or replace or noops the header based on the source layering priority
    pub fn setHeader(self: *Transfer, name: []const u8, value: []const u8, opts: HeaderOpts) !void {
        return self.putHeader(name, value, opts.source, .set);
    }

    // Add or append or noops the header based on the source layering priority
    pub fn appendHeader(self: *Transfer, name: []const u8, value: []const u8, opts: HeaderOpts) !void {
        return self.putHeader(name, value, opts.source, .append);
    }

    fn putHeader(self: *Transfer, name: []const u8, value: []const u8, source: HeaderSource, mode: enum { set, append }) !void {
        if (verifyHeader(name, value) == false) {
            return;
        }

        var found = false;
        var i: usize = 0;
        while (i < self.req_headers.items.len) {
            const hdr = &self.req_headers.items[i];
            if (std.ascii.eqlIgnoreCase(hdr.name, name) == false) {
                i += 1;
                continue;
            }
            if (found) {
                _ = self.req_headers.orderedRemove(i);
                continue;
            }
            found = true;

            if (@backingInt(hdr.source) > @backingInt(source)) {
                if (hdr.source == .fixed) {
                    log.debug(.http, "ignore overriding fixed header", .{ .header = hdr.name });
                }
                return;
            }
            if (mode == .append and hdr.source == source) {
                const sep = if (std.ascii.eqlIgnoreCase(name, "cookie")) "; " else ", ";
                hdr.value = try self.arena.allocator().print("{s}{s}{s}", .{ hdr.value, sep, value });
                return;
            }
            hdr.value = try self.arena.allocator().dupe(u8, value);
            hdr.source = source;
            i += 1;
        }
        if (!found) {
            try self.addHeader(name, value, .{ .source = source });
        }
    }

    // Central gate for every header entering req_headers; name-keyed
    // restrictions live here so entry points don't need their own checks.
    fn verifyHeader(name: []const u8, value: []const u8) bool {
        if (std.ascii.eqlIgnoreCase(name, "user-agent")) {
            lp.Config.validateUserAgent(value) catch |err| {
                log.debug(.http, "invalid header dropped", .{ .name = name, .err = err });
                return false;
            };
        }
        return true;
    }

    // The client's baseline headers, added to every request at creation.
    fn seedHeaders(self: *Transfer) !void {
        for (self.client.baselineHeaders()) |hdr| {
            try self.addHeader(hdr.name, hdr.value, .{ .source = hdr.source });
        }

        // --http-header extras; setHeader so a same-name header (e.g.
        // Accept-Language) overrides the baseline instead of duplicating.
        for (self.client.network.config.httpHeaders()) |hdr| {
            try self.setHeader(hdr.name, hdr.value, .{ .source = .cli });
        }
    }

    // CDP Fetch.continueRequest: the intercepting client supplies the
    // complete header set, replacing whatever the request carried.
    pub fn replaceRequestHeaders(self: *Transfer, headers: []const http.Header) !void {
        lp.assert(self._intercept_original_headers == null, "Transfer.replaceRequestHeaders", .{ .id = self.id });
        self._intercept_original_headers = try self.arena.allocator().dupe(RequestHeader, self.req_headers.items);
        self.req_headers.clearRetainingCapacity();
        try self.seedHeaders();
        for (headers) |hdr| {
            try self.setHeader(hdr.name, hdr.value, .{ .source = .cdp });
        }
    }

    // BiDi network.continueRequest with cookies and no headers: replaces the
    // one header and keeps the others with their sources, as an author header
    // is what makes a CORS preflight. Puts the request's headers back if it's
    // redirected, as replaceRequestHeaders does.
    pub fn replaceRequestHeader(self: *Transfer, name: []const u8, value: []const u8) !void {
        if (self._intercept_original_headers == null) {
            self._intercept_original_headers = try self.arena.allocator().dupe(RequestHeader, self.req_headers.items);
        }
        try self.setHeader(name, value, .{ .source = .cdp });
    }

    fn restoreInterceptHeaders(self: *Transfer) void {
        const headers = self._intercept_original_headers orelse return;
        self.req_headers.clearRetainingCapacity();
        // _intercept_original_headers.items.len MIGHT be larger than self.req_headers.items.len
        // but the capacity never shrank from when _intercept_original_headers WAS req_headers.
        self.req_headers.appendSliceAssumeCapacity(headers);
        self._intercept_original_headers = null;
    }

    // abortAuthChallenge is called when an auth challenge interception is
    // abort. We don't call self.releaseConn here b/c it has been done
    // before interception process.
    fn abortAuthChallenge(self: *Transfer) void {
        if (comptime lp.IS_DEBUG) {
            log.debug(.http, "abort auth transfer", .{ .intercepted = self.client.intercepted });
        }

        // The transfer is still .parked(.intercept_auth)
        self.abortParked(error.AbortAuthChallenge);
    }

    // The only reason we hook into this is to try to detect bad responses which
    // makes it so we can't re-use the connection. We're quick to return a
    // connection to the pool, so this is the first and last place we can check
    // this in all cases
    fn headerCallback(buffer: [*]const u8, chunk_count: usize, chunk_len: usize, data: *anyopaque) callconv(.c) usize {
        if (comptime lp.IS_DEBUG) {
            // libcurl emits 1 header line at a time
            std.debug.assert(chunk_count == 1);
        }

        const line = buffer[0..chunk_len];
        if (std.mem.startsWith(u8, line, "HTTP/")) {
            const conn: *http.Connection = @ptrCast(@alignCast(data));
            const transfer = conn.transport.http;
            transfer.res.status_text = .fromStatusLine(line);
            if (std.mem.startsWith(u8, line, "HTTP/2") or std.mem.startsWith(u8, line, "HTTP/3")) {
                transfer.client.markMultiplexed(transfer);
            }
            return chunk_len;
        }

        if (std.mem.trim(u8, line, "\r\n").len == 0) {
            // End of a header block. A 1xx is followed by another one.
            const conn: *http.Connection = @ptrCast(@alignCast(data));
            const status = conn.getResponseCode() catch return chunk_len;
            if (status >= 200) {
                conn.transport.http.res.headers_complete = true;
            }
            return chunk_len;
        }

        if (announcesBody(line) == false) {
            return chunk_len;
        }

        // If we're here, then the header line announces a body.Let's make sure
        // the rest of the header agrees that this should have a body

        const conn: *http.Connection = @ptrCast(@alignCast(data));
        const status = conn.getResponseCode() catch |err| {
            log.err(.http, "getResponseCode", .{ .err = err, .source = "header callback" });
            return chunk_len;
        };

        if ((status >= 100 and status < 200) or status == 204 or status == 304) {
            // We received a response with a body-less status code but that says
            // it has a body. This connection isn't safe to re-use.
            conn.setForbidReuse() catch |err| {
                log.err(.http, "forbid reuse", .{ .err = err, .source = "header callback" });
            };
        }

        return chunk_len;
    }

    // Whether this response header line claims the message has a body.
    fn announcesBody(line: []const u8) bool {
        if (std.ascii.startsWithIgnoreCase(line, "transfer-encoding:")) {
            return true;
        }
        const prefix = "content-length:";
        if (std.ascii.startsWithIgnoreCase(line, prefix) == false) {
            return false;
        }
        const value = std.mem.trim(u8, line[prefix.len..], " \t\r\n");
        // If we can't parse it, treat it as though it announces a body. This is
        // safer as we're using this to determine if the connection can be
        // kept-alive.
        const length = std.fmt.parseInt(u64, value, 10) catch return true;
        return length > 0;
    }

    fn dataCallback(buffer: [*]const u8, chunk_count: usize, chunk_len: usize, data: *anyopaque) callconv(.c) usize {
        // libcurl should only ever emit 1 chunk at a time
        if (comptime lp.IS_DEBUG) {
            std.debug.assert(chunk_count == 1);
        }

        const conn: *http.Connection = @ptrCast(@alignCast(data));
        var transfer = conn.transport.http;
        const res = &transfer.res;

        if (!res.first_data_received) {
            res.first_data_received = true;

            // Skip body for responses that will be retried (redirects, auth challenges).
            const status = conn.getResponseCode() catch |err| {
                log.err(.http, "getResponseCode", .{ .err = err, .source = "body callback" });
                return http.writefunc_error;
            };

            // Only skip the body when the response will actually be retried
            // as a redirect (a redirect status with a Location header). Any
            // other 3xx is a final response whose body must be kept.
            if (isRedirectStatus(status) and conn.getResponseHeader("location", 0) != null) {
                res.skip_body = true;
                return @intCast(chunk_len);
            }

            // A stream only ever buffers its undelivered batch.
            if (transfer.req.partial == null and !transfer.req.isStreaming()) {
                // Headers aren't materialized yet; read them off the conn.
                const content_length: ?usize = blk: {
                    const hdr = conn.getResponseHeader("content-length", 0) orelse break :blk null;
                    break :blk std.fmt.parseInt(usize, hdr.value, 10) catch null;
                };
                if (content_length) |cl| {
                    if (cl > transfer.client.max_response_size) {
                        res.callback_error = error.ResponseTooLarge;
                        return http.writefunc_error;
                    }
                    // Because of compression, Content-Length is the wire
                    // length, not necessarily the final length; the buffer
                    // still grows past it.
                    res.buffer.ensureTotalCapacityPrecise(cl) catch {};
                }
            }
        }

        if (res.skip_body) {
            return @intCast(chunk_len);
        }

        res.bytes_received += chunk_len;

        if (transfer.req.partial) |partial| {
            const limit = @min(partial, Request.PARTIAL_DRAIN_MAX);
            if (res.buffer.items().len < limit) {
                const count = @min(chunk_len, limit - res.buffer.items().len);
                res.buffer.append(buffer[0..count]) catch |err| {
                    res.callback_error = err;
                    return http.writefunc_error;
                };
            }
            // Plenty of images have no Content-Length to decide this up front, so
            // decide it as the body arrives.
            if (res.bytes_received <= Request.PARTIAL_DRAIN_MAX) {
                return @intCast(chunk_len);
            }

            // Returning writefunc_error is the only way to end a transfer
            // early from a write callback; processOneMessage recognises the
            // flag and treats the resulting CURLE_WRITE_ERROR as a completed
            // response with the kept prefix as its body.
            res.partial_abort = true;
            res.partial_refused = chunk_len;
            return http.writefunc_error;
        }

        const chunk = buffer[0..chunk_len];

        if (transfer.req.isStreaming()) {
            if (transfer.state == .aborted) {
                return http.writefunc_error;
            }
            // A stream's total is unbounded by design; cap the undelivered
            // batch instead — that's what actually occupies memory.
            if (res.buffer.items().len + chunk_len > transfer.client.max_response_size) {
                res.callback_error = error.ResponseTooLarge;
                return http.writefunc_error;
            }
            transfer.streamChunk(conn, chunk) catch |err| {
                res.callback_error = err;
                return http.writefunc_error;
            };
            return @intCast(chunk_len);
        }

        if (res.bytes_received > transfer.client.max_response_size) {
            res.callback_error = error.ResponseTooLarge;
            return http.writefunc_error;
        }

        res.buffer.append(chunk) catch |err| {
            res.callback_error = err;
            return http.writefunc_error;
        };

        if (transfer.state == .aborted) {
            return http.writefunc_error;
        }

        return @intCast(chunk_len);
    }

    fn streamChunk(self: *Transfer, conn: *http.Connection, chunk: []const u8) !void {
        const res = &self.res;
        if (res.stream.started == false) {
            // we haven't delivered the start/header events yet
            try self.materializeResponse(conn, .{});
            try self._events.ensureUnusedCapacity(self.arena.allocator(), 3);
            self._events.appendAssumeCapacity(.start);
            self._events.appendAssumeCapacity(.header);
            res.stream.started = true;
        }
        // append the data to whatever data we already have (but haven't delivered)
        try res.buffer.append(chunk);
        if (res.stream.data_queued == false) {
            res.stream.data_queued = true;
            try self._events.append(self.arena.allocator(), .stream_data);
        }

        switch (self.state) {
            .inflight => self.enqueueDispatch(),
            // deliver() is mid-batch on this transfer; its loop consumes
            // events appended behind its cursor.
            .delivering => {},
            else => if (comptime lp.IS_DEBUG) {
                lp.assert(false, "Transfer.scheduleStreamDispatch", .{ .state = self.state });
            },
        }
    }

    // Response-view accessors. Callbacks receive the *Transfer once the
    // response is materialized, so these are always safe from a callback;
    // header/status are null before that point.
    pub fn responseStatus(self: *const Transfer) ?u16 {
        const rh = self.res.header orelse return null;
        return rh.status;
    }

    pub fn statusText(self: *const Transfer) ?[]const u8 {
        return self.res.status_text.get();
    }

    pub fn contentType(self: *Transfer) ?[]const u8 {
        if (self.res.header) |*rh| {
            return rh.contentType();
        }
        return null;
    }

    pub fn redirectCount(self: *const Transfer) ?u32 {
        const rh = self.res.header orelse return null;
        return rh.redirect_count;
    }

    // Response headers are only available once materialized (i.e. from
    // dispatch). Before that, at pump time, read them off the conn.
    pub fn responseHeaders(self: *const Transfer) []const http.Header {
        return self.res.headers;
    }

    pub fn getContentLength(self: *const Transfer) ?usize {
        const cl = self.responseHeader("content-length") orelse return null;
        return std.fmt.parseInt(usize, cl, 10) catch null;
    }

    // Unless streaming, we've read the entire body before calling
    // header_callback. Code that needs to own the body (most callers) should
    // use the body length NOT the Content-Length (which would be the compressed
    // on-the-wire size, not the actual final length). 0 for streaming.
    pub fn bodyLen(self: *const Transfer) usize {
        return self._body_len;
    }

    // For a callback that runs JS and then wants to carry on: whether that JS
    // aborted the transfer or tore its owner down. Once done_callback has
    // started, no error_callback or shutdown_callback follows, so a
    // done_callback that sees this does its own cleanup.
    pub fn isAborted(self: *const Transfer) bool {
        return self.state == .aborted;
    }

    // For a non-streaming done_callback: the body, borrowed. Valid until the
    // callback returns (or takeBody is called).
    pub fn responseBody(self: *const Transfer) []const u8 {
        lp.assert(self.req.isStreaming() == false, "Transfer.responseBody streaming", .{});
        return self.res.buffer.items();
    }

    // For a non-streaming done_callback: the body, moved out of the
    // transfer (which is left with an empty one).
    pub fn takeBody(self: *Transfer) Body {
        lp.assert(self.req.isStreaming() == false, "Transfer.takeBody streaming", .{});
        const body = self.res.buffer;
        self.res.buffer = .init(self.client.allocator);
        return body;
    }

    // First value of a response header. `name` must be lowercase. Same
    // materialization caveat as responseHeaders.
    fn responseHeader(self: *const Transfer, name: []const u8) ?[]const u8 {
        return findHeader(self.res.headers, name);
    }

    pub fn botChallenge(self: *const Transfer) ?BotChallenge {
        const status = self.responseStatus() orelse return null;
        switch (status) {
            403 => {
                const value = self.responseHeader("cf-mitigated") orelse return null;
                if (std.ascii.eqlIgnoreCase(value, "challenge")) {
                    return .cloudflare;
                }
            },
            429 => {
                const value = self.responseHeader("x-vercel-mitigated") orelse return null;
                if (std.ascii.eqlIgnoreCase(value, "challenge")) {
                    return .vercel;
                }
            },
            202, 405 => {
                const action = self.responseHeader("x-amzn-waf-action") orelse return null;
                if (std.ascii.eqlIgnoreCase(action, "captcha") or std.ascii.eqlIgnoreCase(action, "challenge")) {
                    return .aws_waf;
                }
            },
            else => {},
        }
        return null;
    }

    // Only ever called from tick, delivers buffered events to their consumer.
    // A buffered (completed) transfer gets exactly one deliver() and dies at
    // the end of it. A streaming transfer gets one deliver() per dispatched
    // batch and stays inflight between batches, until a terminal event
    // (done / err) or an abort.
    fn deliver(transfer: *Transfer) void {
        const page_scope = transfer.logScope();
        defer page_scope.exit();

        const task_scope = transfer.taskScope();
        defer if (task_scope) |ts| ts.exit();

        // A streaming batch is delivered while the conn is still inflight;
        // that state is restored after the batch unless it turned terminal.
        const was_inflight = transfer.state == .inflight;

        // Important. If a callback tries to kill the transfer (e.g. abort()),
        // this will cause the teardown to be deferred so that it doesn't get
        // freed from under us.
        transfer.state = .delivering;

        const req = &transfer.req;
        if (transfer._from_cache) {
            transfer.notify(
                .http_request_served_from_cache,
                &.{ .transfer = transfer },
            );
        }

        // Index loop, re-reading len and items on every iteration: a
        // streaming transfer's callback can re-enter the pump (syncRequest)
        // and append more events — possibly the terminal one — to the batch
        // being delivered.
        var terminal = !was_inflight;
        var i: usize = 0;
        while (i < transfer._events.items.len) : (i += 1) {
            if (transfer.state == .aborted) {
                // the state can become aborted as events are processed, check
                // it on every iteration.
                break;
            }
            const event = transfer._events.items[i];
            switch (event) {
                .start => {
                    if (req.start_callback) |cb| {
                        cb(transfer) catch |err| {
                            return transfer.failDelivery(err);
                        };
                    }
                },
                .header => {
                    if (transfer._notify_cdp) {
                        transfer.notify(.http_response_header_done, &.{
                            .transfer = transfer,
                        });
                    }
                    const result = req.header_callback(transfer) catch |err| {
                        return transfer.failDelivery(err);
                    };
                    if (result == .abort) {
                        return transfer.failDelivery(error.Abort);
                    }
                },
                .stream_data => {
                    // Move the batch into stream.spare and deliver it from
                    // there: chunks received during the callback (re-entrant
                    // pump) append to the swapped-in buffer and queue a new
                    // .stream_data that this loop picks up, while the batch
                    // the consumer is reading stays untouched. The batch is
                    // only valid during the callback — it's cleared right
                    // after, ready to be swapped back in.
                    const res = &transfer.res;
                    res.stream.data_queued = false;
                    std.mem.swap(Body, &res.buffer, &res.stream.spare);
                    const chunk = res.stream.spare.items();
                    if (transfer._notify_cdp) {
                        transfer.notify(.http_response_data, &.{
                            .data = chunk,
                            .transfer = transfer,
                        });
                    }
                    transfer._timing.decoded_body_size += chunk.len;
                    req.stream_callback.?(transfer, chunk) catch |err| {
                        return transfer.failDelivery(err);
                    };
                    res.stream.spare.clearRetainingCapacity();
                },
                .done => {
                    terminal = true;
                    if (!req.isStreaming()) {
                        // Read before done_callback, which can takeBody.
                        const body = transfer.res.buffer.items();
                        // A partial body is a prefix, not the response body.
                        if (body.len > 0 and transfer._notify_cdp and req.partial == null) {
                            transfer.notify(.http_response_data, &.{
                                .data = body,
                                .transfer = transfer,
                            });
                        }
                        transfer._timing.decoded_body_size += body.len;
                    }
                    if (transfer._notify_cdp) {
                        transfer.notify(.http_request_done, &.{
                            .transfer = transfer,
                            .encoded_data_length = transfer._encoded_data_length,
                        });
                    }
                    // Before done_callback: a load handler can already see
                    // the entry, as in a browser.
                    transfer.recordResourceTiming();
                    transfer._outcome_delivered = true;
                    req.done_callback(transfer) catch |err| {
                        return transfer.failDelivery(err);
                    };
                },
                .err => |err| {
                    terminal = true;
                    transfer.requestFailed(err);
                    break;
                },
            }
        }

        if (transfer.state == .aborted or terminal) {
            transfer.finishDelivery();
            return;
        }

        // Mid-stream batch fully delivered; the conn is still receiving.
        transfer._events.clearRetainingCapacity();
        transfer.state = .inflight;
    }

    fn finishDelivery(self: *Transfer) void {
        if (self.state == .aborted and self._outcome_delivered == false) {
            // the transfer is aborted and hasn't had a done/error/shutdown
            // callback called yet.
            self.req.shutdown_callback(self.req.ctx);
        }
        self.deinit();
    }
};

// What a transfer collects for its PerformanceResourceTiming entry. Absolute
// boot-clock microseconds, 0 = not (yet) known. Lives on the Transfer, not
// on Response: the redirect fields span hops and reset() must not clear it.
const ResourceTiming = struct {
    // The URL as requested; the entry's name. Redirects rewrite req.url.
    url: [:0]const u8 = "",
    start_time: u64 = 0,
    redirect_start: u64 = 0,
    redirect_end: u64 = 0,
    // Start of the final hop (== start_time without a redirect).
    fetch_start: u64 = 0,
    // When the current hop's conn was handed to the multi.
    hop_start: u64 = 0,
    dns_start: u64 = 0,
    dns_end: u64 = 0,
    connect_start: u64 = 0,
    connect_end: u64 = 0,
    secure_start: u64 = 0,
    request_start: u64 = 0,
    response_start: u64 = 0,
    response_end: u64 = 0,
    // Wire bytes, from libcurl; body bytes handed to the consumer, counted
    // as they're delivered (so a cache hit or a stream is right too).
    encoded_body_size: u64 = 0,
    decoded_body_size: u64 = 0,
    protocol: []const u8 = "",
    cache: CacheState = .none,
    // Cleared by the first redirect response that fails the TAO check.
    timing_allow: bool = true,
    // Set once a redirect hops from one foreign origin to another; from then
    // on only a wildcard Timing-Allow-Origin passes, same-origin included.
    // https://fetch.spec.whatwg.org/#concept-request-tainted-origin
    tainted: bool = false,
    recorded: bool = false,
    redirect_count: u16 = 0,
    // A navigation only exposes its redirects if they all stayed on one origin.
    cross_origin_redirect: bool = false,
    // A hop before the final one was cross-origin to the document.
    left_origin: bool = false,

    const CacheState = enum { none, local, validated };

    fn start(self: *ResourceTiming, url: [:0]const u8) void {
        const now = lp.datetime.microTimestamp(.boot);
        self.url = url;
        self.start_time = now;
        self.fetch_start = now;
    }
};

// Kind of like ArrayListManaged (which is deprecated/being removed). Exists
// just as a safety net to make sure every buffer operation is done with the
// correct allocator (namely, client.allocator). There are a few allocators
// available (e.g. transfer.arena) and this encapsulates the operations so
// that we don't use the wrong one.
pub const Body = struct {
    _list: std.ArrayList(u8) = .empty,
    _allocator: Allocator,

    // Owns nothing and can't grow; for a consumer that gets its body from
    // Transfer.takeBody.
    pub const empty: Body = .{ ._allocator = .failing };

    pub fn init(allocator: Allocator) Body {
        return .{ ._allocator = allocator };
    }

    pub fn deinit(self: *Body) void {
        self._list.deinit(self._allocator);
        self._list = .empty;
    }

    pub fn len(self: *const Body) usize {
        return self._list.items.len;
    }

    pub fn capacity(self: *const Body) usize {
        return self._list.capacity;
    }

    pub fn items(self: *const Body) []const u8 {
        return self._list.items;
    }

    pub fn dupe(allocator: Allocator, bytes: []const u8) !Body {
        return .fromOwnedSlice(allocator, try allocator.dupe(u8, bytes));
    }

    fn fromOwnedSlice(allocator: Allocator, slice: []u8) Body {
        return .{ ._list = .fromOwnedSlice(slice), ._allocator = allocator };
    }

    fn append(self: *Body, data: []const u8) !void {
        try self._list.appendSlice(self._allocator, data);
    }

    fn ensureTotalCapacityPrecise(self: *Body, n: usize) !void {
        try self._list.ensureTotalCapacityPrecise(self._allocator, n);
    }

    fn clearRetainingCapacity(self: *Body) void {
        self._list.clearRetainingCapacity();
    }
};

// Response-state owned by this transfer's currently-in-flight response.
// Reset on every retry (auth retry, redirect) via Transfer.reset — only
// the cross-retry counters (_auth_challenge, _redirect_count) live on
// Transfer itself. Consumers read it through the accessors above
// (status / contentType / responseHeaders / getContentLength).
const Response = struct {
    header: ?http.ResponseHead = null,

    // From the most recent status line curl reported (a CONNECT, a 1xx or
    // an auth challenge can precede the final one).
    status_text: http.StatusText = .{},

    // Full response headers, materialized into the transfer arena at
    // completion (or set directly by cache / synthetic / fulfill). Names are
    // lowercased.
    headers: []const http.Header = &.{},

    // total bytes received in the response, including the response status
    // line, the headers, and the [encoded] body.
    bytes_received: usize = 0,

    skip_body: bool = false,
    first_data_received: bool = false,

    // The final (non-1xx) response's header block has been fully received.
    headers_complete: bool = false,

    // materializeResponse has copied the status, headers and cookies out of
    // the conn.
    materialized: bool = false,

    // Set when dataCallback deliberately killed the transfer to satisfy
    // `Request.partial`. processOneMessage uses it to tell our own abort
    // apart from a real CURLE_WRITE_ERROR and deliver the response (headers,
    // status, kept prefix) as a success.
    partial_abort: bool = false,

    // The read refused to end a partial fetch: libcurl doesn't count it.
    partial_refused: usize = 0,

    // Response body. Filled by dataCallback, consumed in processMessages.
    // See Stream.spare to see how this works in streaming mode
    buffer: Body = .empty,

    // Error captured in dataCallback to be reported in processMessages.
    callback_error: ?anyerror = null,

    // State for streaming. Unused in non-streaming
    stream: Stream = .{},

    const Stream = struct {
        // Whether we've queued the start/header events or not
        started: bool = false,

        // We only queue one .stream_data event at a time, it drains whatever
        // has accumulated since the last deliver
        data_queued: bool = false,

        // Along with the main Response.buffer, acts as a double buffer allowing
        // us to accumulate new data while in a delivery callback.
        spare: Body = .empty,
    };
};

// A single buffered response event. `done`, and `err` are terminal — nothing
// follows them.
const Event = union(enum) {
    start,
    header,
    stream_data, // the payload is carried in res.stream.data_queued
    done,
    err: anyerror,
};

// What the http cache wants from a transfer's response.
const CacheIntent = union(enum) {
    none,

    // Inspect the response at completion and store it if cacheable.
    store,

    // Conditional request in flight; on a 304 the stale entry is renewed
    // and served. Owns the entry (possibly an open file) until resolved.
    revalidate: Cache.CachedResponse,
};

pub const ScriptCache = struct {
    // any update to the cache is aimed here
    key: []const u8,

    // existing cached script bytes. When null, ScriptManagerBase will
    // potentially create it and then use `key` to update the database
    bytes: ?[]const u8,

    // The `muted` (muted errors) the bytes were compiled with. V8 ignores the
    // ScriptOrigin's muted flag when it consumes a code cache and keeps the
    // one baked into the bytes, so a classic script whose muted differs must
    // not consume them. Meaningless when bytes is null.
    muted: bool = false,
};

// Non-network URL schemes whose response is synthesized in-process rather than
// fetched, think blob data URLs.
const Synthetic = struct {
    const data_url = @import("../browser/data_url.zig");

    fn isSynthetic(url: []const u8) bool {
        return std.mem.startsWith(u8, url, "data:") or std.mem.startsWith(u8, url, "blob:");
    }

    // Materialize the synthetic response onto the transfer and buffer it for
    // dispatch — delivered exactly like any other response.
    fn buffer(transfer: *Transfer) !void {
        const arena = transfer.arena;
        const url = transfer.req.url;

        var body: Body = undefined;
        var content_type: []const u8 = "";

        if (std.mem.startsWith(u8, url, "data:")) {
            const parsed = try data_url.parse(arena.allocator(), url);
            content_type = parsed.content_type;
            body = try .dupe(transfer.client.allocator, parsed.body);
        } else {
            // Fetch: a blob: request with any other method is a network error.
            if (transfer.req.method != .GET) {
                return error.BlobMethodNotAllowed;
            }

            const owner = transfer.owner orelse return error.BlobNotFound;
            const key = url[0 .. std.mem.findScalar(u8, url, '#') orelse url.len];
            if (!Owner.Blob.urlBelongsToOrigin(key, owner.scope.origin())) {
                return error.BlobNotFound;
            }
            const blob = (owner.scope.blobUrls().get(key) orelse return error.BlobNotFound).blob;
            // blob can be removed by the time we run, dupe it.
            content_type = try arena.dupe(u8, blob._mime);
            body = try .dupe(transfer.client.allocator, blob._slice);
        }
        transfer.res.buffer.deinit();
        transfer.res.buffer = body;

        const has_content_type = content_type.len > 0;
        transfer.setResponseHead(200, if (has_content_type) content_type else null);
        if (content_type.len > 0) {
            const h = try arena.alloc(http.Header, 1);
            h[0] = .{ .name = "content-type", .value = content_type };
            transfer.setResponseHeaders(h);
        }
        transfer._content_length = body.items().len;
        transfer._encoded_data_length = body.items().len;
        try transfer.bufferEvents();
    }
};

pub const BotChallenge = enum {
    aws_waf,
    cloudflare,
    vercel,
};

const testing = @import("../testing.zig");

// Only the transfer list, the url and the parent matter to the tests using
// it: they build their transfers by hand and never go through newRequest.
fn testOwner(url: ?*const [:0]const u8, parent: ?*const Owner) Owner {
    return .{
        .scope = undefined,
        .url = url,
        .parent = parent,
        .frame_id = 0,
        .document_frame_id = 0,
        .root_frame_id = 0,
        .loader_id = 0,
    };
}
const AdBlocker = @import("adblock/AdBlocker.zig");

// The Network every test client points at: only the fields a test actually
// exercises are ever set, by initTestClient or by the test itself.
var test_network: Network = undefined;

test "HttpClient: isFetchInterceptionMethod matches the Fetch interception methods" {
    try testing.expect(isFetchInterceptionMethod("Fetch.continueRequest"));
    try testing.expect(isFetchInterceptionMethod("Fetch.continueResponse"));
    try testing.expect(isFetchInterceptionMethod("Fetch.getResponseBody"));
    try testing.expect(isFetchInterceptionMethod("Fetch.failRequest"));
    try testing.expect(isFetchInterceptionMethod("Fetch.fulfillRequest"));
    try testing.expect(isFetchInterceptionMethod("Fetch.continueWithAuth"));
}

test "HttpClient: isFetchInterceptionMethod rejects unrelated methods" {
    try testing.expect(!isFetchInterceptionMethod(""));
    try testing.expect(!isFetchInterceptionMethod("Fetch.enable"));
    try testing.expect(!isFetchInterceptionMethod("Fetch.disable"));
    try testing.expect(!isFetchInterceptionMethod("Page.navigate"));
    try testing.expect(!isFetchInterceptionMethod("Runtime.evaluate"));
    // strict-equality check: a prefix of a valid name must not match
    try testing.expect(!isFetchInterceptionMethod("Fetch.continueReq"));
    // trailing space, etc.
    try testing.expect(!isFetchInterceptionMethod("Fetch.continueRequest "));
}

test "HttpClient: allowDuringSyncWait allows ping/close/disconnect" {
    const test_arena = try testing.test_app.arena_factory.acquire("HttpClient test");
    defer test_arena.release();

    var ping_msg = Inbox.Message{
        .arena = test_arena,
        .payload = .{ .ping = .{ .link = undefined, .body = "" } },
    };
    try testing.expect(allowDuringSyncWait(&ping_msg));

    var close_msg = Inbox.Message{
        .arena = test_arena,
        .payload = .close,
    };
    try testing.expect(allowDuringSyncWait(&close_msg));

    var disconnect_msg = Inbox.Message{
        .arena = test_arena,
        .payload = .{ .disconnect = null },
    };
    try testing.expect(allowDuringSyncWait(&disconnect_msg));

    var disconnect_err_msg = Inbox.Message{
        .arena = test_arena,
        .payload = .{ .disconnect = error.PeerClosed },
    };
    try testing.expect(allowDuringSyncWait(&disconnect_err_msg));
}

test "HttpClient: allowDuringSyncWait allows only Fetch interception CDP methods" {
    const test_arena = try testing.test_app.arena_factory.acquire("HttpClient test");
    defer test_arena.release();

    var raw_buf: [16]u8 = undefined;

    inline for ([_][]const u8{
        "Fetch.continueRequest",
        "Fetch.failRequest",
        "Fetch.fulfillRequest",
        "Fetch.continueWithAuth",
    }) |method| {
        var msg = Inbox.Message{
            .arena = test_arena,
            .payload = .{ .cdp = .{
                .raw = &raw_buf,
                .input = .{ .method = method },
                .link = undefined,
            } },
        };
        try testing.expect(allowDuringSyncWait(&msg));
    }
}

test "HttpClient: allowDuringSyncWait denies non-Fetch CDP methods" {
    const test_arena = try testing.test_app.arena_factory.acquire("HttpClient test");
    defer test_arena.release();

    var raw_buf: [16]u8 = undefined;

    inline for ([_][]const u8{
        "Page.navigate",
        "Runtime.evaluate",
        "Target.createTarget",
        "Fetch.enable",
        "Fetch.disable",
        "",
    }) |method| {
        var msg = Inbox.Message{
            .arena = test_arena,
            .payload = .{ .cdp = .{
                .raw = &raw_buf,
                .input = .{ .method = method },
                .link = undefined,
            } },
        };
        try testing.expect(!allowDuringSyncWait(&msg));
    }
}

test "HttpClient: allowDuringSyncWait allows only the BiDi interception methods" {
    const test_arena = try testing.test_app.arena_factory.acquire("HttpClient test");
    defer test_arena.release();

    var raw_buf: [16]u8 = undefined;

    const cases = [_]struct { ?[]const u8, bool }{
        .{ "network.continueRequest", true },
        .{ "network.failRequest", true },
        .{ "network.provideResponse", true },
        .{ "network.continueResponse", true },
        .{ "network.continueWithAuth", true },
        .{ "network.addIntercept", false },
        .{ "script.evaluate", false },
        .{ null, false },
    };
    inline for (cases) |case| {
        var msg = Inbox.Message{
            .arena = test_arena,
            .payload = .{ .bidi = .{ .raw = &raw_buf, .input = .{ .id = 1, .method = case[0] } } },
        };
        try testing.expectEqual(case[1], allowDuringSyncWait(&msg));
    }

    // A frame that isn't valid JSON.
    var msg = Inbox.Message{
        .arena = test_arena,
        .payload = .{ .bidi = .{ .raw = &raw_buf, .input = null } },
    };
    try testing.expectEqual(false, allowDuringSyncWait(&msg));
}

test "HttpClient: isSyncWaitInterrupt matches teardown methods, close and disconnect" {
    const test_arena = try testing.test_app.arena_factory.acquire("HttpClient test");
    defer test_arena.release();

    var raw_buf: [16]u8 = undefined;
    // only its guest flag is read
    var link: std.meta.Child(@FieldType(Inbox.Message.Cdp, "link")) = undefined;

    inline for ([_][]const u8{
        "Target.closeTarget",
        "Target.disposeBrowserContext",
        "Page.close",
    }) |method| {
        var msg = Inbox.Message{
            .arena = test_arena,
            .payload = .{ .cdp = .{
                .raw = &raw_buf,
                .input = .{ .method = method },
                .link = &link,
            } },
        };
        link.guest = false;
        try testing.expect(isSyncWaitInterrupt(&msg));
        // a guest's is refused, so it doesn't interrupt
        link.guest = true;
        try testing.expect(isSyncWaitInterrupt(&msg) == false);
    }

    var close_msg = Inbox.Message{ .arena = test_arena, .payload = .close };
    try testing.expect(isSyncWaitInterrupt(&close_msg));

    var disconnect_msg = Inbox.Message{ .arena = test_arena, .payload = .{ .disconnect = null } };
    try testing.expect(isSyncWaitInterrupt(&disconnect_msg));
}

test "HttpClient: isSyncWaitInterrupt matches BiDi teardown commands" {
    const test_arena = try testing.test_app.arena_factory.acquire("HttpClient test");
    defer test_arena.release();

    var raw_buf: [16]u8 = undefined;

    const cases = [_]struct { ?[]const u8, bool }{
        .{ "browsingContext.close", true },
        .{ "session.end", true },
        .{ "browser.close", true },
        .{ "browser.removeUserContext", true },
        .{ "browsingContext.navigate", false },
        .{ "network.continueRequest", false },
        .{ "session.subscribe", false },
        .{ null, false },
    };
    inline for (cases) |case| {
        var msg = Inbox.Message{
            .arena = test_arena,
            .payload = .{ .bidi = .{ .raw = &raw_buf, .input = .{ .id = 1, .method = case[0] } } },
        };
        try testing.expectEqual(case[1], isSyncWaitInterrupt(&msg));
    }

    // A frame that isn't valid JSON.
    var invalid = Inbox.Message{
        .arena = test_arena,
        .payload = .{ .bidi = .{ .raw = &raw_buf, .input = null } },
    };
    try testing.expectEqual(false, isSyncWaitInterrupt(&invalid));

    // HTTP WebDriver: closing the window does, other commands don't.
    var close_window = Inbox.Message{ .arena = test_arena, .payload = .{ .bidi_http = .close_window } };
    try testing.expectEqual(true, isSyncWaitInterrupt(&close_window));
    var get_title = Inbox.Message{ .arena = test_arena, .payload = .{ .bidi_http = .get_title } };
    try testing.expectEqual(false, isSyncWaitInterrupt(&get_title));
}

test "HttpClient: isSyncWaitInterrupt ignores ping and non-teardown CDP methods" {
    const test_arena = try testing.test_app.arena_factory.acquire("HttpClient test");
    defer test_arena.release();

    var ping_msg = Inbox.Message{ .arena = test_arena, .payload = .{ .ping = .{ .link = undefined, .body = "" } } };
    try testing.expect(!isSyncWaitInterrupt(&ping_msg));

    var raw_buf: [16]u8 = undefined;
    inline for ([_][]const u8{
        "Page.navigate",
        "Runtime.evaluate",
        "Target.createTarget",
        "Fetch.continueRequest",
        "",
    }) |method| {
        var msg = Inbox.Message{
            .arena = test_arena,
            .payload = .{ .cdp = .{
                .raw = &raw_buf,
                .input = .{ .method = method },
                .link = undefined,
            } },
        };
        try testing.expect(!isSyncWaitInterrupt(&msg));
    }
}

fn initTestClient(client: *Client, factory: *ArenaFactory) void {
    client.* = undefined;
    client.allocator = testing.allocator;
    client.arena_factory = factory;
    client.transfers = .empty;
    client.blocking_requests = .empty;
    client.pending_queue = .{};
    client.hosts = .empty;
    client.host_waiting_count = 0;
    client.delayed_queue = .{};
    client.delayed_count = 0;
    client.dispatch_queue = .{};
    client.gated_queue = .{};
    client.ws_dispatch_queue = .{};
    client.ws_dispatch_count = 0;
    client.graveyard = .{};
    client.dispatch_count = 0;
    client.intercepted = 0;
    client.http_active = 0;
    client.ws_active = 0;
    client.cache = &Cache.noop;
    client.serve_mode = false;
    client.obey_robots = false;
    client.http_version = .auto;
    client.robots = .{
        .network = undefined,
        .single_flight = .init(testing.allocator),
    };
    client.url_blocklist = null;
    client.accept_language_override = null;
    client.test_fail_submit = null;
    // isUrlBlocked reaches through here for the adblocker; tests that want
    // one assign it to `client.network` after this returns.
    test_network.adblocker = null;
    client.network = &test_network;
}

test "HttpClient: setBlockedUrls owns, replaces, and clears patterns" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    var client: Client = undefined;
    initTestClient(&client, &factory);
    defer client.clearUrlBlocklist();

    var first = [_]u8{ '*', 'f', 'i', 'r', 's', 't', '*' };
    try client.setBlockedUrls(&.{&first});
    @memset(&first, 'x');

    try testing.expect(client.url_blocklist.?.isBlocked("https://example.test/first.js"));
    try client.setBlockedUrls(&.{"*second*"});
    try testing.expect(!client.url_blocklist.?.isBlocked("https://example.test/first.js"));
    try testing.expect(client.url_blocklist.?.isBlocked("https://example.test/second.js"));

    try client.setBlockedUrls(&.{});
    try testing.expectEqual(null, client.url_blocklist);
}

test "HttpClient: setAcceptLanguageOverride owns, replaces, and clears" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    var client: Client = undefined;
    initTestClient(&client, &factory);
    defer client.clearAcceptLanguageOverride();

    var first = "de-DE,de;q=0.9".*;
    try client.setAcceptLanguageOverride(&first);
    @memset(&first, 'x');
    try std.testing.expectEqualStrings("de-DE,de;q=0.9", client.getAcceptLanguage());
    try testing.expectEqual(2, client.getLanguages().len);

    try client.setAcceptLanguageOverride("fr-FR");
    try std.testing.expectEqualStrings("fr-FR", client.getLanguages()[0]);

    client.clearAcceptLanguageOverride();
    try testing.expectEqual(null, client.accept_language_override);
}

const TestRequest = struct {
    url: [:0]const u8,
    document: [:0]const u8 = "",
    /// The page embedding `document`, when the test wants a deeper chain.
    parent_document: [:0]const u8 = "",
    resource_type: Request.ResourceType = .document,
    internal: bool = false,
};

fn testIsUrlBlocked(client: *const Client, opts: TestRequest) bool {
    // The owner chain a real request carries: [0] the embedding page,
    // [1] the request's document, [2] the frame being navigated — whose url
    // slot already holds the target, so its context is its parent's.
    var chain: [3]Owner = undefined;
    chain[0] = testOwner(
        if (opts.parent_document.len == 0) null else &opts.parent_document,
        null,
    );
    chain[1] = testOwner(
        if (opts.document.len == 0) null else &opts.document,
        if (opts.parent_document.len == 0) null else &chain[0],
    );
    chain[2] = testOwner(&opts.url, if (opts.document.len == 0) null else &chain[1]);

    var transfer: Transfer = .{
        .arena = undefined,
        .owner = if (opts.resource_type == .document)
            &chain[2]
        else if (opts.document.len == 0)
            null
        else
            &chain[1],
        .req = .{
            .method = .GET,
            .url = opts.url,
            .origin = null,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = opts.resource_type,
            .internal = opts.internal,
            .shutdown_callback = noopShutdown,
        },
        .client = undefined,
        .start_time = 0,
    };
    return client.isUrlBlocked(&transfer);
}

test "HttpClient: adblock verdicts apply per request" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    var client: Client = undefined;
    initTestClient(&client, &factory);

    var blocker: AdBlocker = try .init(testing.allocator, testing.test_app.regex_context);
    defer blocker.deinit();
    var list: std.Io.Reader = .fixed(
        \\||ads.example.com^
        \\@@||good.ads.example.com^
        \\||typed.example.com^$script
        \\||partied.example.com^$third-party
        \\||framed.example.com^$subdocument
        \\/\/[a-z]{4}\.js$/$match-case,script
    );
    try blocker.parse(&list);
    try blocker.build();
    client.network.adblocker = blocker;
    defer client.network.adblocker = null;

    // A regex filter reads the URL as requested: case kept, fragment gone.
    try testing.expect(testIsUrlBlocked(&client, .{
        .url = "https://cdn.example.com/abcd.js",
        .resource_type = .script,
    }));
    try testing.expect(testIsUrlBlocked(&client, .{
        .url = "https://cdn.example.com/abcd.js#v2",
        .resource_type = .script,
    }));
    try testing.expect(!testIsUrlBlocked(&client, .{
        .url = "https://cdn.example.com/ABCD.js",
        .resource_type = .script,
    }));

    try testing.expect(testIsUrlBlocked(&client, .{ .url = "https://ads.example.com/pixel.gif" }));
    // Hostnames are matched case-insensitively and without the port.
    try testing.expect(testIsUrlBlocked(&client, .{ .url = "https://SUB.ADS.EXAMPLE.COM:8443/x" }));
    try testing.expect(!testIsUrlBlocked(&client, .{ .url = "https://good.ads.example.com/app.js" }));
    try testing.expect(!testIsUrlBlocked(&client, .{ .url = "https://example.com/" }));
    // Internal transfers (robots.txt, ...) are never adblocked.
    try testing.expect(!testIsUrlBlocked(&client, .{ .url = "https://ads.example.com/", .internal = true }));

    // The request's own type decides, not just its hostname.
    try testing.expect(testIsUrlBlocked(&client, .{
        .url = "https://typed.example.com/a.js",
        .resource_type = .script,
    }));
    try testing.expect(!testIsUrlBlocked(&client, .{
        .url = "https://typed.example.com/a.json",
        .resource_type = .xhr,
    }));

    // A `.document` request is $subdocument only inside a nested frame,
    // which its owner chain tells: the navigated frame has a parent.
    try testing.expect(testIsUrlBlocked(&client, .{
        .url = "https://framed.example.com/",
        .document = "https://news.com/",
    }));
    try testing.expect(!testIsUrlBlocked(&client, .{ .url = "https://framed.example.com/" }));

    // The document URL decides the party; without one the request is first
    // party to itself.
    try testing.expect(testIsUrlBlocked(&client, .{
        .url = "https://partied.example.com/x.js",
        .document = "https://news.com/",
        .resource_type = .script,
    }));
    try testing.expect(!testIsUrlBlocked(&client, .{
        .url = "https://partied.example.com/x.js",
        .document = "https://www.partied.example.com/",
        .resource_type = .script,
    }));

    // A top-level navigation is its own context: the page it was clicked on
    // is not in its owner chain (it only travels as cookie_origin, which the
    // adblocker never reads), so nothing makes it third-party...
    try testing.expect(!testIsUrlBlocked(&client, .{ .url = "https://partied.example.com/" }));
    // ...but a subframe loading the same URL keeps its document's context.
    try testing.expect(testIsUrlBlocked(&client, .{
        .url = "https://partied.example.com/",
        .document = "https://news.com/",
    }));

    // The context is the issuing frame's document even under a cross-site
    // ancestor (the canonical ad iframe) — site-for-cookies semantics would
    // collapse this chain to nothing and lose the party.
    try testing.expect(testIsUrlBlocked(&client, .{
        .url = "https://partied.example.com/x.js",
        .document = "https://adprovider.com/frame.html",
        .parent_document = "https://news.com/",
        .resource_type = .script,
    }));

    // A document hostname DNS could not carry is nothing a filter list has
    // an opinion about: the request is let through, not matched sourceless.
    try testing.expect(testIsUrlBlocked(&client, .{
        .url = "https://ads.example.com/pixel.gif",
        .document = "https://news.com/",
        .resource_type = .image,
    }));
    try testing.expect(!testIsUrlBlocked(&client, .{
        .url = "https://ads.example.com/pixel.gif",
        .document = "https://" ++ repeat("a", 254) ++ ".com/",
        .resource_type = .image,
    }));
    // Same for a URL too long to normalize (uppercase forces the copy).
    try testing.expect(!testIsUrlBlocked(&client, .{
        .url = "https://ads.example.com/" ++ repeat("A", 8 * 1024),
        .document = "https://news.com/",
        .resource_type = .image,
    }));
}

test "HttpClient: URL blocking exempts internal transfers" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    var client: Client = undefined;
    initTestClient(&client, &factory);
    defer client.clearUrlBlocklist();

    try client.setBlockedUrls(&.{"*example.test*"});
    try testing.expect(testIsUrlBlocked(&client, .{ .url = "https://example.test/script.js" }));
    try testing.expect(!testIsUrlBlocked(&client, .{
        .url = "https://example.test/robots.txt",
        .internal = true,
    }));
}

fn testTransfer(arena: *lp.Arena) Transfer {
    return .{
        .arena = arena,
        .owner = null,
        .req = .{
            .method = .GET,
            .url = "http://example.com/",
            .origin = null,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = .document,
            .shutdown_callback = noopShutdown,
        },
        .client = undefined,
        .id = 1,
        .start_time = 0,
    };
}

test "HttpClient: Transfer.setHeader replaces by case-insensitive name" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    const arena = try factory.acquire("test");
    defer arena.release();

    var transfer = testTransfer(arena);

    try transfer.setHeader("User-Agent", "Lightpanda/1.0", .{});
    try transfer.setHeader("X-Twice", "a", .{});

    // force a duplicated value manually
    try transfer.req_headers.append(transfer.arena.allocator(), .{
        .name = "x-twice",
        .value = "b",
        .source = .user_agent,
    });

    // replaces in place, collapsing duplicates
    try transfer.setHeader("user-agent", "Custom/1.0", .{});
    try transfer.setHeader("X-TWICE", "c", .{ .source = .author });
    // no match: appends
    try transfer.setHeader("X-New", "yes", .{});

    const headers = transfer.req_headers.items;
    try testing.expectEqual(3, headers.len);
    try testing.expectEqual("User-Agent", headers[0].name);
    try testing.expectEqual("Custom/1.0", headers[0].value);
    try testing.expectEqual("X-Twice", headers[1].name);
    try testing.expectEqual("c", headers[1].value);
    try testing.expectEqual(.author, headers[1].source);
    try testing.expectEqual("X-New", headers[2].name);
    try testing.expectEqual("yes", headers[2].value);
}

test "HttpClient: Transfer.botChallenge" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    const arena = try factory.acquire("test");
    defer arena.release();

    var transfer = testTransfer(arena);
    const Case = struct {
        status: u16,
        headers: []const http.Header,
        expected: ?BotChallenge,
    };
    const cases = [_]Case{
        .{ .status = 403, .headers = &.{ .{ .name = "server", .value = "cloudflare" }, .{ .name = "cf-mitigated", .value = "challenge" } }, .expected = .cloudflare },
        // the header alone isn't enough, the status gates the lookup
        .{ .status = 200, .headers = &.{.{ .name = "cf-mitigated", .value = "challenge" }}, .expected = null },
        .{ .status = 403, .headers = &.{.{ .name = "server", .value = "cloudflare" }}, .expected = null },
        .{ .status = 429, .headers = &.{.{ .name = "x-vercel-mitigated", .value = "challenge" }}, .expected = .vercel },
        .{ .status = 405, .headers = &.{.{ .name = "x-amzn-waf-action", .value = "captcha" }}, .expected = .aws_waf },
        .{ .status = 202, .headers = &.{.{ .name = "x-amzn-waf-action", .value = "challenge" }}, .expected = .aws_waf },
        // a mitigation other than a challenge
        .{ .status = 405, .headers = &.{.{ .name = "x-amzn-waf-action", .value = "block" }}, .expected = null },
    };

    // no response yet
    try testing.expectEqual(null, transfer.botChallenge());

    for (cases) |case| {
        transfer.setResponseHead(case.status, null);
        transfer.setResponseHeaders(case.headers);
        try testing.expectEqual(case.expected, transfer.botChallenge());
    }
}

test "HttpClient: Transfer.appendHeader combines same-source values" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    const arena = try factory.acquire("test");
    defer arena.release();

    var transfer = testTransfer(arena);

    // no match: appends a new header
    try transfer.appendHeader("Accept-Language", "en-US", .{});
    // a higher layer replaces rather than joins
    try transfer.appendHeader("ACCEPT-LANGUAGE", "fr", .{ .source = .author });
    // a same-source repeat joins onto the existing value
    try transfer.appendHeader("accept-language", "de", .{ .source = .author });

    // Cookie joins with its own separator
    try transfer.appendHeader("Cookie", "a=1", .{ .source = .author });
    try transfer.appendHeader("COOKIE", "b=2", .{ .source = .author });

    const headers = transfer.req_headers.items;
    try testing.expectEqual(2, headers.len);
    try testing.expectEqual("Accept-Language", headers[0].name);
    try testing.expectEqual("fr, de", headers[0].value);
    try testing.expectEqual(.author, headers[0].source);
    try testing.expectEqual("Cookie", headers[1].name);
    try testing.expectEqual("a=1; b=2", headers[1].value);
}

test "HttpClient: Transfer header layering" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    const arena = try factory.acquire("test");
    defer arena.release();

    var transfer = testTransfer(arena);

    try transfer.setHeader("User-Agent", "Lightpanda/1.0", .{});
    try transfer.setHeader("Sec-Ch-Ua", "\"Lightpanda\";v=\"1\"", .{ .source = .fixed });
    try transfer.setHeader("If-None-Match", "\"author-etag\"", .{ .source = .author });

    // a lower layer never takes back a header a higher one owns
    try transfer.setHeader("If-None-Match", "\"cache-etag\"", .{});
    try testing.expectEqual("\"author-etag\"", transfer.findRequestHeader("if-none-match").?);

    // nothing overrides a fixed header, whatever the layer or mode
    try transfer.setHeader("sec-ch-ua", "\"Chromium\";v=\"140\"", .{ .source = .cdp });
    try transfer.appendHeader("SEC-CH-UA", "\"Chromium\";v=\"140\"", .{ .source = .author });
    try testing.expectEqual("\"Lightpanda\";v=\"1\"", transfer.findRequestHeader("sec-ch-ua").?);

    // an invalid User-Agent never enters the list
    try transfer.setHeader("user-agent", "Mozilla/5.0", .{ .source = .author });
    try testing.expectEqual("Lightpanda/1.0", transfer.findRequestHeader("user-agent").?);

    // a valid author User-Agent replaces the default
    try transfer.setHeader("User-Agent", "MyBot/2.0", .{ .source = .author });
    try testing.expectEqual("MyBot/2.0", transfer.findRequestHeader("user-agent").?);
}

test "HttpClient: Fetch header overrides restore after one hop" {
    const original = [_]Transfer.RequestHeader{
        .{ .name = "User-Agent", .value = "original" },
        .{ .name = "X-Original", .value = "yes" },
    };
    var overridden = [_]Transfer.RequestHeader{
        .{ .name = "User-Agent", .value = "override" },
        .{ .name = "X-Override", .value = "yes" },
    };

    var transfer: Transfer = undefined;
    transfer.req_headers = .fromOwnedSlice(&overridden);
    transfer._intercept_original_headers = &original;
    transfer.restoreInterceptHeaders();

    try testing.expectEqual(2, transfer.req_headers.items.len);
    try testing.expectEqual("User-Agent", transfer.req_headers.items[0].name);
    try testing.expectEqual("original", transfer.req_headers.items[0].value);
    try testing.expectEqual("X-Original", transfer.req_headers.items[1].name);
    try testing.expectEqual("yes", transfer.req_headers.items[1].value);
    try testing.expectEqual(null, transfer._intercept_original_headers);

    // idempotent once restored
    transfer.restoreInterceptHeaders();
    try testing.expectEqual(2, transfer.req_headers.items.len);
}

test "HttpClient: only a same-site request or a top-level navigation sets SameSite cookies" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    const set_cookies = [_]http.Header{
        .{ .name = "set-cookie", .value = "strict=1; SameSite=Strict" },
        .{ .name = "set-cookie", .value = "lax=1; SameSite=Lax" },
        .{ .name = "set-cookie", .value = "default=1" },
        .{ .name = "set-cookie", .value = "none=1; SameSite=None; Secure" },
    };

    var top_url: [:0]const u8 = "https://attacker.example/";
    var top = testOwner(&top_url, null);
    var frame_url: [:0]const u8 = "https://victim.example/frame";
    var frame = testOwner(&frame_url, &top);

    const Case = struct { owner: *Owner, resource_type: Request.ResourceType, method: Method = .GET, top: [:0]const u8, stored: []const u8 };
    const cases = [_]Case{
        // A cross-site iframe's document and a cross-site fetch.
        .{ .owner = &frame, .resource_type = .document, .top = "https://attacker.example/", .stored = "none" },
        .{ .owner = &top, .resource_type = .xhr, .top = "https://attacker.example/", .stored = "none" },
        // A top-level navigation, whoever started it.
        .{ .owner = &top, .resource_type = .document, .top = "https://attacker.example/", .stored = "strict lax default none" },
        .{ .owner = &top, .resource_type = .document, .method = .POST, .top = "https://attacker.example/", .stored = "strict lax default none" },
        // Same-site: an iframe and a fetch.
        .{ .owner = &frame, .resource_type = .document, .top = "https://www.victim.example/", .stored = "strict lax default none" },
        .{ .owner = &top, .resource_type = .xhr, .top = "https://www.victim.example/", .stored = "strict lax default none" },
    };

    for (cases) |case| {
        top_url = case.top;
        const arena = try factory.acquire("test");
        defer arena.release();
        var jar = CookieJar.init(testing.allocator, null);
        defer jar.deinit();

        var transfer = testTransfer(arena);
        transfer.req.url = "https://victim.example/";
        transfer.req.credentials_mode = .include;
        transfer.req.resource_type = case.resource_type;
        transfer.req.method = case.method;
        transfer.owner = case.owner;
        transfer.cookie_origin = case.owner.siteForCookies();
        transfer.cookie_jar = &jar;
        try transfer.applySetCookies(&set_cookies);

        var names: std.ArrayList(u8) = .empty;
        defer names.deinit(testing.allocator);
        for (jar.siteCookies("victim.example")) |c| {
            if (names.items.len > 0) try names.append(testing.allocator, ' ');
            try names.appendSlice(testing.allocator, c.name);
        }
        try testing.expectEqual(case.stored, names.items);
    }
}

test "HttpClient: Owner.siteForCookies" {
    var top_url: [:0]const u8 = "http://attacker.example/attacker-nested";
    var top = testOwner(null, null);
    top.url = &top_url;

    var middle_url: [:0]const u8 = "http://victim.example/nested-middle";
    var middle = testOwner(null, null);
    middle.url = &middle_url;
    middle.parent = &top;

    var inner_url: [:0]const u8 = "http://victim.example/inner";
    var inner = testOwner(null, null);
    inner.url = &inner_url;
    inner.parent = &middle;

    // A worker has no site of its own; it takes its creating document's.
    var worker = testOwner(null, null);
    worker.parent = &inner;

    // A top-level document is its own site.
    try testing.expectEqual("http://attacker.example/attacker-nested", top.siteForCookies().url);

    // Cross-site with the top-level document: no site for cookies — for the
    // directly-embedded frame and for the same-site-with-parent frame nested
    // under it alike.
    try testing.expectEqual(true, middle.siteForCookies() == .none);
    try testing.expectEqual(true, inner.siteForCookies() == .none);
    try testing.expectEqual(true, worker.siteForCookies() == .none);

    // A fully same-site chain (subdomains included) keeps its site.
    top_url = "http://victim.example/";
    middle_url = "http://sub.victim.example/nested-middle";
    try testing.expectEqual("http://victim.example/inner", inner.siteForCookies().url);
    try testing.expectEqual("http://sub.victim.example/nested-middle", middle.siteForCookies().url);
    try testing.expectEqual("http://victim.example/inner", worker.siteForCookies().url);

    // about: documents inherit their creator's origin: transparent as an
    // ancestor, and judged through their nearest real ancestor themselves.
    middle_url = "about:blank";
    try testing.expectEqual("http://victim.example/inner", inner.siteForCookies().url);
    try testing.expectEqual("http://victim.example/", middle.siteForCookies().url);

    top_url = "http://attacker.example/";
    try testing.expectEqual(true, inner.siteForCookies() == .none);
    try testing.expectEqual("http://attacker.example/", middle.siteForCookies().url);

    // A worker under an about: document reads through it too.
    worker.parent = &middle;
    try testing.expectEqual("http://attacker.example/", worker.siteForCookies().url);

    // A top-level about:blank has nothing to read through.
    top_url = "about:blank";
    try testing.expectEqual("about:blank", top.siteForCookies().url);
}

test "HttpClient: fulfillIntercepted survives a done_callback that tears down the owner" {
    // Regression: the fulfilled response's done_callback runs JS which
    // navigates / closes the page, re-entrantly killing the transfer
    // (abortOwner -> kill). deliver() holds the transfer in `.delivering`,
    // so the teardown defers and there is exactly one free.
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    var client: Client = undefined;
    initTestClient(&client, &factory);
    // Runs before factory.deinit (LIFO): retired arenas must go back first.
    defer client.processGraveyard();
    defer client.transfers.deinit(testing.allocator);

    var owner = testOwner(null, null);

    const Ctx = struct {
        client: *Client,
        owner: *Owner,
        done_called: bool = false,

        fn doneCallback(transfer: *Transfer) !void {
            const self: *@This() = @ptrCast(@alignCast(transfer.req.ctx));
            self.done_called = true;
            // Mimics a navigation / page-close kicked off from inside the
            // fulfilled response's done_callback, which kills this transfer.
            self.client.abortOwner(self.owner);
        }
    };
    var ctx = Ctx{ .client = &client, .owner = &owner };

    const arena = try factory.acquire("test");
    const transfer = try arena.create(Transfer);
    transfer.* = .{
        .arena = arena,
        .owner = null,
        .req = .{
            .method = .GET,
            .url = "http://example.com/",
            .origin = null,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = .document,
            .shutdown_callback = noopShutdown,
            .ctx = &ctx,
            .done_callback = Ctx.doneCallback,
        },
        .client = &client,
        .id = 1,
        .start_time = 0,
    };

    try client.transfers.putNoClobber(testing.allocator, transfer.id, transfer);
    owner.addTransfer(transfer);
    transfer.owner = &owner;

    // Mirror the interception gate committing the transfer to CDP.
    transfer.park(.intercept_request);
    client.intercepted += 1;

    try client.fulfillIntercepted(transfer, 200, &.{}, "hello");
    // The response is buffered, not delivered from the CDP command.
    try testing.expectEqual(false, ctx.done_called);
    try testing.expectEqual(1, client.dispatch_count);

    _ = client.dispatchCompleted(.all);

    try testing.expect(ctx.done_called);
    // The transfer was freed exactly once: counter back to 0, dropped from the
    // id index and the owner list. A double-free would have underflowed
    // `intercepted` (or tripped the leaveIntercept assert).
    try testing.expectEqual(0, client.intercepted);
    try testing.expectEqual(0, client.dispatch_count);
    try testing.expectEqual(0, client.transfers.count());
    try testing.expectEqual(null, owner.transfers.first);
}

test "HttpClient: kill during done_callback does not also fire shutdown_callback" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    var client: Client = undefined;
    initTestClient(&client, &factory);
    // Runs before factory.deinit (LIFO): retired arenas must go back first.
    defer client.processGraveyard();
    defer client.transfers.deinit(testing.allocator);

    var owner = testOwner(null, null);

    const Ctx = struct {
        client: *Client,
        owner: *Owner,
        in_done: bool = false,
        done_called: bool = false,
        shutdown_called: bool = false,
        shutdown_during_done: bool = false,

        fn doneCallback(transfer: *Transfer) !void {
            const self: *@This() = @ptrCast(@alignCast(transfer.req.ctx));
            self.done_called = true;
            self.in_done = true;
            defer self.in_done = false;
            // Navigation / page-close kicked off by JS inside done_callback.
            self.client.abortOwner(self.owner);
        }

        fn shutdownCallback(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.shutdown_called = true;
            self.shutdown_during_done = self.in_done;
        }
    };
    var ctx = Ctx{ .client = &client, .owner = &owner };

    const arena = try factory.acquire("test");
    const transfer = try arena.create(Transfer);
    transfer.* = .{
        .arena = arena,
        .owner = null,
        .req = .{
            .method = .GET,
            .url = "http://example.com/",
            .origin = null,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = .xhr,
            .shutdown_callback = Ctx.shutdownCallback,
            .ctx = &ctx,
            .done_callback = Ctx.doneCallback,
        },
        .client = &client,
        .id = 1,
        .start_time = 0,
    };

    try client.transfers.putNoClobber(testing.allocator, transfer.id, transfer);
    owner.addTransfer(transfer);
    transfer.owner = &owner;

    transfer.park(.intercept_request);
    client.intercepted += 1;
    try client.fulfillIntercepted(transfer, 200, &.{}, "hello");
    _ = client.dispatchCompleted(.all);

    try testing.expect(ctx.done_called);
    try testing.expectEqual(false, ctx.shutdown_during_done);
    try testing.expectEqual(false, ctx.shutdown_called);

    // Freed exactly once regardless.
    try testing.expectEqual(0, client.intercepted);
    try testing.expectEqual(0, client.transfers.count());
    try testing.expectEqual(null, owner.transfers.first);
}

test "HttpClient: abort during done_callback does not also fire error_callback" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    var client: Client = undefined;
    initTestClient(&client, &factory);
    // Runs before factory.deinit (LIFO): retired arenas must go back first.
    defer client.processGraveyard();
    defer client.transfers.deinit(testing.allocator);

    var owner = testOwner(null, null);

    const Ctx = struct {
        done_called: bool = false,
        aborted_in_done: bool = false,
        error_called: bool = false,
        shutdown_called: bool = false,

        fn doneCallback(transfer: *Transfer) !void {
            const self: *@This() = @ptrCast(@alignCast(transfer.req.ctx));
            self.done_called = true;
            // e.g. xhr.abort() from a progress handler.
            transfer.cancel();
            self.aborted_in_done = transfer.isAborted();
        }

        fn errorCallback(ctx: *anyopaque, _: anyerror) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.error_called = true;
        }

        fn shutdownCallback(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.shutdown_called = true;
        }
    };
    var ctx = Ctx{};

    const arena = try factory.acquire("test");
    const transfer = try arena.create(Transfer);
    transfer.* = .{
        .arena = arena,
        .owner = null,
        .req = .{
            .method = .GET,
            .url = "http://example.com/",
            .origin = null,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = .xhr,
            .shutdown_callback = Ctx.shutdownCallback,
            .error_callback = Ctx.errorCallback,
            .ctx = &ctx,
            .done_callback = Ctx.doneCallback,
        },
        .client = &client,
        .id = 1,
        .start_time = 0,
    };

    try client.transfers.putNoClobber(testing.allocator, transfer.id, transfer);
    owner.addTransfer(transfer);
    transfer.owner = &owner;

    transfer.park(.intercept_request);
    client.intercepted += 1;
    try client.fulfillIntercepted(transfer, 200, &.{}, "hello");
    _ = client.dispatchCompleted(.all);

    try testing.expect(ctx.done_called);
    try testing.expect(ctx.aborted_in_done);
    try testing.expectEqual(false, ctx.error_called);
    try testing.expectEqual(false, ctx.shutdown_called);

    // Freed exactly once regardless.
    try testing.expectEqual(0, client.intercepted);
    try testing.expectEqual(0, client.transfers.count());
    try testing.expectEqual(null, owner.transfers.first);
}

test "HttpClient: kill during a non-terminal callback defers shutdown_callback" {
    // Same re-entrant kill, but from header_callback: the consumer has had no
    // outcome yet, so it must still get shutdown — once, and only after its
    // callback has returned. done_callback must not run on top of it.
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    var client: Client = undefined;
    initTestClient(&client, &factory);
    // Runs before factory.deinit (LIFO): retired arenas must go back first.
    defer client.processGraveyard();
    defer client.transfers.deinit(testing.allocator);

    var owner = testOwner(null, null);

    const Ctx = struct {
        client: *Client,
        owner: *Owner,
        in_header: bool = false,
        done_called: bool = false,
        shutdown_calls: u8 = 0,
        shutdown_during_header: bool = false,

        fn headerCallback(transfer: *Transfer) !Transfer.HeaderResult {
            const self: *@This() = @ptrCast(@alignCast(transfer.req.ctx));
            self.in_header = true;
            defer self.in_header = false;
            self.client.abortOwner(self.owner);
            return .proceed;
        }

        fn doneCallback(transfer: *Transfer) !void {
            const self: *@This() = @ptrCast(@alignCast(transfer.req.ctx));
            self.done_called = true;
        }

        fn shutdownCallback(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.shutdown_calls += 1;
            self.shutdown_during_header = self.in_header;
        }
    };
    var ctx = Ctx{ .client = &client, .owner = &owner };

    const arena = try factory.acquire("test");
    const transfer = try arena.create(Transfer);
    transfer.* = .{
        .arena = arena,
        .owner = null,
        .req = .{
            .method = .GET,
            .url = "http://example.com/",
            .origin = null,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = .xhr,
            .shutdown_callback = Ctx.shutdownCallback,
            .ctx = &ctx,
            .header_callback = Ctx.headerCallback,
            .done_callback = Ctx.doneCallback,
        },
        .client = &client,
        .id = 1,
        .start_time = 0,
    };

    try client.transfers.putNoClobber(testing.allocator, transfer.id, transfer);
    owner.addTransfer(transfer);
    transfer.owner = &owner;

    transfer.park(.intercept_request);
    client.intercepted += 1;
    try client.fulfillIntercepted(transfer, 200, &.{}, "hello");
    _ = client.dispatchCompleted(.all);

    try testing.expectEqual(1, ctx.shutdown_calls);
    try testing.expectEqual(false, ctx.shutdown_during_header);
    try testing.expectEqual(false, ctx.done_called);

    try testing.expectEqual(0, client.intercepted);
    try testing.expectEqual(0, client.transfers.count());
    try testing.expectEqual(null, owner.transfers.first);
}

test "HttpClient: bodyLen is the buffered body, not Content-Length" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    var client: Client = undefined;
    initTestClient(&client, &factory);
    // Runs before factory.deinit (LIFO): retired arenas must go back first.
    defer client.processGraveyard();
    defer client.transfers.deinit(testing.allocator);

    var owner = testOwner(null, null);

    const Ctx = struct {
        body_len: usize = 0,
        content_length: ?usize = null,

        fn headerCallback(transfer: *Transfer) !Transfer.HeaderResult {
            const self: *@This() = @ptrCast(@alignCast(transfer.req.ctx));
            self.body_len = transfer.bodyLen();
            self.content_length = transfer.getContentLength();
            return .proceed;
        }
    };
    var ctx = Ctx{};

    const arena = try factory.acquire("test");
    const transfer = try arena.create(Transfer);
    transfer.* = .{
        .arena = arena,
        .owner = null,
        .req = .{
            .method = .GET,
            .url = "http://example.com/",
            .origin = null,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = .xhr,
            .shutdown_callback = noopShutdown,
            .ctx = &ctx,
            .header_callback = Ctx.headerCallback,
        },
        .client = &client,
        .id = 1,
        .start_time = 0,
    };

    try client.transfers.putNoClobber(testing.allocator, transfer.id, transfer);
    owner.addTransfer(transfer);
    transfer.owner = &owner;

    transfer.park(.intercept_request);
    client.intercepted += 1;
    try client.fulfillIntercepted(transfer, 200, &.{
        .{ .name = "Content-Length", .value = "323838382838" },
    }, "hello");
    _ = client.dispatchCompleted(.all);

    try testing.expectEqual(323838382838, ctx.content_length);
    try testing.expectEqual(5, ctx.body_len);

    try testing.expectEqual(0, client.transfers.count());
    try testing.expectEqual(null, owner.transfers.first);
}

test "HttpClient: aborting a robots-parked transfer unlinks it from the gate" {
    // Regression: RobotsGate's single-flight map kept a raw *Transfer with
    // nothing removing it when a parked transfer was aborted out-of-band
    // (xhr.abort(), owner teardown). The robots.txt resolution would then
    // unpark freed memory.
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    var client: Client = undefined;
    initTestClient(&client, &factory);
    // Runs before factory.deinit (LIFO): retired arenas must go back first.
    defer client.processGraveyard();
    defer client.transfers.deinit(testing.allocator);
    defer client.robots.deinit();

    const robots_url = "http://example.com/robots.txt";

    var transfers: [2]*Transfer = undefined;
    for (0..2) |i| {
        const arena = try factory.acquire("test");
        const transfer = try arena.create(Transfer);
        transfer.* = .{
            .arena = arena,
            .owner = null,
            .req = .{
                .method = .GET,
                .url = "http://example.com/",
                .origin = null,
                .credentials_mode = .omit,
                .request_mode = .no_cors,
                .resource_type = .document,
                .shutdown_callback = noopShutdown,
            },
            .client = &client,
            .id = @intCast(i + 1),
            .start_time = 0,
        };
        try client.transfers.putNoClobber(testing.allocator, transfer.id, transfer);
        transfers[i] = transfer;
    }

    _ = try client.robots.single_flight.enter(robots_url, transfers[0], .robots);
    _ = try client.robots.single_flight.enter(robots_url, transfers[1], .robots);

    const t1 = transfers[0];
    const t2 = transfers[1];

    t1.abort(error.Abort);
    try testing.expectEqual(1, client.robots.single_flight.pending.get(robots_url).?.items.len);
    try testing.expect(client.robots.single_flight.pending.get(robots_url).?.items[0] == t2);
    try testing.expectEqual(1, client.transfers.count());

    t2.abort(error.Abort);
    try testing.expectEqual(0, client.robots.single_flight.pending.get(robots_url).?.items.len);
    try testing.expectEqual(0, client.transfers.count());
}

test "HttpClient: redirects drop body headers only when rewriting the method" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();
    var client: Client = undefined;
    initTestClient(&client, &factory);

    const cases = [_]struct { status: u16, method: Method, expected: Method }{
        .{ .status = 301, .method = .POST, .expected = .GET },
        .{ .status = 302, .method = .POST, .expected = .GET },
        .{ .status = 303, .method = .POST, .expected = .GET },
        .{ .status = 307, .method = .POST, .expected = .POST },
        .{ .status = 308, .method = .POST, .expected = .POST },
        .{ .status = 301, .method = .PUT, .expected = .PUT },
        .{ .status = 302, .method = .PUT, .expected = .PUT },
        .{ .status = 303, .method = .PUT, .expected = .GET },
        .{ .status = 303, .method = .PATCH, .expected = .GET },
        .{ .status = 303, .method = .DELETE, .expected = .GET },
        .{ .status = 301, .method = .HEAD, .expected = .HEAD },
        .{ .status = 302, .method = .HEAD, .expected = .HEAD },
        .{ .status = 303, .method = .HEAD, .expected = .HEAD },
        .{ .status = 301, .method = .GET, .expected = .GET },
        .{ .status = 302, .method = .GET, .expected = .GET },
        .{ .status = 303, .method = .GET, .expected = .GET },
    };
    for (cases) |case| {
        const arena = try factory.acquire("redirect test");
        defer arena.release();
        const body: ?[]const u8 = if (case.method == .GET or case.method == .HEAD) null else "payload";
        var transfer: Transfer = .{
            .arena = arena,
            .owner = null,
            .req = .{
                .method = case.method,
                .url = "http://example.com/start",
                .body = body,
                .origin = null,
                .credentials_mode = .omit,
                .request_mode = .no_cors,
                .resource_type = .document,
                .shutdown_callback = noopShutdown,
                .ctx = undefined,
            },
            .client = &client,
            .id = 1,
            .start_time = 0,
        };
        const body_headers = [_][]const u8{ "content-type", "Content-Encoding", "CONTENT-LANGUAGE", "Content-Location" };
        for (body_headers) |name| try transfer.setHeader(name, "body-value", .{});
        try transfer.setHeader("Accept", "text/html", .{});
        try transfer.setHeader("X-Keep", "yes", .{});

        try transfer.applyRedirectTarget(transfer.req.url, "/end", case.status);
        try testing.expectEqual(case.expected, transfer.req.method);
        const rewritten = case.method != case.expected;
        if (rewritten or body == null) {
            try testing.expectEqual(null, transfer.req.body);
        } else {
            try testing.expectEqual(body.?, transfer.req.body.?);
        }
        for (body_headers) |name| {
            if (rewritten) {
                try testing.expectEqual(null, transfer.findRequestHeader(name));
            } else {
                try testing.expectEqual("body-value", transfer.findRequestHeader(name).?);
            }
        }
        try testing.expectEqual("text/html", transfer.findRequestHeader("accept").?);
        try testing.expectEqual("yes", transfer.findRequestHeader("x-keep").?);
        try testing.expectEqual("http://example.com/end", transfer.req.url);
    }
}

test "HttpClient: cors redirect to a URL with credentials" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();
    var client: Client = undefined;
    initTestClient(&client, &factory);

    const cases = [_]struct { mode: Request.RequestMode, url: [:0]const u8, location: []const u8, allowed: bool }{
        .{ .mode = .cors, .url = "http://a.test/r", .location = "http://b.test/", .allowed = true },
        .{ .mode = .cors, .url = "http://a.test/r", .location = "http://a.test/x", .allowed = true },
        .{ .mode = .cors, .url = "http://a.test/r", .location = "http://user:pw@a.test/x", .allowed = true },
        .{ .mode = .cors, .url = "http://a.test/r", .location = "http://user:pw@b.test/", .allowed = false },
        .{ .mode = .cors, .url = "http://a.test/r", .location = "http://user@b.test/", .allowed = false },
        .{ .mode = .cors, .url = "http://a.test/r", .location = "http://:pw@b.test/", .allowed = false },
        .{ .mode = .cors, .url = "http://b.test/r", .location = "http://user:pw@a.test/", .allowed = false },
        .{ .mode = .cors, .url = "http://b.test/r", .location = "http://user:pw@b.test/", .allowed = false },
        .{ .mode = .no_cors, .url = "http://b.test/r", .location = "http://user:pw@c.test/", .allowed = true },
    };
    for (cases) |case| {
        const arena = try factory.acquire("redirect test");
        defer arena.release();
        var transfer: Transfer = .{
            .arena = arena,
            .owner = null,
            .req = .{
                .method = .GET,
                .url = case.url,
                .origin = "http://a.test",
                .credentials_mode = .omit,
                .request_mode = case.mode,
                .resource_type = .fetch,
                .shutdown_callback = noopShutdown,
                .ctx = undefined,
            },
            .client = &client,
            .id = 1,
            .start_time = 0,
        };
        const result = transfer.applyRedirectTarget(transfer.req.url, case.location, 302);
        if (case.allowed) {
            try result;
        } else {
            try testing.expectError(error.RedirectWithCredentials, result);
        }
    }
}

test "HttpClient: fetch metadata headers" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();
    var client: Client = undefined;
    initTestClient(&client, &factory);

    {
        // A navigation the user started.
        const arena = try factory.acquire("fetch metadata test");
        defer arena.release();
        var transfer: Transfer = .{
            .arena = arena,
            .owner = null,
            .req = .{
                .method = .GET,
                .url = "https://a.test/",
                .origin = "https://a.test",
                .credentials_mode = .include,
                .request_mode = .navigate,
                .resource_type = .document,
                .shutdown_callback = noopShutdown,
                .ctx = undefined,
            },
            .client = &client,
            .id = 1,
            .start_time = 0,
        };
        try setFetchMetadataHeaders(&transfer, transfer.destination());
        try testing.expectEqual("none", transfer.findRequestHeader("sec-fetch-site").?);
        try testing.expectEqual("navigate", transfer.findRequestHeader("sec-fetch-mode").?);
        try testing.expectEqual("?1", transfer.findRequestHeader("sec-fetch-user").?);
        try testing.expectEqual("document", transfer.findRequestHeader("sec-fetch-dest").?);

        // none sticks across redirects
        transfer.req.url = "https://b.test/";
        try setFetchMetadataHeaders(&transfer, transfer.destination());
        try testing.expectEqual("none", transfer.findRequestHeader("sec-fetch-site").?);
    }

    {
        const arena = try factory.acquire("fetch metadata test");
        defer arena.release();
        var transfer: Transfer = .{
            .arena = arena,
            .owner = null,
            .req = .{
                .method = .GET,
                .url = "https://www.a.test/",
                .origin = "https://a.test",
                .initiator_origin = "https://b.test",
                .credentials_mode = .include,
                .request_mode = .no_cors,
                .resource_type = .image,
                .shutdown_callback = noopShutdown,
                .ctx = undefined,
            },
            .client = &client,
            .id = 1,
            .start_time = 0,
        };
        try setFetchMetadataHeaders(&transfer, transfer.destination());
        try testing.expectEqual("same-site", transfer.findRequestHeader("sec-fetch-site").?);
        try testing.expectEqual("no-cors", transfer.findRequestHeader("sec-fetch-mode").?);
        try testing.expectEqual(null, transfer.findRequestHeader("sec-fetch-user"));
        try testing.expectEqual("image", transfer.findRequestHeader("sec-fetch-dest").?);

        // an insecure hop drops them
        transfer.req.url = "http://a.test/";
        try setFetchMetadataHeaders(&transfer, transfer.destination());
        try testing.expectEqual(null, transfer.findRequestHeader("sec-fetch-site"));
        try testing.expectEqual(null, transfer.findRequestHeader("sec-fetch-dest"));

        // coming back to a same-origin URL keeps the furthest site so far
        transfer.req.url = "https://a.test/";
        try setFetchMetadataHeaders(&transfer, transfer.destination());
        try testing.expectEqual("cross-site", transfer.findRequestHeader("sec-fetch-site").?);
    }
}

test "HttpClient: client hint and priority headers" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    const arena = try factory.acquire("test");
    defer arena.release();

    var transfer = testTransfer(arena);
    transfer.req.url = "https://a.test/";

    const Case = struct { type: Request.ResourceType, sync: bool = false, deferred: bool = false, expected: ?[]const u8 };
    for ([_]Case{
        .{ .type = .document, .expected = "u=0, i" },
        .{ .type = .stylesheet, .expected = "u=0" },
        .{ .type = .script, .expected = "u=1" },
        // also drops the previous value
        .{ .type = .script, .deferred = true, .expected = null },
        .{ .type = .xhr, .expected = "u=1, i" },
        .{ .type = .xhr, .sync = true, .expected = "u=0, i" },
        .{ .type = .worker, .expected = "u=4, i" },
        .{ .type = .image, .expected = "u=2, i" },
    }) |case| {
        transfer.req.resource_type = case.type;
        transfer.req.sync = case.sync;
        transfer.req.deferred_script = case.deferred;
        try setPriorityHeader(&transfer);
        try testing.expectEqual(case.expected orelse "none", transfer.findRequestHeader("priority") orelse "none");
    }

    try setClientHintHeaders(&transfer);
    try testing.expectEqual("?0", transfer.findRequestHeader("sec-ch-ua-mobile").?);
    try testing.expectEqual(lp.Config.HttpHeaders.sec_ch_ua_platform, transfer.findRequestHeader("sec-ch-ua-platform").?);

    // a redirect to an insecure URL drops them
    transfer.req.url = "http://a.test/";
    try setPriorityHeader(&transfer);
    try setClientHintHeaders(&transfer);
    try testing.expectEqual(null, transfer.findRequestHeader("priority"));
    try testing.expectEqual(null, transfer.findRequestHeader("sec-ch-ua-mobile"));
    try testing.expectEqual(null, transfer.findRequestHeader("sec-ch-ua-platform"));

    // the page's own wins, and stays
    try transfer.setHeader("Priority", "u=5", .{ .source = .author });
    try setPriorityHeader(&transfer);
    try testing.expectEqual("u=5", transfer.findRequestHeader("priority").?);
    transfer.req.url = "https://a.test/";
    try setPriorityHeader(&transfer);
    try testing.expectEqual("u=5", transfer.findRequestHeader("priority").?);
}

test "HttpClient: fulfillIntercepted follows a 3xx redirect" {
    // Regression for #2828: a CDP Fetch.fulfillRequest with a 3xx status + a
    // Location header must be followed like a real network redirect (re-issued
    // through the pipeline to the resolved target), not delivered as a final
    // response.
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    // Only network.config (httpMaxRedirects, which ignores its config),
    // network.cache, network.web_bot_auth and the (empty) connection pool are
    // read on this path.
    var net: Network = undefined;
    net.cache = Cache.noop;
    net.adblocker = null;
    net.web_bot_auth = null;
    // An empty pool makes processTransfer queue the re-issued request
    // instead of putting it on the wire — the queue IS the capture.
    net.available = .{};
    net.conn_mutex = .init;

    var client: Client = undefined;
    initTestClient(&client, &factory);
    // Runs before factory.deinit (LIFO): retired arenas must go back first.
    defer client.processGraveyard();
    client.network = &net;
    defer client.transfers.deinit(testing.allocator);

    // 302 with a relative Location: rewrite to GET, drop body, resolve target.
    {
        const arena = try factory.acquire("test");
        const transfer = try arena.create(Transfer);
        transfer.* = .{
            .arena = arena,
            .owner = null,
            .req = .{
                .method = .POST,
                .url = "http://example.com/start",
                .origin = null,
                .body = "payload",
                .credentials_mode = .omit,
                .request_mode = .no_cors,
                .resource_type = .document,
                .shutdown_callback = noopShutdown,
                .ctx = undefined,
            },
            .client = &client,
            .id = 1,
            .start_time = 0,
        };
        try client.transfers.putNoClobber(testing.allocator, transfer.id, transfer);

        try transfer.setHeader("Content-Type", "multipart/form-data; boundary=test", .{});
        transfer.park(.intercept_request);
        client.intercepted += 1;

        try client.fulfillIntercepted(transfer, 302, &.{
            .{ .name = "Location", .value = "/end" },
        }, null);

        // Re-issued (queued for the network), not delivered.
        try testing.expectEqual(true, transfer.state == .queued);
        try testing.expectEqual("http://example.com/end", transfer.req.url);
        try testing.expectEqual(.GET, transfer.req.method);
        try testing.expectEqual(null, transfer.req.body);
        try testing.expectEqual(null, transfer.findRequestHeader("content-type"));
        // Unparked exactly once; transfer is still alive.
        try testing.expectEqual(0, client.intercepted);
        try testing.expectEqual(1, client.transfers.count());
        transfer.deinit();
    }

    // 307 with an absolute Location: keep method and body.
    {
        const arena = try factory.acquire("test");
        const transfer = try arena.create(Transfer);
        transfer.* = .{
            .arena = arena,
            .owner = null,
            .req = .{
                .method = .POST,
                .url = "http://example.com/start",
                .origin = null,
                .body = "payload",
                .credentials_mode = .omit,
                .request_mode = .no_cors,
                .resource_type = .document,
                .shutdown_callback = noopShutdown,
                .ctx = undefined,
            },
            .client = &client,
            .id = 2,
            .start_time = 0,
        };
        try client.transfers.putNoClobber(testing.allocator, transfer.id, transfer);

        try transfer.setHeader("Content-Type", "multipart/form-data; boundary=test", .{});
        transfer.park(.intercept_request);
        client.intercepted += 1;

        try client.fulfillIntercepted(transfer, 307, &.{
            .{ .name = "location", .value = "http://example.com/other" },
        }, null);

        try testing.expectEqual(true, transfer.state == .queued);
        try testing.expectEqual("http://example.com/other", transfer.req.url);
        try testing.expectEqual(.POST, transfer.req.method);
        try testing.expectEqual("payload", transfer.req.body.?);
        try testing.expectEqual("multipart/form-data; boundary=test", transfer.findRequestHeader("content-type").?);
        try testing.expectEqual(0, client.intercepted);
        transfer.deinit();
    }
}

test "HttpClient: fulfillIntercepted delivers a 3xx without a Location as the response" {
    // A redirect status with no Location header is not a redirect: the body is
    // delivered as the final response (matching the real-network path).
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    var client: Client = undefined;
    initTestClient(&client, &factory);
    // Runs before factory.deinit (LIFO): retired arenas must go back first.
    defer client.processGraveyard();
    defer client.transfers.deinit(testing.allocator);

    const Ctx = struct {
        done_called: bool = false,
        status: ?u16 = null,

        fn headerCallback(transfer: *Transfer) !Transfer.HeaderResult {
            const self: *@This() = @ptrCast(@alignCast(transfer.req.ctx));
            self.status = transfer.responseStatus();
            return .proceed;
        }

        fn doneCallback(transfer: *Transfer) !void {
            const self: *@This() = @ptrCast(@alignCast(transfer.req.ctx));
            self.done_called = true;
        }
    };
    var ctx = Ctx{};

    const arena = try factory.acquire("test");
    const transfer = try arena.create(Transfer);
    transfer.* = .{
        .arena = arena,
        .owner = null,
        .req = .{
            .method = .GET,
            .url = "http://example.com/",
            .origin = null,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = .document,
            .shutdown_callback = noopShutdown,
            .ctx = &ctx,
            .header_callback = Ctx.headerCallback,
            .done_callback = Ctx.doneCallback,
        },
        .client = &client,
        .id = 1,
        .start_time = 0,
    };
    try client.transfers.putNoClobber(testing.allocator, transfer.id, transfer);

    transfer.park(.intercept_request);
    client.intercepted += 1;

    try client.fulfillIntercepted(transfer, 302, &.{}, "body");
    _ = client.dispatchCompleted(.all);

    // Delivered (done_callback ran) and freed exactly once.
    try testing.expect(ctx.done_called);
    try testing.expectEqual(302, ctx.status.?);
    try testing.expectEqual(0, client.intercepted);
    try testing.expectEqual(0, client.transfers.count());
}

test "HttpClient: abortParked survives an error_callback that tears down the owner" {
    // Same re-entrancy hazard as fulfillRequest, but on the abort path
    // (failRequest / continueWithAuth-cancel / session teardown). abortParked
    // buffers the failure; deliver() fires it while .delivering, so a
    // re-entrant owner teardown defers to the single deinit instead of
    // double-freeing.
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    var client: Client = undefined;
    initTestClient(&client, &factory);
    // Runs before factory.deinit (LIFO): retired arenas must go back first.
    defer client.processGraveyard();
    defer client.transfers.deinit(testing.allocator);

    var owner = testOwner(null, null);

    const Ctx = struct {
        client: *Client,
        owner: *Owner,
        err_called: bool = false,

        fn errorCallback(ctx: *anyopaque, _: anyerror) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.err_called = true;
            self.client.abortOwner(self.owner);
        }
    };
    var ctx = Ctx{ .client = &client, .owner = &owner };

    const arena = try factory.acquire("test");
    const transfer = try arena.create(Transfer);
    transfer.* = .{
        .arena = arena,
        .owner = null,
        .req = .{
            .method = .GET,
            .url = "http://example.com/",
            .origin = null,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = .document,
            .shutdown_callback = noopShutdown,
            .ctx = &ctx,
            .error_callback = Ctx.errorCallback,
        },
        .client = &client,
        .id = 1,
        .start_time = 0,
    };

    try client.transfers.putNoClobber(testing.allocator, transfer.id, transfer);
    owner.addTransfer(transfer);
    transfer.owner = &owner;

    transfer.park(.intercept_request);
    client.intercepted += 1;

    transfer.abortParked(error.Abort);

    // The failure is buffered, not delivered from the CDP command itself —
    // error_callback JS must not run on a blocking request's stack.
    try testing.expectEqual(false, ctx.err_called);
    try testing.expectEqual(0, client.intercepted);
    try testing.expectEqual(1, client.dispatch_count);

    _ = client.dispatchCompleted(.all);

    try testing.expect(ctx.err_called);
    try testing.expectEqual(0, client.dispatch_count);
    try testing.expectEqual(0, client.transfers.count());
    try testing.expectEqual(null, owner.transfers.first);
}

test "HttpClient: abort survives an error_callback that tears down the owner" {
    // Regression: abort() fired error_callback before detachOrDeinit, so JS
    // in that callback that killed the transfer again (navigation ->
    // abortRequests -> kill) freed it inline and abort() then ran
    // detachOrDeinit on freed memory. abort holds .delivering across
    // requestFailed so the re-entrant kill defers to the single teardown.
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    var client: Client = undefined;
    initTestClient(&client, &factory);
    // Runs before factory.deinit (LIFO): retired arenas must go back first.
    defer client.processGraveyard();
    defer client.transfers.deinit(testing.allocator);

    var owner = testOwner(null, null);

    const Ctx = struct {
        client: *Client,
        owner: *Owner,
        err_called: bool = false,

        fn errorCallback(ctx: *anyopaque, _: anyerror) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.err_called = true;
            self.client.abortOwner(self.owner);
        }
    };
    var ctx = Ctx{ .client = &client, .owner = &owner };

    // .created — abort before the transfer was committed anywhere.
    {
        const arena = try factory.acquire("test");
        const transfer = try arena.create(Transfer);
        transfer.* = .{
            .arena = arena,
            .owner = null,
            .req = .{
                .method = .GET,
                .url = "http://example.com/",
                .origin = null,
                .credentials_mode = .omit,
                .request_mode = .no_cors,
                .resource_type = .xhr,
                .shutdown_callback = noopShutdown,
                .ctx = &ctx,
                .error_callback = Ctx.errorCallback,
            },
            .client = &client,
            .id = 1,
            .start_time = 0,
        };
        try client.transfers.putNoClobber(testing.allocator, transfer.id, transfer);
        owner.addTransfer(transfer);
        transfer.owner = &owner;

        transfer.abort(error.Abort);

        try testing.expect(ctx.err_called);
        try testing.expectEqual(0, client.transfers.count());
        try testing.expectEqual(null, owner.transfers.first);
    }

    // .buffered — abort while queued for dispatch; the queue must end up
    // empty and the transfer freed exactly once.
    {
        ctx.err_called = false;
        const arena = try factory.acquire("test");
        const transfer = try arena.create(Transfer);
        transfer.* = .{
            .arena = arena,
            .owner = null,
            .req = .{
                .method = .GET,
                .url = "http://example.com/",
                .origin = null,
                .credentials_mode = .omit,
                .request_mode = .no_cors,
                .resource_type = .xhr,
                .shutdown_callback = noopShutdown,
                .ctx = &ctx,
                .error_callback = Ctx.errorCallback,
            },
            .client = &client,
            .id = 2,
            .start_time = 0,
        };
        try client.transfers.putNoClobber(testing.allocator, transfer.id, transfer);
        owner.addTransfer(transfer);
        transfer.owner = &owner;

        transfer.state = .buffered;
        transfer._dispatch_queued = true;
        client.dispatch_queue.append(&transfer._queue_node);
        client.dispatch_count += 1;

        transfer.abort(error.Abort);

        try testing.expect(ctx.err_called);
        try testing.expectEqual(0, client.dispatch_count);
        try testing.expectEqual(null, client.dispatch_queue.first);
        try testing.expectEqual(0, client.transfers.count());
        try testing.expectEqual(null, owner.transfers.first);
    }
}

test "HttpClient: throttled navigations wait for their per-host slot" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    var net: Network = undefined;
    net.cache = Cache.noop;
    net.adblocker = null;
    net.web_bot_auth = null;
    // An empty pool makes processTransfer queue a started transfer instead
    // of putting it on the wire — .queued IS "entered the pipeline".
    net.available = .{};
    net.conn_mutex = .init;
    net.rate_limiter = @import("RateLimiter.zig").init(testing.allocator, 60_000, 1);
    defer net.rate_limiter.?.deinit();

    var client: Client = undefined;
    initTestClient(&client, &factory);
    defer client.processGraveyard();
    client.network = &net;
    defer client.transfers.deinit(testing.allocator);

    const Helper = struct {
        fn newTransfer(c: *Client, p: *ArenaFactory, id: u32, url: [:0]const u8, throttle: bool) !*Transfer {
            const arena = try p.acquire("test");
            const transfer = try arena.create(Transfer);
            transfer.* = .{
                .arena = arena,
                .owner = null,
                .req = .{
                    .method = .GET,
                    .url = url,
                    .origin = null,
                    .credentials_mode = .omit,
                    .request_mode = .no_cors,
                    .resource_type = .document,
                    .shutdown_callback = noopShutdown,
                    .ctx = undefined,
                    .throttle = throttle,
                },
                .client = c,
                .id = id,
                .start_time = 0,
            };
            try c.transfers.putNoClobber(testing.allocator, transfer.id, transfer);
            return transfer;
        }
    };

    // First navigation to a host goes straight through.
    const a1 = try Helper.newTransfer(&client, &factory, 1, "http://a.example.com/1", true);
    try a1.submit();
    try testing.expectEqual(true, a1.state == .queued);
    try testing.expectEqual(0, client.delayed_count);

    // Later ones to the same host wait, in reservation order.
    const a2 = try Helper.newTransfer(&client, &factory, 2, "http://a.example.com/2", true);
    try a2.submit();
    try testing.expectEqual(true, a2.state == .delayed);
    const a3 = try Helper.newTransfer(&client, &factory, 3, "http://A.EXAMPLE.COM/3", true);
    try a3.submit();
    try testing.expectEqual(true, a3.state == .delayed);
    try testing.expectEqual(true, a2._run_at < a3._run_at);

    // Other hosts are independent, and non-throttled requests never wait.
    const b1 = try Helper.newTransfer(&client, &factory, 4, "http://b.example.com/1", true);
    try b1.submit();
    try testing.expectEqual(true, b1.state == .queued);
    const b2 = try Helper.newTransfer(&client, &factory, 5, "http://b.example.com/2", true);
    try b2.submit();
    try testing.expectEqual(true, b2.state == .delayed);
    const a4 = try Helper.newTransfer(&client, &factory, 6, "http://a.example.com/sub", false);
    try a4.submit();
    try testing.expectEqual(true, a4.state == .queued);

    // delayed_queue is ordered by _run_at: a2 <= b2 < a3
    try testing.expectEqual(3, client.delayed_count);
    try testing.expectEqual(3, client.activity().http);
    {
        var node = client.delayed_queue.first;
        var order: [3]u32 = undefined;
        for (&order) |*o| {
            const t: *Transfer = @fieldParentPtr("_node", node.?);
            o.* = t.id;
            node = node.?.next;
        }
        try testing.expectEqual(null, node);
        try testing.expectEqual(.{ 2, 5, 3 }, order);
    }

    // The tick's poll never sleeps past the next slot.
    const clamped = client.clampToDelayed(200);
    try testing.expectEqual(true, clamped <= 200);
    // and nothing is due yet
    try client.startPending();
    try testing.expectEqual(3, client.delayed_count);

    // Tearing down a delayed transfer unlinks it.
    b2.deinit();
    try testing.expectEqual(2, client.delayed_count);

    // Once its time comes, a delayed transfer enters the pipeline.
    a2._run_at = 0;
    try client.startPending();
    try testing.expectEqual(true, a2.state == .queued);
    try testing.expectEqual(true, a3.state == .delayed);
    try testing.expectEqual(1, client.delayed_count);
    try testing.expectEqual(a3, @as(*Transfer, @fieldParentPtr("_node", client.delayed_queue.first.?)));

    for ([_]*Transfer{ a1, a2, a3, b1, a4 }) |t| {
        t.deinit();
    }
    try testing.expectEqual(0, client.delayed_count);
    try testing.expectEqual(null, client.delayed_queue.first);
    try testing.expectEqual(null, client.pending_queue.first);
}

test "HttpClient: transfers over a host's cap wait for it without a handle" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();

    var net: Network = undefined;
    net.cache = Cache.noop;
    net.adblocker = null;
    net.web_bot_auth = null;
    net.rate_limiter = null;
    net.config = &testing.test_config;
    net.available = .{};
    net.conn_mutex = .init;

    var client: Client = undefined;
    initTestClient(&client, &factory);
    defer client.processGraveyard();
    client.network = &net;
    defer client.transfers.deinit(testing.allocator);
    defer client.hosts.deinit(testing.allocator);

    const Helper = struct {
        fn newTransfer(c: *Client, p: *ArenaFactory, id: u32, url: [:0]const u8) !*Transfer {
            const arena = try p.acquire("test");
            const transfer = try arena.create(Transfer);
            transfer.* = .{
                .arena = arena,
                .owner = null,
                .req = .{
                    .method = .GET,
                    .url = url,
                    .origin = null,
                    .credentials_mode = .omit,
                    .request_mode = .no_cors,
                    .resource_type = .script,
                    .shutdown_callback = noopShutdown,
                    .ctx = undefined,
                },
                .client = c,
                .id = id,
                .start_time = 0,
            };
            try c.transfers.putNoClobber(testing.allocator, transfer.id, transfer);
            return transfer;
        }
    };

    const max = testing.test_config.httpMaxHostOpen();

    var active: [64]*Transfer = undefined;
    for (active[0..max], 0..) |*t, i| {
        t.* = try Helper.newTransfer(&client, &factory, @intCast(100 + i), "http://slow.example.com/script.js");
        try client.claimHost(t.*);
    }
    const host = client.hosts.get("http://slow.example.com").?;
    try testing.expectEqual(max, host.active);

    const w1 = try Helper.newTransfer(&client, &factory, 1, "http://slow.example.com/1");
    try w1.submit();
    const w2 = try Helper.newTransfer(&client, &factory, 2, "http://slow.example.com/2");
    try w2.submit();
    const w3 = try Helper.newTransfer(&client, &factory, 3, "http://slow.example.com/3");
    try w3.submit();
    try testing.expectEqual(true, w1.state == .queued and w1._waiting_on == host);
    try testing.expectEqual(true, w3.state == .queued and w3._waiting_on == host);
    try testing.expectEqual(null, client.pending_queue.first);
    try testing.expectEqual(3, client.host_waiting_count);
    try testing.expectEqual(true, client.activity().pending);

    w2.deinit();
    try testing.expectEqual(2, client.host_waiting_count);

    client.releaseHost(active[0]);
    try testing.expectEqual(null, w1._waiting_on);
    try testing.expectEqual(true, w1.state == .queued);
    try testing.expectEqual(&w1._node, client.pending_queue.last.?);
    try testing.expectEqual(host, w3._waiting_on.?);

    const other = try Helper.newTransfer(&client, &factory, 4, "http://slow.example.com:8080/1");
    try other.submit();
    try testing.expectEqual(null, other._waiting_on);
    try testing.expectEqual(&other._node, client.pending_queue.last.?);

    try client.claimHost(active[0]);
    try client.startPending();
    try testing.expectEqual(host, w1._waiting_on.?);
    try testing.expectEqual(&w1._node, host.waiting.first.?);
    try testing.expectEqual(&other._node, client.pending_queue.first.?);

    client.markMultiplexed(active[0]);
    try testing.expectEqual(0, client.host_waiting_count);
    try testing.expectEqual(null, w3._waiting_on);
    try testing.expectEqual(null, client.fullHost(w3));

    for ([_]*Transfer{ w1, w3, other }) |t| {
        t.deinit();
    }
    for (active[0..max]) |t| {
        client.releaseHost(t);
        t.deinit();
    }
    try testing.expectEqual(null, client.pending_queue.first);
    try testing.expectEqual(0, client.host_waiting_count);

    try testing.expectEqual(host, client.hosts.get("http://slow.example.com").?);
    try testing.expectEqual(0, host.active);
    const plain = try Helper.newTransfer(&client, &factory, 5, "https://plain.example.com/");
    try client.claimHost(plain);
    try testing.expectEqual(2, client.hosts.count());
    client.releaseHost(plain);
    plain.deinit();
    try testing.expectEqual(1, client.hosts.count());

    client.allocator.free(host.key);
    client.allocator.destroy(host);
}

test "HttpClient: bodyless status announcing a body" {
    try testing.expectEqual(true, Transfer.announcesBody("Content-Length: 11\r\n"));
    try testing.expectEqual(true, Transfer.announcesBody("content-length:11\r\n"));
    try testing.expectEqual(true, Transfer.announcesBody("Transfer-Encoding: chunked\r\n"));
    // Nothing good comes of reusing a connection whose framing we can't read.
    try testing.expectEqual(true, Transfer.announcesBody("Content-Length: nope\r\n"));

    try testing.expectEqual(false, Transfer.announcesBody("Content-Length: 0\r\n"));
    try testing.expectEqual(false, Transfer.announcesBody("Content-Type: text/html\r\n"));
    try testing.expectEqual(false, Transfer.announcesBody("\r\n"));
}

// Fetches `url` with the test browser's client and returns the
// encodedDataLength it reports in http_request_done (CDP's loadingFinished).
const EncodedLength = struct {
    reported: ?usize = null,
    bytes_received: usize = 0,

    fn onRequestDone(ctx: *anyopaque, msg: *const Notification.RequestDone) !void {
        const self: *EncodedLength = @ptrCast(@alignCast(ctx));
        self.reported = msg.encoded_data_length;
        self.bytes_received = msg.transfer.res.bytes_received;
    }

    fn fetch(self: *EncodedLength, url: [:0]const u8, partial: ?u32) !usize {
        const notification = try Notification.init(testing.allocator);
        defer notification.deinit();
        try notification.register(.http_request_done, self, onRequestDone);

        const client = &testing.test_browser.http_client;
        self.reported = null;
        try client.request(.{
            .method = .GET,
            .url = url,
            .origin = null,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = .xhr,
            .partial = partial,
            .notification = notification,
            .shutdown_callback = noopShutdown,
        }, null);
        for (0..250) |_| {
            if (self.reported != null) break;
            _ = try client.tick(20);
        }
        // The delivering tick retired the transfer; the next one releases it.
        _ = try client.tick(0);
        return self.reported orelse error.NotReported;
    }
};

test "HttpClient: encodedDataLength of an early-stopped partial fetch is the bytes that arrived" {
    const large = testing.raw_responses.large;
    var e: EncodedLength = .{};
    const reported = try e.fetch("http://127.0.0.1:9582/raw/large", 16 * 1024);
    try testing.expect(e.bytes_received < large.body.len);
    try testing.expectEqual(large.head.len + e.bytes_received, reported);
}

test "HttpClient: encodedDataLength of a cache hit is the stored body, of a revalidation the 304's bytes" {
    const client = &testing.test_browser.http_client;
    var cache: Cache = .{ .kind = .{ .sqlite = try @import("cache/SqliteCache.zig").init(testing.allocator, .memory, 0, false) } };
    defer cache.deinit();
    const previous = client.cache;
    client.cache = &cache;
    defer client.cache = previous;

    const raw = testing.raw_responses;
    var e: EncodedLength = .{};
    _ = try e.fetch("http://127.0.0.1:9582/raw/cacheable", null);
    try testing.expectEqual(raw.cacheable.body.len, try e.fetch("http://127.0.0.1:9582/raw/cacheable", null));

    _ = try e.fetch("http://127.0.0.1:9582/raw/revalidated", null);
    try testing.expectEqual(raw.not_modified.head.len, try e.fetch("http://127.0.0.1:9582/raw/revalidated", null));
}

test "HttpClient: privatecache caches Set-Cookie responses" {
    const client = &testing.test_browser.http_client;
    const previous = client.cache;
    defer client.cache = previous;

    inline for (.{ .{ false, "skip" }, .{ true, "strip" } }) |mode| {
        var cache: Cache = .{
            .kind = .{ .sqlite = try @import("cache/SqliteCache.zig").init(testing.allocator, .memory, 0, mode[0]) },
            .private_cache = mode[0],
        };
        defer cache.deinit();
        client.cache = &cache;

        try testing.htmlRunner("net/cache_set_cookie_" ++ mode[1] ++ ".html", .{});
    }
}

test "HttpClient: a cors-mode fetch is blocked even when the response is a cache hit" {
    const client = &testing.test_browser.http_client;
    const previous = client.cache;
    defer client.cache = previous;

    var cache: Cache = .{ .kind = .{ .sqlite = try @import("cache/SqliteCache.zig").init(testing.allocator, .memory, 0, false) } };
    defer cache.deinit();
    client.cache = &cache;

    try testing.htmlRunner("net/cache_cors.html", .{});
}

test "HttpClient: a Range request and a URL with userinfo skip the cache" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();
    var client: Client = undefined;
    initTestClient(&client, &factory);
    var cache: Cache = .{ .kind = .{ .sqlite = try @import("cache/SqliteCache.zig").init(testing.allocator, .memory, 0, false) } };
    defer cache.deinit();
    client.cache = &cache;

    // A miss tags the request to be stored: one that skips the cache stays untagged.
    const cases = [_]struct { url: [:0]const u8, range: bool, intent: std.meta.Tag(CacheIntent) }{
        .{ .url = "http://example.com/", .range = false, .intent = .store },
        .{ .url = "http://example.com/", .range = true, .intent = .none },
        .{ .url = "http://u:p@example.com/", .range = false, .intent = .none },
        .{ .url = "http://u@example.com/", .range = false, .intent = .none },
    };
    for (cases) |case| {
        const arena = try factory.acquire("test");
        defer arena.release();
        var transfer = testTransfer(arena);
        transfer.req.url = case.url;
        if (case.range) try transfer.setHeader("Range", "bytes=0-3", .{});
        try testing.expectEqual(false, try client.cacheLookup(&transfer));
        try testing.expectEqual(case.intent, std.meta.activeTag(transfer._cache_intent));
    }
}

test "HttpClient: Vary sees the jar's cookies" {
    var factory = ArenaFactory.init(testing.allocator);
    defer factory.deinit();
    var client: Client = undefined;
    initTestClient(&client, &factory);
    var cache: Cache = .{ .kind = .{ .sqlite = try @import("cache/SqliteCache.zig").init(testing.allocator, .memory, 0, false) } };
    defer cache.deinit();
    client.cache = &cache;

    const arena = try factory.acquire("test");
    defer arena.release();
    var transfer = testTransfer(arena);
    transfer.req.credentials_mode = .include;
    transfer.cookie_origin = .{ .url = transfer.req.url };
    var jar = CookieJar.init(testing.allocator, null);
    defer jar.deinit();
    try jar.populateFromResponse(transfer.req.url, "who=a");
    transfer.cookie_jar = &jar;
    try transfer.setHeader("Accept", "text/html", .{});
    _ = try client.cacheLookup(&transfer);

    const headers = try transfer.cacheRequestHeaders();
    try testing.expectEqual(2, headers.len);
    try testing.expectEqual("Accept", headers[0].name);
    try testing.expectEqual("text/html", headers[0].value);
    try testing.expectEqual("cookie", headers[1].name);
    try testing.expectEqual("who=a", headers[1].value);
}
