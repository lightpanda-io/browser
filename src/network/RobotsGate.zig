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

// robots.txt gate for the HttpClient request pipeline. Answers allow/deny
// from the robot store; on a store miss it parks the transfer, coalesces
// concurrent requests for the same robots.txt behind a single internal
// fetch, and resumes (or fails) the parked transfers when it resolves.

const std = @import("std");
const lp = @import("lightpanda");

const URL = @import("../browser/URL.zig");

const http = @import("http.zig");
const Robots = @import("Robots.zig");
const Network = @import("Network.zig");
const HttpClient = @import("HttpClient.zig");
const SingleFlight = @import("SingleFlight.zig");

const log = lp.log;
const Transfer = HttpClient.Transfer;

const RobotsGate = @This();

network: *Network,
single_flight: SingleFlight,

pub const Result = enum { allowed, blocked, robots_unreachable, pending };

const fetch_timeout_ms = 5000;

pub fn deinit(self: *RobotsGate) void {
    self.single_flight.deinit();
}

pub fn check(self: *RobotsGate, transfer: *Transfer) !Result {
    const url = transfer.req.url;
    const robots_url = try URL.getRobotsUrl(transfer.arena.allocator(), url);
    const path = try robotsPath(transfer.arena.allocator(), url);

    if (self.network.robot_store.checkPath(robots_url, path)) |decision| {
        switch (decision) {
            .allowed => return .allowed,
            .blocked => {
                log.debug(.http, "blocked by robots", .{ .url = url });
                return .blocked;
            },
            .robots_unreachable => {
                log.debug(.http, "robots.txt unreachable", .{ .url = url });
                return .robots_unreachable;
            },
        }
    }

    try self.fetchThenResume(robots_url, transfer);
    return .pending;
}

// RFC 9309 2.2.2: rules match the path and the query, never the fragment.
fn robotsPath(allocator: std.mem.Allocator, url: [:0]const u8) ![]const u8 {
    const path = URL.getPathname(url);
    const search = URL.getSearch(url);
    if (search.len == 0) {
        return path;
    }
    return std.mem.concat(allocator, u8, &.{ path, search });
}

// A parked transfer is dying out-of-band (abort, owner teardown) — unlink
// it so the robots.txt resolution doesn't touch freed memory. The map entry
// stays: the in-flight fetch owns it (the key lives on the fetch's context
// arena) and still resolves the remaining waiters.
pub fn remove(self: *RobotsGate, transfer: *Transfer) void {
    self.single_flight.remove(transfer);
}

fn fetchThenResume(self: *RobotsGate, robots_url: [:0]const u8, transfer: *Transfer) !void {
    const client = transfer.client;

    const result = try self.single_flight.enter(robots_url, transfer, .robots);
    if (result == .queued) return;
    errdefer {
        self.single_flight.discard(robots_url);
        transfer.unpark();
    }

    const arena = try client.arena_factory.acquire("RobotsGate.RobotsContext");
    errdefer arena.release();

    const owned_url = try arena.dupeSentinel(u8, robots_url, 0);
    const robots_ctx = try arena.create(RobotsContext);
    robots_ctx.* = .{
        .gate = self,
        .arena = arena,
        .robots_url = owned_url,
    };

    log.debug(.browser, "fetching robots.txt", .{ .robots_url = owned_url });

    // Ownerless: no cookies, credentials, or headers. We attribute to the
    // parent for CDP correlation
    const http_timeout_ms = client.network.config.httpTimeout();
    const fetch_transfer = try client.newRequest(.{
        .url = owned_url,
        .method = .GET,
        .internal = true,
        .resource_type = .fetch,
        .frame_id = transfer.req.frame_id,
        .document_frame_id = transfer.req.document_frame_id,
        .root_frame_id = transfer.req.root_frame_id,
        .loader_id = transfer.req.loader_id,
        .notification = transfer.req.notification,
        .origin = null,
        .credentials_mode = .omit,
        .request_mode = .no_cors,
        .timeout_ms = if (http_timeout_ms == 0) fetch_timeout_ms else @min(fetch_timeout_ms, http_timeout_ms),
        .ctx = robots_ctx,
        .header_callback = RobotsContext.headerCallback,
        .done_callback = RobotsContext.doneCallback,
        .error_callback = RobotsContext.errorCallback,
        .shutdown_callback = RobotsContext.shutdownCallback,
    }, null);

    // From here the fetch owns the pending entry and the context arena. If
    // submit fails it fires error_callback — possibly synchronously, right
    // here — which resolves the waiters (fail-open, may already have resumed
    // `transfer`) and releases the arena. So there is nothing to unwind
    // locally and the errdefers above must not run: swallow the error.
    fetch_transfer.submit() catch {};
}

