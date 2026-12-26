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
const truncateUtf8 = @import("../string.zig").truncateUtf8;

const App = @import("../App.zig");
const Config = @import("../Config.zig");
const Notification = @import("../Notification.zig");

const Window = @import("webapi/Window.zig");
const storage = @import("webapi/storage/storage.zig");
const CacheStore = @import("webapi/cache/Store.zig");
const EventTarget = @import("webapi/EventTarget.zig");
const Navigation = @import("webapi/navigation/Navigation.zig");
const IdbManager = @import("webapi/storage/idb/idb.zig").Manager;
const SharedWorkerGlobalScope = @import("webapi/SharedWorkerGlobalScope.zig");
const ServiceWorkerGlobalScope = @import("webapi/ServiceWorkerGlobalScope.zig");

const URL = @import("URL.zig");
const Page = @import("Page.zig");
const Frame = @import("Frame.zig");
const Factory = @import("Factory.zig");
const Browser = @import("Browser.zig");
const PageGroup = @import("PageGroup.zig");
pub const Runner = @import("Runner.zig");

const log = lp.log;
const ArenaFactory = App.ArenaFactory;
const QueuedNavigation = Frame.QueuedNavigation;

// A Session represents a browsing context group (cookie jar, session storage,
// navigation history) within a Browser. It owns a set of live Pages — each a
// root Frame and all of its descendants — and is responsible for Page
// lifecycle (create, remove, replace on root navigation).

const Session = @This();

browser: *Browser,
arena: *lp.Arena,
// Session history, one per top-level browsing context, keyed by its root
// frame id. Outlives the Page: a root navigation's replacement Page reuses the
// frame id, and so the history. Removed by closePage.
navigations: std.AutoHashMapUnmanaged(u32, *Navigation) = .empty,
// localStorage, per origin. Its buckets' `session` is unused: sessionStorage
// belongs to a top-level browsing context, in `session_storage`.
storage_shed: storage.Shed,
// sessionStorage, per top-level browsing context (keyed by its root frame id),
// then per origin. Like `navigations`, it outlives the Page: a root
// navigation's replacement reuses the frame id, and so the storage.
session_storage: std.AutoHashMapUnmanaged(u32, *storage.Shed) = .empty,
idb: IdbManager, // Per-origin IndexedDB engines
cache_store: CacheStore, // Per-origin CacheStorage
// Backs `globalThis.lp.*`; values pre-stringified so the prelude splices
// them in without re-encoding.
bridge_store: std.StringHashMapUnmanaged([]const u8) = .empty,
notification: *Notification,
cookie_jar: storage.Cookie.Jar,
/// User-provided scripts to inject into header.
inject_scripts: []const []const u8 = &.{},

// Shared allocator. Used by Session itself and borrowed by Pages.
arena_factory: *ArenaFactory,

// All live top-level Pages, popups included, oldest first: a replacement
// takes its page's slot, so pages[0] stays the first page opened. During a
// root navigation this transiently holds both the live page and its in-flight
// replacement.
pages: std.ArrayList(*Page) = .empty,

// Monotonic creation counter for BroadcastChannels in this Session. A
// postMessage captures the current value so delivery targets only channels
// that existed when it was called
broadcast_sequence: u64 = 0,

// Live SharedWorkerGlobalScopes, keyed by "url\x00name", so every
// `new SharedWorker(url, name)` in the session connects to the same instance.
// Owned by the Page that creates it.
shared_workers: std.StringHashMapUnmanaged(*SharedWorkerGlobalScope) = .empty,

// url => SWGS. The SWGS is owned by the page, but can be shared with other
// pages by url.
service_workers: std.StringHashMapUnmanaged(*ServiceWorkerGlobalScope) = .empty,

_page_destruction_queue: std.ArrayList(*Page) = .empty,

// Popups whose window.close() ran. Their frames stopped right away; they
// leave `pages` at the next processQueuedNavigation, outside any JS call.
_closing_pages: std.ArrayList(*Page) = .empty,

// Round-robin cursor for fair page iteration (processQueuedNavigation)
_nav_cursor: usize = 0,

// Set by the agent script Runtime around one tool call so each `Page` handle's
// tools act on its own frame, not `pages[0]`. Null for all other callers.
// A frame id, not a pointer: a tool-triggered navigation commits a replacement
// Page mid-call, freeing the old Frame while keeping its frame id (see
// `commitPendingPage`).
_tool_frame_override: ?u32 = null,

// A popup the last action opened, or one `popups {follow}` chose; tools act
// on it until it closes. Only an explicit follow outranks
// `_tool_frame_override`, and only on that page: the Runtime re-arms the
// override every call, and a click's popup must not move a script's handle.
_followed_popup: ?FollowedPopup = null,

// Loader IDs are scoped to the Session: each new BrowserContext gets a
// fresh counter. Frame IDs (`frame_id_gen`) live on `Browser` instead so
// CDP target IDs stay unique across BrowserContext lifecycle on a single
// connection (see `Browser.frame_id_gen` and issue #2472).
loader_id_gen: u32 = 0,

// Console.* capture for the `consoleLogs` tool, capped at `max_console_bytes`.
// Opt-in via `enableConsoleCapture`: plain CDP `serve` never drains it, so
// leaving the listener off keeps the buffer at zero bytes.
_console_messages: std.Io.Writer.Allocating,
_console_capture: bool = false,
_console_last_url_start: usize = 0,
_console_last_url_len: usize = 0,

// configured external resources (images, stylesheet, worker, iframe) to load
load_resources: Config.LoadResources,

// opt-in unstable features (--experimental-features)
experimental_features: Config.ExperimentalFeatures,

/// Caller-supplied cancellation probe. `Runner._wait` polls it between
/// ticks; once `check` returns true the wait returns `error.Cancelled`.
/// The agent installs this so SIGINT can abort an in-flight tool call
/// (goto, search, waitForSelector, …) without sitting through the full
/// timeout.
cancel_hook: ?CancelHook = null,
/// Host handler for `PaymentRequest`; see `PaymentRequest.Hook`.
payment_hook: ?@import("webapi/payment/PaymentRequest.zig").Hook = null,
// Like Chrome, one PaymentRequest is shown at a time.
payment_showing: bool = false,
tool_observer: ?@import("tools.zig").Observer = null,

// Download handling configured via the `Browser.setDownloadBehavior` CDP
// method (see issue #2701). When `download_behavior` is `.allow` or
// `.allow_and_name`, a navigation whose response carries
// `Content-Disposition: attachment` is written to `download_path` instead
// of being parsed as a page, and (when `download_events_enabled` is set)
// `Browser.downloadWillBegin` / `Browser.downloadProgress` events are emitted.
// `download_path` is duped into the Session arena.
download_behavior: DownloadBehavior = .deny,
download_path: ?[]const u8 = null,
download_events_enabled: bool = false,

pub const DownloadBehavior = enum {
    allow,
    allow_and_name,
    // The CDP `default` behavior is mapped to `deny`: we don't write downloads
    // to disk unless the driver explicitly opts in with `allow`/`allowAndName`.
    deny,
    /// LP extension to `DownloadBehavior`; instead of writing files to disk,
    /// they are streamed over CDP.
    stream,
};

const CancelHook = struct {
    context: *anyopaque,
    check: *const fn (*anyopaque) bool,
};

pub fn isCancelled(self: *const Session) bool {
    const hook = self.cancel_hook orelse return false;
    return hook.check(hook.context);
}

const max_console_bytes = 64 * 1024;
const max_console_url_bytes = 512;

pub fn init(self: *Session, browser: *Browser, notification: *Notification) !void {
    const allocator = browser.app.allocator;
    const arena_factory = browser.arena_factory;

    const arena = try arena_factory.acquire("Session");
    errdefer arena.release();

    self.* = .{
        .arena = arena,
        .arena_factory = arena_factory,
        .storage_shed = .{},
        .idb = IdbManager.init(allocator),
        .cache_store = CacheStore.init(allocator),
        .browser = browser,
        .notification = notification,
        .cookie_jar = storage.Cookie.Jar.init(allocator, notification),
        ._console_messages = .init(allocator),
        .load_resources = browser.app.config.loadResources(),
        .experimental_features = browser.app.config.experimentalFeatures(),
    };
    errdefer self._console_messages.deinit();
}

