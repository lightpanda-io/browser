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

const std = @import("std");
const lp = @import("lightpanda");

const Regex = @import("Regex.zig");
const Config = @import("Config.zig");
const Watchdog = @import("Watchdog.zig");
pub const ArenaPool = @import("ArenaPool.zig");

const Snapshot = @import("browser/js/Snapshot.zig");
const Platform = @import("browser/js/Platform.zig");
const screenshot = @import("browser/screenshot.zig");
const Sanitizer = @import("browser/webapi/Sanitizer.zig");
const Cloud = @import("Cloud.zig");

const Network = @import("network/Network.zig");
const Telemetry = @import("telemetry/telemetry.zig").Telemetry;
const zenai = @import("zenai");

const log = lp.log;
const Allocator = std.mem.Allocator;

const App = @This();

network: Network,
config: *const Config,
platform: Platform,
snapshot: Snapshot,
telemetry: Telemetry,
watchdog: Watchdog,
allocator: Allocator,
arena_pool: ArenaPool,
app_dir_path: ?[]const u8,

regex_context: *Regex.Context,
default_sanitizer: *Sanitizer,
render_fonts: screenshot.Fonts,

// Set while a Browser holds Emulation.setTimezoneOverride. Only 1 per process
timezone_override_held: std.atomic.Value(bool) = .init(false),

// Monotonic frame-ID generator shared across all Browsers in this process.
// Lives on App so CDP target IDs (`FID-{d:0>10}`) are unique both across
// BrowserContexts on a single connection (issue #2472) and across concurrent
// browsers on `serve`, allowing `/devtools/page/{page_id}` to name a page
// without a separate browser id. Wraps at 2^32; ids can repeat only after
// 2^32 frames process-wide.
frame_id_gen: std.atomic.Value(u32) = .init(0),

/// One connection pool and CA bundle for the API clients outside the page
/// network stack (decisions, search, the agent's model), so a call to a host
/// already reached skips the handshakes. Shared across threads, which its
/// allocator (`allocator`, thread-safe) allows.
http_client: std.http.Client,

/// Clients for asking a decision model (Gemini or TypeSafe Jev), pooled so
/// concurrent calls each get their own and keep its connection warm. It reads
/// the provider and its API key from the environment on every ask, unless
/// LIGHTPANDA_TOKEN routes it through the Lightpanda Cloud gateway. Usable
/// from any thread: it touches no browser state.
decisions: zenai.decisions.Pool,

/// Loaded on first use, so modes that never ask a model never reach the
/// gateway. Read through `loadedCloud`.
cloud: ?Cloud = null,
cloud_loaded: bool = false,
cloud_mutex: std.Io.Mutex = .init,

/// Picks the decision model's provider, "gemini" or "typesafe". Unset,
/// TypeSafe answers: a Google key alone never sends page content to Gemini.
pub const decision_provider_env_var_name = "LIGHTPANDA_DECISION_PROVIDER";

/// What to set for the decision model, for a message telling someone to.
pub const decision_env_hint = zenai.decisions.envHint(decision_provider_env_var_name);

pub fn init(allocator: Allocator, config: *const Config) !*App {
    const platform = try Platform.init(.{
        .v8_flags = config.v8Flags(),
        .gc_auto_min_mb = config.v8GCAutoMinMb(),
        .maglev_invocation_count = config.v8MaglevInvocationCount(),
        .locale = config.locale(),
        .timezone = config.timezone(),
    });
    errdefer platform.deinit();

    const snapshot = try Snapshot.load();
    errdefer snapshot.deinit();

    const regex_context: *Regex.Context = try .init(allocator);
    errdefer regex_context.deinit();

    var render_fonts: screenshot.Fonts = try .load(allocator, config.renderFonts());
    errdefer render_fonts.deinit(allocator);

    const app = try allocator.create(App);
    errdefer allocator.destroy(app);

    app.* = .{
        .config = config,
        .allocator = allocator,
        .platform = platform,
        .snapshot = snapshot,
        .regex_context = regex_context,
        .render_fonts = render_fonts,
        .network = undefined,
        .app_dir_path = undefined,
        .telemetry = undefined,
        .arena_pool = undefined,
        .default_sanitizer = undefined,
        .watchdog = .init(config.watchdogMs()),
        .http_client = zenai.http.newClient(lp.io, allocator),
        // The calling session waits on an ask, so fail fast rather than
        // honouring a Retry-After on the browser thread.
        .decisions = .init(lp.io, allocator, lp.environ, .{
            .retry_policy = .disabled,
            .request_timeout_ms = 10_000,
            .provider_env_var_name = decision_provider_env_var_name,
            .http_client = &app.http_client,
            .source = .{ .context = app, .credentials = cloudDecisions },
        }),
    };
    errdefer app.decisions.deinit();

    try app.watchdog.start();
    errdefer app.watchdog.deinit();

    app.network = try Network.init(app);
    errdefer app.network.deinit();

    app.app_dir_path = getAndMakeAppDir(allocator);

    app.telemetry = try Telemetry.init(app);
    errdefer app.telemetry.deinit(allocator);

    var arena_config: ArenaPool.Config = .{};
    // Undocumented, for experimentation on remove the pool
    if (std.c.getenv("LIGHTPANDA_DISABLE_ARENA_POOL") != null) {
        arena_config.enabled = false;
        log.info(.app, "arena pool disabled", .{});
    }
    app.arena_pool = ArenaPool.init(allocator, arena_config);
    errdefer app.arena_pool.deinit();

    app.default_sanitizer = try .initDefault(&app.arena_pool);

    return app;
}

