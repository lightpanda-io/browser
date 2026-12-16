// Copyright (C) 2023-2024  Lightpanda (Selecy SAS)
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
const Config = @import("../../../Config.zig");
const Mime = @import("../../../browser/Mime.zig");
const js = @import("../../../browser/js/js.zig");
const VirtualTime = @import("../../../browser/VirtualTime.zig");

const log_domain = @import("log.zig");

const log = lp.log;

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        setEmulatedMedia,
        setFocusEmulationEnabled,
        setDeviceMetricsOverride,
        clearDeviceMetricsOverride,
        setTouchEmulationEnabled,
        setUserAgentOverride,
        setGeolocationOverride,
        clearGeolocationOverride,
        setLocaleOverride,
        setTimezoneOverride,
        setScriptExecutionDisabled,
        setDefaultBackgroundColorOverride,
        setVirtualTimePolicy,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .setEmulatedMedia => return setEmulatedMedia(cmd),
        .setFocusEmulationEnabled => return setFocusEmulationEnabled(cmd),
        .setDeviceMetricsOverride => return setDeviceMetricsOverride(cmd),
        .clearDeviceMetricsOverride => return clearDeviceMetricsOverride(cmd),
        .setTouchEmulationEnabled => return setTouchEmulationEnabled(cmd),
        .setUserAgentOverride => return setUserAgentOverride(cmd),
        .setGeolocationOverride => return setGeolocationOverride(cmd),
        .clearGeolocationOverride => return clearGeolocationOverride(cmd),
        .setLocaleOverride => return setLocaleOverride(cmd),
        .setTimezoneOverride => return setTimezoneOverride(cmd),
        .setScriptExecutionDisabled => return setScriptExecutionDisabled(cmd),
        // Nothing is painted with a background.
        .setDefaultBackgroundColorOverride => return cmd.sendResult(null, .{}),
        .setVirtualTimePolicy => return setVirtualTimePolicy(cmd),
    }
}

// TODO: noop method
fn setEmulatedMedia(cmd: *CDP.Command) !void {
    // const input = (try const incoming.params(struct {
    //     media: ?[]const u8 = null,
    //     features: ?[]struct{
    //         name: []const u8,
    //         value: [] const u8
    //     } = null,
    // })) orelse return error.InvalidParams;

    return cmd.sendResult(null, .{});
}

// TODO: noop method
fn setFocusEmulationEnabled(cmd: *CDP.Command) !void {
    // const input = (try const incoming.params(struct {
    //     enabled: bool,
    // })) orelse return error.InvalidParams;
    return cmd.sendResult(null, .{});
}

fn setDeviceMetricsOverride(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        width: u32,
        height: u32,
        deviceScaleFactor: ?f64 = null,
        mobile: ?bool = null,
        scale: ?f64 = null,
        screenWidth: ?u32 = null,
        screenHeight: ?u32 = null,
    })) orelse return error.InvalidParams;

    // Not-yet-emulated parameters: accept them but log so the caller knows
    // they are ignored.
    if (params.mobile) |v| {
        if (v) log.debug(.not_implemented, "setDeviceMetricsOverride", .{
            .cdp_cmd = "Emulation.setDeviceMetricsOverride",
            .param = "mobile",
            .value = v,
        });
    }
    if (params.scale) |v| {
        if (v != 0) log.debug(.not_implemented, "setDeviceMetricsOverride", .{
            .cdp_cmd = "Emulation.setDeviceMetricsOverride",
            .param = "scale",
            .value = v,
        });
    }

    // The override is stored on the Browser so it persists across page
    // navigations. Browser.closeSession clears it with the context's session.
    const browser = &cmd.cdp.browser;

    // CDP convention: a 0 width/height means "don't override that dimension",
    // so keep the current value for any dimension passed as 0.
    const current = browser.getViewport();
    // Same convention for deviceScaleFactor: 0 means "don't override".
    const dsf: f32 = if (params.deviceScaleFactor) |v| @floatCast(v) else 0;
    browser.setViewportOverride(.{
        .width = if (params.width > 0) params.width else current.width,
        .height = if (params.height > 0) params.height else current.height,
        .scale = if (dsf > 0) dsf else current.scale,
        .screen_width = if (params.screenWidth orelse 0 > 0) params.screenWidth else current.screen_width,
        .screen_height = if (params.screenHeight orelse 0 > 0) params.screenHeight else current.screen_height,
    });

    return cmd.sendResult(null, .{});
}

fn clearDeviceMetricsOverride(cmd: *CDP.Command) !void {
    cmd.cdp.browser.setViewportOverride(null);
    return cmd.sendResult(null, .{});
}

// TODO: noop method
fn setTouchEmulationEnabled(cmd: *CDP.Command) !void {
    return cmd.sendResult(null, .{});
}

// Emulation.setUserAgentOverride is also called by Network.setUserAgentOverride
pub fn setUserAgentOverride(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        userAgent: []const u8,
        acceptLanguage: ?[]const u8 = null,
        platform: ?[]const u8 = null,
    })) orelse return error.InvalidParams;

    if (params.platform) |v| {
        log.debug(.not_implemented, "Emulation.setUserAgentOverride", .{ .param = "platform", .value = v });
    }

    const ua = params.userAgent;
    const reserved = if (Config.validateUserAgent(ua)) false else |err| switch (err) {
        error.NonPrintable => return cmd.sendError(-32602, "User agent contains non-printable characters", .{}),
        error.Reserved => true,
    };

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const http_client = &cmd.cdp.browser.http_client;

    // Applied even when the user agent is refused below: Playwright always
    // sends a Mozilla user agent alongside the locale it was asked for.
    if (params.acceptLanguage) |accept_language| {
        if (!Mime.isHttpHeaderValue(accept_language)) {
            return cmd.sendError(-32602, "Accept-Language contains CR, LF or NUL", .{});
        }
        try http_client.setAcceptLanguageOverride(accept_language);
    }

    // An empty user agent means "keep the browser's own", as in Chrome:
    // Playwright sends one whenever a context has a locale and no user agent.
    if (ua.len == 0) {
        http_client.clearUserAgentOverride();
        return cmd.sendResult(null, .{});
    }

    if (reserved) {
        log.warn(.cdp, "Emulation.setUserAgentOverride", .{ .param = "userAgent", .value = ua, .info = "User agent must not contain Mozilla. The `userAgent` parameter was ignored." });
        try log_domain.sendWarning(cmd, "User agent override ignored: it must not contain Mozilla.");
        return cmd.sendResult(null, .{});
    }

    try http_client.setUserAgentOverride(ua);
    bc.user_agent_changed = true;

    return cmd.sendResult(null, .{});
}