pub fn deinit(self: *Session) void {
    if (self._console_capture) {
        self.notification.unregister(.console_message, self);
    }

    self.closeAllPages();

    // CorsGate/RobotsGate fetches are ownerless, so page/frame teardown above
    // never reaches them.
    //
    // They still carry this notification and can outlive it, so clear the pointer here or
    // Transfer.kill's later notify() dispatches through a freed Notification
    // once the caller runs notification.deinit() after this returns.
    var transfer_it = self.browser.http_client.transfers.valueIterator();
    while (transfer_it.next()) |t| {
        if (t.*.req.notification == self.notification) {
            t.*.req.notification = null;
        }
    }

    self.cookie_jar.deinit();

    {
        // Every context is disposed; this GC must not arm a termination.
        const env = &self.browser.env;
        const was_tearing_down = env.tearing_down;
        env.tearing_down = true;
        defer env.tearing_down = was_tearing_down;
        env.memoryPressureNotification(.critical);
    }

    self.storage_shed.deinit(self.browser.app.allocator);
    self.clearSessionStorage();
    self.session_storage.deinit(self.browser.app.allocator);
    self.idb.deinit();
    self.cache_store.deinit();
    {
        const allocator = self.browser.app.allocator;
        var it = self.bridge_store.iterator();
        while (it.next()) |kv| {
            allocator.free(kv.key_ptr.*);
            allocator.free(kv.value_ptr.*);
        }
        self.bridge_store.deinit(allocator);
    }
    self._console_messages.deinit();
    self.arena.release();
}

/// Register the console listener so `drainConsoleMessages` returns output. Idempotent.
pub fn enableConsoleCapture(self: *Session) !void {
    if (self._console_capture) return;
    try self.notification.register(.console_message, self, onConsoleMessage);
    self._console_capture = true;
}

fn onConsoleMessage(ctx: *anyopaque, msg: *const Notification.ConsoleMessage) !void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const aw = &self._console_messages;
    const start = aw.written().len;
    if (start >= max_console_bytes) return;

    const raw_url = if (self.findFrameByFrameId(msg.frame_id)) |frame|
        if (frame.page.frame.url.len > 0) frame.page.frame.url else "about:blank"
    else
        "unknown";
    const page_url = truncateUtf8(raw_url, max_console_url_bytes);
    const last_url: ?[]const u8 = if (self._console_last_url_len > 0)
        aw.written()[self._console_last_url_start .. self._console_last_url_start + self._console_last_url_len]
    else
        null;
    const need_header = last_url == null or !std.mem.eql(u8, last_url.?, page_url);

    // Format into a scratch buffer sized to the remaining budget so a single
    // 10 MB `console.log` can't bust the cap before the post-hoc check fires.
    const remaining = max_console_bytes - start;
    var scratch_buf: [max_console_bytes]u8 = undefined;
    var scratch: std.Io.Writer = .fixed(scratch_buf[0..remaining]);
    if (need_header) {
        scratch.print("--- {s} ---\n", .{page_url}) catch return;
    }
    const header_end = scratch.buffered().len;
    appendConsoleMessageInner(&scratch, msg) catch {};
    // Don't emit a page header with zero message bytes after it.
    if (need_header and scratch.buffered().len == header_end) return;

    aw.writer.writeAll(scratch.buffered()) catch {
        aw.shrinkRetainingCapacity(start);
        return;
    };
    if (need_header) {
        self._console_last_url_start = start + 4;
        self._console_last_url_len = page_url.len;
    }
}

fn appendConsoleMessageInner(w: *std.Io.Writer, msg: *const Notification.ConsoleMessage) !void {
    try w.print("[{s}] ", .{@tagName(msg.type)});
    for (msg.values, 0..) |value, i| {
        if (i > 0) try w.writeAll(" ");
        try value.format(w);
    }
    try w.writeByte('\n');
}

/// Drains and clears the buffered console output. The returned slice is valid
/// until the next dispatched `console_message` reuses the backing storage,
/// so callers must consume or copy it before that happens.
pub fn drainConsoleMessages(self: *Session) []const u8 {
    const text = self._console_messages.written();
    self._console_messages.clearRetainingCapacity();
    self._console_last_url_start = 0;
    self._console_last_url_len = 0;
    return text;
}

pub fn processDestroyQueues(self: *Session) void {
    {
        const queue = self._page_destruction_queue.items;
        if (queue.len > 0) {
            for (queue) |page| {
                if (comptime lp.IS_DEBUG) {
                    std.debug.assert(log.currentPage() != &page.log_context);
                }
                page.deinit();
                self.browser.page_pool.destroy(page);
            }
            self._page_destruction_queue.clearRetainingCapacity();
        }
    }
}

pub fn hasPage(self: *const Session) bool {
    return self.pages.items.len != 0;
}

// Allocate and initialize a Page.
fn allocatePage(self: *Session, frame_id: u32, group: ?*PageGroup) !*Page {
    const browser = self.browser;
    const page = try browser.page_pool.create(browser.allocator);
    errdefer browser.page_pool.destroy(page);

    try Page.init(page, self, frame_id, group);
    return page;
}

// Tear down and free a Page allocated via allocatePage.
fn queuePageDestruction(self: *Session, page: *Page) void {
    if (page.destroying) {
        // see Page.destroying field for why this is necessary.
        return;
    }
    page.destroying = true;
    if (std.mem.findScalar(*Page, self._closing_pages.items, page)) |i| {
        _ = self._closing_pages.swapRemove(i);
    }
    if (!page._frame_torn_down) {
        page.group.forgetOpener(page.frame.window);
    }
    self._page_destruction_queue.append(self.arena.allocator(), page) catch @panic("OOM");
}

fn retire(self: *Session, page: *Page) void {
    if (page.replaces) |live| {
        // page is being destroyed, if it was replacing a page, then update that
        // page's replacement to keep replaces<->replacement consistent.
        live.replacement = null;
        // Might have retired while transfer was active and the Frame's
        // header/error callback might still happen. Setting this null prevents
        // those callbacks from using this page post-retirement
        page.replaces = null;
    }

    if (page.replacement) |replacement| {
        // page is being destroyed, also detroy its replacement
        self.discardPendingPage(replacement);
    }

    page.frame.abortTransfers();
    self.removePageFromList(page);
    self.queuePageDestruction(page);
}

fn removePageFromList(self: *Session, page: *Page) void {
    if (std.mem.findScalar(*Page, self.pages.items, page)) |i| {
        // Ordered, so pages[0] stays the oldest page (see `pages`).
        _ = self.pages.orderedRemove(i);
    }
}

// Moves `new`, the last page in the list, to `old`'s slot, which `old` leaves.
fn takeSlot(self: *Session, old: *Page, new: *Page) void {
    const pages = self.pages.items;
    const i = std.mem.findScalar(*Page, pages, old) orelse return;
    const j = std.mem.findScalar(*Page, pages, new) orelse return;
    pages[i] = new;
    _ = self.pages.orderedRemove(j);
}

// Tear down the currently-active Page. Dispatches `frame_remove` first
// so CDP can clear inspector state while the OLD page is still walkable,
// then frees the slot and notifies Navigation. Used by removePage and
// by the synthetic-nav path (replaceRootImmediate). Does NOT touch any
// pending page — callers handle that themselves.
//
// Frame IDs are NOT reset here — the counter lives on `Browser` and is
// monotonic for the lifetime of the CDP connection so target IDs stay
// unique (issue #2472). The previous reset-to-zero behaviour was
// invisible within a single Session/BrowserContext (the next
// `installNewActivePage` was usually called with the old frame's
// explicit `frame_id`, see `replaceRootImmediate`) but caused
// `Duplicate target FID-...` collisions when a new BrowserContext
// allocated its first page after dispose.
//
// NOT a substitute for the careful 5-step sequence in commitPendingPage,
// which interleaves the OLD-page teardown with the pending-page promotion
// in a specific order.
fn tearDownPage(self: *Session, page: *Page, closing: bool) void {
    self.notification.dispatch(.frame_remove, .{ .frame_id = page.frame._frame_id, .closing = closing });
    self.retire(page);
}

