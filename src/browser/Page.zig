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

const js = @import("js/js.zig");

const Frame = @import("Frame.zig");
const Session = @import("Session.zig");
const PageState = @import("PageState.zig");
const Factory = @import("Factory.zig");
const Viewport = @import("Viewport.zig");
const PageStatus = @import("PageStatus.zig");

const Blob = @import("webapi/Blob.zig");
const FileList = @import("webapi/FileList.zig");
const StreamConsumer = @import("webapi/net/body_consume.zig").StreamConsumer;
const Element = @import("webapi/Element.zig");
const EventTarget = @import("webapi/EventTarget.zig");
const WorkerGlobalScope = @import("webapi/WorkerGlobalScope.zig");
const SharedWorkerGlobalScope = @import("webapi/SharedWorkerGlobalScope.zig");
const ServiceWorkerGlobalScope = @import("webapi/ServiceWorkerGlobalScope.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;

// A Page is the container for a root Frame and all of its descendants
// (nested iframes): the navigation, input and health state of one top-level
// browsing context. The DOM factory, arena, JS identity map and the side
// tables keyed by DOM objects live in its PageState.
//
// In the future, a Session may hold multiple Pages at once (e.g. during a
// navigation, while the old Page is retiring and the new one is provisional).
// For now, Session still holds a single Page.
const Page = @This();

session: *Session,

// Monotonic creation counter for BroadcastChannels in this Page. A postMessage
// captures the current value so delivery targets only channels that existed
// when it was called
broadcast_sequence: u64 = 0,

// Health signals for this Page
status: PageStatus = .{},

// Tracked work still pending (--wait-until settled)
settle: js.Attribution.Settle = .{},

// Entered (logScope) around any work done on this Page's behalf.
log_context: log.PageContext,

// Shared with the Pages whose documents can reach this one's.
state: *PageState,

// `state.arena` and `&state.factory`, short for their many call sites.
arena: Allocator,
factory: *Factory,

// Every live WorkerGlobalScope of this page
worker_scopes: std.DoublyLinkedList = .{},

// Double buffered so that, as we process one list of queued navigations, new
// entries are added to the separate buffer. Prevents endless navigation loops
// and invalidation of the list during iteration.
queued_navigation_1: std.ArrayList(*Frame) = .empty,
queued_navigation_2: std.ArrayList(*Frame) = .empty,
// pointer to either queued_navigation_1 or queued_navigation_2
queued_navigation: *std.ArrayList(*Frame) = undefined,

// Temporary buffer for about:blank navigations during processing.
// We process async navigations first (safe from re-entrance), then sync
// about:blank navigations (which may add to queued_navigation).
queued_queued_navigation: std.ArrayList(*Frame) = .empty,

// The root Frame of this Page. Non-optional — a Page always has a root frame.
frame: Frame,

input_modifiers: if (lp.build_config.wpt_extensions) @import("frame/user_input.zig").Modifiers else struct {} = .{},

// The element the synthetic pointer is currently over
input_hover_target: ?*Element = null,
// Shared across frames because a hovered child designates its containing iframe.
hover_selector_observed: bool = false,

// Touch contact and tap state; see user_input.TouchInput.
input_touch: @import("frame/user_input.zig").TouchInput = .{},

// Per-gesture button state for the synthetic mouse pointer; see
// user_input.PointerButtons.
input_pointer: @import("frame/user_input.zig").PointerButtons = .{},

// Pointer capture for the mouse and the touch contact; see
// user_input.PointerCapture.
input_capture: @import("frame/user_input.zig").PointerCapture = .{},

// A drag from outside the page a CDP client is driving; see
// user_input.DragInput.
input_drag: @import("frame/user_input.zig").DragInput = .{},

// Popup Frames opened by window.open. They are top-level browsing contexts
// (parent == null, no iframe element) but share this Page's factory, arena,
// and identity map.
// Their lifetime is bound to the Page: on Page.deinit they
// are torn down. TODO: this is far from correct. An new window shouldn't be tied
// to the original page like this.
popups: std.ArrayList(*Frame) = .empty,

// Popup Frames that have been closed. The window can still be referenced / used
// from JS, so we defer shutting them down until page tear down (which isn't
// ideal from a memory point of view).
closed_frames: std.ArrayList(*Frame) = .empty,

// SharedWorkerGlobalScopes created by this Page's frames (also registered in
// session.shared_workers so other pages can connect).
shared_workers: std.ArrayList(*SharedWorkerGlobalScope) = .empty,

// ServiceWorkerGlobalScopes created by this Page's frames. The page "owns" it,
// but it's also shared with the Session so that two registers with the same URL
// return the same SWGS, even across pages (but the owning page will tear it down)
service_workers: std.ArrayList(*ServiceWorkerGlobalScope) = .empty,

// In-flight navigation for a root page. When not null, this page will "replace"
// the referenced page once the response header arrives. This is necessary
// because, during navigation, both the "old" and "new" pages remain addressable
// in CDP
replaces: ?*Page = null,

// Inverse of `replaces`. While we don't strictly need both, it does streamline
// code. The two are kept in sync.
replacement: ?*Page = null,

// Prevents double entry in session._page_destruction_queue. Can happen since
// various paths can enter this, and there isn't always a single clear owner
// of who should errdefer, e.g. if this happens before a navigation's
// transfer.submit(), then the caller needs to handle the failure. If it happens
// after, then frameErrorCallback does.
destroying: bool = false,

pub fn collectionVersion(self: *const Page) usize {
    return self.state.dom_version +% self.state.parser_inserts;
}

// The viewport every consumer should read. The runtime override (set via
// Emulation.setDeviceMetricsOverride) is stored on the Browser so it persists
// across page navigations; delegate to it here, keeping a single read path for
// every viewport consumer.
pub fn getViewport(self: *const Page) Viewport {
    return self.session.browser.getViewport();
}

pub fn viewportChanged(self: *Page) void {
    self.frame.viewportChanged();
    var i: usize = 0;
    while (i < self.popups.items.len) : (i += 1) {
        self.popups.items[i].viewportChanged();
    }
}

// Initialize a Page and its root Frame.
pub fn init(self: *Page, session: *Session, frame_id: u32) !void {
    const state = try PageState.init(session);
    errdefer state._arena.release();

    self.* = .{
        .session = session,
        .state = state,
        .arena = state.arena,
        .factory = &state.factory,
        .frame = undefined,
        .log_context = .{ .id = log.nextPageId(), .url = &self.frame.url },
    };
    errdefer state.identity.deinit();
    state.factory = Factory.init(self, state.arena, &session.browser.documents);
    self.queued_navigation = &self.queued_navigation_1;

    try Frame.init(&self.frame, frame_id, self, .{});
}

pub fn logScope(self: *Page) log.PageScope {
    return log.enterPage(&self.log_context);
}

// Tear down the Page and its root Frame. Equivalent to the old
// Session.removePage + Session.resetFrameResources.
pub fn deinit(self: *Page) void {
    const page_scope = self.logScope();
    defer page_scope.exit();

    log.log(.frame, self.log_context.max_level, "navigation done", .{ .url = self.frame.url });

    for (self.popups.items) |popup| {
        self.session.removeNavigation(popup._frame_id);
        popup.deinit();
    }
    self.popups = .empty;

    for (self.closed_frames.items) |frame| {
        if (frame.parent == null) {
            // A closed popup: its window stayed reachable until now, and so
            // did its session history.
            self.session.removeNavigation(frame._frame_id);
        }
        frame.deinit();
    }
    self.closed_frames = .empty;

    const frame_id = self.frame._frame_id;
    self.frame.deinit();

    // The JS of a closed page can run until now, so its session history must
    // stay until now too. A root navigation's replacement page reuses the
    // frame id and keeps the history.
    if (self.session.livePage(frame_id) == null) {
        self.session.removeNavigation(frame_id);
    }

    {
        var svg_point_lists = self.state._svg_point_lists.valueIterator();
        while (svg_point_lists.next()) |list| {
            list.*.deinit(self);
        }

        var svg_transform_lists = self.state.svg_animated_transform_lists.valueIterator();
        while (svg_transform_lists.next()) |list| {
            list.*.deinit(self);
        }
    }

    for (self.shared_workers.items) |scope| {
        scope.deinit();
    }
    self.shared_workers = .empty;

    for (self.service_workers.items) |scope| {
        scope.deinit();
    }
    self.service_workers = .empty;

    {
        if (comptime lp.IS_DEBUG) {
            std.debug.assert(self.state.blob_urls.count() == 0);
        }

        // Defensive cleanup
        var it = self.state.blob_urls.valueIterator();
        while (it.next()) |entry| {
            entry.blob.releaseRef(self);
        }
        self.state.blob_urls = .empty;
    }

    for (self.state._file_lists.items) |file_list| {
        for (file_list._files) |file| {
            file._proto.releaseRef(self);
        }
    }
    self.state._file_lists = .empty;

    StreamConsumer.releasePending(self);

    const session = self.session;
    lp.metrics.js_heap_size_bytes.observe(session.browser.env.isolate.getHeapStatistics().total_physical_size);
    session.browser.reportJsHeap();
    defer session.browser.env.memoryPressureNotification(.moderate);

    self.state.identity.deinit();

    // Force cleanup all remaining finalized objects.
    {
        var it = self.state.finalizer_callbacks.valueIterator();
        while (it.next()) |fc| {
            fc.deinit(self);
        }
        self.state.finalizer_callbacks = .empty;
    }

    self.state.globals.deinit();

    if (comptime lp.IS_DEBUG) {
        std.debug.assert(self.state.origins.count() == 0);
    }
    // Defensive cleanup in case origins leaked.
    {
        const app = session.browser.app;
        var it = self.state.origins.valueIterator();
        while (it.next()) |value| {
            value.*.deinit(app);
        }
        self.state.origins = .empty;
    }

    self.factory.deinit();
    self.state._arena.release();
}

pub fn recordJsError(self: *Page, err: anyerror) void {
    self.status.js_errors += 1;
    lp.metrics.js_errors.incr(if (err == error.JsException) .js_exception else .other);
}

pub fn getArena(self: *Page, size_or_bucket: anytype, debug: []const u8) !*lp.Arena {
    return self.session.getArena(size_or_bucket, debug);
}

pub fn getPinnedArena(self: *Page, size_or_bucket: anytype, debug: []const u8) !*lp.Arena {
    return self.session.getPinnedArena(size_or_bucket, debug);
}

pub fn getOrCreateOrigin(self: *Page, key_: ?[]const u8) !*js.Origin {
    const session = self.session;
    const key = key_ orelse {
        var opaque_origin: [36]u8 = undefined;
        @import("../id.zig").uuidv4(&opaque_origin);
        // Origin.init will dupe opaque_origin. It's fine that this doesn't
        // get added to state.origins. In fact, it further isolates it. When the
        // context is freed, it'll call Page.releaseOrigin which will free it.
        return js.Origin.init(session.browser.app, session.browser.env.isolate, &opaque_origin);
    };

    const gop = try self.state.origins.getOrPut(session.arena.allocator(), key);
    if (gop.found_existing) {
        const origin = gop.value_ptr.*;
        origin.rc += 1;
        return origin;
    }

    errdefer _ = self.state.origins.remove(key);

    const origin = try js.Origin.init(session.browser.app, session.browser.env.isolate, key);
    gop.key_ptr.* = origin.key;
    gop.value_ptr.* = origin;
    return origin;
}

pub fn createBlobUrl(self: *Page, blob: *Blob, origin: ?[]const u8, creator_frame_id: u32) ![]const u8 {
    var uuid: [36]u8 = undefined;
    @import("../id.zig").uuidv4(&uuid);

    const url = try self.arena.print("blob:{s}/{s}", .{ origin orelse "null", uuid });
    try self.state.blob_urls.put(self.arena, url, .{ .blob = blob, .creator = creator_frame_id });
    blob.acquireRef();
    return url;
}

pub fn trackFileList(self: *Page, file_list: *FileList) !void {
    try self.state._file_lists.append(self.arena, file_list);
}

pub fn revokeBlobUrl(self: *Page, url: []const u8) void {
    if (self.state.blob_urls.fetchRemove(url)) |entry| {
        entry.value.blob.releaseRef(self);
    }
}

pub fn revokeBlobUrlsFor(self: *Page, creator: u32) void {
    var it = self.state.blob_urls.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.creator != creator) {
            continue;
        }
        entry.value_ptr.blob.releaseRef(self);
        self.state.blob_urls.removeByPtr(entry.key_ptr);
        // Removal invalidates the iterator; restart. Entry counts are tiny.
        it = self.state.blob_urls.iterator();
    }
}

