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
const URL = @import("../URL.zig");

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const Factory = @import("../../Factory.zig");

const Event = @import("../Event.zig");
const Element = @import("../Element.zig");
const EventTarget = @import("../EventTarget.zig");
const AbortSignal = @import("../AbortSignal.zig");
const DOMException = @import("../DOMException.zig");
const FormData = @import("../net/FormData.zig");
const ErrorEvent = @import("../event/ErrorEvent.zig");
const NavigateEvent = @import("../event/NavigateEvent.zig");

const log = lp.log;

// https://developer.mozilla.org/en-US/docs/Web/API/Navigation
const Navigation = @This();

pub const Proto = EventTarget;

const NavigationType = @import("root.zig").NavigationType;
const NavigationKind = @import("root.zig").NavigationKind;
const NavigationActivation = @import("NavigationActivation.zig");
const NavigationTransition = @import("root.zig").NavigationTransition;
const NavigationState = @import("root.zig").NavigationState;
const OngoingNavigation = @import("root.zig").OngoingNavigation;

const NavigationHistoryEntry = @import("NavigationHistoryEntry.zig");
const NavigationDestination = @import("NavigationDestination.zig");
const NavigationCurrentEntryChangeEvent = @import("../event/NavigationCurrentEntryChangeEvent.zig");

_proto: *EventTarget,

// The browsing context this is the session history of. An id, not a handle: the
// history is kept when the frame navigates.
_frame_id: u32,

_current_navigation_kind: ?NavigationKind = null,

_index: usize = 0,
// Need to be stable pointers, because Events can reference entries.
_entries: std.ArrayList(*NavigationHistoryEntry) = .empty,
_next_entry_id: usize = 0,
_activation: ?NavigationActivation = null,

// True right after createPage seeds the synthetic initial about:blank
// entry, and never otherwise. Per spec, the first real navigation away
// from that initial entry replaces it.
_initial_entry: bool = false,

pub fn asEventTarget(self: *Navigation) *EventTarget {
    return self._proto;
}

// The frame this Navigation acts on, whatever realm the method came from. Null
// once the frame is removed.
pub fn targetFrame(self: *const Navigation, running: *Frame) ?*Frame {
    if (running._frame_id == self._frame_id and running.isRemoved() == false) {
        return running;
    }
    return running._session.findFrameByFrameId(self._frame_id);
}

fn getActivation(self: *const Navigation, frame: *Frame) ?NavigationActivation {
    if (self.targetFrame(frame) == null) {
        return null;
    }
    return self._activation;
}

fn getCanGoBack(self: *const Navigation, frame: *Frame) bool {
    return self._index > 0 and self.targetFrame(frame) != null;
}

fn getCanGoForward(self: *const Navigation, frame: *Frame) bool {
    return self._entries.items.len > self._index + 1 and self.targetFrame(frame) != null;
}

fn getCurrentEntryOrNull(self: *Navigation) ?*NavigationHistoryEntry {
    if (self._entries.items.len > self._index) {
        return self._entries.items[self._index];
    } else return null;
}

pub fn getCurrentEntry(self: *Navigation) *NavigationHistoryEntry {
    // This should never fail. An entry should always be created before
    // we run the scripts on the frame we are loading.
    const len = self._entries.items.len;
    lp.assert(len > 0, "Navigation.getCurrentEntry", .{ .len = len });

    return self.getCurrentEntryOrNull().?;
}

fn getCurrentEntryJs(self: *Navigation, frame: *Frame) ?*NavigationHistoryEntry {
    if (self.targetFrame(frame) == null) {
        return null;
    }
    return self.getCurrentEntry();
}

fn getTransition(_: *const Navigation) ?NavigationTransition {
    // For now, all transitions are just considered complete.
    return null;
}

const NavigationReturn = struct {
    committed: js.Promise.Global,
    finished: js.Promise.Global,
};

const NavigationOptions = struct {
    info: ?js.Value = null,
};

fn back(self: *Navigation, opts: ?NavigationOptions, frame: *Frame) !NavigationReturn {
    const index = if (self._index > 0) self._index - 1 else null;
    return self.traverseToIndex(index, opts, frame);
}

pub fn entries(self: *const Navigation, frame: *Frame) []*NavigationHistoryEntry {
    if (self.targetFrame(frame) == null) {
        return &.{};
    }
    return self._entries.items;
}

fn forward(self: *Navigation, opts: ?NavigationOptions, frame: *Frame) !NavigationReturn {
    const index = self._index + 1;
    return self.traverseToIndex(if (index < self._entries.items.len) index else null, opts, frame);
}

pub fn updateEntries(
    self: *Navigation,
    url: [:0]const u8,
    kind: NavigationKind,
    frame: *Frame,
    should_dispatch: bool,
) !void {
    switch (kind) {
        .replace => |state| {
            _ = try self.replaceEntry(
                url,
                .{ .source = .navigation, .value = state },
                frame,
                should_dispatch,
            );
        },
        .push => |state| {
            _ = try self.pushEntry(
                url,
                .{ .source = .navigation, .value = state },
                frame,
                should_dispatch,
            );
        },
        .traverse => |index| {
            self._index = index;
        },
        .reload => {},
    }
}