fn setGeolocationOverride(cmd: *CDP.Command) !void {
    const Params = struct {
        latitude: ?f64 = null,
        longitude: ?f64 = null,
        accuracy: ?f64 = null,
    };
    // Absent params emulates "position unavailable" (Chrome semantics), so fall
    // back to all-null defaults rather than erroring.
    const params = (try cmd.params(Params)) orelse Params{};

    const browser = &cmd.cdp.browser;
    if (params.latitude) |lat| {
        if (params.longitude) |lon| {
            browser.geolocation_override = .{
                .latitude = lat,
                .longitude = lon,
                .accuracy = params.accuracy orelse 0,
            };
            return cmd.sendResult(null, .{});
        }
    }
    browser.geolocation_override = null;
    return cmd.sendResult(null, .{});
}

fn clearGeolocationOverride(cmd: *CDP.Command) !void {
    cmd.cdp.browser.geolocation_override = null;
    return cmd.sendResult(null, .{});
}

// Accepted so drivers can finish context setup; Intl keeps the process locale
// (--locale). Changing it at runtime needs zig-v8-fork bindings for
// Isolate::LocaleConfigurationChangeNotification and the ICU default locale.
fn setLocaleOverride(cmd: *CDP.Command) !void {
    const Params = struct { locale: ?[]const u8 = null };
    const params = (try cmd.params(Params)) orelse Params{};
    if (params.locale) |v| {
        log.debug(.not_implemented, "Emulation.setLocaleOverride", .{ .locale = v });
    }
    return cmd.sendResult(null, .{});
}

// Opt-in (--cdp-allow-timezone-override), because ICU has one default time
// zone per process: every connection sees the override. Date and Intl follow
// the zone until an empty id, or the end of the browser context, puts the
// process zone back (--timezone, else the host's).
fn setTimezoneOverride(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        timezoneId: []const u8,
    })) orelse return error.InvalidParams;

    const browser = &cmd.cdp.browser;
    const id = params.timezoneId;
    if (!cmd.cdp.app.config.cdpAllowTimezoneOverride()) {
        if (id.len > 0) {
            log.warn(.cdp, "Emulation.setTimezoneOverride", .{ .timezoneId = id, .info = "Ignored: start with --cdp-allow-timezone-override to change the time zone at runtime, or with --timezone to set it for the process." });
            try log_domain.sendWarning(cmd, "Time zone override ignored: the browser was not started with --cdp-allow-timezone-override.");
        }
        return cmd.sendResult(null, .{});
    }
    if (id.len == 0) {
        browser.clearTimezoneOverride();
        return cmd.sendResult(null, .{});
    }

    // Same shape check as --timezone; it also bounds the id for the buffer.
    Config.validateTimezone(id) catch return cmd.sendError(-32602, "Invalid timezone id", .{});
    var buf: [65]u8 = undefined;
    @memcpy(buf[0..id.len], id);
    buf[id.len] = 0;
    browser.setTimezoneOverride(buf[0..id.len :0]) catch |err| switch (err) {
        error.UnknownTimeZone => return cmd.sendError(-32602, "Invalid timezone id", .{}),
        error.AlreadyOverridden => return cmd.sendError(-32000, "Timezone override is already in effect", .{}),
    };

    return cmd.sendResult(null, .{});
}

fn setScriptExecutionDisabled(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        value: bool,
    })) orelse return error.InvalidParams;
    if (params.value) {
        return cmd.sendError(-32000, "Disabling script execution is not supported", .{});
    }
    return cmd.sendResult(null, .{});
}

/// Once the budget runs out the session goes back to real time; Chrome
/// pauses virtual time instead, which needs a frozen clock we don't have.
fn setVirtualTimePolicy(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        policy: enum { advance, pause, pauseIfNetworkFetchesPending },
        budget: ?f64 = null,
        maxVirtualTimeTaskStarvationCount: ?i64 = null,
        initialVirtualTime: ?f64 = null,
    })) orelse return error.InvalidParams;

    if (params.policy == .pause) {
        return cmd.sendError(-32000, "Pausing virtual time is not supported", .{});
    }
    if (params.initialVirtualTime != null) {
        return cmd.sendError(-32000, "Setting the initial virtual time is not supported", .{});
    }
    if (params.maxVirtualTimeTaskStarvationCount) |v| {
        log.warn(.not_implemented, "Emulation.setVirtualTimePolicy", .{ .maxVirtualTimeTaskStarvationCount = v });
    }

    if (cmd.cdp.browser.app.live_drivers.load(.monotonic) > 1) {
        return cmd.sendError(-32000, "Virtual time moves the whole process's clock; not available with other connections open", .{});
    }

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const budget_ms: ?u32 = if (params.budget) |b| blk: {
        if (std.math.isNan(b) or b < 0) {
            return error.InvalidParams;
        }
        break :blk @ceil(@min(b, std.math.maxInt(u32)));
    } else null;

    const session_id = try cmd.sessionId();
    try cmd.sendResult(.{ .virtualTimeTicksBase = VirtualTime.milli() }, .{});
    if (budget_ms == 0) {
        bc.virtualTimeDisable();
        return cmd.sendEvent("Emulation.virtualTimeBudgetExpired", null, .{ .session_id = session_id });
    }

    bc.virtual_time_session_id = session_id;
    bc.session.virtual_time = .{
        .remaining_ms = budget_ms orelse 0,
        .refill = if (budget_ms != null) .expires else .unbounded,
        .skip_during_fetches = params.policy == .advance,
    };
}

