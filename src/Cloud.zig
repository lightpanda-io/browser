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

//! Lightpanda Cloud: the agent and decision models through the Lightpanda
//! gateway, on the user's LIGHTPANDA_TOKEN. The gateway's `/v1/config` names
//! the protocol and route for each. `App` loads it once per process.

const std = @import("std");
const zenai = @import("zenai");
const lp = @import("lightpanda");

const log = lp.log;
const Route = zenai.gateway.Route;

const Cloud = @This();

arena: std.heap.ArenaAllocator,
gateway: zenai.gateway.Gateway,
config: Config,
/// The agent model's endpoint, or `error.UnsupportedProtocol` when this
/// version can't speak the agent route's protocol.
agent: error{UnsupportedProtocol}!zenai.provider.Endpoint,
/// The decisions route; null when this version can't speak it.
decisions: ?zenai.decisions.Pool.Credentials,
/// The decisions route in Gemini, for when the decision provider is forced
/// to it; null when the gateway doesn't serve decisions in Gemini.
gemini_decisions: ?zenai.decisions.Pool.Credentials,

pub const token_env_var_name = "LIGHTPANDA_TOKEN";
const gateway_url_env_var_name = "LIGHTPANDA_GATEWAY_URL";
const default_gateway_url = "https://llm.lightpanda.io";

/// Sent on every gateway call: the gateway counts traffic and decides
/// deprecation per version.
const version_headers = [_]std.http.Header{.{ .name = "X-Lightpanda-Version", .value = lp.build_config.version }};

const capture_headers = [_][]const u8{ "x-lightpanda-error", "x-lightpanda-resets-at", "x-lightpanda-model" };

pub fn token() ?[:0]const u8 {
    const t = zenai.provider.envGet(lp.environ(), token_env_var_name) orelse return null;
    return if (t.len == 0) null else t;
}

pub fn gatewayUrl() []const u8 {
    const url = zenai.provider.envGet(lp.environ(), gateway_url_env_var_name) orelse return default_gateway_url;
    return std.mem.trimEnd(u8, url, "/");
}

/// `/v1/config`.
pub const Config = struct {
    agent: Route,
    decisions: Route,
    /// Set when the gateway will stop serving this version.
    deprecation: ?struct {
        /// When it stops, as the gateway words it.
        sunset: ?[]const u8 = null,
    } = null,
};

/// Null without LIGHTPANDA_TOKEN, or when neither the gateway nor the cache in
/// `app_dir` has a config (the cause is logged). Warns when the gateway marks
/// this version deprecated.
pub fn load(allocator: std.mem.Allocator, app_dir: ?[]const u8, http_client: ?*std.http.Client) error{OutOfMemory}!?Cloud {
    const api_token = token() orelse return null;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const gateway: zenai.gateway.Gateway = .{
        .url = gatewayUrl(),
        .key = api_token,
        .extra_headers = &version_headers,
        .capture_headers = &capture_headers,
    };
    const config = gateway.config(Config, lp.io, a, .{
        .path = "/v1/config",
        .cache_path = if (app_dir) |dir| try std.fs.path.join(a, &.{ dir, "lightpanda-gateway.json" }) else null,
        .http_client = http_client,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GatewayUnavailable => {
            arena.deinit();
            return null;
        },
    };
    if (config.deprecation) |d| {
        log.warn(.app, "lightpanda version deprecated", .{ .sunset = d.sunset orelse "soon", .hint = "update lightpanda" });
    }
    const agent: error{UnsupportedProtocol}!zenai.provider.Endpoint = agentEndpoint(a, gateway, config) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedProtocol => error.UnsupportedProtocol,
    };
    return .{
        .arena = arena,
        .gateway = gateway,
        .config = config,
        .agent = agent,
        .decisions = try decisionCredentials(a, gateway, decisionRoute(config, null)),
        .gemini_decisions = try decisionCredentials(a, gateway, decisionRoute(config, .gemini)),
    };
}

pub fn deinit(self: *Cloud) void {
    self.arena.deinit();
}

/// The decisions route, or with Gemini `forced`, a route that speaks it. Wins
/// over TYPESAFE_API_KEY; null leaves the env keys to answer.
pub fn decisionsFor(self: *const Cloud, forced: ?zenai.decisions.Provider) ?zenai.decisions.Pool.Credentials {
    return if (forced == .gemini) self.gemini_decisions else self.decisions;
}