const Outcome = union(enum) {
    allowed,
    robots_unreachable,
    robots_timed_out,
    robots: Robots.Robots,
    challenged,
};

// The robots.txt fetch resolved: hand every waiter back to the pipeline,
// each judged against its own path. No store entry (fetch failed, or a 200
// whose body never got parsed) fails open.
fn flushPending(self: *RobotsGate, robots_url: []const u8, outcome: Outcome) void {
    var queued = self.single_flight.take(robots_url) orelse return;
    defer queued.deinit(self.single_flight.allocator);

    for (queued.items) |transfer| {
        transfer.unpark();

        const decision: Robots.RobotStore.Decision = switch (outcome) {
            .allowed => .allowed,
            .robots_unreachable, .robots_timed_out => .robots_unreachable,
            .robots => |r| blk: {
                const path = robotsPath(transfer.arena.allocator(), transfer.req.url) catch |err| {
                    transfer.failAsync(err);
                    continue;
                };
                break :blk if (r.isAllowed(path)) .allowed else .blocked;
            },
            .challenged => {
                lp.metrics.robots_access.incr(.deny);
                transfer.failAsync(error.BotChallenge);
                continue;
            },
        };

        switch (decision) {
            .allowed => {},
            .blocked => {
                lp.metrics.robots_access.incr(.deny);
                log.debug(.http, "blocked by robots", .{ .url = transfer.req.url });
                transfer.failAsync(error.RobotsBlocked);
                continue;
            },
            .robots_unreachable => {
                lp.metrics.robots_access.incr(.deny);
                log.debug(.http, "robots.txt unreachable", .{ .url = transfer.req.url });
                transfer.failAsync(error.RobotsUnreachable);
                continue;
            },
        }
        // Hand back to the pipeline; the robots gate is the last step
        // before the network. If it fails while we still own the transfer,
        // clean up here.
        lp.metrics.robots_access.incr(.allow);
        transfer.client.resumeAfterRobots(transfer) catch |e| {
            transfer.abortPipelineError(e);
        };
    }
}

