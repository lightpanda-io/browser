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

const App = @import("../App.zig");
const Watchdog = @import("../Watchdog.zig");
const Notification = @import("../Notification.zig");
const HttpClient = @import("../network/HttpClient.zig");

const js = @import("js/js.zig");
const Page = @import("Page.zig");
const Session = @import("Session.zig");
const Viewport = @import("Viewport.zig");
const DocumentRegistry = @import("DocumentRegistry.zig");

const Selector = @import("webapi/selector/Selector.zig");
const Geolocation = @import("webapi/geolocation/Geolocation.zig");
const PermissionState = @import("webapi/Permissions.zig").State;

const log = lp.log;
const ArenaPool = App.ArenaPool;
const Allocator = std.mem.Allocator;

// Browser is an instance of the browser.
// You can create multiple browser instances.
// A browser contains only one session.
const Browser = @This();

env: js.Env,
app: *App,
session: ?Session,
allocator: Allocator,
arena_pool: *ArenaPool,
http_client: HttpClient,

// Shared across pages, survives navigation. See Selector.Cache.
selector_cache: Selector.Cache,

// Pinned-arena bytes we haven't told v8 about yet
arena_account: lp.Arena.Account = .{},

// Our isolate's heap size as of the last reportJsHeap().
last_reported_js_bytes: usize = 0,
last_js_heap_sample_ms: u64 = 0,

// Permission state set via CDP Browser.grantPermissions / setPermission /
// resetPermissions, keyed by permission name (e.g. "geolocation"). Read back
// by navigator.permissions.query(). Scoped to the Browser so it persists
// across page navigations, mirroring how Chrome scopes permissions to the
// browser context. Keys are owned by `allocator`; values are enum tags.
permissions: std.StringHashMapUnmanaged(PermissionState) = .empty,

// What navigator.clipboard.writeText last wrote, owned by `allocator`. Never
// the system clipboard: each Browser (a CDP connection, an MCP session) has
// its own, kept across navigations.
clipboard: []const u8 = "",

// Runtime viewport override
viewport_override: ?Viewport = null,

// Screenshot renderer (fonts, glyph cache); created on the first screenshot.
renderer: ?*lp.screenshot.Renderer = null,

// Runtime geolocation override
geolocation_override: ?Geolocation.Override = null,

// Set while Emulation.setTimezoneOverride has moved ICU's default time zone,
// so closing the session knows to put the host's zone back.
timezone_overridden: bool = false,

// Every Document allocated in this browser session, allows nodes to refer to
// documents by their index. (TODO: this will probably eventually be moved
// to the Page, but we need other changes first)
documents: DocumentRegistry,

// used by sessions to allocate pages.
page_pool: std.heap.MemoryPool(Page),

// Registered with App.watchdog for the lifetime of the env. The watchdog
// checker thread reads it until Browser.deinit unregisters.
watchdog_entry: Watchdog.Entry,

// Pool for FinalizerCallback.Identity structs — the records V8 weak-callback
// parameters point at. Scoped to the Browser (i.e. the V8 Isolate's lifetime)
// rather than the Session: V8 can run a weak finalizer arbitrarily late, any
// time up until the Isolate is torn down, so these must outlive every Session.
// Freed in deinit *after* env.deinit() tears down the Isolate — the point past
// which no finalizer can fire.
fc_identity_pool: std.heap.MemoryPool(js.FinalizerCallback.Identity),

// Monotonic frame-ID generator scoped to this Browser (one per CDP
// connection). Lives here, not on Session, because CDP target IDs
// (encoded as `FID-{d:0>10}`) must be unique for the lifetime of the
// connection -- a Session-scoped counter would re-issue the same
// `FID-0000000001` for every fresh BrowserContext on the connection,
// which Playwright rejects with `Duplicate target FID-...` (issue
// #2472).
frame_id_gen: u32 = 0,

foreground_task_posted: std.atomic.Value(bool) = .init(false),

// Open for the lifetime of the Browser: begun in init, ended in deinit.
tracy_zone: lp.tracy.Ctx,

const InitOpts = struct {
    env: js.Env.InitOpts = .{},
};