// Allocate a Page in a free slot, publish it as the active page, and
// dispatch `frame_created` so CDP can bind its page handle to the new
// frame. Used by createPage and by the synthetic-nav path. Does NOT
// dispatch `frame_navigate` — the caller does that (or doesn't, for a
// blank initial page).
//
// On any failure after allocation, the errdefers roll back the Page
// and `active`, leaving the session pageless (the caller is responsible
// for any prior teardown of an old page).
//
// `index`: the slot the page takes (a replaced page's), else the end.
fn installNewActivePage(self: *Session, frame_id: u32, group: ?*PageGroup, index: ?usize) !*Frame {
    const page = try self.allocatePage(frame_id, group);
    errdefer self.queuePageDestruction(page);

    const i = index orelse self.pages.items.len;
    try self.pages.insert(self.arena.allocator(), i, page);
    errdefer _ = self.pages.orderedRemove(i);

    const frame = &page.frame;
    // Inform CDP the main frame has been created so it can point its page
    // handle at the new frame.
    self.notification.dispatch(.frame_created, frame);
    return frame;
}

pub fn createPage(self: *Session) !PageHandle {
    // Drain any pending Page deinits now, while we're at a known-safe point
    self.processDestroyQueues();

    if (comptime lp.IS_DEBUG) {
        log.debug(.browser, "create page", .{});
    }

    const frame_id = self.nextFrameId();
    const frame = try self.installNewActivePage(frame_id, null, null);

    frame.document._ready_state = .complete;
    try self.createNavigation(frame);

    return .{ .session = self, .frame_id = frame_id };
}

pub const OpenPopupOpts = struct {
    url: [:0]const u8,
    name: []const u8,
    opener: ?*Window, // null: noopener, the popup gets a PageGroup of its own.
    initiator_origin: ?[]const u8, // The origin of the frame that opens it.
};

// A new top-level browsing context, opened by `opener`'s script
pub fn openPopup(self: *Session, opener: *Frame, opts: OpenPopupOpts) !*Frame {
    const opener_page = opener.page;
    const frame_id = self.nextFrameId();
    const group = if (opts.opener != null) opener_page.group else null;
    const popup = try self.installNewActivePage(frame_id, group, null);
    const page = popup.page;
    errdefer self.closePage(frame_id);
    page.script_opened = true;

    // A popup is a top-level browsing context: it has its own session history.
    try self.createNavigation(popup);
    // and its own sessionStorage, which starts as a copy of its opener's
    if (opts.opener != null) {
        if (self.session_storage.get(opener_page.frame._frame_id)) |opener_shed| {
            const shed = try self.sessionStorageFor(popup);
            try shed.copySessionFrom(self.browser.app.allocator, opener_shed);
        }
    }

    popup.window._opener = opts.opener;
    if (opts.name.len > 0 and
        !std.ascii.eqlIgnoreCase(opts.name, "_blank") and
        !std.ascii.eqlIgnoreCase(opts.name, "_self") and
        !std.ascii.eqlIgnoreCase(opts.name, "_parent") and
        !std.ascii.eqlIgnoreCase(opts.name, "_top"))
    {
        popup.window._name = try page.arena.dupe(u8, opts.name);
    }

    const owner = self.popupOwner(opener_page);
    try owner.popups.append(owner.arena, frame_id);
    // the tools count them: a popup that never opened mustn't be one
    errdefer _ = owner.popups.pop();
    page.popup_owner = owner.frame._frame_id;
    self.notification.dispatch(.popup_opened, &.{ .popup = popup, .opener = opener });

    popup.navigate(opts.url, .{ .reason = .script, .initiator_origin = opts.initiator_origin }) catch |err| {
        log.debug(.frame, "popup navigate failure", .{ .url = opts.url, .err = err });
        return err;
    };
    return popup;
}

// The Page whose `popups` lists `page`'s windows
pub fn popupOwner(self: *Session, page: *Page) *Page {
    const owner_id = page.popup_owner orelse return page;
    return self.livePage(owner_id) orelse page;
}

// window.close() of a popup. Frames stop now and the Page at the next
// processQueuedNavigation (we're in the popup's JS, or its opener's).
pub fn closePopup(self: *Session, page: *Page) !void {
    try self._closing_pages.ensureUnusedCapacity(self.arena.allocator(), 1);
    page.frame.close();
    self._closing_pages.appendAssumeCapacity(page);
}

fn processClosingPages(self: *Session) bool {
    if (self._closing_pages.items.len == 0) {
        return false;
    }

    // A page closed another way since (CDP, a replacement's commit) left the
    // list (queuePageDestruction). Popped, since closing one can remove others.
    while (self._closing_pages.pop()) |page| {
        self.removeClosedPage(page);
    }
    return true;
}

// Takes `page`, whose frames were closed (Frame.close), out of the session.
fn removeClosedPage(self: *Session, page: *Page) void {
    self.notification.dispatch(.frame_remove, .{ .frame_id = page.frame._frame_id, .closing = true });
    if (page.replacement) |pending| {
        self.discardPendingPage(pending);
    }
    self.removePageFromList(page);

    if (page.group.isShared() == false) {
        self.queuePageDestruction(page);
        return;
    }
    // The other Pages' JS can still use its Window: its frames stay until
    // the group goes.
    page.group.forgetOpener(page.frame.window);
    page.group.parkPage(page) catch |err| {
        log.err(.browser, "park closed popup", .{ .err = err });
        self.queuePageDestruction(page);
    };
}

// Tear down the live page for `frame_id` and any in-flight replacement.
pub fn closePage(self: *Session, frame_id: u32) void {
    const live = self.livePage(frame_id) orelse return;

    // Its popups go with it. Chrome keeps them open, as tabs of their own,
    // but ours aren't BiDi contexts yet, and the agent's tools would fall
    // back to one as pages[0].
    for (live.popups.items) |popup_id| {
        if (popup_id != frame_id) {
            self.closePage(popup_id);
        }
    }

    // As for window.close(): the other Pages of its group still see its
    // Window (w.closed), so it's parked, not destroyed.
    if (live.group.isShared()) {
        if (std.mem.findScalar(*Page, self._closing_pages.items, live)) |i| {
            _ = self._closing_pages.swapRemove(i);
        }
        live.frame.close();
        self.removeClosedPage(live);
        return;
    }

    // If a navigation is in flight, drop the pending Page first. Its
    // transfer was protected from abort to survive commitPendingPage's
    // teardown of the old page, but we are now permanently removing the
    // page state — the pending transfer should die with it.
    if (self.replacementOf(live)) |pending| {
        self.discardPendingPage(pending);
    }
    self.tearDownPage(live, true);
}

// Creates the session history of `frame`, a new browsing context: a page's
// root frame, a popup or an iframe.
// https://html.spec.whatwg.org/multipage/document-sequences.html --
// Creating a new browsing context always produces an initial about:blank
// Document with its own session history entry, even before any real
// navigation happens. Without this, navigation.currentEntry crashes on
// a browsing context that hasn't navigated yet.
pub fn createNavigation(self: *Session, frame: *Frame) !void {
    const navigation = try self.getOrCreateNavigation(frame._frame_id);
    _ = try navigation.pushEntry(
        frame.url,
        .{ .source = .navigation, .value = null },
        frame,
        false,
    );
    navigation._initial_entry = true;
}

// Drops the session history of the browsing context `frame_id`.
// The Navigation's memory lives in the session arena.
pub fn removeNavigation(self: *Session, frame_id: u32) void {
    _ = self.navigations.remove(frame_id);
}

// The sessionStorage of `frame`'s top-level browsing context, per origin.
pub fn sessionStorageFor(self: *Session, frame: *const Frame) !*storage.Shed {
    const allocator = self.browser.app.allocator;
    const gop = try self.session_storage.getOrPut(allocator, topFrame(frame)._frame_id);
    if (gop.found_existing) {
        return gop.value_ptr.*;
    }
    errdefer _ = self.session_storage.remove(topFrame(frame)._frame_id);
    const shed = try allocator.create(storage.Shed);
    shed.* = .{};
    gop.value_ptr.* = shed;
    return shed;
}

// As sessionStorageFor, but null when the browsing context never used it.
pub fn sessionStorageIfAny(self: *const Session, frame: *const Frame) ?*storage.Shed {
    return self.session_storage.get(topFrame(frame)._frame_id);
}

// Drops the sessionStorage of the top-level browsing context `frame_id`.
pub fn removeSessionStorage(self: *Session, frame_id: u32) void {
    const kv = self.session_storage.fetchRemove(frame_id) orelse return;
    const allocator = self.browser.app.allocator;
    kv.value.deinit(allocator);
    allocator.destroy(kv.value);
}

fn clearSessionStorage(self: *Session) void {
    const allocator = self.browser.app.allocator;
    var it = self.session_storage.valueIterator();
    while (it.next()) |shed| {
        shed.*.deinit(allocator);
        allocator.destroy(shed.*);
    }
    self.session_storage.clearRetainingCapacity();
}