// This is for after true navigation processing, where we need to ensure that our entries are up to date.
//
// This is only really safe to run in the `frameDoneCallback`
// where we can guarantee that the URL and NavigationKind are correct.
pub fn commitNavigation(self: *Navigation, frame: *Frame) !void {
    const url = frame.url;

    var kind: NavigationKind = self._current_navigation_kind orelse .{ .push = null };
    defer self._current_navigation_kind = null;

    const from_entry = self.getCurrentEntryOrNull();
    const was_initial_entry = self._initial_entry;
    if (from_entry == null) {
        kind = .{ .push = null };
    } else if (was_initial_entry) {
        kind = .{ .replace = null };
    } else switch (kind) {
        // A pushState since the traversal was queued can have removed its entry.
        .traverse => |index| if (index >= self._entries.items.len) {
            kind = .{ .push = null };
        },
        else => {},
    }
    self._initial_entry = false;

    try self.updateEntries(url, kind, frame, false);

    // A traversal or reload recreates the document of the entry it lands on:
    // the new frame takes over that document's id, so the other entries of
    // that document stay same-document with it.
    switch (kind) {
        .traverse, .reload => frame._history_document_id = self.getCurrentEntry()._document_id,
        .push, .replace => {},
    }

    self._activation = NavigationActivation{
        // If we are navigating away from the initial about:blank, we have no from.
        ._from = if (was_initial_entry) null else from_entry,
        ._entry = self.getCurrentEntry(),
        ._type = kind.toNavigationType(),
    };
}

/// Pushes an entry into the Navigation stack WITHOUT actually navigating to it.
/// For that, use `navigate`.
pub fn pushEntry(
    self: *Navigation,
    _url: [:0]const u8,
    state: NavigationState,
    frame: *Frame,
    should_dispatch: bool,
) !*NavigationHistoryEntry {
    const arena = frame._session.arena;
    const url = try arena.dupeSentinel(u8, _url, 0);

    // truncates our history here.
    const retained_index = self._index + 1;

    // Can't use call_arena, as this can be called outside of JS, so exactly
    // when call_arena will be reset is unknown.
    var disposed_arena: ?*lp.Arena = null;
    defer if (disposed_arena) |a| a.release();

    var disposed: []*NavigationHistoryEntry = &.{};
    if (self._entries.items.len > retained_index) {
        disposed_arena = try frame.getArena("Navigation.disposed");
        disposed = try disposed_arena.?.dupe(
            *NavigationHistoryEntry,
            self._entries.items[retained_index..],
        );
        self._entries.shrinkRetainingCapacity(retained_index);
    }

    // Per spec, dispose fires last: after the entry list is updated and
    // currententrychange has been dispatched. These entries are already out
    // of _entries, so fire even if a later step fails, and don't let one
    // entry's failure skip the others.
    defer for (disposed) |d| {
        d.fireDispose(frame) catch |err| {
            log.debug(.event, "NavigationHistoryEntry.dispose", .{ .err = err });
        };
    };

    const index = self._entries.items.len;

    const id = self._next_entry_id;
    self._next_entry_id += 1;

    const id_str = try arena.allocator().print("{d}", .{id});

    const entry = try Factory.chainedWithAllocator(arena.allocator(), .{
        EventTarget{ ._type = .navigation_history_entry },
        NavigationHistoryEntry{
            ._proto = undefined,
            ._navigation = self,
            ._id = id_str,
            ._key = id_str,
            ._url = url,
            ._state = state,
            ._document_id = frame._history_document_id,
        },
    });

    // we don't always have a current entry...
    const previous = if (self._entries.items.len > 0) self.getCurrentEntry() else null;
    try self._entries.append(arena.allocator(), entry);
    self._index = index;

    if (should_dispatch) {
        if (previous) |p| {
            try self.fireCurrentEntryChangeEvent(p, .{ .push = state.value }, frame);
        }
    }

    return entry;
}

pub fn replaceEntry(
    self: *Navigation,
    _url: [:0]const u8,
    state: NavigationState,
    frame: *Frame,
    should_dispatch: bool,
) !*NavigationHistoryEntry {
    const arena = frame._session.arena;
    const url = try arena.dupeSentinel(u8, _url, 0);

    const previous = self.getCurrentEntry();

    const id = self._next_entry_id;
    self._next_entry_id += 1;
    const id_str = try arena.allocator().print("{d}", .{id});

    const entry = try Factory.chainedWithAllocator(arena.allocator(), .{
        EventTarget{ ._type = .navigation_history_entry },
        NavigationHistoryEntry{
            ._proto = undefined,
            ._navigation = self,
            ._id = id_str,
            ._key = previous._key,
            ._url = url,
            ._state = state,
            ._document_id = frame._history_document_id,
        },
    });

    const old_entry = self._entries.items[self._index];
    self._entries.items[self._index] = entry;

    // Per spec, dispose fires last, after currententrychange. old_entry is
    // already out of _entries, so fire even if the dispatch below fails.
    defer old_entry.fireDispose(frame) catch |err| {
        log.debug(.event, "NavigationHistoryEntry.dispose", .{ .err = err });
    };

    if (should_dispatch) {
        try self.fireCurrentEntryChangeEvent(previous, .{ .replace = state.value }, frame);
    }

    return entry;
}