// Allocate the next frame ID. Wrapping `+%` keeps this safe past 2^32
// allocations on a single connection (which would take days of
// continuous navigation; in practice we wrap the connection long
// before that). Callers must format with `FID-{d:0>10}` to match the
// existing CDP target-ID encoding (`src/cdp/id.zig`).
pub fn nextFrameId(self: *Browser) u32 {
    const id = self.frame_id_gen +% 1;
    self.frame_id_gen = id;
    return id;
}

pub fn init(self: *Browser, app: *App, opts: InitOpts) !void {
    const zone = lp.tracy.traceNamed(@src(), "Browser");
    errdefer zone.end();

    const allocator = app.allocator;

    var env = try js.Env.init(app, opts.env);
    errdefer env.deinit();

    self.* = .{
        .app = app,
        .env = env,
        .session = null,
        .page_pool = .empty,
        .documents = .init(allocator),
        .allocator = allocator,
        .arena_pool = &app.arena_pool,
        .http_client = undefined,
        .fc_identity_pool = .empty,
        .selector_cache = .init(allocator),
        .watchdog_entry = undefined,
        .tracy_zone = zone,
    };
    self.env.protectHeapLimit();
    try self.http_client.init(app);

    self.watchdog_entry = .{
        .env = &self.env,
        .heartbeat = &self.http_client.heartbeat,
    };
    app.watchdog.register(&self.watchdog_entry);

    self.env.setForegroundTaskPostedCallback(onForegroundTaskPosted, self);
}

pub fn deinit(self: *Browser) void {
    const zone = self.tracy_zone;
    defer zone.end();

    const allocator = self.allocator;

    self.prepareForTeardown();

    self.closeSession();

    lp.metrics.js_heap_physical_bytes.add(-@as(i64, @intCast(self.last_reported_js_bytes)));
    self.last_reported_js_bytes = 0;

    // V8 workers can post until the isolate is gone; http_client is freed
    // after env.
    self.env.setForegroundTaskPostedCallback(null, null);
    self.env.deinit();
    // After env.deinit() the Isolate is gone, so no further weak finalizer can
    // fire — only now is it safe to free the pool backing their parameters.
    self.fc_identity_pool.deinit(allocator);
    self.page_pool.deinit(allocator);
    self.documents.deinit();
    self.http_client.deinit();
    if (self.renderer) |r| r.deinit();
    self.clearPermissions();
    self.permissions.deinit(allocator);
    allocator.free(self.clipboard);
    self.selector_cache.deinit();
}

// Callback from v8 when a foreground task is posted.
// !!Can be called from various threads!! (v8 worker threads)
fn onForegroundTaskPosted(ctx: ?*anyopaque, delay_in_seconds: f64) callconv(.c) void {
    if (delay_in_seconds > 0) {
        return;
    }
    const self: *Browser = @ptrCast(@alignCast(ctx.?));
    if (self.foreground_task_posted.swap(true, .acq_rel)) {
        // it was already woken up before
        return;
    }

    // wakeup is thread-safe
    self.http_client.handles.wakeup() catch |err| {
        log.err(.browser, "foreground task wakeup", .{ .err = err });
    };
}

// Wait out a watchdog scan before clearing its termination request.
pub fn prepareForTeardown(self: *Browser) void {
    self.app.watchdog.unregister(&self.watchdog_entry);
    self.env.cancelTerminate();
}

// Set (or overwrite) the stored state for a permission. The name is duped into
// `allocator`; the state is a plain enum tag. Used by CDP
// Browser.grantPermissions / setPermission.
pub fn setPermission(self: *Browser, name: []const u8, state: PermissionState) !void {
    const gop = try self.permissions.getOrPut(self.allocator, name);
    if (!gop.found_existing) {
        gop.key_ptr.* = self.allocator.dupe(u8, name) catch |err| {
            _ = self.permissions.remove(name);
            return err;
        };
    }
    gop.value_ptr.* = state;
}

pub fn setClipboard(self: *Browser, text: []const u8) !void {
    const copy = try self.allocator.dupe(u8, text);
    self.allocator.free(self.clipboard);
    self.clipboard = copy;
}