fn topFrame(frame: *const Frame) *const Frame {
    var top = frame;
    while (top.parent) |parent| {
        top = parent;
    }
    return top;
}

fn getOrCreateNavigation(self: *Session, frame_id: u32) !*Navigation {
    const gop = try self.navigations.getOrPut(self.arena.allocator(), frame_id);
    if (gop.found_existing) {
        return gop.value_ptr.*;
    }
    errdefer _ = self.navigations.remove(frame_id);
    gop.value_ptr.* = try Factory.chainedWithAllocator(self.arena.allocator(), .{
        EventTarget{ ._type = .navigation },
        Navigation{ ._proto = undefined },
    });
    return gop.value_ptr.*;
}

// The session history of `frame`'s own browsing context, kept when the frame
// navigates.
// TODO: window.history is joint in Chrome: its length and traversals cover the
// entries of every frame of the page. Ours only covers the frame's own.
pub fn navigationFor(self: *const Session, frame: *const Frame) *Navigation {
    return self.navigations.get(frame._frame_id) orelse {
        lp.assert(false, "Session.navigationFor no navigation", .{ .frame_id = frame._frame_id });
    };
}

// Does not dispatch notifications. Used in session.deinit() and used in tests.
// We queue then process so that there is a single place (processDestroyQueues)
// where pages get destroyed.
pub fn closeAllPages(self: *Session) void {
    self._closing_pages.clearRetainingCapacity();
    for (self.pages.items) |page| {
        page.frame.abortTransfers();
        self.queuePageDestruction(page);
    }
    self.pages.clearRetainingCapacity();
    self.navigations.clearRetainingCapacity();
    self.clearSessionStorage();
    self.processDestroyQueues();
}

pub fn getArena(self: *Session, debug: []const u8) !*lp.Arena {
    return self.arena_factory.acquire(debug);
}

// For an arena owned by a JS-exposed object, freed by its finalizer.
pub fn getPinnedArena(self: *Session, debug: []const u8) !*lp.Arena {
    return self.arena_factory.acquirePinned(&self.browser.arena_account, debug);
}

pub fn stopLoading(self: *Session, frame_id: u32) void {
    const live = self.livePage(frame_id) orelse return;
    if (self.replacementOf(live)) |pending| {
        pending.frame.stopLoading();
    }
    live.frame.stopLoading();
}

pub fn livePage(self: *Session, frame_id: u32) ?*Page {
    for (self.pages.items) |page| {
        if (page.frame._frame_id == frame_id) {
            // If this page is replacing another page, then other page is
            // considered the "live" on. Only once this page is committed will
            // that swap.
            return page.replaces orelse page;
        }
    }
    return null;
}

pub fn pendingOrLivePage(self: *Session, frame_id: u32) ?*Page {
    for (self.pages.items) |page| {
        if (page.frame._frame_id == frame_id) {
            return page.replacement orelse page;
        }
    }
    return null;
}

// The in-flight replacement for `page`
pub fn replacementOf(self: *Session, page: *Page) ?*Page {
    const replacement = page.replacement;

    if (comptime lp.IS_DEBUG) {
        // quick check to make sure our replacement <=> replaces link is in sync
        var found: ?*Page = null;
        for (self.pages.items) |p| {
            if (p.replaces == page) {
                found = p;
                break;
            }
        }
        std.debug.assert(found == replacement);
    }
    return replacement;
}

// DEPRECATED.
// Needed by Runner so long as Runner is largel single-page driven.
// Ultimately the goal is that runner is full multi-page, but during this
// transition to multi-page sessions, we maintain the idea that one page is
// the "main" page.
pub fn primaryPage(self: *Session) ?PageHandle {
    if (self.pages.items.len == 0) {
        return null;
    }
    const page = self.pages.items[0];
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(page.replaces == null);
    }
    return .{ .session = self, .frame_id = page.frame._frame_id };
}

// DEPRECATED. Exists during our transition to multi-page sessions.
pub fn currentFrame(self: *Session) ?*Frame {
    if (self._tool_frame_override) |frame_id| {
        // No pages[0] fallthrough: the override targets one specific page.
        const override_frame = self.findFrameByFrameId(frame_id) orelse return null;
        // Not cleared on a mismatch: a follow on a sibling page applies again
        // when the Runtime calls into it.
        const followed = self._followed_popup orelse return override_frame;
        if (!followed.explicit) return override_frame;
        const popup = self.findFrameByFrameId(followed.frame_id) orelse return override_frame;
        // a window this page opened, not another page's
        const owner = self.popupOwner(override_frame.page);
        if (popup.parent != null or std.mem.findScalar(u32, owner.popups.items, followed.frame_id) == null) {
            return override_frame;
        }
        return popup;
    }
    if (self._followed_popup) |followed| {
        if (self.findFrameByFrameId(followed.frame_id)) |frame| {
            return frame;
        }
        self._followed_popup = null;
    }
    if (self.pages.items.len == 0) {
        return null;
    }
    const page = self.pages.items[0];
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(page.replaces == null);
    }
    return &page.frame;
}

/// See `_tool_frame_override`. Pass null to clear.
pub fn setToolFrameOverride(self: *Session, frame_id: ?u32) void {
    self._tool_frame_override = frame_id;
}

pub const FollowedPopup = struct {
    frame_id: u32,
    explicit: bool,
};

/// See `_followed_popup`.
pub fn followPopup(self: *Session, popup: FollowedPopup) void {
    self._followed_popup = popup;
}

// Multi-page aware: frame ids are globally unique (monotonic on `Browser`).
// First we find the "live" page for a frame, then we search every nested
// frame within that page.
pub fn findFrameByFrameId(self: *Session, frame_id: u32) ?*Frame {
    if (self.livePage(frame_id)) |page| {
        return &page.frame;
    }
    for (self.pages.items) |page| {
        if (page.findFrameByFrameId(frame_id)) |frame| {
            return frame;
        }
    }
    return null;
}

/// The frame showing the document with this loader id, which a navigation
/// replaces even though the frame keeps its id.
pub fn findFrameByLoaderId(self: *Session, loader_id: u32) ?*Frame {
    for (self.pages.items) |page| {
        if (page.findFrameByLoaderId(loader_id)) |frame| {
            return frame;
        }
    }
    return null;
}

pub fn runner(self: *Session, opts: Runner.Opts) Runner {
    return Runner.init(self, opts);
}

/// Page transfers run on the session thread's curl multi; left unserviced
/// while the frontend waits on input they die on curl's wall-clock timeout.
/// Returns how long the caller may block before pumping again.
pub fn idleSlice(self: *Session) u31 {
    const quiet_ms = 250;
    self.processDestroyQueues();

    if (self.pages.items.len == 0) {
        // no page, we don't want the watchdog to kill us.
        self.browser.http_client.heartbeat.disarm();
        return quiet_ms;
    }
    const page = self.pages.items[0];

    var r = self.runner(.{});
    const result = r.tickForFrame(page.frame._frame_id, 25, .{ .until = .done }) catch return quiet_ms;
    return switch (result) {
        .done => quiet_ms,
        .ok => |next_ms| @intCast(@min(next_ms, quiet_ms)),
    };
}

/// Pump until another thread sets `event`, so a blocking call made off this
/// thread doesn't starve the page.
pub fn pumpUntil(self: *Session, event: *std.Io.Event) void {
    while (!event.isSet()) {
        const idle_ms = self.idleSlice();
        event.waitTimeout(lp.io, .{ .duration = .{ .raw = .fromMilliseconds(idle_ms), .clock = .awake } }) catch {};
    }
}

/// `@call(.auto, func, args)` on a helper thread, pumping until it returns.
/// Falls back to calling it here if the thread can't start.
pub fn runPumped(self: *Session, comptime func: anytype, args: anytype) @TypeOf(@call(.auto, func, args)) {
    const Call = struct {
        result: @TypeOf(@call(.auto, func, args)) = undefined,
        done: std.Io.Event = .unset,

        fn run(call: *@This(), call_args: @TypeOf(args)) void {
            call.result = @call(.auto, func, call_args);
            call.done.set(lp.io);
        }
    };
    var call: Call = .{};
    const thread = std.Thread.spawn(.{}, Call.run, .{ &call, args }) catch return @call(.auto, func, args);
    self.pumpUntil(&call.done);
    thread.join();
    return call.result;
}