// https://chromedevtools.github.io/devtools-protocol/tot/Emulation/#event-virtualTimeBudgetExpired
pub fn virtualTimeBudgetExpired(bc: *CDP.BrowserContext) !void {
    const session_id = bc.virtual_time_session_id orelse return;
    bc.virtual_time_session_id = null;
    return bc.cdp.sendEvent("Emulation.virtualTimeBudgetExpired", null, .{ .session_id = session_id });
}

const testing = @import("../testing.zig");

test "cdp.Emulation: locale and script execution stubs" {
    testing.silenceLog(&.{.not_implemented});
    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.loadBrowserContext(.{ .id = "BID-EMU" });

    try ctx.processMessage(.{ .id = 1, .method = "Emulation.setLocaleOverride", .params = .{ .locale = "fr-FR" } });
    try ctx.expectSentResult(null, .{ .id = 1 });

    try ctx.processMessage(.{ .id = 2, .method = "Emulation.setScriptExecutionDisabled", .params = .{ .value = false } });
    try ctx.expectSentResult(null, .{ .id = 2 });

    try ctx.processMessage(.{ .id = 3, .method = "Emulation.setScriptExecutionDisabled", .params = .{ .value = true } });
    try ctx.expectSentError(-32000, "Disabling script execution is not supported", .{ .id = 3 });

    try ctx.processMessage(.{ .id = 4, .method = "Emulation.setDefaultBackgroundColorOverride", .params = .{ .color = .{ .r = 0, .g = 0, .b = 0, .a = 0 } } });
    try ctx.expectSentResult(null, .{ .id = 4 });
}