pub const NavigateEventParams = struct {
    navigation_type: NavigationType,
    url: [:0]const u8,
    same_document: bool,
    // The entry a traversal goes to.
    entry: ?*NavigationHistoryEntry = null,
    // Serialized state given to navigation.navigate() or reload().
    state: ?[]const u8 = null,
    info: ?js.Value = null,
    source_element: ?*Element = null,
    // The entry list of a POST form submission.
    form_data: ?*FormData = null,
    user_initiated: bool = false,
    // pushState/replaceState: never a hashChange, even for a fragment-only URL.
    classic_history: bool = false,
    // The promises of a Navigation API method.
    committed: ?js.PromiseResolver = null,
    finished: ?js.PromiseResolver = null,
};

pub const NavigateEventResult = union(enum) {
    // Don't navigate: a listener canceled the event, or started a navigation
    // that aborted this one.
    canceled,
    // No event: an iframe, the initial about:blank, or nothing could observe it.
    not_fired,
    // Navigate. A same-document navigation then calls commitSameDocument.
    fired: struct {
        signal: *AbortSignal,
        // intercept() was called: even a cross-document navigation stays in
        // this document and is driven by the handlers, like a same-document
        // one.
        intercepted: bool,
    },
};

// Fires `navigate` at a navigation about to happen in `frame`, aborting the
// ongoing one first.
// https://html.spec.whatwg.org/multipage/nav-history-apis.html#inner-navigate-event-firing-algorithm
pub fn fireNavigateEvent(self: *Navigation, params: NavigateEventParams, frame: *Frame) !NavigateEventResult {
    // TODO: Chrome also fires it in an iframe, on the iframe's Navigation.
    if (frame.parent != null) {
        return .not_fired;
    }
    // The initial about:blank has "entries and events disabled".
    if (self._initial_entry) {
        return .not_fired;
    }

    try self.abortOngoing(frame);

    if (params.entry) |entry| {
        // An abort or navigateerror listener's pushState can remove the entry
        // this traversal goes to.
        if (std.mem.indexOfScalar(*NavigationHistoryEntry, self._entries.items, entry) == null) {
            const dom = try frame.page_arena.create(DOMException);
            dom.* = .init("Navigation was aborted", "AbortError");
            if (params.committed) |c| {
                c.reject("Navigation.traverse committed", dom);
            }
            if (params.finished) |f| {
                f.reject("Navigation.traverse finished", dom);
            }
            return .canceled;
        }
    }

    const target = self.asEventTarget();
    if (params.finished == null and
        frame.hasDirectListeners(target, "navigate") == false and
        frame.hasDirectListeners(target, "navigateerror") == false and
        frame.hasDirectListeners(target, "navigatesuccess") == false)
    {
        return .not_fired;
    }

    const destination = try frame.page_arena.create(NavigationDestination);
    destination.* = .{
        ._url = try frame.page_arena.dupe(u8, params.url),
        ._same_document = params.same_document,
        ._state = params.state,
    };
    if (params.entry) |entry| {
        destination._entry = entry;
        destination._state = entry.navigationState();
    }

    // A fragment change: the URLs differ only by their fragment.
    const hash_change = params.same_document and
        params.classic_history == false and
        URL.eqlDocument(frame.url, params.url) and
        std.mem.eql(u8, frame.url, params.url) == false;

    const signal = try AbortSignal.init(&frame.js.execution);
    // Same-origin navigations are interceptable whether or not they're
    // same-document — that's what lets a listener turn a cross-document
    // link click into client-side routing. A traversal landing on a
    // different document can't be intercepted: the entry it's going to
    // already belongs to another document, so there's nothing for a
    // handler to drive it to.
    const can_intercept = frame.isSameOrigin(params.url) and
        (params.navigation_type != .traverse or params.same_document);
    const event = try NavigateEvent.initTrusted(.{
        // A traversal to another document can't be canceled.
        .cancelable = params.navigation_type != .traverse or params.same_document,
        .navigationType = @tagName(params.navigation_type),
        .canIntercept = can_intercept,
        .destination = destination,
        .userInitiated = params.user_initiated,
        .hashChange = hash_change,
        .signal = signal,
        .formData = params.form_data,
        .info = if (params.info) |info| try info.persist() else null,
        .sourceElement = params.source_element,
    }, frame);
    event.asEvent().acquireRef();
    defer event.asEvent().releaseRef(frame.page_group);

    frame._ongoing_navigate = .{
        .signal = signal,
        .event = event,
        .committed = if (params.committed) |c| try c.persist() else null,
        .finished = if (params.finished) |f| try f.persist() else null,
    };

    {
        errdefer if (ongoingFor(signal, frame)) |ongoing| {
            ongoing.event = null;
        };
        try self.dispatch(event.asEvent(), frame);
    }

    // Gone when a listener started a navigation, which aborted this one.
    const ongoing = ongoingFor(signal, frame) orelse return .canceled;
    ongoing.event = null;

    if (event.asEvent().getDefaultPrevented()) {
        try self.abortOngoing(frame);
        return .canceled;
    }

    if (event._handlers.items.len > 0) {
        const handlers = try frame.page_arena.alloc(js.Function.Global, event._handlers.items.len);
        @memcpy(handlers, event._handlers.items);
        ongoing.intercept_handlers = handlers;
        event._handlers.clearRetainingCapacity();
    }

    const intercepted = event._intercepted;

    if (params.same_document == false and !intercepted) {
        // The promises of a navigation to another document never settle: this
        // document goes away. It stays ongoing until then, so that a newer
        // navigation or window.stop() still aborts it.
        ongoing.releasePromises();
    }
    return .{ .fired = .{ .signal = signal, .intercepted = intercepted } };
}