// Snapshots the Execution of every global with `origin` in the live Pages:
// their frames, descendant iframes and each frame's worker scopes.
//
// The returned set is fixed, so a caller may run user JS (which can create or
// tear down frames/workers) while walking it without invalidating the slice.
pub fn executionsForOrigin(self: *Session, arena: std.mem.Allocator, origin: []const u8) ![]*lp.js.Execution {
    var list: std.ArrayList(*lp.js.Execution) = .empty;
    for (self.pages.items) |page| {
        if (page.replaces != null) {
            // pending, its replaced page is the live one
            continue;
        }
        try page.appendExecutionsForOrigin(arena, origin, &list);
    }
    return list.items;
}

// Emulated offline (CDP's Network.emulateNetworkConditions): requests fail as
// with no network, navigator.onLine is false, and every window hears the
// change before this returns. The handlers run page JS, which can add or
// remove pages and frames, so the windows are collected first. A closed page
// or a removed frame is only freed later, so the list stays valid.
pub fn setOffline(self: *Session, offline: bool) !void {
    const client = &self.browser.http_client;
    if (client.offline == offline) {
        return;
    }
    client.offline = offline;

    const arena = try self.getArena("Session.setOffline");
    defer arena.release();

    var frames: std.ArrayList(*Frame) = .empty;
    for (self.pages.items) |page| {
        if (page.replaces != null) {
            // pending, its replaced page is the live one
            continue;
        }
        try appendFrameTree(arena.allocator(), &page.frame, &frames);
    }
    for (frames.items) |frame| {
        try Window.fireOnlineChange(frame, offline);
    }
}

fn appendFrameTree(arena: std.mem.Allocator, frame: *Frame, list: *std.ArrayList(*Frame)) !void {
    try list.append(arena, frame);
    for (frame.child_frames.items) |child| {
        try appendFrameTree(arena, child, list);
    }
}

pub fn scheduleNavigation(_: *Session, frame: *Frame) !void {
    return frame.page.scheduleNavigation(frame);
}

// Drain one page's queued navigations and return whether any page had work.
// Processing a root navigation mutates self.pages, so it's safer to do this
// just once, signal the caller, and have them call again. We use a cursor
// to prevent one page from starving the rest.
pub fn processQueuedNavigation(self: *Session) !bool {
    if (self.processClosingPages()) {
        return true;
    }

    const pages = self.pages.items;
    if (pages.len == 0) {
        return false;
    }

    var i = self._nav_cursor;
    if (i >= pages.len) {
        i = 0;
    }

    for (0..pages.len) |_| {
        const page = pages[i];

        i += 1;
        if (i == pages.len) {
            i = 0;
        }

        if (page.queued_navigation.items.len != 0) {
            // i was already incremented (and wrapped) to the "next" page
            self._nav_cursor = i;
            try self.processPageQueuedNavigation(page);
            return true;
        }
    }
    return false;
}

fn processPageQueuedNavigation(self: *Session, page: *Page) !void {
    const navigations = page.queued_navigation;
    if (page.queued_navigation == &page.queued_navigation_1) {
        page.queued_navigation = &page.queued_navigation_2;
    } else {
        page.queued_navigation = &page.queued_navigation_1;
    }

    if (page.frame._queued_navigation != null) {
        // This is both an optimization and a simplification of sorts. If the
        // root frame is navigating, then we don't need to process any other
        // navigation. Also, the navigation for the root frame and for a frame
        // is different enough that have two distinct code blocks is, imo,
        // better. Yes, there will be duplication.
        navigations.clearRetainingCapacity();
        if (page.group.isShared()) {
            // Navigates in place, like an iframe: see PageGroup.isShared.
            return self.processFrameNavigation(&page.frame, page.frame._queued_navigation.?);
        }
        return self.processRootQueuedNavigation(page);
    }

    const about_blank_queue = &page.queued_queued_navigation;
    defer about_blank_queue.clearRetainingCapacity();

    // First pass: process async navigations (non-about:blank)
    for (navigations.items) |frame| {
        const qn = frame._queued_navigation orelse {
            // Dropped since it was queued: a navigation processed before it
            // tore the frame down with its parent, or cancelled it.
            log.debug(.frame, "skipped null queued nav", .{});
            continue;
        };

        if (qn.is_about_something) {
            // Defer about:blank or about:srcdoc to second pass
            try about_blank_queue.append(self.arena.allocator(), frame);
            continue;
        }

        // qn is invalid after this
        self.processFrameNavigation(frame, qn) catch {
            // already logged
        };
    }

    navigations.clearRetainingCapacity();

    // Second pass: process synchronous navigations (about:blank)
    // These may trigger new navigations which go into queued_navigation.
    // Mirror the first pass: a failure on one frame must not orphan the
    // rest of the queue (the `defer clearRetainingCapacity` would wipe
    // siblings whose _queued_navigation stays set).
    for (about_blank_queue.items) |frame| {
        const qn = frame._queued_navigation orelse {
            // Dropped since the first pass, as above.
            log.debug(.frame, "skipped null queued nav", .{});
            continue;
        };
        self.processFrameNavigation(frame, qn) catch |err| {
            log.debug(.frame, "frame navigation", .{ .url = qn.url, .err = err });
        };
    }

    // Safety: Remove any about:blank navigations that were queued during
    // processing to prevent infinite loops. New navigations have been queued
    // in the other buffer.
    const new_navigations = page.queued_navigation;
    var i: usize = 0;
    while (i < new_navigations.items.len) {
        const frame = new_navigations.items[i];
        if (frame._queued_navigation) |qn| {
            if (qn.is_about_something) {
                log.debug(.frame, "recursive about blank", .{});
                // Never processed: it must not hold settled. The frame keeps it
                // until deinit.
                qn.settle_hold.release();
                _ = page.queued_navigation.swapRemove(i);
                continue;
            }
        }
        i += 1;
    }
}

fn processFrameNavigation(self: *Session, frame: *Frame, qn: *QueuedNavigation) !void {
    frame._queued_navigation = null;
    defer qn.release();

    // A popup whose window was close()'d is parked in its group and torn
    // down with it. It must never be navigated. This navigation
    // can happen _after_ window.close() has been called (because JS can do
    // anything with that window), so the safest place to prevent navigation
    // from happening is here.
    if (frame.window._closed) {
        return;
    }

    const task_scope = frame.js.attribution.enter(qn.task);
    defer task_scope.exit();

    self._processFrameNavigation(frame, qn) catch |err| {
        log.debug(.frame, "frame navigation", .{ .url = qn.url, .err = err });
        return err;
    };
}

fn _processFrameNavigation(self: *Session, frame: *Frame, qn: *QueuedNavigation) !void {
    // The root of a Page whose group is shared (see PageGroup.isShared).
    if (frame.parent == null) {
        return self.navigateRootInPlace(frame.page, qn.url, qn.opts);
    }

    const iframe = frame.iframe.?;
    const parent = frame.parent.?;

    errdefer iframe._window = null;

    // was the previous navigation of this frame delaying the paren't load event?
    const was_delaying = frame._delays_parent_load and !frame._parent_notified;

    // we weren't delaying the parent' load navigation, but now we should
    const starts_delaying = !was_delaying and !iframe.isLazyLoading();

    if (starts_delaying) {
        parent._pending_loads += 1;
    }

    const frame_id = frame._frame_id;
    const reuse_window = frame.window;
    // The browsing context's name survives a navigation (it lives in the Page
    // arena), but Frame.init resets the window.
    const saved_name = reuse_window._name;
    const page = frame.page;
    frame.deinit();
    frame.* = undefined;

    errdefer {
        // If anything fails from this point on, frame.deinit will be called
        // and we need to remove the frame from the parent's frame list.
        for (parent.child_frames.items, 0..) |f, i| {
            if (f == frame) {
                parent.child_frames_sorted = false;
                _ = parent.child_frames.swapRemove(i);
                break;
            }
        }
    }

    try Frame.init(frame, frame_id, page, .{ .parent = parent, .reuse_window = reuse_window });
    errdefer {
        if (starts_delaying) {
            parent._pending_loads -= 1;
        }
        frame.deinit();
    }

    frame.iframe = iframe;
    frame.window._name = saved_name;
    // If we transition from was_delaying to !starts_delaying, we could potentially
    // call `parent._pending_loads -= 1;` but it's hard to reason through the
    // edge cases. So instead we carry it over, at worse delaying the parent's load
    // in the very unlikely case that the iframe was switch from non-lazy to lazy.
    frame._delays_parent_load = was_delaying or starts_delaying;
    iframe._window = frame.window;

    frame.navigate(qn.url, qn.opts) catch |err| {
        log.debug(.browser, "queued frame navigation error", .{ .err = err });
        return err;
    };
}