test "cdp.Emulation: setTimezoneOverride moves Date and Intl" {
    const opts = &testing.base.test_config.mode.serve;
    opts.cdp_allow_timezone_override = true;
    defer opts.cdp_allow_timezone_override = false;

    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-TZ1", .url = "hi.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    // Read both before the override, so V8 has the host's offsets cached.
    _ = try ls.local.exec(
        \\window.zone = () => Intl.DateTimeFormat().resolvedOptions().timeZone;
        \\window.offset = () => new Date(Date.UTC(2026, 0, 15)).getTimezoneOffset();
        \\window.host = zone() + ' ' + offset();
    , null);

    try ctx.processMessage(.{ .id = 1, .method = "Emulation.setTimezoneOverride", .params = .{ .timezoneId = "Asia/Tokyo" } });
    try ctx.expectSentResult(null, .{ .id = 1 });
    var v = try ls.local.exec("zone() === 'Asia/Tokyo' && offset() === -540", null);
    try testing.expect(v.toBool());

    // A second override replaces the first.
    try ctx.processMessage(.{ .id = 2, .method = "Emulation.setTimezoneOverride", .params = .{ .timezoneId = "America/Phoenix" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    v = try ls.local.exec("zone() === 'America/Phoenix' && offset() === 420", null);
    try testing.expect(v.toBool());

    // An unknown zone is refused and leaves the override in place.
    try ctx.processMessage(.{ .id = 3, .method = "Emulation.setTimezoneOverride", .params = .{ .timezoneId = "Mars/Phobos" } });
    try ctx.expectSentError(-32602, "Invalid timezone id", .{ .id = 3 });
    try ctx.processMessage(.{ .id = 4, .method = "Emulation.setTimezoneOverride", .params = .{ .timezoneId = "Europe/ Paris" } });
    try ctx.expectSentError(-32602, "Invalid timezone id", .{ .id = 4 });
    v = try ls.local.exec("zone() === 'America/Phoenix' && offset() === 420", null);
    try testing.expect(v.toBool());

    // An empty id restores the host's zone.
    try ctx.processMessage(.{ .id = 5, .method = "Emulation.setTimezoneOverride", .params = .{ .timezoneId = "" } });
    try ctx.expectSentResult(null, .{ .id = 5 });
    v = try ls.local.exec("zone() + ' ' + offset() === host", null);
    try testing.expect(v.toBool());
    try testing.expectEqual(false, ctx.cdp().app.timezone_override_held.load(.monotonic));
}

test "cdp.Emulation: setTimezoneOverride is refused while another browser holds it" {
    const opts = &testing.base.test_config.mode.serve;
    opts.cdp_allow_timezone_override = true;
    defer opts.cdp_allow_timezone_override = false;

    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.loadBrowserContext(.{ .id = "BID-TZ4", .url = "hi.html" });

    // Another connection's browser holds the override.
    const held = &ctx.cdp().app.timezone_override_held;
    held.store(true, .monotonic);
    defer held.store(false, .monotonic);

    try ctx.processMessage(.{ .id = 1, .method = "Emulation.setTimezoneOverride", .params = .{ .timezoneId = "Asia/Tokyo" } });
    try ctx.expectSentError(-32000, "Timezone override is already in effect", .{ .id = 1 });
    try testing.expectEqual(false, ctx.cdp().browser.timezone_overridden);

    // Clearing what this browser never set leaves the holder alone.
    try ctx.processMessage(.{ .id = 2, .method = "Emulation.setTimezoneOverride", .params = .{ .timezoneId = "" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try testing.expectEqual(true, held.load(.monotonic));
}

test "cdp.Emulation: setTimezoneOverride is ignored without --cdp-allow-timezone-override" {
    testing.expectLog(&.{.cdp});

    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-TZ0", .url = "hi.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.exec("window.zone = Intl.DateTimeFormat().resolvedOptions().timeZone", null);

    // Kiritimati is UTC+14: no host a test runs on is likely to share it.
    try ctx.processMessage(.{ .id = 1, .method = "Emulation.setTimezoneOverride", .params = .{ .timezoneId = "Pacific/Kiritimati" } });
    try ctx.expectSentResult(null, .{ .id = 1 });
    const v = try ls.local.exec("Intl.DateTimeFormat().resolvedOptions().timeZone === zone", null);
    try testing.expect(v.toBool());
    try testing.expectEqual(false, ctx.cdp().browser.timezone_overridden);
}

test "cdp.Emulation: setTimezoneOverride ends with the browser context" {
    const opts = &testing.base.test_config.mode.serve;
    opts.cdp_allow_timezone_override = true;
    defer opts.cdp_allow_timezone_override = false;

    var ctx = try testing.context();
    defer ctx.deinit();
    const probe = "Intl.DateTimeFormat().resolvedOptions().timeZone + ' ' + new Date(Date.UTC(2026, 0, 15)).getTimezoneOffset()";
    var buf: [128]u8 = undefined;
    var host: []const u8 = undefined;

    {
        const bc = try ctx.loadBrowserContext(.{ .id = "BID-TZ2", .url = "hi.html" });
        const frame = (try testing.firstTarget(bc)).mainFrame().?;
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        host = try std.fmt.bufPrint(&buf, "{s}", .{try (try ls.local.exec(probe, null)).toStringSlice()});

        // Kiritimati is UTC+14: no host a test runs on is likely to share it.
        try ctx.processMessage(.{ .id = 1, .method = "Emulation.setTimezoneOverride", .params = .{ .timezoneId = "Pacific/Kiritimati" } });
        try ctx.expectSentResult(null, .{ .id = 1 });
        try testing.expectEqual("Pacific/Kiritimati -840", try (try ls.local.exec(probe, null)).toStringSlice());
    }

    // loadBrowserContext disposes the previous context first.
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-TZ3", .url = "hi.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    try testing.expectEqual(host, try (try ls.local.exec(probe, null)).toStringSlice());
}

test "cdp.Emulation: viewport override fires matchMedia change events" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-MQL", .url = "hi.html", .target_id = "FID-0000000MQL".* });
    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;

    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec(
            \\window.mql = matchMedia('(max-width: 500px)');
            \\window.events = [];
            \\mql.addListener(e => events.push('listener:' + e.matches));
            \\mql.onchange = e => events.push('onchange:' + e.media);
        , null);
    }

    try ctx.processMessage(.{ .id = 1, .method = "Emulation.setDeviceMetricsOverride", .params = .{ .width = 400, .height = 800, .deviceScaleFactor = 1, .mobile = false } });
    try ctx.expectSentResult(null, .{ .id = 1 });
    // Same side of the breakpoint: nothing to report.
    try ctx.processMessage(.{ .id = 2, .method = "Emulation.setDeviceMetricsOverride", .params = .{ .width = 300, .height = 800, .deviceScaleFactor = 1, .mobile = false } });
    try ctx.processMessage(.{ .id = 3, .method = "Emulation.clearDeviceMetricsOverride" });

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const v = try ls.local.exec("events.join() === 'listener:true,onchange:(max-width: 500px),listener:false,onchange:(max-width: 500px)'", null);
    try testing.expect(v.toBool());
}

test "cdp.Emulation: setDeviceMetricsOverride screenWidth/screenHeight reach window.screen" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-SCR", .url = "hi.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Emulation.setDeviceMetricsOverride",
        .params = .{ .width = 1280, .height = 720, .deviceScaleFactor = 2, .mobile = false, .screenWidth = 2560, .screenHeight = 1440 },
    });
    try ctx.expectSentResult(null, .{ .id = 1 });
    var v = try ls.local.exec("screen.width === 2560 && screen.height === 1440 && innerWidth === 1280 && innerHeight === 720 && devicePixelRatio === 2", null);
    try testing.expect(v.toBool());

    // 0 keeps the current value, as for width/height.
    try ctx.processMessage(.{
        .id = 2,
        .method = "Emulation.setDeviceMetricsOverride",
        .params = .{ .width = 1024, .height = 0, .deviceScaleFactor = 0, .mobile = false, .screenWidth = 0, .screenHeight = 0 },
    });
    v = try ls.local.exec("screen.width === 2560 && screen.height === 1440 && innerWidth === 1024 && innerHeight === 720 && devicePixelRatio === 2", null);
    try testing.expect(v.toBool());

    try ctx.processMessage(.{ .id = 3, .method = "Emulation.clearDeviceMetricsOverride" });
    v = try ls.local.exec("screen.width === innerWidth && screen.height === innerHeight && devicePixelRatio === 1", null);
    try testing.expect(v.toBool());
}

test "cdp.Emulation: setUserAgentOverride with valid user agent" {
    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.loadBrowserContext(.{ .id = "BID-UA1" });

    try ctx.processMessage(.{
        .id = 1,
        .method = "Emulation.setUserAgentOverride",
        .params = .{ .userAgent = "CustomBot/1.0" },
    });

    try ctx.expectSentResult(null, .{ .id = 1 });
}

test "cdp.Emulation: setUserAgentOverride with an empty user agent keeps the default" {
    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.loadBrowserContext(.{ .id = "BID-UA6" });
    const http_client = &ctx.cdp().browser.http_client;
    const default = http_client.getUserAgent();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Emulation.setUserAgentOverride",
        .params = .{ .userAgent = "CustomBot/1.0" },
    });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try testing.expectEqual("CustomBot/1.0", http_client.getUserAgent());

    try ctx.processMessage(.{
        .id = 2,
        .method = "Emulation.setUserAgentOverride",
        .params = .{ .userAgent = "", .acceptLanguage = "sv-SE" },
    });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try testing.expectEqual(default, http_client.getUserAgent());
}

test "cdp.Emulation: setUserAgentOverride ignores mozilla" {
    testing.expectLog(&.{.cdp});

    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.loadBrowserContext(.{ .id = "BID-UA2" });

    try ctx.processMessage(.{
        .id = 2,
        .method = "Emulation.setUserAgentOverride",
        .params = .{ .userAgent = "Mozilla/5.0 (Windows NT 10.0)" },
    });

    try ctx.expectSentResult(null, .{});
    try testing.expectEqual(false, ctx.cdp().browser_context.?.user_agent_changed);
}