fn ongoingFor(signal: *AbortSignal, frame: *Frame) ?*OngoingNavigation {
    if (frame._ongoing_navigate) |*ongoing| {
        if (ongoing.signal == signal) {
            return ongoing;
        }
    }
    return null;
}

// https://html.spec.whatwg.org/multipage/nav-history-apis.html#abort-the-ongoing-navigation
pub fn abortOngoing(self: *Navigation, frame: *Frame) !void {
    var ongoing = frame._ongoing_navigate orelse return;
    frame._ongoing_navigate = null;
    defer ongoing.releasePromises();

    if (ongoing.event) |event| {
        // Aborted by one of its own listeners: the event is now canceled.
        event.asEvent()._prevent_default = true;
    }

    // One instance, so the signal's reason, navigateerror's error and the
    // rejections are the same object. The message matches Chrome's.
    const dom = try frame.page_arena.create(DOMException);
    dom.* = .init("Navigation was aborted", "AbortError");
    try ongoing.signal.abort(.{ .dom = dom }, &frame.js.execution);

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    const err = try local.zigValueToJs(dom, .{});
    try self.fireNavigateError(err, "AbortError: Navigation was aborted", frame);

    if (ongoing.committed) |c| {
        c.local(local).rejectValue(err) catch |e| {
            log.debug(.event, "Navigation.abort committed", .{ .err = e });
        };
    }
    if (ongoing.finished) |f| {
        f.local(local).rejectValue(err) catch |e| {
            log.debug(.event, "Navigation.abort finished", .{ .err = e });
        };
    }
}

// A same-document navigation updated the URL and entries: the committed
// promise resolves now. Per spec, the commit steps invoke any intercept()
// handlers synchronously, right here — not in a later microtask. When
// there's no handler, navigatesuccess and the finished promise still follow
// in a microtask.
pub fn commitSameDocument(self: *Navigation, signal: *AbortSignal, frame: *Frame) !void {
    // Gone when the commit steps (currententrychange, popstate) started a
    // navigation that aborted this one.
    resolveCommitted(signal, frame);
    const ongoing = ongoingFor(signal, frame) orelse return;
    ongoing.committed_same_document = true;

    if (ongoing.intercept_handlers.len > 0) {
        const handlers = ongoing.intercept_handlers;
        ongoing.intercept_handlers = &.{};
        self.runInterceptHandlers(handlers, signal, frame);
        return;
    }

    try frame.js.queueNavigateSuccess();
}

// Before the entry update: its currententrychange listeners can start a
// navigation that aborts this one, which mustn't reject the committed promise.
fn resolveCommitted(signal: *AbortSignal, frame: *Frame) void {
    const ongoing = ongoingFor(signal, frame) orelse return;
    const committed = ongoing.committed orelse return;
    ongoing.committed = null;
    defer committed.release();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    committed.local(&ls.local).resolve("navigation committed", {});
}

// The microtask queued by commitSameDocument when there's no intercept()
// handler to run (that case fires navigatesuccess synchronously instead,
// from settleIntercept once the handler's promise settles).
pub fn finishSameDocument(self: *Navigation, frame: *Frame) void {
    {
        const ongoing_ptr = if (frame._ongoing_navigate) |*o| o else return;
        if (ongoing_ptr.committed_same_document == false) {
            // A newer navigation replaced it.
            return;
        }
    }

    var ongoing = frame._ongoing_navigate.?;
    frame._ongoing_navigate = null;
    defer ongoing.releasePromises();

    self.fireNavigateSuccess(frame) catch |err| {
        log.debug(.event, "Navigation.navigatesuccess", .{ .err = err });
    };

    if (ongoing.finished) |f| {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        f.local(&ls.local).resolve("navigation finished", {});
    }
}