// Re-navigates the root Frame of `page` in place: the Frame pointer and its
// Window stay, so the Window another Page of the group holds (window.open's
// return value, window.opener) follows the navigation.
fn navigateRootInPlace(self: *Session, page: *Page, url_: [:0]const u8, opts_: Frame.NavigateOpts) !void {
    // An older navigation, started before the group was shared, would commit
    // over this one.
    if (page.replacement) |pending| {
        self.discardPendingPage(pending);
    }

    // The caller's url and opts can live in the frame's call_arena (CDP's
    // Page.navigate, BiDi's navigate), which frame.deinit releases.
    const arena = try self.getArena("navigateRootInPlace");
    defer arena.release();
    const url, const opts = try dupeNavigation(arena.allocator(), url_, opts_);

    const frame = &page.frame;
    const frame_id = frame._frame_id;
    const reuse_window = frame.window;
    // _name lives in the group's arena and survives Frame.deinit
    const saved_name = reuse_window._name;
    const saved_opener = reuse_window._opener;

    if (comptime lp.IS_DEBUG) {
        log.debug(.browser, "root navigation in place", .{ .url = url });
    }

    // As for a replaced Page: CDP drops the old document's contexts and nodes
    // first, then binds the new frame.
    self.notification.dispatch(.frame_remove, .{ .frame_id = frame_id });
    frame.deinit();
    frame.* = undefined;

    Frame.init(frame, frame_id, page, .{ .reuse_window = reuse_window }) catch |err| {
        log.err(.browser, "root navigation in place", .{ .err = err, .url = url });
        reuse_window._closed = true;
        page._frame_torn_down = true;
        self.removePageFromList(page);
        self.queuePageDestruction(page);
        return err;
    };
    frame.window._name = saved_name;
    frame.window._opener = saved_opener;
    self.notification.dispatch(.frame_created, frame);

    frame.navigate(url, opts) catch |err| {
        log.debug(.browser, "root navigation in place", .{ .err = err, .url = url });
        return err;
    };
}

fn dupeNavigation(arena: std.mem.Allocator, url: [:0]const u8, opts: Frame.NavigateOpts) !struct { [:0]const u8, Frame.NavigateOpts } {
    var owned = opts;
    if (opts.body) |v| owned.body = try arena.dupe(u8, v);
    if (opts.header) |v| owned.header = try arena.dupeSentinel(u8, v, 0);
    if (opts.referer) |v| owned.referer = try arena.dupe(u8, v);
    if (opts.initiator_origin) |v| owned.initiator_origin = try arena.dupe(u8, v);
    if (opts.initiator_url) |site| switch (site) {
        .none => {},
        .url => |v| owned.initiator_url = .{ .url = try arena.dupeSentinel(u8, v, 0) },
    };
    switch (opts.kind) {
        .push => |state| if (state) |v| {
            owned.kind = .{ .push = try arena.dupe(u8, v) };
        },
        .replace => |state| if (state) |v| {
            owned.kind = .{ .replace = try arena.dupe(u8, v) };
        },
        .traverse, .reload => {},
    }
    // read by scheduleNavigation only, never by navigate
    owned.source_element = null;
    owned.form_data = null;
    return .{ try arena.dupeSentinel(u8, url, 0), owned };
}

fn processRootQueuedNavigation(self: *Session, page: *Page) !void {
    const current_frame = &page.frame;

    // Detach the QueuedNavigation. Whether we keep it on the active frame
    // (synthetic path) or transfer it to the pending frame (HTTP path), the
    // current frame must no longer claim it.
    const qn = current_frame._queued_navigation.?;
    current_frame._queued_navigation = null;

    // Synthetic navigations (about:blank, blob:) commit instantly — no HTTP,
    // so there is no in-flight window to worry about. Use the optimized
    // immediate-swap path for them.
    const is_synthetic = qn.is_about_something or std.mem.startsWith(u8, qn.url, "blob:");

    // The qn arena is consumed here regardless of success — frame.navigate
    // dupes the URL into the page's own arena, so we can release the qn
    // arena as soon as navigate returns.
    defer qn.release();

    if (is_synthetic) {
        return self.replaceRootImmediate(current_frame._frame_id, qn.url, qn.opts);
    }
    return self.initiateRootNavigation(current_frame._frame_id, qn.url, qn.opts);
}

// Immediate-swap path for synthetic navigations (about:blank, blob:): there is
// no in-flight HTTP and therefore no "pending" window to span — and no
// frameHeaderDoneCallback to commit a pending Page. Tear down the active page
// and create a new one in its place, then navigate it. Reached from both the
// queued-navigation path (processRootQueuedNavigation) and the CDP entry point
// (initiateRootNavigation); each caller owns any arena tied to `url`/`opts`.
fn replaceRootImmediate(self: *Session, frame_id: u32, url: [:0]const u8, opts: Frame.NavigateOpts) !void {
    var index: ?usize = null;
    // Its destruction is queued, so its popup list stays readable below.
    var old: ?*Page = null;
    if (self.livePage(frame_id)) |page| {
        old = page;
        index = std.mem.findScalar(*Page, self.pages.items, page);
        self.tearDownPage(page, false);
    } else if (comptime lp.IS_DEBUG) {
        lp.assert(false, "Session.replaceRootImmediate - no live page", .{});
    }
    const new_frame = try self.installNewActivePage(frame_id, null, index);
    if (old) |o| {
        try new_frame.page.inheritPopups(o);
    }

    new_frame.navigate(url, opts) catch |err| {
        log.debug(.browser, "synthetic navigation error", .{ .err = err, .url = url });
        return err;
    };
}

// Real HTTP root navigation: allocate a pending Page, leave the active Page
// alive, and dispatch the navigation HTTP request against the pending frame.
// The active Page (and its V8 context) stays addressable across the round-
// trip — Runtime.evaluate, DOM.*, etc. continue to operate on the OLD page
// until commitPendingPage swaps the pointer when response headers arrive.
pub fn initiateRootNavigation(self: *Session, frame_id: u32, url: [:0]const u8, opts: Frame.NavigateOpts) !void {
    const live = self.livePage(frame_id) orelse {
        lp.assert(false, "Session.initiateRootNavigation - no live page", .{});
    };

    // Re-navigation before a previous root nav committed: drop the outstanding
    // replacement so `replaces` stays a single link, never a chain.
    if (self.replacementOf(live)) |old_replacement| {
        self.discardPendingPage(old_replacement);
    }

    if (live.group.isShared()) {
        return self.navigateRootInPlace(live, url, opts);
    }

    // Synthetic navigations (about:blank, blob:) have no HTTP round-trip and
    // therefore no frameHeaderDoneCallback to commit a pending Page. Swap the
    // active Page immediately instead of allocating a pending one that would
    // never be promoted, leaving the previous document in place (issue #2363).
    if (URL.isAboutBlank(url) or std.mem.startsWith(u8, url, "blob:")) {
        return self.replaceRootImmediate(frame_id, url, opts);
    }

    const page = try self.allocatePage(frame_id, null);
    errdefer self.queuePageDestruction(page);

    // Reuses `live`'s frame_id: the replacement IS the same browsing context.
    // `replaces` keeps `live` addressable until commit; the `replacement`
    // back-pointer is its inverse
    page.replaces = live;
    live.replacement = page;

    errdefer live.replacement = null;
    try self.pages.append(self.arena.allocator(), page);
    // don't just pop, frame.navitate() can itself remove this page from the pages list
    errdefer self.removePageFromList(page);

    if (comptime lp.IS_DEBUG) {
        log.debug(.browser, "initiate root navigation", .{ .url = url });
    }

    // No frame_created notification yet — CDP must not see the pending page
    // (no isolated worlds, no Target.* visibility). Both the pending main
    // world and the isolated worlds get registered with the V8 inspector at
    // commit, after frame_remove tears down the OLD page's context group.

    page.frame.navigate(url, opts) catch |err| {
        log.debug(.browser, "pending navigation start", .{ .err = err, .url = url });
        // A transfer that fails inside submit() runs its error_callback before
        // returning, which commits an error document: `page` is live now, the
        // errdefers must not destroy it.
        if (page.replaces == null and page.destroying == false) {
            return;
        }
        return err;
    };

    live.frame.abortDocumentLoad();
    live.frame.abortedDocumentIsComplete();
}