test "cdp.Emulation: setUserAgentOverride ignores mozilla case insensitive" {
    testing.expectLog(&.{.cdp});

    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.loadBrowserContext(.{ .id = "BID-UA3" });

    try ctx.processMessage(.{
        .id = 3,
        .method = "Emulation.setUserAgentOverride",
        .params = .{ .userAgent = "MOZILLA/5.0 test" },
    });

    try ctx.expectSentResult(null, .{});
    try testing.expectEqual(false, ctx.cdp().browser_context.?.user_agent_changed);
}

test "cdp.Emulation: setUserAgentOverride rejects non-printable characters" {
    testing.silenceLog(&.{.not_implemented});

    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.loadBrowserContext(.{ .id = "BID-UA4" });

    try ctx.processMessage(.{
        .id = 4,
        .method = "Emulation.setUserAgentOverride",
        .params = .{ .userAgent = "Bot/1.0\x01hidden" },
    });

    try ctx.expectSentError(-32602, "User agent contains non-printable characters", .{ .id = 4 });
}

test "cdp.Emulation: setUserAgentOverride with optional params" {
    testing.silenceLog(&.{.not_implemented});

    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.loadBrowserContext(.{ .id = "BID-UA5" });

    try ctx.processMessage(.{
        .id = 5,
        .method = "Emulation.setUserAgentOverride",
        .params = .{
            .userAgent = "CustomBot/2.0",
            .acceptLanguage = "en-US",
            .platform = "Linux",
        },
    });

    try ctx.expectSentResult(null, .{ .id = 5 });
}

test "cdp.Emulation: setUserAgentOverride acceptLanguage drives navigator.languages" {
    testing.expectLog(&.{.cdp});

    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-AL", .url = "hi.html", .target_id = "FID-00000000AL".* });
    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;

    // The default locale reaches both navigator and ICU.
    try expectJs(frame, "navigator.language === 'en-US' && navigator.languages.join() === 'en-US,en'");
    try expectJs(frame, "Intl.DateTimeFormat().resolvedOptions().locale === navigator.language");

    try ctx.processMessage(.{
        .id = 1,
        .method = "Emulation.setUserAgentOverride",
        .params = .{ .userAgent = "CustomBot/2.0", .acceptLanguage = "de-DE,de;q=0.9, en;q=0.8" },
    });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try expectJs(frame, "navigator.language === 'de-DE' && navigator.languages.join() === 'de-DE,de,en'");
    try std.testing.expectEqualStrings("de-DE,de;q=0.9, en;q=0.8", ctx.cdp().browser.http_client.getAcceptLanguage());

    // A Mozilla user agent is refused, the language still applies.
    try ctx.processMessage(.{
        .id = 2,
        .method = "Emulation.setUserAgentOverride",
        .params = .{ .userAgent = "Mozilla/5.0", .acceptLanguage = "fr-FR" },
    });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try expectJs(frame, "navigator.language === 'fr-FR' && navigator.languages.length === 1");
    try std.testing.expectEqualStrings("CustomBot/2.0", ctx.cdp().browser.http_client.getUserAgent());

    try ctx.processMessage(.{
        .id = 3,
        .method = "Emulation.setUserAgentOverride",
        .params = .{ .userAgent = "CustomBot/2.0", .acceptLanguage = "" },
    });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try expectJs(frame, "navigator.language === '' && navigator.languages.length === 0");

    try ctx.processMessage(.{
        .id = 4,
        .method = "Emulation.setUserAgentOverride",
        .params = .{ .userAgent = "CustomBot/2.0", .acceptLanguage = "en\r\nX-Injected: 1" },
    });
    try ctx.expectSentError(-32602, "Accept-Language contains CR, LF or NUL", .{ .id = 4 });
}

fn expectJs(frame: *lp.Frame, expression: [:0]const u8) !void {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const value = try ls.local.exec(expression, null);
    try testing.expect(value.toBool());
}

test "cdp.Emulation: setUserAgentOverride can be called multiple times" {
    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.loadBrowserContext(.{ .id = "BID-UA6" });

    try ctx.processMessage(.{
        .id = 6,
        .method = "Emulation.setUserAgentOverride",
        .params = .{ .userAgent = "FirstBot/1.0" },
    });

    try ctx.expectSentResult(null, .{ .id = 6 });

    try ctx.processMessage(.{
        .id = 7,
        .method = "Emulation.setUserAgentOverride",
        .params = .{ .userAgent = "SecondBot/2.0" },
    });

    try ctx.expectSentResult(null, .{ .id = 7 });
}

test "cdp.Emulation: setDeviceMetricsOverride and clear" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-DM1" });
    _ = try bc.session.createPage();
    const page = (try testing.firstTarget(bc)).mainPage().?;

    // Defaults to the compile-time viewport before any override.
    try testing.expectEqual(1920, page.getViewport().width);
    try testing.expectEqual(1080, page.getViewport().height);

    try ctx.processMessage(.{
        .id = 8,
        .method = "Emulation.setDeviceMetricsOverride",
        .params = .{ .width = 375, .height = 812 },
    });

    try ctx.expectSentResult(null, .{ .id = 8 });
    try testing.expectEqual(375, page.getViewport().width);
    try testing.expectEqual(812, page.getViewport().height);

    // The override lives on the Browser, so it persists across page
    // navigations rather than being lost with the page.
    try testing.expectEqual(375, bc.session.browser.getViewport().width);
    try testing.expectEqual(812, bc.session.browser.getViewport().height);

    try ctx.processMessage(.{
        .id = 9,
        .method = "Emulation.clearDeviceMetricsOverride",
    });

    try ctx.expectSentResult(null, .{ .id = 9 });
    try testing.expectEqual(1920, page.getViewport().width);
    try testing.expectEqual(1080, page.getViewport().height);
}