pub fn releaseOrigin(self: *Page, origin: *js.Origin) void {
    const rc = origin.rc;
    if (rc == 1) {
        _ = self.state.origins.remove(origin.key);
        origin.deinit(self.session.browser.app);
    } else {
        origin.rc = rc - 1;
    }
}

pub fn scheduleNavigation(self: *Page, frame: *Frame) !void {
    const list = self.queued_navigation;

    // Check if frame is already queued
    for (list.items) |existing| {
        if (existing == frame) {
            // Already queued
            return;
        }
    }

    return list.append(self.session.arena.allocator(), frame);
}

pub fn findFrameByFrameId(self: *Page, frame_id: u32) ?*Frame {
    if (findFrameBy(&self.frame, "_frame_id", frame_id)) |found| {
        return found;
    }
    return self.findPopupBy("_frame_id", frame_id);
}

// Returns the popup Frame registered under `name`, or null.
pub fn findPopupByName(self: *Page, name: []const u8) ?*Frame {
    for (self.popups.items) |popup| {
        if (std.mem.eql(u8, popup.window._name, name)) {
            return popup;
        }
    }
    return null;
}

pub fn findFrameByLoaderId(self: *Page, loader_id: u32) ?*Frame {
    if (findFrameBy(&self.frame, "_loader_id", loader_id)) |found| {
        return found;
    }
    return self.findPopupBy("_loader_id", loader_id);
}