// Promote a pending replacement Page to be the live Page.
// Called from frameHeaderDoneCallback, aka when we get the headers, of the
// replacement page.
//
// Order matters here:
//   1. frame_remove dispatch — CDP's frameRemove resets the V8 inspector
//      context group (emits Runtime.executionContextsCleared) and clears
//      isolated world contexts plus the node_registry. OLD is still the live
//      page and its memory is alive (intentional: CDP teardown can walk
//      old-page state without UAF).
//   2. frame_created dispatch — CDP rebinds its page handle to the new
//      frame. `replacement.replaces` is still set, so the session still
//      reports an in-flight nav and CDP's frameCreated skips its frame_arena
//      reset and captured_responses zeroing (the captured response for the
//      request we are committing was just inserted by
//      onHttpResponseHeadersDone moments earlier and must survive). The
//      isolated worlds emptied in step 1 are NOT refilled here — CDP rebuilds
//      their contexts on the frame_navigate the caller dispatches afterwards.
//   3. Promote: clear `replaces` and unlink OLD from `pages`, so
//      `currentFrame()` / `livePage()` now resolve to `replacement`. Done AFTER
//      step 2 so the in-commit signal (replaces != null) survives the dispatch
//      — this is why no separate "committing" flag is needed.
//   4. Tear down OLD last.
pub fn commitPendingPage(self: *Session, replacement: *Page) !void {
    const old = replacement.replaces orelse {
        lp.assert(false, "Session.commitPendingPage - page has no replaces", .{});
    };

    if (comptime lp.IS_DEBUG) {
        log.debug(.browser, "commit pending page", .{});
    }

    // Before anything is torn down: a failure leaves the pending page as is.
    try replacement.inheritPopups(old);

    // Step 1: clear the OLD page's CDP / V8 inspector state while it is still
    // walkable (node_registry, inspector context group, isolated worlds). OLD
    // is still the live page (index 0); its memory stays alive until step 4.
    self.notification.dispatch(.frame_remove, .{ .frame_id = old.frame._frame_id });

    // Step 2: register the new page with CDP. `replacement.replaces` is still
    // set, so the session still reports an in-flight nav and CDP's frameCreated
    // skips the captured_responses / frame_arena reset that would wipe the
    // response we just received.
    self.notification.dispatch(.frame_created, &replacement.frame);

    // Step 3: promote — clear `replaces` and unlink OLD so  `livePage()`
    // resolve to `replacement` (both share OLD's frame_id). OLD stays allocated
    // (torn down next) but is no longer the addressable live page.

    old.replacement = null;
    replacement.replaces = null;
    self.takeSlot(old, replacement);

    // Step 4: tear down the OLD page LAST. Anything in steps 1-3 that needed to
    // walk the OLD page's state has already done so. Kill any remaining
    // transfers/websockets synchronously before queuing for deferred destroy —
    // otherwise a still-inflight transfer firing its done_callback after this
    // point would re-enter against the now-live `replacement` and trip a
    // half-torn-down session.
    old.frame.abortTransfers();
    self.queuePageDestruction(old);
}

// Discard a pending Page without committing. Used for failure paths
// (HTTP error before commit, session deinit during pending, etc.). The
// active page is untouched.
pub fn discardPendingPage(self: *Session, replacement: *Page) void {
    if (comptime lp.IS_DEBUG) {
        log.debug(.browser, "discard pending page", .{});
    }

    // Force abort all inflight queries (HTTP + WS) and queue for deferred
    // destroy. The live page it was replacing is untouched.
    self.retire(replacement);
}

// Frame IDs come from `Browser` (per-CDP-connection scope), not
// `Session` (per-BrowserContext). Kept as a Session method so existing
// callers (Frame, Worker) don't have to thread a Browser pointer.
pub fn nextFrameId(self: *Session) u32 {
    return self.browser.nextFrameId();
}

pub fn nextLoaderId(self: *Session) u32 {
    const id = self.loader_id_gen +% 1;
    self.loader_id_gen = id;
    return id;
}

// A stable, navigation-safe reference to a top-level browsing context (what
// `openPage` opens).
pub const PageHandle = struct {
    frame_id: u32,
    session: *Session,

    pub fn frame(self: PageHandle) ?*Frame {
        return &(self.page() orelse return null).frame;
    }

    pub fn page(self: PageHandle) ?*Page {
        return self.session.livePage(self.frame_id);
    }

    pub fn inCommit(self: PageHandle) bool {
        const live = self.page() orelse return false;
        return self.session.replacementOf(live) != null;
    }

    pub fn close(self: PageHandle) void {
        self.session.closePage(self.frame_id);
    }

    pub fn navigate(self: PageHandle, request_url: [:0]const u8, opts: Frame.NavigateOpts) !void {
        const f = self.frame() orelse return error.FrameNotLoaded;
        return f.navigate(request_url, opts);
    }
};

const testing = @import("../testing.zig");
test "Session: retiring a pending page destroys it once" {
    const session = testing.test_session;
    defer session.closeAllPages();

    const handle = try session.createPage();
    const live = handle.page().?;

    // A pending root navigation, set up like initiateRootNavigation does.
    const pending = try session.allocatePage(live.frame._frame_id, null);
    pending.replaces = live;
    live.replacement = pending;
    try session.pages.append(session.arena.allocator(), pending);

    // Its transfer failed inside submit(): the error_callback discards the
    // pending page...
    session.discardPendingPage(pending);
    try testing.expectEqual(null, pending.replaces);
    try testing.expectEqual(null, live.replacement);

    // ...and then submit's error unwinds initiateRootNavigation's errdefers
    // over a page that is already off the list and already queued.
    session.removePageFromList(pending);
    session.queuePageDestruction(pending);

    try testing.expectEqual(1, session.pages.items.len);
    try testing.expectEqual(live, session.pages.items[0]);
    try testing.expectEqual(1, session._page_destruction_queue.items.len);

    // Would deinit `pending` twice if it had been queued twice.
    session.processDestroyQueues();
}

test "Session: a root navigation whose submit fails commits an error document" {
    const session = testing.test_session;
    defer session.closeAllPages();

    const handle = try session.createPage();
    const live = handle.page().?;

    const client = &session.browser.http_client;
    client.test_fail_submit = error.TestSubmitFailure;
    defer client.test_fail_submit = null;

    try session.initiateRootNavigation(live.frame._frame_id, "http://127.0.0.1:9582/src/browser/tests/hi.html", .{});

    const committed = handle.page().?;
    try testing.expect(committed != live);
    try testing.expectEqual(false, committed.destroying);
    try testing.expectEqual(null, committed.replaces);
    try testing.expectEqual(1, session.pages.items.len);
    try testing.expectEqual(committed, session.pages.items[0]);

    const js = @import("js/js.zig");
    var ls: js.Local.Scope = undefined;
    committed.frame.js.localScope(&ls);
    defer ls.deinit();
    const text = try ls.local.exec("document.querySelector('p')?.textContent", null);
    try testing.expectEqual("Reason: TestSubmitFailure", try text.toStringSlice());
}

test "Session: each page has its own session history" {
    const session = testing.test_session;
    defer session.closeAllPages();

    const a = (try session.createPage()).frame().?;
    const b = (try session.createPage()).frame().?;
    const nav_a = session.navigationFor(a);
    const nav_b = session.navigationFor(b);
    try testing.expect(nav_a != nav_b);

    const js = @import("js/js.zig");
    var ls: js.Local.Scope = undefined;
    a.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.exec("history.pushState(null, '', '#one'); history.pushState(null, '', '#two')", null);

    try testing.expectEqual(3, nav_a._entries.items.len);
    try testing.expectEqual(1, nav_b._entries.items.len);
}

test "Session: a popup has its own session history" {
    const session = testing.test_session;
    defer session.closeAllPages();

    const frame = (try session.createPage()).frame().?;
    const popup = try frame.openPopup(.{ .url = "about:blank", .name = "", .opener = frame.window });
    const frame_nav = session.navigationFor(frame);
    const popup_nav = session.navigationFor(popup);
    try testing.expect(frame_nav != popup_nav);

    const js = @import("js/js.zig");
    var ls: js.Local.Scope = undefined;
    popup.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.exec("history.pushState(null, '', '#one')", null);

    try testing.expectEqual(1, frame_nav._entries.items.len);
    try testing.expectEqual("about:blank", frame_nav.getCurrentEntry()._url.?);
    try testing.expectEqual("about:blank#one", popup_nav.getCurrentEntry()._url.?);
}