fn decisionCredentials(arena: std.mem.Allocator, gateway: zenai.gateway.Gateway, route: ?Route) !?zenai.decisions.Pool.Credentials {
    const r = route orelse return null;
    return gateway.decisionCredentials(arena, r) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedProtocol => {
            log.warn(.app, "gateway decisions unsupported", .{ .protocol = r.protocol, .hint = "update lightpanda" });
            return null;
        },
    };
}

/// The gateway serves its `default` alias unless the config names a model.
fn agentEndpoint(arena: std.mem.Allocator, gateway: zenai.gateway.Gateway, config: Config) zenai.gateway.RouteError!zenai.provider.Endpoint {
    var route = config.agent;
    if (route.model == null) route.model = "default";
    return gateway.endpoint(arena, route);
}

/// The decisions route, in Gemini when forced to it; null when the gateway
/// doesn't serve decisions in Gemini.
fn decisionRoute(config: Config, forced: ?zenai.decisions.Provider) ?Route {
    if (forced == .gemini) return config.decisions.speaking("gemini");
    return config.decisions;
}

/// The concrete model the gateway routed the last request to, or null when
/// absent or empty.
pub fn resolvedModel(headers: zenai.http.CapturedHeaders) ?[]const u8 {
    const m = headers.get("x-lightpanda-model") orelse return null;
    return if (m.len == 0) null else m;
}

/// True when the gateway refused the request because the user's or gateway's
/// allowance is used up (so a local API key can take over for the session).
pub fn isQuotaExceeded(headers: zenai.http.CapturedHeaders) bool {
    const code = headers.get("x-lightpanda-error") orelse return false;
    return std.mem.eql(u8, code, "quota_exceeded") or std.mem.eql(u8, code, "capacity_exceeded");
}

/// `/v1/me` response from the gateway.
pub const Me = struct {
    plan: ?[]const u8 = null,
    llm: bool,
    usage: Usage,

    pub const Usage = struct {
        day_micro_usd: i64,
        daily_limit_micro_usd: ?i64 = null,
        month_micro_usd: i64,
        monthly_limit_micro_usd: ?i64 = null,
        month_resets_at: []const u8,
    };
};

/// Fetch the caller's plan and spend from `{gateway.url}/v1/me`, allocated in `arena`.
pub fn fetchMe(self: *const Cloud, arena: std.mem.Allocator, http_client: ?*std.http.Client) !Me {
    const url = try std.mem.concat(arena, u8, &.{ self.gateway.url, "/v1/me" });
    const uri = try std.Uri.parse(url);
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = try std.Io.net.HostName.fromUri(uri, &host_buf);
    const port = uri.port orelse if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) @as(u16, 443) else 80;
    try zenai.http.probeConnect(lp.io, host, port, 3_000);

    var transport: zenai.http.Transport = .init(lp.io, arena, .{
        .request_timeout_ms = 10_000,
        .retry_policy = .disabled,
        .extra_headers = self.gateway.extra_headers,
        .log_tag = "gateway",
        .http_client = http_client,
    });
    defer transport.deinit();
    var bearer: zenai.http.BearerAuth = .{};
    const response = try transport.getJson(url, &.{try bearer.header(arena, self.gateway.key)}, Me);
    // Not deinit'ed: its strings live in `arena`.
    return response.value;
}

fn formatMicroUsd(buf: []u8, micro_usd: i64) []const u8 {
    const clamped: u64 = if (micro_usd <= 0) 0 else @intCast(micro_usd);
    const cents = clamped / 10_000;
    return std.mem.print(buf, "${d}.{d:0>2}", .{ cents / 100, cents % 100 }) catch "$?";
}

fn formatCap(buf: []u8, spent: i64, limit: ?i64) []const u8 {
    var spent_buf: [32]u8 = undefined;
    const spent_s = formatMicroUsd(&spent_buf, spent);
    const lim = limit orelse return std.mem.print(buf, "{s} (unlimited)", .{spent_s}) catch spent_s;
    var lim_buf: [32]u8 = undefined;
    const lim_s = formatMicroUsd(&lim_buf, lim);
    return std.mem.print(buf, "{s} / {s}", .{ spent_s, lim_s }) catch spent_s;
}