const RobotsContext = struct {
    gate: *RobotsGate,
    arena: *lp.Arena,
    robots_url: [:0]const u8,
    status: u16 = 0,
    challenge: ?HttpClient.BotChallenge = null,

    fn headerCallback(transfer: *Transfer) anyerror!Transfer.HeaderResult {
        const self: *RobotsContext = @ptrCast(@alignCast(transfer.req.ctx));
        if (transfer.res.header) |hdr| {
            log.debug(.browser, "robots status", .{ .status = hdr.status, .robots_url = self.robots_url });
            self.status = hdr.status;
        }
        self.challenge = transfer.botChallenge();
        lp.metrics.robots_status.incr(http.statusCategory(self.status));
        return .proceed;
    }

    fn doneCallback(transfer: *Transfer) anyerror!void {
        const self: *RobotsContext = @ptrCast(@alignCast(transfer.req.ctx));
        const robots_url = self.robots_url;
        const network = self.gate.network;

        if (self.challenge) |challenge| {
            // Nothing here can solve it, but the challenge might be gone by
            // the next request, so don't cache it.
            log.warn(.http, "robots.txt bot challenge", .{
                .url = robots_url,
                .status = self.status,
                .provider = challenge,
            });
            self.settle(.{ .outcome = .challenged, .cache = false });
            return;
        }

        switch (self.status) {
            200 => {
                const body = transfer.responseBody();
                if (body.len == 0) {
                    // Empty robots.txt means we can short-circuit the allowed path.
                    self.settle(.{ .outcome = .allowed });
                    return;
                }

                const robots = network.robot_store.robotsFromBytes(
                    network.config.http_headers.user_agent,
                    body,
                ) catch |err| {
                    // We only return an error if an allocation or something fails.
                    // Our parser does already leniently handle malformed input and takes whichever rules it can parse.
                    // On this case of an allocation failure, it is our fault so we treat robots.txt as unreachable.
                    log.debug(.browser, "error while parsing robots.txt", .{ .robots_url = robots_url, .err = err });
                    self.settle(.{ .outcome = .robots_unreachable });
                    return;
                };

                // BE CAREFUL: robots can be invalidated after this call
                self.settle(.{ .outcome = .{ .robots = robots } });
            },
            // Unauthorized/Forbidden: keep blocking since we can't verify permissions,
            // but distinguish from explicit robots.txt rules via RobotsUnreachable.
            401, 403 => {
                log.debug(.http, "robots.txt access denied", .{
                    .url = robots_url,
                    .status = self.status,
                });
                self.settle(.{ .outcome = .robots_unreachable });
            },
            // RFC9309: Unavailable (400-499, excluding 401/403) means that we may access any resources on the server.
            400, 402, 404...499 => {
                log.debug(.http, "robots.txt unavailable", .{
                    .url = robots_url,
                    .status = self.status,
                });
                self.settle(.{ .outcome = .allowed });
            },
            // RFC9309: Unreachable (500-599) means that we are completely disallowed.
            500...599 => {
                log.debug(.http, "robots.txt unreachable", .{
                    .url = robots_url,
                    .status = self.status,
                });
                self.settle(.{ .outcome = .robots_unreachable });
            },
            else => {
                log.debug(.http, "unexpected status on robots", .{
                    .url = robots_url,
                    .status = self.status,
                });
                self.settle(.{ .outcome = .robots_unreachable });
            },
        }
    }

    fn errorCallback(ctx_ptr: *anyopaque, err: anyerror) void {
        const self: *RobotsContext = @ptrCast(@alignCast(ctx_ptr));

        if (err == error.OperationTimedout) {
            log.debug(.http, "robots fetch timed out", .{ .url = self.robots_url });
            self.settle(.{ .outcome = .robots_timed_out });
            return;
        }

        log.debug(.http, "robots fetch failed", .{ .err = err });
        self.settle(.{
            .outcome = .allowed,
            .cache = false,
        });
    }

    fn shutdownCallback(ctx_ptr: *anyopaque) void {
        const self: *RobotsContext = @ptrCast(@alignCast(ctx_ptr));

        log.debug(.http, "robots fetch shutdown", .{});
        const gate = self.gate;
        const arena = self.arena;
        gate.single_flight.discard(self.robots_url);
        arena.release();
    }

    const SettleOptions = struct {
        outcome: RobotsGate.Outcome,
        cache: bool = true,
    };

    fn settle(self: *RobotsContext, options: SettleOptions) void {
        const arena = self.arena;
        defer arena.release();

        const gate = self.gate;
        const network = gate.network;

        gate.flushPending(self.robots_url, options.outcome);

        if (options.cache) {
            switch (options.outcome) {
                .allowed => network.robot_store.putAllowed(self.robots_url) catch |err| {
                    log.warn(.browser, "cache robots decision", .{ .url = self.robots_url, .err = err });
                },
                .robots_unreachable => network.robot_store.putUnreachable(self.robots_url) catch |err| {
                    log.warn(.browser, "cache robots decision", .{ .url = self.robots_url, .err = err });
                },
                .robots_timed_out => network.robot_store.putTimedOut(self.robots_url) catch |err| {
                    log.warn(.browser, "cache robots decision", .{ .url = self.robots_url, .err = err });
                },
                .robots => |r| network.robot_store.put(self.robots_url, r) catch |err| {
                    log.warn(.browser, "cache robots rules", .{ .url = self.robots_url, .err = err });
                },
                .challenged => {},
            }
        }
    }
};

const testing = @import("../testing.zig");
const ArenaFactory = @import("../ArenaFactory.zig");

const robots_test_url = "http://example.com/robots.txt";