test "cdp.Emulation: context disposal clears viewport overrides" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-EMULATION-OLD", .url = "cdp/dom1.html" });
    const browser = &ctx.cdp().browser;
    const defaults = browser.getViewport();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Emulation.setDeviceMetricsOverride",
        .params = .{ .width = 321, .height = 543, .deviceScaleFactor = 2, .screenWidth = 642, .screenHeight = 1086 },
    });
    try ctx.expectSentResult(null, .{ .id = 1 });
    const configured = browser.getViewport();
    try testing.expectEqual(321, configured.width);
    try testing.expectEqual(543, configured.height);
    try testing.expectEqual(@as(f32, 2), configured.scale);
    try testing.expectEqual(642, configured.screen_width.?);
    try testing.expectEqual(1086, configured.screen_height.?);

    try ctx.processMessage(.{
        .id = 2,
        .method = "Page.navigate",
        .params = .{ .url = "http://127.0.0.1:9582/src/browser/tests/cdp/dom2.html" },
    });
    try testing.waitForPage(bc);
    _ = try testing.sentResult(&ctx, 2);
    try testing.expectEqualSlices(u8, "http://127.0.0.1:9582/src/browser/tests/cdp/dom2.html", (try testing.firstTarget(bc)).mainFrame().?.url);
    try std.testing.expectEqualDeep(configured, browser.getViewport());
    try expectJs((try testing.firstTarget(bc)).mainFrame().?, "innerWidth === 321 && innerHeight === 543 && devicePixelRatio === 2 && screen.width === 642 && screen.height === 1086");

    try ctx.processMessage(.{ .id = 3, .method = "Target.disposeBrowserContext", .params = .{ .browserContextId = "BID-UNKNOWN" } });
    try ctx.expectSentError(-32000, "Failed to find context with id BID-UNKNOWN", .{ .id = 3 });
    try std.testing.expectEqualDeep(configured, browser.getViewport());

    try ctx.processMessage(.{ .id = 4, .method = "Target.disposeBrowserContext", .params = .{ .browserContextId = "BID-EMULATION-OLD" } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try testing.expectEqual(null, browser.viewport_override);
    try std.testing.expectEqualDeep(defaults, browser.getViewport());

    const fresh = try ctx.loadBrowserContext(.{ .id = "BID-EMULATION-NEW", .url = "cdp/dom1.html" });
    try testing.expectEqual(null, browser.viewport_override);
    try expectJs((try testing.firstTarget(fresh)).mainFrame().?, "innerWidth === 1920 && innerHeight === 1080 && devicePixelRatio === 1 && screen.width === innerWidth && screen.height === innerHeight");
}

test "cdp.Emulation: setGeolocationOverride and clear" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-GEO", .url = "cdp/dom1.html" });
    const browser = bc.session.browser;

    try ctx.processMessage(.{
        .id = 1,
        .method = "Emulation.setGeolocationOverride",
        .params = .{ .latitude = 48.8584, .longitude = 2.2945, .accuracy = 10 },
    });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try testing.expectEqual(48.8584, browser.geolocation_override.?.latitude);
    try testing.expectEqual(2.2945, browser.geolocation_override.?.longitude);

    // no coordinates => emulate "position unavailable" (stored as null)
    try ctx.processMessage(.{ .id = 2, .method = "Emulation.setGeolocationOverride" });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try testing.expect(browser.geolocation_override == null);

    // re-set then clear
    try ctx.processMessage(.{
        .id = 3,
        .method = "Emulation.setGeolocationOverride",
        .params = .{ .latitude = 1.0, .longitude = 2.0, .accuracy = 5 },
    });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.processMessage(.{ .id = 4, .method = "Emulation.clearGeolocationOverride" });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try testing.expect(browser.geolocation_override == null);
}