/// Format a one-line summary of `/v1/me` for `/usage`.
pub fn formatUsageLine(buf: []u8, me: Me) []const u8 {
    const plan = me.plan orelse "free";
    var day_buf: [64]u8 = undefined;
    var month_buf: [64]u8 = undefined;
    const day = formatCap(&day_buf, me.usage.day_micro_usd, me.usage.daily_limit_micro_usd);
    const month = formatCap(&month_buf, me.usage.month_micro_usd, me.usage.monthly_limit_micro_usd);
    const at = me.usage.month_resets_at;
    const reset = if (at.len >= 10 and at[4] == '-') at[0..10] else at;
    const suffix = if (me.llm) "" else " · model access off";
    return std.mem.print(buf, "Lightpanda Cloud ({s}): today {s} · month {s} (resets {s}){s}", .{ plan, day, month, reset, suffix }) catch "Lightpanda Cloud";
}

/// What to tell the user about a failure the gateway itself reported, or
/// null when it came from the provider behind it.
pub fn describeError(buf: []u8, headers: zenai.http.CapturedHeaders) ?[]const u8 {
    const code = headers.get("x-lightpanda-error") orelse return null;
    const Code = enum { unauthorized, llm_not_enabled, model_not_allowed, plan_required, rate_limited, quota_exceeded, capacity_exceeded, upstream_rate_limited, route_removed };
    const known = std.meta.stringToEnum(Code, code) orelse return std.mem.print(buf, "Lightpanda gateway: {s}", .{code}) catch code;
    const used_up = "Lightpanda Cloud allowance used up";
    const capacity = "Lightpanda Cloud reached its daily model capacity";
    return switch (known) {
        .unauthorized => "Lightpanda rejected the token; check " ++ token_env_var_name,
        .llm_not_enabled => "model access is off for this Lightpanda token; turn it on in the Lightpanda console",
        .model_not_allowed => "Lightpanda Cloud doesn't serve this model; run /model default",
        .plan_required => "this model needs a paid Lightpanda plan; run /model default",
        .rate_limited => "too many requests to Lightpanda Cloud; wait a moment and retry",
        .quota_exceeded => if (headers.get("x-lightpanda-resets-at")) |at|
            std.mem.print(buf, used_up ++ "; it resets at {s}", .{at}) catch used_up
        else
            used_up,
        .capacity_exceeded => if (headers.get("x-lightpanda-resets-at")) |at|
            std.mem.print(buf, capacity ++ "; it resets at {s}", .{at}) catch capacity
        else
            capacity,
        .upstream_rate_limited => "the model provider is rate-limiting Lightpanda Cloud (not your allowance); retry shortly",
        .route_removed => "Lightpanda Cloud no longer serves this version; update lightpanda",
    };
}

const testing = std.testing;

const test_gateway: zenai.gateway.Gateway = .{ .url = "https://gw", .key = "tok", .extra_headers = &version_headers };

const test_config: Config = .{
    .agent = .{ .protocol = "gemini", .path = "/gemini" },
    .decisions = .{ .protocol = "typesafe", .path = "/typesafe" },
};

test "Cloud.agentEndpoint: the client the gateway names, on its default alias" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const agent = try agentEndpoint(arena.allocator(), test_gateway, test_config);
    try testing.expectEqual(zenai.provider.Tag.gemini, agent.tag());
    try testing.expectEqualStrings("https://gw/gemini", agent.base_url.?);
    try testing.expectEqualStrings("default", agent.defaultModel());
    try testing.expectEqualStrings("X-Lightpanda-Version", agent.extra_headers[0].name);

    var unknown = test_config;
    unknown.agent.protocol = "lightpanda-v2";
    try testing.expectError(error.UnsupportedProtocol, agentEndpoint(arena.allocator(), test_gateway, unknown));
}

test "Cloud.decisionRoute: the decisions route, in Gemini when forced" {
    try testing.expectEqualDeep(test_config.decisions, decisionRoute(test_config, null).?);
    // Not served in Gemini: the env keys answer.
    try testing.expectEqual(null, decisionRoute(test_config, .gemini));

    var served = test_config;
    served.decisions.model = "default";
    served.decisions.alternatives = &.{.{ .protocol = "gemini", .path = "/decisions/gemini" }};
    const forced = decisionRoute(served, .gemini).?;
    try testing.expectEqualStrings("gemini", forced.protocol);
    try testing.expectEqualStrings("/decisions/gemini", forced.path);
    try testing.expectEqualStrings("default", forced.model.?);
}

fn captured(comptime pairs: []const std.http.Header) zenai.http.CapturedHeaders {
    return .{ .items = @constCast(pairs) };
}