// The spec's "wait for all" settles as soon as any handler's result
// rejects -- it doesn't wait for the rest to settle -- and only settles as
// a success once every handler has fulfilled (a non-promise return counts
// as an already-fulfilled one).
const WaitAllHandlers = struct {
    navigation: *Navigation,
    signal: *AbortSignal,
    frame: js.FrameHandle,
    pending: usize,
    done: bool,

    fn settleOne(ctx: *WaitAllHandlers, index: usize, reason: ?js.Value) void {
        _ = index;
        if (ctx.done) {
            return;
        }
        const frame = ctx.frame.get() orelse return;

        if (reason) |r| {
            ctx.done = true;
            ctx.navigation.settleIntercept(ctx.signal, frame, .{ .failure = r });
            return;
        }

        ctx.pending -= 1;
        if (ctx.pending > 0) {
            return;
        }

        ctx.done = true;
        ctx.navigation.settleIntercept(ctx.signal, frame, .success);
    }
};

fn runInterceptHandlers(
    self: *Navigation,
    handlers: []js.Function.Global,
    signal: *AbortSignal,
    frame: *Frame,
) void {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    const ctx = frame.page_arena.create(WaitAllHandlers) catch {
        for (handlers) |handler| {
            handler.release();
        }
        self.settleIntercept(signal, frame, .success);
        return;
    };
    ctx.* = .{
        .navigation = self,
        .signal = signal,
        .frame = frame.handle(),
        .pending = handlers.len,
        .done = false,
    };

    for (handlers, 0..) |handler, i| {
        defer handler.release();
        const handler_fn = handler.local(local);

        var try_catch: js.TryCatch = undefined;
        try_catch.init(local);
        defer try_catch.deinit();

        const ret = handler_fn.callRethrow(js.Value, .{}) catch |err| {
            if (err == error.TryCatchRethrow) {
                if (try_catch.exceptionValue()) |exc| {
                    ctx.settleOne(i, exc);
                } else {
                    const reason: ?js.Value = local.zigValueToJs(js.Undefined{}, .{}) catch null;
                    ctx.settleOne(i, reason);
                }
                continue;
            }
            if (err == error.ExecutionTerminated) {
                // Unwinding the whole call stack; don't settle anything.
                return;
            }
            log.debug(.event, "Navigation.intercept handler", .{ .err = err });
            ctx.settleOne(i, null);
            continue;
        };

        if (!ret.isPromise()) {
            ctx.settleOne(i, null);
            continue;
        }

        const HandlerContext = struct { ctx: *WaitAllHandlers, index: usize };
        const handler_ctx = frame.page_arena.create(HandlerContext) catch {
            ctx.settleOne(i, null);
            continue;
        };
        handler_ctx.* = .{ .ctx = ctx, .index = i };

        const on_fulfilled = local.newCallback(struct {
            fn f(c: *HandlerContext, _: ?js.Value) void {
                c.ctx.settleOne(c.index, null);
            }
        }.f, handler_ctx);

        const on_rejected = local.newCallback(struct {
            fn f(c: *HandlerContext, reason: ?js.Value) void {
                c.ctx.settleOne(c.index, reason);
            }
        }.f, handler_ctx);

        _ = ret.toPromise().thenAndCatch(on_fulfilled, on_rejected) catch {
            ctx.settleOne(i, null);
        };
    }
}

const InterceptResult = union(enum) { success, failure: js.Value };

fn settleIntercept(self: *Navigation, signal: *AbortSignal, frame: *Frame, result: InterceptResult) void {
    const ongoing_ptr = ongoingFor(signal, frame) orelse return;
    var ongoing = ongoing_ptr.*;
    frame._ongoing_navigate = null;
    defer ongoing.releasePromises();

    switch (result) {
        .success => {
            self.fireNavigateSuccess(frame) catch |err| {
                log.debug(.event, "Navigation.navigatesuccess", .{ .err = err });
            };
            if (ongoing.finished) |f| {
                var ls: js.Local.Scope = undefined;
                frame.js.localScope(&ls);
                defer ls.deinit();
                f.local(&ls.local).resolve("navigation finished", {});
            }
        },
        .failure => |reason| {
            self.fireNavigateError(reason, "Error: a navigate event handler rejected", frame) catch |err| {
                log.debug(.event, "Navigation.navigateerror", .{ .err = err });
            };
            if (ongoing.finished) |f| {
                var ls: js.Local.Scope = undefined;
                frame.js.localScope(&ls);
                defer ls.deinit();
                f.local(&ls.local).rejectValue(reason) catch |err| {
                    log.debug(.event, "Navigation.intercept reject", .{ .err = err });
                };
            }
        },
    }
}

fn fireNavigateSuccess(self: *Navigation, frame: *Frame) !void {
    if (!frame.hasDirectListeners(self.asEventTarget(), "navigatesuccess")) {
        return;
    }

    const event = Event.initTrusted(
        .wrap("navigatesuccess"),
        null,
        frame.page,
    ) catch |err| {
        log.debug(.event, "Navigation.navigatesuccess", .{ .err = err });
        return;
    };

    try self.dispatch(event, frame);
}

fn fireNavigateError(self: *Navigation, err: js.Value, message: []const u8, frame: *Frame) !void {
    if (!frame.hasDirectListeners(self.asEventTarget(), "navigateerror")) {
        return;
    }

    const event = try ErrorEvent.initTrusted(.wrap("navigateerror"), .{
        .@"error" = try err.persist(),
        .message = message,
        .filename = frame.url,
    }, frame.page);

    try self.dispatch(event.asEvent(), frame);
}