test "cdp.Emulation: context disposal clears the geolocation override" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const browser = &ctx.cdp().browser;

    try ctx.processMessage(.{
        .id = 1,
        .method = "Emulation.setGeolocationOverride",
        .params = .{ .latitude = 12.0, .longitude = 34.0, .accuracy = 5 },
    });
    try ctx.expectSentResult(null, .{ .id = 1 });

    _ = try ctx.loadBrowserContext(.{ .id = "BID-GEO-OLD" });
    try testing.expectEqual(12.0, browser.geolocation_override.?.latitude);
    try testing.expectEqual(34.0, browser.geolocation_override.?.longitude);
    try testing.expectEqual(5.0, browser.geolocation_override.?.accuracy);

    try ctx.processMessage(.{ .id = 2, .method = "Target.disposeBrowserContext", .params = .{ .browserContextId = "BID-GEO-OLD" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try testing.expectEqual(null, browser.geolocation_override);

    _ = try ctx.loadBrowserContext(.{ .id = "BID-GEO-NEW" });
    try testing.expectEqual(null, browser.geolocation_override);
}

test "cdp.Emulation: navigator.geolocation reads the override" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-GEO2", .url = "cdp/dom1.html" });

    try ctx.processMessage(.{
        .id = 1,
        .method = "Browser.grantPermissions",
        .params = .{ .permissions = &[_][]const u8{"geolocation"} },
    });
    try ctx.expectSentResult(null, .{ .id = 1, .session_id = null });

    try ctx.processMessage(.{
        .id = 2,
        .method = "Emulation.setGeolocationOverride",
        .params = .{ .latitude = 48.0, .longitude = 2.0, .accuracy = 10 },
    });
    try ctx.expectSentResult(null, .{ .id = 2 });

    const target = try testing.firstTarget(bc);
    const frame = target.mainFrame() orelse unreachable;

    {
        // Registers the callback synchronously; getCurrentPosition schedules
        // delivery on the calling context's scheduler and returns before it runs.
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        _ = try ls.local.exec(
            \\ window.__geo_ok = false;
            \\ navigator.geolocation.getCurrentPosition(p => {
            \\   window.__geo_ok = (Math.round(p.coords.latitude) === 48 && Math.round(p.coords.longitude) === 2);
            \\   // outlives both the callback and the position wrapper
            \\   window.__geo_coords = p.coords;
            \\   window.__geo_json = JSON.stringify(p);
            \\ });
        , null);
    }

    // Drive the session loop so the scheduled Task fires: Runner._tick runs
    // browser.runMacrotasks() (which drains frame.js.scheduler) on every tick
    // for a loaded page, same primitive Runner.waitForSelector/waitForScript
    // use to pump pending scheduler work under a CDP-loaded page.
    var runner = bc.session.runner(.{});
    _ = try runner.tickForFrame(target.frame_id.?, 1000, .{ .until = .done });

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const v = try ls.local.exec("window.__geo_ok && Math.round(window.__geo_coords.latitude) === 48", null);
    try testing.expect(v.isTrue());

    // toJSON nests a plain object, so the coords survive JSON.stringify
    const j = try ls.local.exec(
        \\ (() => {
        \\   const p = JSON.parse(window.__geo_json);
        \\   return Math.round(p.coords.latitude) === 48 && p.coords.altitude === null && p.timestamp > 0;
        \\ })()
    , null);
    try testing.expect(j.isTrue());
}

test "cdp.Emulation: navigator.geolocation watchPosition delivers the override" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-GEO4", .url = "cdp/dom1.html" });

    try ctx.processMessage(.{
        .id = 1,
        .method = "Browser.grantPermissions",
        .params = .{ .permissions = &[_][]const u8{"geolocation"} },
    });
    try ctx.expectSentResult(null, .{ .id = 1, .session_id = null });

    try ctx.processMessage(.{
        .id = 2,
        .method = "Emulation.setGeolocationOverride",
        .params = .{ .latitude = 48.0, .longitude = 2.0, .accuracy = 10 },
    });
    try ctx.expectSentResult(null, .{ .id = 2 });

    const target = try testing.firstTarget(bc);
    const frame = target.mainFrame() orelse unreachable;

    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        // The second watch is cleared before the scheduler gets to run either,
        // so only the first one may report.
        _ = try ls.local.exec(
            \\ window.__geo_watched = 0;
            \\ window.__geo_cleared = 0;
            \\ navigator.geolocation.watchPosition(p => { window.__geo_watched = p.coords.latitude; });
            \\ const id = navigator.geolocation.watchPosition(() => { window.__geo_cleared += 1; });
            \\ navigator.geolocation.clearWatch(id);
        , null);
    }

    var runner = bc.session.runner(.{});
    _ = try runner.tickForFrame(target.frame_id.?, 1000, .{ .until = .done });

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const v = try ls.local.exec("window.__geo_watched === 48 && window.__geo_cleared === 0", null);
    try testing.expect(v.isTrue());
}

test "cdp.Emulation: navigator.geolocation needs an explicit permission grant" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-GEO5", .url = "cdp/dom1.html" });

    // An override with no grant leaves the permission at "prompt", which headless
    // Chrome resolves as denied.
    try ctx.processMessage(.{
        .id = 1,
        .method = "Emulation.setGeolocationOverride",
        .params = .{ .latitude = 48.0, .longitude = 2.0, .accuracy = 10 },
    });
    try ctx.expectSentResult(null, .{ .id = 1 });

    try testing.expectEqual(1, try errorCodeFor(bc));
}

test "cdp.Emulation: navigator.geolocation granted without an override is POSITION_UNAVAILABLE" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-GEO6", .url = "cdp/dom1.html" });

    try ctx.processMessage(.{
        .id = 1,
        .method = "Browser.grantPermissions",
        .params = .{ .permissions = &[_][]const u8{"geolocation"} },
    });
    try ctx.expectSentResult(null, .{ .id = 1, .session_id = null });

    try testing.expectEqual(2, try errorCodeFor(bc));
}

// Runs getCurrentPosition, pumps the scheduler, and returns the code the error
// callback saw (0 if the success callback ran instead).
fn errorCodeFor(bc: *CDP.BrowserContext) !i32 {
    const target = try testing.firstTarget(bc);
    const frame = target.mainFrame() orelse unreachable;

    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        _ = try ls.local.exec(
            \\ window.__geo_code = 0;
            \\ navigator.geolocation.getCurrentPosition(
            \\   () => { window.__geo_code = 0; },
            \\   (err) => { window.__geo_code = err.code; },
            \\ );
        , null);
    }

    var runner = bc.session.runner(.{});
    _ = try runner.tickForFrame(target.frame_id.?, 1000, .{ .until = .done });

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    return (try ls.local.exec("window.__geo_code", null)).toZig(i32);
}

test "cdp.Emulation: navigator.geolocation errors PERMISSION_DENIED when permission is denied" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-GEO3", .url = "cdp/dom1.html" });

    try ctx.processMessage(.{
        .id = 1,
        .method = "Browser.setPermission",
        .params = .{ .permission = .{ .name = "geolocation" }, .setting = "denied" },
    });
    try ctx.expectSentResult(null, .{ .id = 1, .session_id = null });

    // Denied is authoritative over the override: even though an override is
    // set, the denied permission must still win and produce PERMISSION_DENIED.
    try ctx.processMessage(.{
        .id = 2,
        .method = "Emulation.setGeolocationOverride",
        .params = .{ .latitude = 48.0, .longitude = 2.0, .accuracy = 10 },
    });
    try ctx.expectSentResult(null, .{ .id = 2 });

    const target = try testing.firstTarget(bc);
    const frame = target.mainFrame() orelse unreachable;

    {
        // Registers the callback synchronously; getCurrentPosition schedules
        // delivery on the calling context's scheduler and returns before it runs.
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        _ = try ls.local.exec(
            \\ window.__geo_code = 0;
            \\ navigator.geolocation.getCurrentPosition(p => {
            \\   p;
            \\ }, error => {
            \\   window.__geo_code = error.code;
            \\ });
        , null);
    }

    // Drive the session loop so the scheduled Task fires: Runner._tick runs
    // browser.runMacrotasks() (which drains frame.js.scheduler) on every tick
    // for a loaded page, same primitive Runner.waitForSelector/waitForScript
    // use to pump pending scheduler work under a CDP-loaded page.
    var runner = bc.session.runner(.{});
    _ = try runner.tickForFrame(target.frame_id.?, 1000, .{ .until = .done });

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const v = try ls.local.exec("window.__geo_code === 1", null);
    try testing.expect(v.isTrue());
}