// Drives the RobotsContext callbacks by hand. There's no connection available,
// so an allowed transfer ends up .queued.
const TestGate = struct {
    factory: ArenaFactory,
    arena: *lp.Arena,
    network: Network,
    client: HttpClient,

    fn init(self: *TestGate) !void {
        self.factory = .init(testing.allocator);
        errdefer self.factory.deinit();
        self.arena = try self.factory.acquire("test");

        self.network = undefined;
        self.network.config = &testing.test_config;
        self.network.robot_store = .init(testing.allocator, 32);
        self.network.available = .{};
        self.network.conn_mutex = .init;

        self.client = undefined;
        self.client.network = &self.network;
        self.client.pending_queue = .{};
        self.client.hosts = .empty;
        self.client.host_waiting_count = 0;
        self.client.dispatch_queue = .{};
        self.client.dispatch_count = 0;
        self.client.robots = .{
            .network = &self.network,
            .single_flight = .init(testing.allocator),
        };
    }

    fn deinit(self: *TestGate) void {
        self.client.robots.deinit();
        self.network.robot_store.deinit();
        self.arena.release();
        self.factory.deinit();
    }

    fn newTransfer(self: *TestGate, url: [:0]const u8) !*Transfer {
        const transfer = try self.arena.create(Transfer);
        transfer.* = .{
            .arena = self.arena,
            .owner = null,
            .req = .{
                .method = .GET,
                .url = url,
                .origin = null,
                .credentials_mode = .omit,
                .request_mode = .no_cors,
                .resource_type = .document,
                .shutdown_callback = HttpClient.noopShutdown,
            },
            .client = &self.client,
            .id = 1,
            .start_time = 0,
        };
        return transfer;
    }

    fn park(self: *TestGate, url: [:0]const u8) !*Transfer {
        const transfer = try self.newTransfer(url);
        _ = try self.client.robots.single_flight.enter(robots_test_url, transfer, .robots);
        return transfer;
    }

    // Released by whichever callback settles it.
    fn newContext(self: *TestGate) !*RobotsContext {
        const arena = try self.factory.acquire("test.RobotsContext");
        errdefer arena.release();

        const ctx = try arena.create(RobotsContext);
        ctx.* = .{
            .gate = &self.client.robots,
            .arena = arena,
            .robots_url = robots_test_url,
        };
        return ctx;
    }

    fn respond(self: *TestGate, status: u16, headers: []const http.Header, body: []const u8) !void {
        const fetch = try self.newTransfer(robots_test_url);
        fetch.res.header = .{ .url = robots_test_url, .status = status, .redirect_count = 0 };
        fetch.res.headers = headers;
        fetch.res.buffer = .init(self.arena.allocator());
        try fetch.res.buffer._list.appendSlice(self.arena.allocator(), body);

        fetch.req.ctx = try self.newContext();
        _ = try RobotsContext.headerCallback(fetch);
        try RobotsContext.doneCallback(fetch);
    }

    // A null `err` means the transfer was allowed.
    fn expectSettled(self: *TestGate, transfer: *const Transfer, err: ?anyerror) !void {
        try testing.expectEqual(0, self.client.robots.single_flight.count());
        if (err) |e| {
            try testing.expect(transfer.state == .buffered);
            try testing.expectEqual(1, transfer._events.items.len);
            try testing.expectEqual(e, transfer._events.items[0].err);
        } else {
            try testing.expect(transfer.state == .queued);
            try testing.expectEqual(0, transfer._events.items.len);
        }
    }
};