fn findFrameBy(frame: *Frame, comptime field: []const u8, id: u32) ?*Frame {
    if (@field(frame, field) == id) {
        return frame;
    }
    for (frame.child_frames.items) |f| {
        if (findFrameBy(f, field, id)) |found| {
            return found;
        }
    }
    return null;
}

fn findPopupBy(self: *Page, comptime field: []const u8, id: u32) ?*Frame {
    for (self.popups.items) |frame| {
        if (findFrameBy(frame, field, id)) |found| {
            return found;
        }
    }
    return null;
}

// Called when an EventTarget is eagerly freed. Any listener it installed need
// to be freed.
pub fn removeTarget(self: *Page, target: *EventTarget) void {
    self.state.event_listeners.removeTarget(target);
    var node = self.worker_scopes.first;
    while (node) |n| : (node = n.next) {
        const wgs: *WorkerGlobalScope = @alignCast(@fieldParentPtr("_page_node", n));
        wgs._event_manager.removeTarget(target);
    }
}

// Snapshots the Execution of every same-origin global in this Page — the root
// frame, descendant iframes, popups (and their descendants), and each frame's
// worker scopes — into `arena`.
//
// The returned set is fixed, so a caller may run user JS (which can create or
// tear down frames/workers) while walking it without invalidating the slice.
pub fn executionsForOrigin(self: *Page, arena: Allocator, origin: []const u8) ![]*js.Execution {
    var list: std.ArrayList(*js.Execution) = .empty;
    try appendFrameExecutions(&self.frame, origin, arena, &list);
    for (self.popups.items) |popup| {
        try appendFrameExecutions(popup, origin, arena, &list);
    }
    return list.items;
}

fn appendFrameExecutions(frame: *Frame, origin: []const u8, arena: Allocator, list: *std.ArrayList(*js.Execution)) !void {
    if (frame.origin) |fo| {
        if (std.mem.eql(u8, fo, origin)) {
            try list.append(arena, &frame.js.execution);
        }
    }
    for (frame.workers.items) |worker| {
        const wgs = worker._worker_scope.?._proto;
        if (wgs.origin) |wo| {
            if (std.mem.eql(u8, wo, origin)) {
                try list.append(arena, &wgs.js.execution);
            }
        }
    }
    for (frame.child_frames.items) |child| {
        try appendFrameExecutions(child, origin, arena, list);
    }
}

const testing = @import("../testing.zig");

test "Page: status counts uncaught JS errors" {
    // One uncaught top-level script exception, one uncaught timer-callback
    // exception.
    testing.expectLog(&.{ .page_error, .page_error });
    const page = try testing.pageTest("page_js_error.html", .{});
    defer page.close();

    try testing.expectEqual(2, page.frame().?.page.status.js_errors);
}