fn navigateUnderCDP(bc: *CDP.BrowserContext, comptime fixture: []const u8, pump_ms: u32) !*lp.Frame {
    const page = try bc.session.createPage();
    try page.navigate("http://127.0.0.1:9582/src/browser/tests/" ++ fixture, .{});
    var runner = bc.session.runner(.{});
    try runner.waitForFrameCDP(page.frame_id, pump_ms, .done);
    const target = try testing.firstTarget(bc);
    return target.mainFrame().?;
}

fn setPolicy(ctx: *testing.TestContext, id: i64, session_id: []const u8, params: anytype) !void {
    try ctx.processMessage(.{ .id = id, .method = "Emulation.setVirtualTimePolicy", .sessionId = session_id, .params = params });
    try ctx.expectSentResult(null, .{ .id = @intCast(id), .session_id = session_id });
}

test "cdp.Emulation: setVirtualTimePolicy skips timers and expires the budget" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-VT1", .session_id = "SID-VT1", .target_id = "TID-0000000VT1".* });
    try setPolicy(&ctx, 1, "SID-VT1", .{ .policy = "pauseIfNetworkFetchesPending", .budget = 5000 });

    const start = lp.datetime.milliTimestamp(.boot);
    const frame = try navigateUnderCDP(bc, "runner/virtual_time.html", 1000);
    try testing.expectEqual(true, lp.datetime.milliTimestamp(.boot) - start < 1500);

    try expectJs(frame, "document.getElementById('out').textContent === 'virtual-done'");
    // With nothing left scheduled the rest of the budget runs out at once.
    try ctx.expectSentEvent("Emulation.virtualTimeBudgetExpired", null, .{ .session_id = "SID-VT1" });
    try testing.expectEqual(null, bc.session.virtual_time);
}

test "cdp.Emulation: setVirtualTimePolicy without a budget never expires" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-VT2", .session_id = "SID-VT2", .target_id = "TID-0000000VT2".* });
    try setPolicy(&ctx, 1, "SID-VT2", .{ .policy = "advance" });

    const frame = try navigateUnderCDP(bc, "runner/virtual_time.html", 500);
    try expectJs(frame, "document.getElementById('out').textContent === 'virtual-done'");
    try testing.expectEqual(true, bc.session.virtual_time != null);
    try testing.expectEqual(0, try ctx.countSentEvents("Emulation.virtualTimeBudgetExpired", "SID-VT2"));
}

test "cdp.Emulation: setVirtualTimePolicy rejects pause and a zero budget expires at once" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-VT3", .session_id = "SID-VT3", .target_id = "TID-0000000VT3".* });

    try ctx.processMessage(.{
        .id = 1,
        .method = "Emulation.setVirtualTimePolicy",
        .params = .{ .policy = "pause" },
    });
    try ctx.expectSentError(-32000, "Pausing virtual time is not supported", .{ .id = 1 });
    try testing.expectEqual(null, bc.session.virtual_time);

    try setPolicy(&ctx, 2, "SID-VT3", .{ .policy = "pauseIfNetworkFetchesPending", .budget = 0 });
    try ctx.expectSentEvent("Emulation.virtualTimeBudgetExpired", null, .{ .session_id = "SID-VT3" });
    try testing.expectEqual(null, bc.session.virtual_time);
}

test "cdp.Emulation: setVirtualTimePolicy belongs to the session that set it" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-VT4", .session_id = "SID-PRIMARY", .target_id = "TID-0000000VT4".* });
    _ = try bc.attachSession(try testing.firstTarget(bc), "SID-AUX", null, &bc.cdp.link);

    try setPolicy(&ctx, 1, "SID-AUX", .{ .policy = "pauseIfNetworkFetchesPending", .budget = 0 });
    try ctx.expectSentEvent("Emulation.virtualTimeBudgetExpired", null, .{ .session_id = "SID-AUX" });

    try setPolicy(&ctx, 2, "SID-AUX", .{ .policy = "pauseIfNetworkFetchesPending", .budget = 5000 });
    try testing.expectEqual(true, bc.session.virtual_time != null);

    try testing.expectEqual(true, bc.detachSession("SID-AUX"));
    try testing.expectEqual(null, bc.session.virtual_time);
    try testing.expectEqual(null, bc.virtual_time_session_id);
}

test "cdp.Emulation: setVirtualTimePolicy needs the process to itself" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-VT5", .session_id = "SID-VT5", .target_id = "TID-0000000VT5".* });
    const live_drivers = &bc.session.browser.app.live_drivers;
    defer live_drivers.store(0, .monotonic);

    live_drivers.store(2, .monotonic);
    try ctx.processMessage(.{
        .id = 1,
        .method = "Emulation.setVirtualTimePolicy",
        .params = .{ .policy = "pauseIfNetworkFetchesPending", .budget = 5000 },
    });
    try ctx.expectSentError(-32000, "Virtual time moves the whole process's clock; not available with other connections open", .{ .id = 1 });

    live_drivers.store(1, .monotonic);
    try setPolicy(&ctx, 2, "SID-VT5", .{ .policy = "pauseIfNetworkFetchesPending", .budget = 5000 });

    live_drivers.store(2, .monotonic);
    const frame = try navigateUnderCDP(bc, "runner/virtual_time.html", 300);
    try expectJs(frame, "document.getElementById('out').textContent === ''");
    try testing.expectEqual(5000, bc.session.virtual_time.?.remaining_ms);
}