test "RobotsGate: robots.txt status" {
    // the bot challenges
    testing.expectLog(&.{ .http, .http, .http });

    const Case = struct {
        status: u16,
        headers: []const http.Header = &.{},
        err: ?anyerror = null,
        // null when the outcome isn't cached
        cached: ?Robots.RobotStore.Decision,
    };
    const cases = [_]Case{
        // an empty body
        .{ .status = 200, .cached = .allowed },

        .{ .status = 401, .err = error.RobotsUnreachable, .cached = .robots_unreachable },
        .{ .status = 403, .err = error.RobotsUnreachable, .cached = .robots_unreachable },
        // cloudflare, but not a challenge
        .{ .status = 403, .headers = &.{.{ .name = "server", .value = "cloudflare" }}, .err = error.RobotsUnreachable, .cached = .robots_unreachable },

        .{ .status = 400, .cached = .allowed },
        .{ .status = 402, .cached = .allowed },
        .{ .status = 404, .cached = .allowed },
        // a WAF action other than a challenge
        .{ .status = 405, .headers = &.{.{ .name = "x-amzn-waf-action", .value = "block" }}, .cached = .allowed },
        .{ .status = 429, .cached = .allowed },
        .{ .status = 499, .cached = .allowed },

        .{ .status = 500, .err = error.RobotsUnreachable, .cached = .robots_unreachable },
        .{ .status = 599, .err = error.RobotsUnreachable, .cached = .robots_unreachable },
        .{ .status = 300, .err = error.RobotsUnreachable, .cached = .robots_unreachable },
        .{ .status = 999, .err = error.RobotsUnreachable, .cached = .robots_unreachable },

        .{ .status = 403, .headers = &.{.{ .name = "cf-mitigated", .value = "challenge" }}, .err = error.BotChallenge, .cached = null },
        .{ .status = 429, .headers = &.{.{ .name = "x-vercel-mitigated", .value = "challenge" }}, .err = error.BotChallenge, .cached = null },
        .{ .status = 405, .headers = &.{.{ .name = "x-amzn-waf-action", .value = "challenge" }}, .err = error.BotChallenge, .cached = null },
    };

    for (cases) |case| {
        errdefer std.debug.print("robots.txt status: {d}\n", .{case.status});

        var gate: TestGate = undefined;
        try gate.init();
        defer gate.deinit();

        const transfer = try gate.park("http://example.com/page");
        try gate.respond(case.status, case.headers, "");

        try gate.expectSettled(transfer, case.err);
        try testing.expectEqual(case.cached, gate.network.robot_store.checkPath(robots_test_url, "/page"));
    }
}

test "RobotsGate: cached unreachable robots.txt" {
    var gate: TestGate = undefined;
    try gate.init();
    defer gate.deinit();

    try gate.network.robot_store.putUnreachable(robots_test_url);
    const transfer = try gate.newTransfer("http://example.com/page");
    try testing.expectEqual(.robots_unreachable, try gate.client.robots.check(transfer));
}

test "RobotsGate: each waiter is judged against its own path" {
    var gate: TestGate = undefined;
    try gate.init();
    defer gate.deinit();

    const blocked = try gate.park("http://example.com/private/secret");
    const allowed = try gate.park("http://example.com/public/page");
    try gate.respond(200, &.{}, "User-Agent: *\nDisallow: /private/\n");

    try gate.expectSettled(blocked, error.RobotsBlocked);
    try gate.expectSettled(allowed, null);

    const cached = try gate.newTransfer("http://example.com/private/other");
    try testing.expectEqual(.blocked, try gate.client.robots.check(cached));
}

test "RobotsGate: rules match the query string" {
    var gate: TestGate = undefined;
    try gate.init();
    defer gate.deinit();

    const by_query = try gate.park("http://example.com/page?title=X#frag");
    const allowed_query = try gate.park("http://example.com/w/load.php?modules=site");
    const no_query = try gate.park("http://example.com/w/load.php");
    try gate.respond(200, &.{}, "User-Agent: *\nDisallow: /*?title=\nAllow: /w/load.php?\nDisallow: /w/\n");

    try gate.expectSettled(by_query, error.RobotsBlocked);
    try gate.expectSettled(allowed_query, null);
    try gate.expectSettled(no_query, error.RobotsBlocked);

    const cached = try gate.newTransfer("http://example.com/other?title=Y");
    try testing.expectEqual(.blocked, try gate.client.robots.check(cached));
    const cached_plain = try gate.newTransfer("http://example.com/other");
    try testing.expectEqual(.allowed, try gate.client.robots.check(cached_plain));
}

test "RobotsGate: failed robots.txt fetch allows without caching" {
    var gate: TestGate = undefined;
    try gate.init();
    defer gate.deinit();

    const transfer = try gate.park("http://example.com/page");
    RobotsContext.errorCallback(try gate.newContext(), error.CouldntConnect);

    try gate.expectSettled(transfer, null);
    try testing.expectEqual(null, gate.network.robot_store.checkPath(robots_test_url, "/page"));
}