fn fireCurrentEntryChangeEvent(
    self: *Navigation,
    previous: *NavigationHistoryEntry,
    kind: ?NavigationKind,
    frame: *Frame,
) !void {
    if (!frame.hasDirectListeners(self.asEventTarget(), "currententrychange")) {
        return;
    }

    const event =
        NavigationCurrentEntryChangeEvent.initTrusted(
            .wrap("currententrychange"),
            .{
                .from = previous,
                .navigationType = if (kind) |k| @tagName(k) else null,
            },
            frame,
        ) catch |err| {
            log.debug(.event, "Navigation.currententrychange", .{ .err = err });
            return;
        };

    try self.dispatch(event.asEvent(), frame);
}

const NavigateOptions = struct {
    history: ?[]const u8 = null,
    info: ?js.Value = null,
    state: ?js.Value = null,
};

// The options of a Navigation API method, for its navigate event.
const ApiOptions = struct {
    info: ?js.Value = null,
    // Serialized, reload()'s. navigate()'s is in its NavigationKind.
    state: ?[]const u8 = null,
    // null for history.back()/forward()/go(), which return none.
    promises: ?Promises = null,
};

const Promises = struct {
    committed: js.PromiseResolver,
    finished: js.PromiseResolver,
};

// Runs a Navigation API method on this Navigation's frame. The promises belong
// to that frame's realm: ones of the running realm would never settle if it
// went away first. A null `kind` is a traversal to an entry that doesn't exist.
fn runMethod(self: *Navigation, url: ?[:0]const u8, kind: ?NavigationKind, opts: ApiOptions, running: *Frame) !NavigationReturn {
    const target = self.targetFrame(running);

    var ls: js.Local.Scope = undefined;
    const other_realm = target != null and target.? != running;
    if (other_realm) {
        target.?.main_js.localScope(&ls);
    }
    defer if (other_realm) ls.deinit();
    const local = if (other_realm) &ls.local else running.js.local.?;

    const promises: Promises = .{
        .committed = local.createPromiseResolver(),
        .finished = local.createPromiseResolver(),
    };
    // Per spec, a rejection is reported through the committed promise only.
    promises.finished.promise().markAsHandled();

    var api = opts;
    api.promises = promises;
    const result = blk: {
        const frame = target orelse break :blk error.InvalidStateError;
        break :blk self.navigateInner(url, kind orelse break :blk error.InvalidStateError, api, frame);
    };
    result catch |err| switch (err) {
        error.InvalidStateError, error.SyntaxError => {
            const reason = try local.zigValueToJs(DOMException.fromError(err).?, .{});
            try promises.committed.rejectValue(reason);
            try promises.finished.rejectValue(reason);
        },
        else => return err,
    };

    return .{
        .committed = try promises.committed.promise().persist(),
        .finished = try promises.finished.promise().persist(),
    };
}