// Clear all stored permissions, freeing the keys. Used by CDP
// Browser.resetPermissions and on teardown.
pub fn clearPermissions(self: *Browser) void {
    var it = self.permissions.keyIterator();
    while (it.next()) |key| {
        self.allocator.free(key.*);
    }
    self.permissions.clearRetainingCapacity();
}

// The viewport every consumer should read: the runtime override if set,
// otherwise the compile-time default.
pub fn setViewportOverride(self: *Browser, viewport: ?Viewport) void {
    self.viewport_override = viewport;
    const session = &(self.session orelse return);
    for (session.pages.items) |page| page.viewportChanged();
}

pub fn getViewport(self: *const Browser) Viewport {
    return self.viewport_override orelse Viewport.default;
}

// ICU has one default time zone per process, so the override reaches every
// isolate; only this one is told to drop its cached offsets.
pub fn setTimezoneOverride(self: *Browser, id: [:0]const u8) error{ UnknownTimeZone, AlreadyOverridden }!void {
    const acquired = !self.timezone_overridden;
    if (acquired and self.app.timezone_override_held.cmpxchgStrong(false, true, .acquire, .monotonic) != null) {
        return error.AlreadyOverridden;
    }
    errdefer if (acquired) {
        self.app.timezone_override_held.store(false, .release);
    };

    try js.Platform.setDefaultTimeZone(id);
    self.timezone_overridden = true;
    self.env.isolate.timeZoneChanged(.skip);
}

pub fn clearTimezoneOverride(self: *Browser) void {
    if (!self.timezone_overridden) {
        return;
    }
    self.timezone_overridden = false;
    self.env.isolate.timeZoneChanged(.redetect);
    self.app.timezone_override_held.store(false, .release);
}

pub fn newSession(self: *Browser, notification: *Notification) !*Session {
    self.closeSession();
    self.session = @as(Session, undefined);
    errdefer self.session = null;
    const session = &self.session.?;
    try Session.init(session, self, notification);
    return session;
}

pub fn closeSession(self: *Browser) void {
    if (self.session) |*session| {
        session.deinit();
        self.session = null;
        self.viewport_override = null;
        self.geolocation_override = null;
    }
    self.clearTimezoneOverride();
    self.flushArenaMemory();
}

// Tell v8 the net change in pinned native memory. This can start a GC.
pub fn flushArenaMemory(self: *Browser) void {
    const delta = self.arena_account.pending;
    if (delta == 0) {
        return;
    }
    self.arena_account.pending = 0;
    self.env.isolate.adjustAmountOfExternalAllocatedMemory(delta);
}

pub fn reportJsHeap(self: *Browser) void {
    const bytes = self.env.isolate.getHeapStatistics().total_physical_size;
    lp.metrics.js_heap_physical_bytes.add(@as(i64, @intCast(bytes)) - @as(i64, @intCast(self.last_reported_js_bytes)));
    self.last_reported_js_bytes = bytes;
}

// Called every Runner tick
pub fn sampleJsHeap(self: *Browser) void {
    const now = lp.datetime.milliTimestamp(.boot);
    if (now - self.last_js_heap_sample_ms < 1000) {
        // a busy page ticks often, we don't need to track this more than once
        // per second
        return;
    }
    self.last_js_heap_sample_ms = now;
    self.reportJsHeap();
}

pub fn runMicrotasks(self: *Browser) void {
    self.env.runMicrotasks();
}

pub fn runMacrotasks(self: *Browser) !void {
    const env = &self.env;

    try self.env.runMacrotasks();
    self.foreground_task_posted.store(false, .release);
    env.pumpMessageLoop();

    // either of the above could have queued more microtasks
    env.runMicrotasks();
}

pub fn hasBackgroundTasks(self: *Browser) bool {
    return self.env.hasBackgroundTasks();
}

pub fn waitForBackgroundTasks(self: *Browser) void {
    self.env.waitForBackgroundTasks();
}

pub fn hasMacrotasks(self: *Browser) bool {
    return self.env.hasMacrotasks();
}

pub fn msToNextTask(self: *Browser) ?u64 {
    return self.env.msToNextTask();
}

pub fn msToNextBlockingTask(self: *Browser) ?u64 {
    return self.env.msToNextBlockingTask();
}

pub fn runIdleTasks(self: *const Browser) void {
    self.env.runIdleTasks();
}