test "Cloud.describeError: gateway codes get a message, provider errors don't" {
    var buf: [256]u8 = undefined;
    try testing.expectEqual(null, describeError(&buf, .{}));
    try testing.expectStringStartsWith(describeError(&buf, captured(&.{.{ .name = "x-lightpanda-error", .value = "llm_not_enabled" }})).?, "model access is off");
    try testing.expectStringStartsWith(describeError(&buf, captured(&.{.{ .name = "x-lightpanda-error", .value = "plan_required" }})).?, "this model needs a paid");
    try testing.expectEqualStrings(
        "Lightpanda Cloud allowance used up; it resets at 2026-12-01T00:00:00Z",
        describeError(&buf, captured(&.{
            .{ .name = "x-lightpanda-error", .value = "quota_exceeded" },
            .{ .name = "x-lightpanda-resets-at", .value = "2026-12-01T00:00:00Z" },
        })).?,
    );
    try testing.expectEqualStrings(
        "Lightpanda Cloud reached its daily model capacity",
        describeError(&buf, captured(&.{.{ .name = "x-lightpanda-error", .value = "capacity_exceeded" }})).?,
    );
    try testing.expectEqualStrings(
        "Lightpanda Cloud reached its daily model capacity; it resets at 2026-12-02T00:00:00Z",
        describeError(&buf, captured(&.{
            .{ .name = "x-lightpanda-error", .value = "capacity_exceeded" },
            .{ .name = "x-lightpanda-resets-at", .value = "2026-12-02T00:00:00Z" },
        })).?,
    );
    try testing.expectEqualStrings("Lightpanda gateway: brand_new_code", describeError(&buf, captured(&.{.{ .name = "x-lightpanda-error", .value = "brand_new_code" }})).?);
}

test "Cloud.resolvedModel and isQuotaExceeded" {
    try testing.expectEqual(null, resolvedModel(.{}));
    try testing.expectEqual(null, resolvedModel(captured(&.{.{ .name = "x-lightpanda-model", .value = "" }})));
    try testing.expectEqualStrings(
        "gemini-2.5-flash",
        resolvedModel(captured(&.{.{ .name = "X-Lightpanda-Model", .value = "gemini-2.5-flash" }})).?,
    );

    try testing.expect(!isQuotaExceeded(.{}));
    try testing.expect(!isQuotaExceeded(captured(&.{.{ .name = "x-lightpanda-error", .value = "rate_limited" }})));
    try testing.expect(isQuotaExceeded(captured(&.{.{ .name = "x-lightpanda-error", .value = "quota_exceeded" }})));
    try testing.expect(isQuotaExceeded(captured(&.{.{ .name = "x-lightpanda-error", .value = "capacity_exceeded" }})));
}

test "Cloud.Me parsing and formatUsageLine" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buf: [256]u8 = undefined;

    const capped_json =
        \\{"user_id":"u1","email":"a@b.c","plan":"builder","token_id":"t1","llm":true,"usage":{"day_micro_usd":120000,"daily_limit_micro_usd":1000000,"month_micro_usd":340000,"monthly_limit_micro_usd":5000000,"month_resets_at":"2027-01-01T00:00:00Z"}}
    ;
    const capped = try std.json.parseFromSliceLeaky(Me, arena.allocator(), capped_json, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings(
        "Lightpanda Cloud (builder): today $0.12 / $1.00 · month $0.34 / $5.00 (resets 2027-01-01)",
        formatUsageLine(&buf, capped),
    );

    const free_json =
        \\{"user_id":"u2","email":"d@e.f","plan":null,"token_id":"t2","llm":false,"usage":{"day_micro_usd":50000,"daily_limit_micro_usd":null,"month_micro_usd":0,"monthly_limit_micro_usd":null,"month_resets_at":"2027-01-01T00:00:00Z"}}
    ;
    const free = try std.json.parseFromSliceLeaky(Me, arena.allocator(), free_json, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings(
        "Lightpanda Cloud (free): today $0.05 (unlimited) · month $0.00 (unlimited) (resets 2027-01-01) · model access off",
        formatUsageLine(&buf, free),
    );

    const minimal_json =
        \\{"plan":"builder","llm":true,"usage":{"day_micro_usd":10000,"daily_limit_micro_usd":1000000,"month_micro_usd":20000,"monthly_limit_micro_usd":5000000,"month_resets_at":"2027-01-01T00:00:00Z"}}
    ;
    const minimal = try std.json.parseFromSliceLeaky(Me, arena.allocator(), minimal_json, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings(
        "Lightpanda Cloud (builder): today $0.01 / $1.00 · month $0.02 / $5.00 (resets 2027-01-01)",
        formatUsageLine(&buf, minimal),
    );
}