pub fn navigateInner(
    self: *Navigation,
    _url: ?[:0]const u8,
    kind: NavigationKind,
    api: ApiOptions,
    frame: *Frame,
) !void {
    const arena = frame._session.arena;
    const url = _url orelse return error.MissingURL;

    var new_url = URL.resolve(arena.allocator(), frame.url, url, .{}) catch |err| switch (err) {
        error.TypeError => return error.SyntaxError,
        else => return err,
    };
    const is_same_url = URL.eqlDocument(new_url, frame.url);
    // navigate() stays in the document only for a fragment change, but a
    // traversal stays in it whenever the entry belongs to it, whatever URL
    // pushState gave the entry. A reload never does.
    const is_same_document_pre = switch (kind) {
        .traverse => |index| self._entries.items[index].sameDocument(frame),
        .reload => false,
        else => is_same_url,
    };

    // In case of navigation to the same document, we force an url duplication.
    // Keeping the same url generates a crash during WPT test navigate-history-push-same-url.html.
    // When building a script's src, script's base and frame url overlap.
    if (is_same_document_pre) {
        new_url = try arena.dupeSentinel(u8, new_url, 0);
    }

    const result = try self.fireNavigateEvent(.{
        .navigation_type = kind.toNavigationType(),
        .url = new_url,
        .same_document = is_same_document_pre,
        .entry = switch (kind) {
            .traverse => |index| self._entries.items[index],
            else => null,
        },
        .state = switch (kind) {
            .push, .replace => |state| state,
            // reload() without a state keeps the current entry's
            .reload => api.state orelse self.getCurrentEntry().navigationState(),
            .traverse => null,
        },
        .info = api.info,
        .committed = if (api.promises) |p| p.committed else null,
        .finished = if (api.promises) |p| p.finished else null,
    }, frame);

    const signal: ?*AbortSignal = switch (result) {
        // aborting the navigation rejected the promises
        .canceled => return,
        .not_fired => null,
        .fired => |f| f.signal,
    };
    const intercepted = switch (result) {
        .fired => |f| f.intercepted,
        else => false,
    };

    // intercept() turns even a cross-document navigation into one that
    // stays in this document, driven by the handlers.
    const is_same_document = is_same_document_pre or intercepted;

    // Captured before a same-document navigation overwrites frame.url; used
    // to queue the hashchange once below.
    const old_url = frame.url;

    const previous = self.getCurrentEntry();

    if (is_same_document) {
        frame.url = new_url;
        try frame.window._location._url.setHref(new_url, &frame.js.execution);
        // `:target` matches off the fragment, which might have just changed.
        Frame.change.documentStateChanged(.target, frame);

        frame._session.notification.dispatch(.frame_navigated_within_document, &.{
            .url = new_url,
            .frame_id = frame._frame_id,
            .navigation_type = .fragment,
        });

        if (signal) |s| {
            resolveCommitted(s, frame);
        } else if (api.promises) |p| {
            p.committed.resolve("navigation committed", {});
        }
    }

    switch (kind) {
        .push => |state| {
            if (is_same_document) {
                _ = try self.pushEntry(new_url, .{ .source = .navigation, .value = state }, frame, true);
                try self.settleSameDocument(api.promises, signal, frame);
            } else {
                try frame.scheduleNavigation(url, .{ .reason = .navigation, .kind = kind }, .{ .script = frame });
            }
        },
        .replace => |state| {
            if (is_same_document) {
                _ = try self.replaceEntry(new_url, .{ .source = .navigation, .value = state }, frame, true);
                try self.settleSameDocument(api.promises, signal, frame);
            } else {
                try frame.scheduleNavigation(url, .{ .reason = .navigation, .kind = kind }, .{ .script = frame });
            }
        },
        .traverse => |index| {
            self._index = index;

            if (is_same_document) {
                try self.fireCurrentEntryChangeEvent(previous, kind, frame);
                try self.settleSameDocument(api.promises, signal, frame);
            } else {
                try frame.scheduleNavigation(url, .{ .reason = .navigation, .kind = kind }, .{ .script = frame });
            }
        },
        .reload => {
            if (api.state) |state| {
                previous._state = .{ .source = .navigation, .value = state };
                try self.fireCurrentEntryChangeEvent(previous, .reload, frame);
            }
            if (is_same_document) {
                try self.settleSameDocument(api.promises, signal, frame);
            } else {
                try frame.scheduleNavigation(url, .{ .reason = .navigation, .kind = kind }, .{ .script = frame });
            }
        },
    }

    if (is_same_document and is_same_url and !std.mem.eql(u8, old_url, new_url)) {
        try frame.queueHashChange(old_url, new_url);
    }
}

fn settleSameDocument(
    self: *Navigation,
    promises: ?Promises,
    signal: ?*AbortSignal,
    frame: *Frame,
) !void {
    if (signal) |s| {
        return self.commitSameDocument(s, frame);
    }
    // No navigate event fired, nothing can abort it.
    if (promises) |p| {
        p.finished.resolve("navigation finished", {});
    }
    try self.fireNavigateSuccess(frame);
}

// These will only settle on same-document navigation (mostly intended for SPAs).
// It is fine (and expected) for these to not settle on cross-document requests :)
// https://github.com/WICG/navigation-api/issues/95
pub fn navigate(self: *Navigation, _url: [:0]const u8, _opts: ?NavigateOptions, frame: *Frame) !NavigationReturn {
    const arena = frame._session.arena;
    const opts = _opts orelse NavigateOptions{};
    const json = if (opts.state) |state| try serializeState(state, arena.allocator()) else null;

    const kind: NavigationKind = if (opts.history) |history|
        if (std.mem.eql(u8, "replace", history)) .{ .replace = json } else .{ .push = json }
    else
        .{ .push = json };

    return self.runMethod(_url, kind, .{ .info = opts.info }, frame);
}

const ReloadOptions = struct {
    info: ?js.Value = null,
    state: ?js.Value = null,
};

pub fn reload(self: *Navigation, _opts: ?ReloadOptions, frame: *Frame) !NavigationReturn {
    const arena = frame._session.arena;

    const opts = _opts orelse ReloadOptions{};
    const state = if (opts.state) |state| try serializeState(state, arena.allocator()) else null;

    return self.runMethod(self.getCurrentEntry()._url, .reload, .{ .info = opts.info, .state = state }, frame);
}

fn traverseTo(self: *Navigation, key: []const u8, opts: ?NavigationOptions, frame: *Frame) !NavigationReturn {
    const index = for (self._entries.items, 0..) |entry, i| {
        if (std.mem.eql(u8, key, entry._key)) break i;
    } else null;
    return self.traverseToIndex(index, opts, frame);
}

fn traverseToIndex(self: *Navigation, index: ?usize, _opts: ?NavigationOptions, frame: *Frame) !NavigationReturn {
    const opts = _opts orelse NavigationOptions{};
    const url = if (index) |i| self._entries.items[i]._url else null;
    const kind: ?NavigationKind = if (index) |i| .{ .traverse = i } else null;
    return self.runMethod(url, kind, .{ .info = opts.info }, frame);
}