test "Session: console capture runs no page JS" {
    const js = @import("js/js.zig");

    const session = testing.test_session;
    try session.enableConsoleCapture();
    defer {
        session.notification.unregister(.console_message, session);
        session._console_capture = false;
        _ = session.drainConsoleMessages();
    }

    const frame = try testing.createFrame();
    defer session.closeAllPages();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.exec(
        \\globalThis.probed = 0;
        \\const probe = { toString() { globalThis.probed++; console.log('inner'); return 'outer'; } };
        \\console.log('head', probe, 10n, Symbol('s'));
    , null);

    try testing.expectEqualSlices(u8, "--- about:blank ---\n[log] head [object Object] 10n Symbol(s)\n", session.drainConsoleMessages());
    const probed = try ls.local.exec("globalThis.probed", null);
    try testing.expectEqual(0, try probed.toF64());
}

test "Session: console capture groups messages by page URL" {
    const js = @import("js/js.zig");

    const session = testing.test_session;
    try session.enableConsoleCapture();
    defer {
        session.notification.unregister(.console_message, session);
        session._console_capture = false;
        _ = session.drainConsoleMessages();
    }

    const handle_a = try session.createPage();
    defer session.closeAllPages();
    try session.initiateRootNavigation(handle_a.frame_id, "http://127.0.0.1:9582/src/browser/tests/hi.html", .{});
    var r = session.runner(.{});
    try r.waitForFrame(handle_a.frame_id, 2000, .{ .until = .done });

    const frame_a = handle_a.frame().?;
    const frame_b = (try session.createPage()).frame().?;

    var ls_a: js.Local.Scope = undefined;
    frame_a.js.localScope(&ls_a);
    defer ls_a.deinit();
    _ = try ls_a.local.exec("console.log('a1');", null);
    _ = try ls_a.local.exec("console.log('a2');", null);

    var ls_b: js.Local.Scope = undefined;
    frame_b.js.localScope(&ls_b);
    defer ls_b.deinit();
    _ = try ls_b.local.exec("console.log('b1');", null);

    _ = try ls_a.local.exec("console.log('a3');", null);

    try testing.expectEqualSlices(
        u8,
        "--- http://127.0.0.1:9582/src/browser/tests/hi.html ---\n" ++
            "[log] a1\n" ++
            "[log] a2\n" ++
            "--- about:blank ---\n" ++
            "[log] b1\n" ++
            "--- http://127.0.0.1:9582/src/browser/tests/hi.html ---\n" ++
            "[log] a3\n",
        session.drainConsoleMessages(),
    );

    // After draining, the next batch starts with its page header again.
    _ = try ls_a.local.exec("console.log('after');", null);
    try testing.expectEqualSlices(
        u8,
        "--- http://127.0.0.1:9582/src/browser/tests/hi.html ---\n[log] after\n",
        session.drainConsoleMessages(),
    );

    // Long URLs (such as data: documents) are capped in the header without dropping the message.
    const old_url = frame_b.url;
    const long_body: [600]u8 = @splat('x');
    const long_url = "data:text/html," ++ long_body;
    frame_b.url = long_url;
    defer frame_b.url = old_url;
    _ = try ls_b.local.exec("console.log('from-long');", null);
    try testing.expectEqualSlices(
        u8,
        "--- " ++ long_url[0..max_console_url_bytes] ++ " ---\n[log] from-long\n",
        session.drainConsoleMessages(),
    );
}

test "Session: a popup is a Page of its opener's group, a noopener one isn't" {
    const session = testing.test_session;
    defer session.closeAllPages();

    const frame = (try session.createPage()).frame().?;
    const popup = try frame.openPopup(.{ .url = "about:blank", .name = "", .opener = frame.window });
    const noopener = try frame.openPopup(.{ .url = "about:blank", .name = "", .opener = null });

    try testing.expect(popup.page != frame.page);
    try testing.expectEqual(frame.page.group, popup.page.group);
    try testing.expect(noopener.page.group != frame.page.group);
    try testing.expectEqual(true, frame.page.group.isShared());
    try testing.expectEqual(false, noopener.page.group.isShared());

    // Both listed on the opener, in order, and in the session after it.
    try testing.expectEqual(2, frame.page.popups.items.len);
    try testing.expectEqual(popup._frame_id, frame.page.popups.items[0]);
    try testing.expectEqual(noopener._frame_id, frame.page.popups.items[1]);
    try testing.expectEqual(frame.page, session.pages.items[0]);
    try testing.expectEqual(3, session.pages.items.len);
}

test "Session: a root navigation in a shared group keeps the Page and its Window" {
    const session = testing.test_session;
    defer session.closeAllPages();

    const frame = (try session.createPage()).frame().?;
    const popup = try frame.openPopup(.{ .url = "about:blank", .name = "", .opener = frame.window });
    const page = popup.page;
    const window = popup.window;

    try session.initiateRootNavigation(popup._frame_id, "http://127.0.0.1:9582/src/browser/tests/hi.html", .{});
    var r = session.runner(.{});
    try r.waitForFrame(popup._frame_id, 2000, .{ .until = .done });

    const live = session.livePage(popup._frame_id).?;
    try testing.expectEqual(page, live);
    try testing.expectEqual(window, live.frame.window);
    try testing.expectEqual(frame.window, live.frame.window._opener.?);
    try testing.expectEqual("http://127.0.0.1:9582/src/browser/tests/hi.html", live.frame.url);
}

test "Session: a replacement takes its page's slot" {
    const session = testing.test_session;
    defer session.closeAllPages();

    const handle = try session.createPage();
    const old = handle.page().?;

    // [old, pending], then the old page opens a popup: [old, pending, popup].
    // Unlinking old must not move the popup to pages[0].
    try session.initiateRootNavigation(handle.frame_id, "http://127.0.0.1:9582/src/browser/tests/hi.html", .{});
    _ = try old.frame.openPopup(.{ .url = "about:blank", .name = "", .opener = null });
    try testing.expectEqual(3, session.pages.items.len);

    var r = session.runner(.{});
    try r.waitForFrame(handle.frame_id, 2000, .{ .until = .done });

    const live = handle.page().?;
    try testing.expect(live != old);
    try testing.expectEqual(2, session.pages.items.len);
    try testing.expectEqual(live, session.pages.items[0]);
}

test "Session: a closed popup is parked until its group goes" {
    const session = testing.test_session;
    defer session.closeAllPages();

    const frame = (try session.createPage()).frame().?;
    const popup = try frame.openPopup(.{ .url = "about:blank", .name = "", .opener = frame.window });
    const grandchild = try popup.openPopup(.{ .url = "about:blank", .name = "", .opener = popup.window });
    const group = frame.page.group;

    popup.window.close();
    try testing.expectEqual(true, popup.window._closed);
    // stays in the session until it's processed, outside the JS call
    try testing.expectEqual(3, session.pages.items.len);
    _ = try session.processQueuedNavigation();

    try testing.expectEqual(2, session.pages.items.len);
    try testing.expectEqual(1, group.closed_pages.items.len);
    try testing.expectEqual(null, session.findFrameByFrameId(popup._frame_id));
    // the grandchild lost its opener, and is still listed on the first page
    try testing.expectEqual(null, grandchild.window._opener);
    try testing.expectEqual(grandchild._frame_id, frame.page.popups.items[1]);
}

test "Session: a page's popups close with it, and stay listed across a replacement" {
    const session = testing.test_session;
    defer session.closeAllPages();

    const handle = try session.createPage();
    // noopener, so the page navigates by replacement
    const popup = try handle.frame().?.openPopup(.{ .url = "about:blank", .name = "", .opener = null });
    const popup_id = popup._frame_id;

    try session.initiateRootNavigation(handle.frame_id, "http://127.0.0.1:9582/src/browser/tests/hi.html", .{});
    var r = session.runner(.{});
    try r.waitForFrame(handle.frame_id, 2000, .{ .until = .done });
    try testing.expectEqual(popup_id, handle.page().?.popups.items[0]);
    try testing.expectEqual(handle.page().?, session.popupOwner(popup.page));

    session.followPopup(.{ .frame_id = popup_id, .explicit = false });
    try testing.expectEqual(popup_id, session.currentFrame().?._frame_id);

    handle.close();
    try testing.expectEqual(0, session.pages.items.len);
    try testing.expectEqual(null, session.currentFrame());
    try testing.expectEqual(null, session._followed_popup);
}