/// Null without LIGHTPANDA_TOKEN or when the gateway can't be reached.
pub fn loadedCloud(self: *App) error{OutOfMemory}!?*const Cloud {
    self.cloud_mutex.lockUncancelable(lp.io);
    defer self.cloud_mutex.unlock(lp.io);
    if (!self.cloud_loaded and !lp.IS_TEST) {
        self.cloud = try Cloud.load(self.allocator, self.app_dir_path, &self.http_client);
    }
    self.cloud_loaded = true;
    return if (self.cloud) |*c| c else null;
}

/// `decisions`' source: Lightpanda Cloud, loaded by the first ask.
fn cloudDecisions(context: *anyopaque) error{OutOfMemory}!?zenai.decisions.Pool.Credentials {
    const self: *App = @ptrCast(@alignCast(context));
    const cloud = try self.loadedCloud() orelse return null;
    // An unknown provider is the env path's error to report.
    const forced = zenai.decisions.envForcedProvider(lp.environ(), decision_provider_env_var_name) catch return null;
    return cloud.decisionsFor(forced);
}

pub fn nextFrameId(self: *App) u32 {
    return self.frame_id_gen.fetchAdd(1, .monotonic) +% 1;
}

pub fn deinit(self: *App) void {
    const allocator = self.allocator;
    // All browsers are gone by now, so the entry list is empty; this just
    // stops the checker thread.
    self.watchdog.deinit();
    if (self.app_dir_path) |app_dir_path| {
        allocator.free(app_dir_path);
        self.app_dir_path = null;
    }
    self.telemetry.deinit(allocator);
    self.network.deinit();
    // After `network`: its adblock regexes free through this context.
    self.regex_context.deinit();
    self.snapshot.deinit();
    self.platform.deinit();
    self.default_sanitizer.deinitDefault();
    self.render_fonts.deinit(allocator);
    self.arena_pool.deinit();

    self.decisions.deinit();
    if (self.cloud) |*c| c.deinit();
    self.http_client.deinit();

    allocator.destroy(self);
}

pub fn getAndMakeAppDir(allocator: Allocator) ?[]const u8 {
    if (lp.IS_TEST) {
        return allocator.dupe(u8, "/tmp") catch unreachable;
    }
    const app_dir_path = getAppDataDir(allocator, "lightpanda") catch |err| {
        log.warn(.app, "get data dir", .{ .err = err });
        return null;
    };

    std.Io.Dir.cwd().createDirPath(lp.io, app_dir_path) catch |err| switch (err) {
        else => {
            log.warn(.app, "create data dir", .{ .err = err, .path = app_dir_path });
            allocator.free(app_dir_path);
            return null;
        },
    };
    return app_dir_path;
}

pub fn getAppDataDir(allocator: Allocator, appname: []const u8) ![]const u8 {
    switch (@import("builtin").os.tag) {
        .macos, .ios => {
            const home = std.c.getenv("HOME") orelse return error.AppDataDirUnavailable;
            return std.fs.path.join(allocator, &.{ std.mem.span(home), "Library", "Application Support", appname });
        },
        else => {
            if (std.c.getenv("XDG_DATA_HOME")) |xdg| {
                const x = std.mem.span(xdg);
                if (x.len > 0) {
                    return std.fs.path.join(allocator, &.{ x, appname });
                }
            }
            const home = std.c.getenv("HOME") orelse return error.AppDataDirUnavailable;
            return std.fs.path.join(allocator, &.{ std.mem.span(home), ".local", "share", appname });
        },
    }
}