const UpdateCurrentEntryOptions = struct {
    state: js.Value,
};

fn updateCurrentEntry(self: *Navigation, options: UpdateCurrentEntryOptions, frame: *Frame) !void {
    // `state` is required, and undefined counts as missing.
    if (options.state.isUndefined()) {
        return error.TypeError;
    }
    const target = self.targetFrame(frame) orelse return error.InvalidStateError;
    const arena = target._session.arena;

    const previous = self.getCurrentEntry();
    self.getCurrentEntry()._state = .{
        .source = .navigation,
        .value = try serializeState(options.state, arena.allocator()),
    };

    try self.fireCurrentEntryChangeEvent(previous, null, target);
}

/// A history entry's state as JSON, null for undefined. JSON stands in for
/// structured clone: what it can't encode is a DataCloneError.
pub fn serializeState(state: js.Value, allocator: std.mem.Allocator) !?[]const u8 {
    if (state.isUndefined()) {
        return null;
    }
    const json = state.toJson(allocator) catch return error.DataClone;
    return json orelse error.DataClone;
}

pub fn dispatch(self: *Navigation, event: *Event, frame: *Frame) !void {
    return frame.dispatch(self.asEventTarget(), event, .{ .context = "Navigation" });
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Navigation);

    pub const Meta = struct {
        pub const name = "Navigation";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const activation = bridge.accessor(Navigation.getActivation, null, .{});
    pub const canGoBack = bridge.accessor(Navigation.getCanGoBack, null, .{});
    pub const canGoForward = bridge.accessor(Navigation.getCanGoForward, null, .{});
    pub const currentEntry = bridge.accessor(Navigation.getCurrentEntryJs, null, .{});
    pub const transition = bridge.accessor(Navigation.getTransition, null, .{});
    pub const back = bridge.function(Navigation.back, .{});
    pub const entries = bridge.function(Navigation.entries, .{});
    pub const forward = bridge.function(Navigation.forward, .{});
    pub const navigate = bridge.function(Navigation.navigate, .{});
    pub const reload = bridge.function(Navigation.reload, .{});
    pub const traverseTo = bridge.function(Navigation.traverseTo, .{});
    pub const updateCurrentEntry = bridge.function(Navigation.updateCurrentEntry, .{});

    pub const onnavigate = EventTarget.handlerAccessor(Navigation, "navigate");
    pub const oncurrententrychange = EventTarget.handlerAccessor(Navigation, "currententrychange");
    pub const onnavigatesuccess = EventTarget.handlerAccessor(Navigation, "navigatesuccess");
    pub const onnavigateerror = EventTarget.handlerAccessor(Navigation, "navigateerror");
};

const testing = @import("../../../testing.zig");

test "Navigation: about:blank commits entry" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    // Drop the entry createPage seeds so we exercise an empty stack.
    const navigation = testing.test_session.navigationFor(frame);
    navigation._entries.clearRetainingCapacity();
    navigation._index = 0;

    try frame.navigate("about:blank", .{});
    try testing.waitForFrame();

    // about:blank / blob: handling in Frame.navigate bypasses rameDoneCallback,
    // so commitNavigation never runs and _entries stays empty. Reading
    // `navigation.currentEntry` from JS then hits the `lp.assert(len > 0, ...)`
    // in Navigation.getCurrentEntry
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const result = try ls.local.exec(
        "navigation.currentEntry.url === 'about:blank'",
        "Navigation.test",
    );
    try testing.expect(result.isTrue());
}

test "Navigation: reload on empty stack seeds an entry" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const navigation = testing.test_session.navigationFor(frame);
    navigation._entries.clearRetainingCapacity();
    navigation._index = 0;

    // Mirrors CDP Page.reload arriving on a fresh session: doReload reads
    // frame.url (default "about:blank") and routes through the synchronous
    // about:blank commit with kind=.reload. updateEntries is a no-op for
    // .reload, so without the empty-stack guard this would assert
    // `len: 0` in getCurrentEntry.
    try frame.navigate("about:blank", .{ .kind = .reload });
    try testing.waitForFrame();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const result = try ls.local.exec(
        "navigation.currentEntry.url === 'about:blank'",
        "Navigation.test",
    );
    try testing.expect(result.isTrue());
}

test "Navigation: a traversal whose entry is gone commits as a push" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const navigation = testing.test_session.navigationFor(frame);
    navigation._initial_entry = false;
    try testing.expectEqual(1, navigation._entries.items.len);

    // As left by history.go(2); history.go(-2); history.pushState(...) on the
    // first of three documents: the first go() is still queued when pushState
    // removes the entry it goes to.
    navigation._current_navigation_kind = .{ .traverse = 2 };
    try navigation.commitNavigation(frame);

    try testing.expectEqual(2, navigation._entries.items.len);
    try testing.expectEqual(1, navigation._index);
    try testing.expectEqual(frame.url, navigation.getCurrentEntry()._url.?);
}

test "WebApi: NavigateEvent" {
    try testing.htmlRunner("navigation", .{});
}
