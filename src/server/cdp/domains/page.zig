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

const id = @import("../id.zig");
const CDP = @import("../CDP.zig");
const target_domain = @import("target.zig");
const network = @import("network.zig");

const js = @import("../../../browser/js/js.zig");
const URL = @import("../../../browser/URL.zig");
const Frame = @import("../../../browser/Frame.zig");
const History = @import("../../../browser/webapi/History.zig");
const referrer = @import("../../../browser/referrer.zig");
const Notification = @import("../../../Notification.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        enable,
        disable,
        getFrameTree,
        getNavigationHistory,
        setLifecycleEventsEnabled,
        addScriptToEvaluateOnNewDocument,
        removeScriptToEvaluateOnNewDocument,
        createIsolatedWorld,
        navigate,
        navigateToHistoryEntry,
        reload,
        stopLoading,
        close,
        captureScreenshot,
        printToPDF,
        getLayoutMetrics,
        handleJavaScriptDialog,
        setBypassCSP,
        bringToFront,
        setInterceptFileChooserDialog,
        setDocumentContent,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .enable => return pageEnable(cmd, true),
        .disable => return pageEnable(cmd, false),
        .getFrameTree => return getFrameTree(cmd),
        .getNavigationHistory => return getNavigationHistory(cmd),
        .setLifecycleEventsEnabled => return setLifecycleEventsEnabled(cmd),
        .addScriptToEvaluateOnNewDocument => return addScriptToEvaluateOnNewDocument(cmd),
        .removeScriptToEvaluateOnNewDocument => return removeScriptToEvaluateOnNewDocument(cmd),
        .createIsolatedWorld => return createIsolatedWorld(cmd),
        .navigate => return navigate(cmd),
        .navigateToHistoryEntry => return navigateToHistoryEntry(cmd),
        .reload => return doReload(cmd),
        .stopLoading => return stopLoading(cmd),
        .close => return close(cmd),
        .captureScreenshot => return captureScreenshot(cmd),
        .printToPDF => return printToPDF(cmd),
        .getLayoutMetrics => return getLayoutMetrics(cmd),
        .handleJavaScriptDialog => return handleJavaScriptDialog(cmd),
        .setDocumentContent => return setDocumentContent(cmd),
        .setInterceptFileChooserDialog => return setInterceptFileChooserDialog(cmd),
        // CSP isn't enforced, and headless pages are all in front: each of
        // these already holds.
        .setBypassCSP, .bringToFront => return cmd.sendResult(null, .{}),
    }
}

// Historically, we always treated this as enabled. With `--experimental-features
// sharedbrowser`  that changes a little. The first page still gets this by
// default. But guest sessions have to opt-in.
fn pageEnable(cmd: *CDP.Command, enabled: bool) !void {
    if (cmd.routing_session_id) |session_id| {
        if (cmd.browser_context) |bc| {
            if (bc.attached_sessions.get(session_id)) |attached| {
                attached.page_enabled = enabled;
            }
        }
    }
    return cmd.sendResult(null, .{});
}

fn getFrameTree(cmd: *CDP.Command) !void {
    // Stagehand parses the response and error if we don't return a
    // correct one for this call when browser context or target id are missing.
    const startup = .{
        .frameTree = .{
            .frame = .{
                .id = "TID-STARTUP",
                .loaderId = "LID-STARTUP",
                .securityOrigin = @import("../CDP.zig").URL_BASE,
                .url = "about:blank",
                .secureContextType = "Secure",
            },
        },
    };
    const target = cmd.target() catch return cmd.sendResult(startup, .{});
    if (target.target_id == null) {
        return cmd.sendResult(startup, .{});
    }
    const frame = target.mainFrame() orelse return cmd.sendResult(startup, .{});

    return cmd.sendResult(.{
        .frameTree = FrameTreeWriter{ .target = target, .frame = frame },
    }, .{});
}

fn setLifecycleEventsEnabled(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        enabled: bool,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();

    if (params.enabled == false) {
        target.lifecycleEventsDisable();
        return cmd.sendResult(null, .{});
    }

    // Enable lifecycle events.
    try target.lifecycleEventsEnable();

    // When we enable lifecycle events, we must dispatch events for all
    // attached targets.
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;

    switch (frame._load_state) {
        .parsing, .interactive, .load => {
            // The page is in progress, events will be dispatch later.
            return cmd.sendResult(null, .{});
        },
        .waiting, .complete => {
            // The page is loaded (or waiting for navigation) always dispatch
            // load event.
            const frame_id = &id.toFrameId(frame._frame_id);
            const loader_id = &id.toLoaderId(frame._loader_id);

            const now = lp.datetime.floatTimestamp(.boot);
            try sendPageLifecycle(target, "DOMContentLoaded", now, frame_id, loader_id);
            try sendPageLifecycle(target, "load", now, frame_id, loader_id);

            // Dispatch network events only for complete page, ie. w/ real nav
            // done.
            if (frame._load_state == .complete) {
                const http_client = frame._session.browser.http_client;
                const http_active = http_client.http_active;
                const http_buffered = http_client.dispatch_count;
                const total_network_activity = http_active + http_buffered + http_client.intercepted;
                if (frame._notified_network_almost_idle.check(total_network_activity <= 2)) {
                    try sendPageLifecycle(target, "networkAlmostIdle", now, frame_id, loader_id);
                }
                if (frame._notified_network_idle.check(total_network_activity == 0)) {
                    try sendPageLifecycle(target, "networkIdle", now, frame_id, loader_id);
                }
                if (frame.checkSettled()) {
                    try sendPageLifecycle(target, "settled", now, frame_id, loader_id);
                }
            }
        },
    }

    return cmd.sendResult(null, .{});
}

fn addScriptToEvaluateOnNewDocument(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        source: []const u8,
        worldName: ?[]const u8 = null,
        includeCommandLineAPI: bool = false,
        runImmediately: bool = false,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    const arena = target.arena.allocator();

    // A worldName registers the world itself.
    var world_name: ?[]const u8 = null;
    if (params.worldName) |name| {
        if (name.len > 0) {
            _ = try target.createIsolatedWorld(name, true);
            world_name = try arena.dupe(u8, name);
        }
    }

    const script_id = target.next_script_id;
    target.next_script_id += 1;

    const source_dupe = try arena.dupe(u8, params.source);
    try target.scripts_on_new_document.append(arena, .{
        .identifier = script_id,
        .source = source_dupe,
        .world_name = world_name,
    });

    // runImmediately: also evaluate in the current document, in the requested world.
    if (params.runImmediately) {
        if (target.mainFrame()) |frame| {
            const js_context = if (world_name) |name| blk: {
                const world = target.findIsolatedWorld(name) orelse break :blk null;
                break :blk world.contextFor(frame);
            } else frame.js;
            if (js_context) |context| {
                var ls: js.Local.Scope = undefined;
                context.localScope(&ls);
                defer ls.deinit();

                var try_catch: lp.js.TryCatch = undefined;
                try_catch.init(&ls.local);
                defer try_catch.deinit();

                ls.local.eval(source_dupe, null) catch |err| {
                    const caught = try_catch.caughtOrError(cmd.arena, err);
                    log.debug(.cdp, "script on new doc", .{ .caught = caught });
                };
            }
        }
    }

    var id_buf: [16]u8 = undefined;
    const id_str = std.mem.print(&id_buf, "{d}", .{script_id}) catch "1";
    return cmd.sendResult(.{
        .identifier = id_str,
    }, .{});
}

fn removeScriptToEvaluateOnNewDocument(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        identifier: []const u8,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();

    const target_id = std.fmt.parseInt(u32, params.identifier, 10) catch
        return cmd.sendResult(null, .{});

    for (target.scripts_on_new_document.items, 0..) |script, i| {
        if (script.identifier == target_id) {
            _ = target.scripts_on_new_document.orderedRemove(i);
            break;
        }
    }
    return cmd.sendResult(null, .{});
}

fn close(cmd: *CDP.Command) !void {
    const target = try cmd.target();

    if (target.target_id == null) {
        return error.TargetNotLoaded;
    }

    // can't be null if we have a target_id
    lp.assert(target.session.hasPage(), "CDP.frame.close null frame", .{});

    try cmd.sendResult(null, .{});
    try target.bc.closeTarget(target);
}

fn createIsolatedWorld(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        frameId: []const u8,
        worldName: []const u8,
        grantUniveralAccess: bool = false,
    })) orelse return error.InvalidParams;
    if (!params.grantUniveralAccess) {
        log.debug(.not_implemented, "Page.createIsolatedWorld", .{ .param = "grantUniveralAccess" });
        // When grantUniveralAccess == false and the client attempts to resolve
        // or otherwise access a DOM or other JS Object from another context that should fail.
    }
    const target = try cmd.target();

    const frame_id = try id.parseFrameId(params.frameId);
    const frame = target.findFrame(frame_id) orelse {
        return cmd.sendError(-32000, "Frame with the given id does not belong to the target.", .{});
    };

    const gop = try target.createIsolatedWorld(params.worldName, params.grantUniveralAccess);
    const world = gop.world;

    errdefer if (gop.found_existing == false) {
        target.removeIsolatedWorld(world);
    };

    // Seed before creating: frameNavigated only rebuilds contexts for frames
    // the world was seeded into.
    try world.seed(frame._frame_id);

    // use the existing world context for a frame if we have it, else create one
    const js_context = world.contextFor(frame) orelse try createIsolatedWorldContext(cmd.arena, target, world, frame, null);

    var ls: js.Local.Scope = undefined;
    js_context.localScope(&ls);
    defer ls.deinit();
    const context_id = target.bc.inspector().getContextId(&ls.local);
    return cmd.sendResult(.{ .executionContextId = context_id }, .{});
}

// Creates `world`'s context for `frame` and registers it with the inspector
fn createIsolatedWorldContext(arena: Allocator, target: *CDP.Target, world: *CDP.IsolatedWorld, frame: *Frame, loader_id: ?[]const u8) !*js.Context {
    const js_context = try world.createContext(frame);
    errdefer world.removeContext(frame);
    try registerIsolatedWorldContext(arena, target, world, js_context, frame, loader_id);
    return js_context;
}

// Registers a world context with the inspector, which assigns the id clients
// use and sends Runtime.executionContextCreated. We may re-register a living
// context, the client will get a new id, but both ids are still valid. This
// happens when we fast-path via `canNavigateInPlace`, `frameNavigated` still
// fires so registerIsolatedWorldContext gets re-called for the same context.
// Not the end of the world since it's bound to a single about:blank -> navigate
// and necessary since we call executionContextsCleared which tells the client
// the old id is invalid
fn registerIsolatedWorldContext(arena: Allocator, target: *CDP.Target, world: *CDP.IsolatedWorld, js_context: *js.Context, frame: *const Frame, loader_id: ?[]const u8) !void {
    const frame_id = &id.toFrameId(frame._frame_id);
    const aux_data = if (loader_id) |lid|
        try arena.print("{{\"isDefault\":false,\"type\":\"isolated\",\"frameId\":\"{s}\",\"loaderId\":\"{s}\"}}", .{ frame_id, lid })
    else
        try arena.print("{{\"isDefault\":false,\"type\":\"isolated\",\"frameId\":\"{s}\"}}", .{frame_id});

    var ls: js.Local.Scope = undefined;
    js_context.localScope(&ls);
    defer ls.deinit();

    try target.bc.inspector().contextCreated(
        target.group_id,
        &ls.local,
        world.name,
        frame.origin orelse "",
        aux_data,
        false,
    );
}

fn navigate(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        url: [:0]const u8,
        referrer: ?[:0]const u8 = null,
        // transitionType: ?[]const u8 = null, // TODO: enum
        // frameId: ?[]const u8 = null,
        referrerPolicy: ?[]const u8 = null,
    })) orelse return error.InvalidParams;

    // Chrome applies the default policy, not unsafe-url, when none is given.
    const policy: referrer.Policy = if (params.referrerPolicy) |name|
        cdp_referrer_policies.get(name) orelse return cmd.sendError(-32602, "Invalid referrerPolicy", .{})
    else
        .default;

    const target = try cmd.target();

    // didn't create?
    // const target_id = target.target_id orelse return error.TargetIdNotLoaded;

    // didn't attach?
    if (target.session_id == null) {
        return error.SessionIdNotLoaded;
    }

    const session = target.session;
    const frame = try rootFrameToNavigate(target);

    const encoded_url = try URL.resolveNavigation(cmd.arena, params.url, .{});

    const opts: Frame.NavigateOpts = .{
        .reason = .address_bar,
        .cdp_id = cmd.input.id,
        .kind = .{ .push = null },
        .referer = if (params.referrer) |source| try referrer.compute(cmd.arena, policy, source, encoded_url) else null,
        .referrer_policy = policy,
    };

    // A URL that only changes the fragment of the current document is a
    // same-document navigation: Chrome scrolls to the fragment instead of
    // reloading, reports Page.navigatedWithinDocument and answers without a
    // loaderId, which Puppeteer and Playwright read as "no new document".
    // https://html.spec.whatwg.org/multipage/browsing-the-web.html#navigate
    if (std.mem.findScalar(u8, encoded_url, '#') != null and URL.eqlDocument(frame.url, encoded_url)) {
        var fragment_opts = opts;
        fragment_opts.cdp_id = null;
        try frame.scheduleNavigation(encoded_url, fragment_opts, .{ .script = null });
        return cmd.sendResult(.{ .frameId = &id.toFrameId(frame._frame_id) }, .{});
    }

    if (canNavigateInPlace(target, frame)) {
        return frame.navigate(encoded_url, opts);
    }
    try session.initiateRootNavigation(frame._frame_id, encoded_url, opts);
}

const cdp_referrer_policies = std.StaticStringMap(referrer.Policy).initComptime(.{
    .{ "noReferrer", .no_referrer },
    .{ "noReferrerWhenDowngrade", .no_referrer_when_downgrade },
    .{ "origin", .origin },
    .{ "originWhenCrossOrigin", .origin_when_cross_origin },
    .{ "sameOrigin", .same_origin },
    .{ "strictOrigin", .strict_origin },
    .{ "strictOriginWhenCrossOrigin", .strict_origin_when_cross_origin },
    .{ "unsafeUrl", .unsafe_url },
});

fn stopLoading(cmd: *CDP.Command) !void {
    const target = try cmd.target();
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;
    target.session.stopLoading(frame._frame_id);
    return cmd.sendResult(null, .{});
}

// https://chromedevtools.github.io/devtools-protocol/tot/Page/#method-setDocumentContent
// Puppeteer's page.setContent() sends this. Blink answers it with
// Document::SetContent: open() the document, write the markup, close().
fn setDocumentContent(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        frameId: []const u8,
        html: []const u8,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    const frame_id = try id.parseFrameId(params.frameId);
    const frame = target.findFrame(frame_id) orelse {
        return cmd.sendError(-32000, "No frame for given id found", .{});
    };

    // open() is a no-op while the frame's own parser is running, which would
    // leave the document untouched and still report success. Blink aborts the
    // load instead; until we do too, say so.
    if (frame._load_state == .parsing) {
        return cmd.sendError(-32000, "Document is still loading", .{});
    }

    const doc = frame.document;
    _ = try doc.open(frame);
    try doc.write(.init(&.{params.html}), frame);
    try doc.close(frame);
    return cmd.sendResult(null, .{});
}

// The page's root frame, for a navigation.
fn rootFrameToNavigate(target: *const CDP.Target) !*Frame {
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;
    if (frame.window._closed) {
        return error.TargetClosed;
    }
    return frame;
}

// Fast path that allows using the initial about:blank Frame as-is. Only safe
// when the frame is still waiting for a navigate AND no JS has been run in the
// instance (for about:blank, that's only possible via an Runtime.* call)
fn canNavigateInPlace(target: *const CDP.Target, frame: *const Frame) bool {
    return frame._load_state == .waiting and !target.main_world_touched;
}

fn doReload(cmd: *CDP.Command) !void {
    const params = try cmd.params(struct {
        ignoreCache: ?bool = null,
        scriptToEvaluateOnLoad: ?[]const u8 = null,
    });

    const target = try cmd.target();

    if (target.session_id == null) {
        return error.SessionIdNotLoaded;
    }

    const session = target.session;
    const frame = try rootFrameToNavigate(target);

    // Capture URL plus the prior navigation's method/body/header before
    // we free the old frame's arena. Replaying the same HTTP
    // method on reload matches Chrome's F5 behavior — POST navigations
    // re-submit, GET navigations re-fetch.
    const reload_url = try cmd.arena.dupeSentinel(u8, frame.url, 0);
    const prev_nav = frame._navigated_options;
    const prev_body: ?[]const u8, const prev_header: ?[:0]const u8, const prev_initiator: ?[]const u8 = blk: {
        const p = prev_nav orelse break :blk .{ null, null, null };
        break :blk .{
            if (p.body) |b| try cmd.arena.dupe(u8, b) else null,
            if (p.header) |h| try cmd.arena.dupeSentinel(u8, h, 0) else null,
            if (p.reloadInitiatorOrigin()) |o| try cmd.arena.dupe(u8, o) else null,
        };
    };

    try session.initiateRootNavigation(frame._frame_id, reload_url, .{
        .reason = .address_bar,
        .cdp_id = cmd.input.id,
        .kind = .reload,
        .force = if (params) |p| p.ignoreCache orelse false else false,
        .method = if (prev_nav) |p| p.method else .GET,
        .body = prev_body,
        .header = prev_header,
        .initiator_origin = prev_initiator,
        .referrer_policy = if (prev_initiator != null) prev_nav.?.referrer_policy else null,
    });
}

const NavigationEntry = struct {
    id: i64,
    url: []const u8,
    userTypedURL: []const u8,
    title: []const u8,
    transitionType: []const u8,
};

fn getNavigationHistory(cmd: *CDP.Command) !void {
    const target = try cmd.target();
    if (target.session_id == null) {
        return error.SessionIdNotLoaded;
    }

    const frame = target.mainFrame() orelse return error.FrameNotLoaded;
    const nav = target.session.navigationFor(frame);
    const entries_in = nav._entries.items;

    const entries_out = try cmd.arena.alloc(NavigationEntry, entries_in.len);
    for (entries_in, 0..) |entry, i| {
        // Navigation.pushEntry always formats _id as a decimal usize counter,
        // so parse failure here is an internal invariant violation, not a
        // recoverable runtime error.
        const eid = std.fmt.parseInt(i64, entry._id, 10) catch @panic("Navigation entry _id is not a base-10 integer");
        entries_out[i] = .{
            .id = eid,
            .url = entry._url orelse "",
            .userTypedURL = entry._url orelse "",
            .title = "",
            .transitionType = "other",
        };
    }

    return cmd.sendResult(.{
        .currentIndex = @as(i64, @intCast(nav._index)),
        .entries = entries_out,
    }, .{});
}

fn navigateToHistoryEntry(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        entryId: i64,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    if (target.session_id == null) {
        return error.SessionIdNotLoaded;
    }

    const session = target.session;
    const frame = try rootFrameToNavigate(target);
    const nav = session.navigationFor(frame);

    var target_index: ?usize = null;
    var target_url: ?[:0]const u8 = null;
    for (nav._entries.items, 0..) |entry, i| {
        const eid = std.fmt.parseInt(i64, entry._id, 10) catch @panic("Navigation entry _id is not a base-10 integer");
        if (eid == params.entryId) {
            target_index = i;
            target_url = entry._url;
            break;
        }
    }

    const idx = target_index orelse return error.InvalidParams;
    const url = target_url orelse return error.InvalidParams;

    // An entry of the current document (pushState, fragment) is restored in
    // place, as history.back() does: same document, popstate, no reload.
    if (nav._entries.items[idx].sameDocument(frame)) {
        try History.traverse(idx, frame);
        return cmd.sendResult(null, .{});
    }

    const opts = Frame.NavigateOpts{
        .reason = .history,
        .cdp_id = cmd.input.id,
        .kind = .{ .traverse = idx },
    };

    if (canNavigateInPlace(target, frame)) {
        return frame.navigate(url, opts);
    }

    try session.initiateRootNavigation(frame._frame_id, url, opts);
}

pub fn frameNavigate(target: *CDP.Target, event: *const Notification.FrameNavigate) !void {
    // detachTarget could be called, in which case, we still have a frame doing
    // things, but no session.
    if (target.session_id == null) {
        return;
    }

    // Child-frame navigations must not invalidate node IDs owned by other
    // frames. A pending root keeps its old page addressable until frameRemove;
    // other root navigations can clear the registry immediately.
    if (!event.is_pending_root) {
        const root_frame = target.mainFrame() orelse return error.FrameNotLoaded;
        if (event.frame_id == root_frame._frame_id) {
            target.reset();
        }
    }

    const frame_id = &id.toFrameId(event.frame_id);
    const loader_id = &id.toLoaderId(event.loader_id);

    const reason_: ?[]const u8 = switch (event.opts.reason) {
        .anchor => "anchorClick",
        .script, .history, .navigation => "scriptInitiated",
        .form => switch (event.opts.method) {
            .GET => "formSubmissionGet",
            .POST => "formSubmissionPost",
            else => unreachable,
        },
        .address_bar => null,
        .initialFrameNavigation => "initialFrameNavigation",
    };
    if (reason_) |reason| {
        if (event.opts.reason != .initialFrameNavigation) {
            try sendPageEvent(target, "Page.frameScheduledNavigation", .{
                .frameId = frame_id,
                .delay = 0,
                .reason = reason,
                .url = event.url,
            });
        }
        try sendPageEvent(target, "Page.frameRequestedNavigation", .{
            .frameId = frame_id,
            .reason = reason,
            .url = event.url,
            .disposition = "currentTab",
        });
    }

    // frameStartedNavigating event
    try sendPageEvent(target, "Page.frameStartedNavigating", .{
        .frameId = frame_id,
        .url = event.url,
        .loaderId = loader_id,
        .navigationType = "differentDocument",
    });

    // frameStartedLoading event
    try sendPageEvent(target, "Page.frameStartedLoading", .{
        .frameId = frame_id,
    });
}

pub fn frameRemove(target: *CDP.Target) void {
    // Clear all remote object mappings to prevent stale objectIds from being used
    // after the context is destroy
    target.bc.inspector().resetContextGroup(target.group_id);

    // The main frame is going to be removed, we need to remove contexts from other worlds first.
    for (target.isolated_worlds.items) |isolated_world| {
        isolated_world.removeAllContexts();
    }

    // node_registry / node_search_list reference Nodes from the page being
    // torn down — clear them before the page's memory is freed. For pending
    // root commits this is the only reset, because frameNavigate set
    // is_pending_root=true and deliberately skipped its own reset so the
    // OLD page's nodes stayed addressable during the in-flight HTTP. For
    // synthetic / non-pending navs frameNavigate also calls target.reset()
    // (via the !is_pending_root branch); the two are redundant but harmless.
    target.reset();
}

pub fn frameCreated(target: *CDP.Target) !void {
    // Detect "in commit" mode: Session.commitPendingPage dispatches frame_
    // created BEFORE clearing `replaces` (deliberate ordering — see
    // Session.commitPendingPage), so the replacement still reports as in-flight.
    // The captured_response for the request we just committed was inserted by
    // onHttpResponseHeadersDone moments ago and lives in the target's
    // frame_arena; resetting either would lose it.
    const in_commit = target.inCommit();

    if (!in_commit) {
        _ = target.frame_arena.reset(.{ .retain_with_limit = 1024 * 512 });
        target.main_world_touched = false;
    }

    if (in_commit == false) {
        // Only retain captured responses until a navigation event. In CDP
        // terms, this is called a "renderer" and the cache-duration can be
        // controlled via Network.configureDurableMessages (which we don't
        // support).
        target.captured_requests = .empty;
        target.clearCapturedResponses();
    }
}

// A root navigation failed before commit — the pending Page is being
// discarded and no frameNavigated will ever fire, but the Page.navigate
// command that initiated it is still awaiting its response. Answer it with
// an errorText (Chrome semantics: "present if and only if navigation has
// failed") so the client isn't left waiting on the command id forever.
pub fn frameNavigateFailed(target: *CDP.Target, event: *const Notification.FrameNavigateFailed) !void {
    const session_id = target.session_id orelse return;

    const input_id = event.opts.cdp_id orelse return;
    try target.cdp.sendJSON(.{
        .id = input_id,
        .result = .{
            .frameId = &id.toFrameId(event.frame_id),
            .loaderId = &id.toLoaderId(event.loader_id),
            .errorText = network.errorText(event.err),
        },
        .sessionId = session_id,
    }, .{ .session_id = session_id });
}

// Fired from Frame.deinit while the frame's JS is still alive.
pub fn frameDestroyed(target: *CDP.Target, frame: *const Frame) void {
    for (target.isolated_worlds.items) |isolated_world| {
        isolated_world.removeContext(frame);
    }
}

pub fn frameChildFrameCreated(target: *CDP.Target, event: *const Notification.FrameChildFrameCreated) !void {
    const session_id = target.session_id orelse return;

    const cdp = target.cdp;
    const frame_id = &id.toFrameId(event.frame_id);

    try sendPageEvent(target, "Page.frameAttached", .{
        .frameId = frame_id,
        .parentFrameId = &id.toFrameId(event.parent_id),
    });

    if (target.page_life_cycle_events) {
        try cdp.sendEvent("Page.lifecycleEvent", LifecycleEvent{
            .name = "init",
            .frameId = frame_id,
            .loaderId = &id.toLoaderId(event.loader_id),
            .timestamp = lp.datetime.fractionalSeconds(event.timestamp_us),
        }, .{ .session_id = session_id });
    }
}

pub fn frameChildFrameDetached(target: *CDP.Target, event: *const Notification.FrameChildFrameDetached) !void {
    if (target.session_id == null) {
        return;
    }
    try sendPageEvent(target, "Page.frameDetached", .{
        .frameId = &id.toFrameId(event.frame_id),
        .reason = "remove",
    });
}

pub fn frameNavigated(arena: Allocator, target: *CDP.Target, event: *const Notification.FrameNavigated) !void {
    const frame_id = &id.toFrameId(event.frame_id);
    const loader_id = &id.toLoaderId(event.loader_id);

    const session_id = target.session_id orelse {
        // No session, e.g. a target not attched yet. Discovery sitll follows the
        // URL so that a session can attach later to find thew new document's context
        const frame = target.session.findFrameByFrameId(event.frame_id) orelse return error.FrameNotFound;
        const root_frame = target.mainFrame() orelse return error.FrameNotLoaded;
        try target_domain.sendTargetInfoChanged(target, event.frame_id);
        return registerDefaultContext(arena, target, frame, frame_id, loader_id, event.frame_id == root_frame._frame_id);
    };

    var cdp = target.cdp;

    // Drivers are sensitive to the order of events. Some more than others.
    // The result for the Page.navigate seems like it _must_ come after
    // the frameStartedLoading, but before any lifecycleEvent. So we
    // unfortunately have to put the input_id ito the NavigateOpts which gets
    // passed back into the notification.
    if (event.opts.cdp_id) |input_id| {
        try cdp.sendJSON(.{
            .id = input_id,
            .result = .{
                .frameId = frame_id,
                .loaderId = loader_id,
            },
            .sessionId = session_id,
        }, .{ .session_id = session_id });
    }

    if (target.page_life_cycle_events) {
        try cdp.sendEvent("Page.lifecycleEvent", LifecycleEvent{
            .name = "init",
            .frameId = frame_id,
            .loaderId = loader_id,
            .timestamp = lp.datetime.fractionalSeconds(event.timestamp_us),
        }, .{ .session_id = session_id });
    }

    const reason_: ?[]const u8 = switch (event.opts.reason) {
        .anchor => "anchorClick",
        .script, .history, .navigation => "scriptInitiated",
        .form => switch (event.opts.method) {
            .GET => "formSubmissionGet",
            .POST => "formSubmissionPost",
            else => unreachable,
        },
        .address_bar => null,
        .initialFrameNavigation => "initialFrameNavigation",
    };

    if (reason_ != null) {
        try sendPageEvent(target, "Page.frameClearedScheduledNavigation", .{
            .frameId = frame_id,
        });
    }

    const root_frame = target.mainFrame() orelse return error.FrameNotLoaded;
    const is_root_frame = event.frame_id == root_frame._frame_id;

    // When we actually recreated the context we should have the inspector send
    // this event, see: resetContextGroup. Sending this event will tell the
    // client that the context ids they had are invalid and the context should
    // be dropped. The client will expect us to send new contextCreated events,
    // such that the client has new id's for the active contexts.
    // Only send executionContextsCleared for main frame navigations. For child
    // frames (iframes), clearing all contexts would destroy the main frame's
    // context, causing Puppeteer's frame.evaluate()/frame.content() to hang
    // forever.
    if (is_root_frame) {
        target.emit(.runtime, "Runtime.executionContextsCleared", null);
    }

    // Look up the actual navigated frame. For main frame navigations this is
    // the root frame; for iframes it is the child frame. Using the correct
    // frame's JS context for inspector.contextCreated prevents re-registering
    // the root context under a new id (which silently invalidates the
    // previous id on the V8 side).
    const frame = target.session.findFrameByFrameId(event.frame_id) orelse return error.FrameNotFound;

    // frameNavigated event
    try sendPageEvent(target, "Page.frameNavigated", .{
        .type = "Navigation",
        .frame = FrameWriter{ .target = target, .frame = frame },
    });
    try target_domain.sendTargetInfoChanged(target, event.frame_id);
    try registerDefaultContext(arena, target, frame, frame_id, loader_id, is_root_frame);
    // A worldName preload script seeds its world into every frame. This is the
    // only way for a world to reach a frame besides the explicit Page.createIsolatedWorld.
    for (target.scripts_on_new_document.items) |script| {
        const world = target.findIsolatedWorld(script.world_name orelse continue) orelse continue;
        world.seed(frame._frame_id) catch |err| {
            log.warn(.cdp, "isolated world seed", .{ .err = err, .world = world.name, .frame_id = frame._frame_id });
        };
    }

    // Every world seeded into this frame gets a context, rebuilt on each
    // navigation as blink rebuilds a detached isolated-world window proxy.
    for (target.isolated_worlds.items) |isolated_world| {
        if (isolated_world.contextFor(frame)) |js_context| {
            // The context was already created ahead of time and still carries
            // the origin the frame had then. Move it onto the navigated origin.
            js_context.setOrigin(frame.origin) catch |err| {
                log.warn(.cdp, "isolated world origin", .{ .err = err, .world = isolated_world.name, .frame_id = frame._frame_id });
            };
            // A child keeps the id the client was given. The root's id was just
            // invalidated by executionContextsCleared: the first navigation of a
            // pristine about:blank keeps the Frame and its contexts.
            if (!is_root_frame) {
                continue;
            }
            registerIsolatedWorldContext(arena, target, isolated_world, js_context, frame, loader_id) catch |err| {
                log.warn(.cdp, "isolated world context", .{ .err = err, .world = isolated_world.name, .frame_id = frame._frame_id });
            };
            continue;
        }

        if (!isolated_world.isSeeded(frame._frame_id)) {
            continue;
        }

        _ = createIsolatedWorldContext(arena, target, isolated_world, frame, loader_id) catch |err| {
            log.warn(.cdp, "isolated world context", .{ .err = err, .world = isolated_world.name, .frame_id = frame._frame_id });
        };
    }

    // Evaluate scripts registered via Page.addScriptToEvaluateOnNewDocument.
    // Must run after the execution context is created but before the client
    // receives frameNavigated/loadEventFired so polyfills are available for
    // subsequent CDP commands.
    for (target.scripts_on_new_document.items) |script| {
        const js_context = if (script.world_name) |name| blk: {
            const world = target.findIsolatedWorld(name) orelse continue;
            break :blk world.contextFor(frame) orelse continue;
        } else frame.js;

        var ls: js.Local.Scope = undefined;
        js_context.localScope(&ls);
        defer ls.deinit();

        var try_catch: lp.js.TryCatch = undefined;
        try_catch.init(&ls.local);
        defer try_catch.deinit();

        ls.local.eval(script.source, null) catch |err| {
            const caught = try_catch.caughtOrError(arena, err);
            log.debug(.cdp, "script on new doc", .{ .caught = caught });
        };
    }

    // The DOM.documentUpdated event must be send after the frameNavigated one.
    // chromedp client expects to receive the events is this order.
    // see https://github.com/chromedp/chromedp/issues/1558
    try cdp.sendEvent("DOM.documentUpdated", null, .{ .session_id = session_id });
}

// The inspector assigns the context its id and announces it to the sessions
// with Runtime enabled, now or when one enables it later.
fn registerDefaultContext(arena: Allocator, target: *CDP.Target, frame: *Frame, frame_id: []const u8, loader_id: []const u8, is_root_frame: bool) !void {
    const aux_data = try arena.print("{{\"isDefault\":true,\"type\":\"default\",\"frameId\":\"{s}\",\"loaderId\":\"{s}\"}}", .{ frame_id, loader_id });

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    try target.bc.inspector().contextCreated(
        target.group_id,
        &ls.local,
        "",
        frame.origin orelse "",
        aux_data,
        is_root_frame,
    );
}

pub fn frameNavigatedWithinDocument(target: *CDP.Target, event: *const Notification.FrameNavigatedWithinDocument) !void {
    if (target.session_id == null) {
        return target_domain.sendTargetInfoChanged(target, event.frame_id);
    }
    const frame_id = &id.toFrameId(event.frame_id);

    // Same-document navigation (pushState / replaceState / fragment). The
    // document and its execution context are unchanged, so — unlike
    // frameNavigated — we deliberately do NOT send Runtime.executionContextsCleared
    // or DOM.documentUpdated; doing so would invalidate the client's live
    // execution context ids and break Puppeteer's frame.evaluate().
    try sendPageEvent(target, "Page.navigatedWithinDocument", .{
        .frameId = frame_id,
        .url = event.url,
        .navigationType = @tagName(event.navigation_type),
    });
    try target_domain.sendTargetInfoChanged(target, event.frame_id);
}

pub fn frameDOMContentLoaded(target: *CDP.Target, event: *const Notification.FrameDOMContentLoaded) !void {
    const session_id = target.session_id orelse return;
    const timestamp = lp.datetime.fractionalSeconds(event.timestamp_us);
    var cdp = target.cdp;

    // These events carry no frameId and belong to the target's main frame
    // only, matching Chrome; child frames report via Page.lifecycleEvent.
    if (target.frame_id == event.frame_id) {
        try sendPageEvent(target, "Page.domContentEventFired", .{ .timestamp = timestamp });
    }

    if (target.page_life_cycle_events) {
        const frame_id = &id.toFrameId(event.frame_id);
        const loader_id = &id.toLoaderId(event.loader_id);
        try cdp.sendEvent("Page.lifecycleEvent", LifecycleEvent{
            .timestamp = timestamp,
            .name = "DOMContentLoaded",
            .frameId = frame_id,
            .loaderId = loader_id,
        }, .{ .session_id = session_id });
    }
}

pub fn frameLoaded(target: *CDP.Target, event: *const Notification.FrameLoaded) !void {
    const session_id = target.session_id orelse return;
    const timestamp = lp.datetime.fractionalSeconds(event.timestamp_us);
    var cdp = target.cdp;

    const frame_id = &id.toFrameId(event.frame_id);

    if (target.frame_id == event.frame_id) {
        try sendPageEvent(target, "Page.loadEventFired", .{ .timestamp = timestamp });
        // The title is usually known by now, not at navigation.
        try target_domain.sendTargetInfoChanged(target, event.frame_id);
    }

    if (target.page_life_cycle_events) {
        const loader_id = &id.toLoaderId(event.loader_id);
        try cdp.sendEvent("Page.lifecycleEvent", LifecycleEvent{
            .timestamp = timestamp,
            .name = "load",
            .frameId = frame_id,
            .loaderId = loader_id,
        }, .{ .session_id = session_id });
    }

    return sendPageEvent(target, "Page.frameStoppedLoading", .{
        .frameId = frame_id,
    });
}

pub fn frameNetworkIdle(target: *CDP.Target, event: *const Notification.FrameNetworkIdle) !void {
    return sendPageLifecycle(target, "networkIdle", lp.datetime.fractionalSeconds(event.timestamp_us), &id.toFrameId(event.frame_id), &id.toLoaderId(event.loader_id));
}

pub fn frameNetworkAlmostIdle(target: *CDP.Target, event: *const Notification.FrameNetworkAlmostIdle) !void {
    return sendPageLifecycle(target, "networkAlmostIdle", lp.datetime.fractionalSeconds(event.timestamp_us), &id.toFrameId(event.frame_id), &id.toLoaderId(event.loader_id));
}

// Puppeteer and Playwright ignore names they don't know, so it is harmless to
// them and useful through a raw CDP session.
pub fn frameSettled(target: *CDP.Target, event: *const Notification.FrameSettled) !void {
    return sendPageLifecycle(target, "settled", lp.datetime.fractionalSeconds(event.timestamp_us), &id.toFrameId(event.frame_id), &id.toLoaderId(event.loader_id));
}

fn sendPageLifecycle(target: *CDP.Target, name: []const u8, timestamp: f64, frame_id: []const u8, loader_id: []const u8) !void {
    // detachTarget could be called, in which case, we still have a frame doing
    // things, but no session.
    const session_id = target.session_id orelse return;

    return target.cdp.sendEvent("Page.lifecycleEvent", LifecycleEvent{
        .name = name,
        .frameId = frame_id,
        .loaderId = loader_id,
        .timestamp = timestamp,
    }, .{ .session_id = session_id });
}

// https://chromedevtools.github.io/devtools-protocol/tot/Page/#method-handleJavaScriptDialog
fn handleJavaScriptDialog(cmd: *CDP.Command) !void {
    // Dialogs auto-dismiss in headless mode. By the time the CDP client
    // sends this command, the dialog has already returned and there is
    // no pending dialog to accept or dismiss.
    //
    // Lightpanda-aware clients that want to control confirm/prompt return
    // values can pre-arm a response via LP.handleJavaScriptDialog instead
    // (see src/cdp/domains/lp.zig).
    _ = try cmd.params(struct {
        accept: bool,
        promptText: ?[]const u8 = null,
    });
    return cmd.sendError(-32000, "No dialog is showing", .{});
}

// https://chromedevtools.github.io/devtools-protocol/tot/Page/#event-javascriptDialogOpening
pub fn javascriptDialogOpening(target: *CDP.Target, event: *const Notification.JavascriptDialogOpening) !void {
    // Pop any response pre-armed via LP.handleJavaScriptDialog onto the
    // dispatch's output param so the calling alert/confirm/prompt returns
    // the CDP client's choice. Cleared unconditionally — a stash applies
    // to exactly one dialog.
    if (target.pending_dialog_response) |pending| {
        event.response.* = pending;
        target.pending_dialog_response = null;
    }

    if (target.session_id == null) {
        return;
    }

    try sendPageEvent(target, "Page.javascriptDialogOpening", .{
        .url = event.url,
        .frameId = &id.toFrameId(event.frame_id),
        .message = event.message,
        .type = event.dialog_type,
        .hasBrowserHandler = false,
        .defaultPrompt = event.default_prompt,
    });
}

// https://chromedevtools.github.io/devtools-protocol/tot/Page/#method-setInterceptFileChooserDialog
// With `cancel`, Chrome also cancels the chooser; there's none to cancel here.
fn setInterceptFileChooserDialog(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        enabled: bool,
        cancel: bool = false,
    })) orelse return error.InvalidParams;
    // Before a page exists there's nothing to intercept yet: accepted, as
    // Chrome does.
    if (cmd.target()) |target| {
        target.intercept_file_chooser = params.enabled;
    } else |_| {}
    return cmd.sendResult(null, .{});
}

// https://chromedevtools.github.io/devtools-protocol/tot/Page/#event-fileChooserOpened
pub fn fileChooserOpening(target: *CDP.Target, event: *const Notification.FileChooserOpening) !void {
    if (target.intercept_file_chooser == false) {
        return;
    }
    const node = try target.node_registry.register(event.input);
    try sendPageEvent(target, "Page.fileChooserOpened", .{
        .frameId = &id.toFrameId(event.frame_id),
        .mode = if (event.multiple) "selectMultiple" else "selectSingle",
        .backendNodeId = node.id,
    });
}

// https://chromedevtools.github.io/devtools-protocol/tot/Page/#event-javascriptDialogClosed
// Sent right after Page.javascriptDialogOpening: our dialogs don't wait for
// Page.handleJavaScriptDialog, so the dialog is already closed.
pub fn javascriptDialogClosed(target: *CDP.Target, event: *const Notification.JavascriptDialogClosed) !void {
    if (target.session_id == null) {
        return;
    }

    try sendPageEvent(target, "Page.javascriptDialogClosed", .{
        .frameId = &id.toFrameId(event.frame_id),
        .result = event.result,
        .userInput = event.user_input orelse "",
    });
}

// Sends a page event to the primary session and to any guest that has called
// Page.enable.
fn sendPageEvent(target: *CDP.Target, method: []const u8, params: anytype) !void {
    const cdp = target.cdp;
    const primary = target.session_id;
    if (primary) |session_id| {
        try cdp.sendEvent(method, params, .{ .session_id = session_id });
    }
    const sessions = target.bc.attached_sessions.values();
    if (sessions.len <= 1) {
        return;
    }
    for (sessions) |attached| {
        if (attached.target != target or attached.page_enabled == false) {
            continue;
        }
        if (primary) |session_id| {
            // target.session_id is the primary's own id slice
            if (session_id.ptr == attached.id.ptr) {
                continue;
            }
        }

        cdp.sendEvent(method, params, .{ .session_id = attached.id }) catch |err| {
            log.debug(.cdp, "page event", .{ .err = err, .method = method, .session_id = attached.id });
        };
    }
}

const FrameWriter = struct {
    frame: *const Frame,
    target: *const CDP.Target,

    pub fn jsonStringify(self: *const FrameWriter, w: anytype) error{WriteFailed}!void {
        try w.beginObject();
        try write(self.target, self.frame, w);
        try w.endObject();
    }

    fn write(target: *const CDP.Target, frame: *const Frame, w: anytype) error{WriteFailed}!void {
        try w.objectField("id");
        try w.write(&id.toFrameId(frame._frame_id));

        if (frame.parent) |parent| {
            try w.objectField("parentId");
            try w.write(&id.toFrameId(parent._frame_id));
        }

        try w.objectField("loaderId");
        try w.write(&id.toLoaderId(frame._loader_id));

        try w.objectField("url");
        try w.write(frame.url);

        try w.objectField("domainAndRegistry");
        try w.write("");

        try w.objectField("securityOrigin");
        try w.write(frame.origin orelse target.security_origin);

        try w.objectField("mimeType");
        try w.write("text/html");

        try w.objectField("adFrameStatus");
        try w.write(.{ .adFrameType = "none" });

        try w.objectField("secureContextType");
        try w.write(target.secure_context_type);

        try w.objectField("crossOriginIsolatedContextType");
        try w.write("NotIsolated");

        try w.objectField("gatedAPIFeatures");
        try w.beginArray();
        try w.endArray();
    }
};

const FrameTreeWriter = struct {
    target: *const CDP.Target,
    frame: *const Frame,

    pub fn jsonStringify(self: *const FrameTreeWriter, w: anytype) error{WriteFailed}!void {
        try write(self.target, self.frame, w);
    }

    fn write(target: *const CDP.Target, frame: *const Frame, w: anytype) error{WriteFailed}!void {
        try w.beginObject();

        try w.objectField("frame");
        try w.beginObject();
        try FrameWriter.write(target, frame, w);
        try w.endObject();

        const child_frames = frame.child_frames.items;
        if (child_frames.len > 0) {
            try w.objectField("childFrames");
            try w.beginArray();
            for (child_frames) |child| {
                try write(target, child, w);
            }
            try w.endArray();
        }

        try w.endObject();
    }
};

const LifecycleEvent = struct {
    frameId: []const u8,
    loaderId: ?[]const u8,
    name: []const u8,
    timestamp: f64,
};

const Viewport = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    scale: f64,
};

fn captureScreenshot(cmd: *CDP.Command) !void {
    const Params = struct {
        format: ?[]const u8 = "png",
        quality: ?u8 = null,
        clip: ?Viewport = null,
        fromSurface: ?bool = false,
        captureBeyondViewport: ?bool = false,
        optimizeForSpeed: ?bool = false,
    };
    const params = try cmd.params(Params) orelse Params{};

    const format = params.format orelse "png";
    if (!std.mem.eql(u8, format, "png")) {
        log.debug(.not_implemented, "Page.captureScreenshot params", .{ .format = format });
        return cmd.sendError(-32000, "unsupported screenshot format.", .{});
    }
    if (params.quality != null) {
        log.debug(.not_implemented, "Page.captureScreenshot params", .{ .quality = params.quality });
    }

    const target = try cmd.target();
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;
    const viewport = cmd.cdp.browser.getViewport();

    var opts: lp.screenshot.Opts = .fromViewport(viewport, params.captureBeyondViewport orelse false, .layout);
    if (params.clip) |clip| {
        opts.clip = .{
            .x = @floatCast(clip.x),
            .y = @floatCast(clip.y),
            .width = @floatCast(clip.width),
            .height = @floatCast(clip.height),
        };
        opts.scale *= @floatCast(clip.scale);
    }

    // Prepared streams itself as base64 straight into the outgoing message.
    const shot = try lp.screenshot.preparePng(cmd.arena, .{ .root = frame.window._document.asNode() }, opts, frame);
    return cmd.sendResult(.{ .data = shot }, .{});
}

fn printToPDF(cmd: *CDP.Command) !void {
    // Lengths in inches; Chrome's defaults.
    const Params = struct {
        landscape: bool = false,
        displayHeaderFooter: bool = false,
        printBackground: bool = false,
        scale: f32 = 1,
        paperWidth: f32 = 8.5,
        paperHeight: f32 = 11,
        marginTop: f32 = 0.4,
        marginBottom: f32 = 0.4,
        marginLeft: f32 = 0.4,
        marginRight: f32 = 0.4,
        pageRanges: []const u8 = "",
        transferMode: enum { ReturnAsBase64, ReturnAsStream } = .ReturnAsBase64,
    };
    const params = try cmd.params(Params) orelse Params{};
    if (params.displayHeaderFooter) {
        log.debug(.not_implemented, "Page.printToPDF params", .{ .displayHeaderFooter = true });
    }

    const target = try cmd.target();
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;

    const paper_w = if (params.landscape) params.paperHeight else params.paperWidth;
    const paper_h = if (params.landscape) params.paperWidth else params.paperHeight;
    const opts: lp.pdf.Opts = .{
        .paper_width = paper_w * 96,
        .paper_height = paper_h * 96,
        .margin_top = params.marginTop * 96,
        .margin_right = params.marginRight * 96,
        .margin_bottom = params.marginBottom * 96,
        .margin_left = params.marginLeft * 96,
        .scale = params.scale,
        .print_background = params.printBackground,
        .page_ranges = lp.pdf.parsePageRanges(cmd.arena, params.pageRanges) catch |err| switch (err) {
            error.InvalidPageRangeSyntax => return cmd.sendError(-32000, "Invalid page range syntax", .{}),
            error.InvalidPageRange => return cmd.sendError(-32000, "Invalid page range", .{}),
            error.OutOfMemory => return error.OutOfMemory,
        },
    };
    const prepared = lp.pdf.prepare(cmd.arena, .{ .root = frame.window._document.asNode() }, opts, frame) catch |err| switch (err) {
        error.InvalidPdfOptions => return cmd.sendError(-32602, "invalid print parameters", .{}),
        error.PageRangeExceedsPageCount => return cmd.sendError(-32000, "Page range exceeds page count", .{}),
        else => return err,
    };

    if (params.transferMode == .ReturnAsBase64) {
        return cmd.sendResult(.{ .data = prepared }, .{});
    }

    // Read via IO.read
    var aw: std.Io.Writer.Allocating = .init(cmd.cdp.allocator);
    errdefer aw.deinit();
    try prepared.write(&aw.writer);
    const handle = try cmd.cdp.streams.add(try aw.toOwnedSlice());
    return cmd.sendResult(.{
        .data = "",
        .stream = try cmd.arena.print("{d}", .{handle}),
    }, .{});
}

fn getLayoutMetrics(cmd: *CDP.Command) !void {
    // The viewport override lives on the Browser, so read it there directly:
    // it stays correct even when no page is currently loaded.
    const viewport = cmd.cdp.browser.getViewport();
    const width = viewport.width;
    const height = viewport.height;

    const frame: ?*Frame = blk: {
        const target = cmd.target() catch break :blk null;
        break :blk target.mainFrame();
    };

    // Full-page height as the screenshot lays it out, so a fullPage
    // screenshot (getLayoutMetrics → captureScreenshot) is consistent.
    const content_height: u32 = blk: {
        const f = frame orelse break :blk height;
        const h = lp.screenshot.contentHeight(cmd.arena, f.window._document.asNode(), width, .layout, f) catch break :blk height;
        break :blk @max(height, h);
    };

    // Where the viewport sits in the document. Drivers add it to a node's
    // viewport quads to get the document point DOM.getNodeForLocation takes.
    const page_x: u32 = if (frame) |f| f.window.getScrollX() else 0;
    const page_y: u32 = if (frame) |f| f.window.getScrollY() else 0;

    return cmd.sendResult(.{
        .layoutViewport = .{
            .pageX = page_x,
            .pageY = page_y,
            .clientWidth = width,
            .clientHeight = height,
        },
        .visualViewport = .{
            .offsetX = 0,
            .offsetY = 0,
            .pageX = page_x,
            .pageY = page_y,
            .clientWidth = width,
            .clientHeight = height,
            .scale = 1,
            .zoom = 1,
        },
        .contentSize = .{
            .x = 0,
            .y = 0,
            .width = width,
            .height = content_height,
        },
        .cssLayoutViewport = .{
            .pageX = page_x,
            .pageY = page_y,
            .clientWidth = width,
            .clientHeight = height,
        },
        .cssVisualViewport = .{
            .offsetX = 0,
            .offsetY = 0,
            .pageX = page_x,
            .pageY = page_y,
            .clientWidth = width,
            .clientHeight = height,
            .scale = 1,
            .zoom = 1,
        },
        .cssContentSize = .{
            .x = 0,
            .y = 0,
            .width = width,
            .height = content_height,
        },
    }, .{});
}

const testing = @import("../testing.zig");
const Event = @import("../../../browser/webapi/Event.zig");

test "cdp.page: fileChooserOpened for the file inputs the user clicks" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-F", .url = "cdp/file_chooser.html", .target_id = "FID-000000000X".* });
    const target = try testing.firstTarget(bc);
    const frame = target.mainFrame().?;

    const click = struct {
        fn at(c: anytype, msg_id: usize, y: f64) !void {
            try c.processMessage(.{ .id = msg_id, .method = "Input.dispatchMouseEvent", .params = .{ .type = "mousePressed", .x = 100, .y = y, .button = "left", .clickCount = 1 } });
            try c.processMessage(.{ .id = msg_id + 1, .method = "Input.dispatchMouseEvent", .params = .{ .type = "mouseReleased", .x = 100, .y = y, .button = "left", .clickCount = 1 } });
        }
    }.at;
    const backendNodeId = struct {
        fn of(t: *CDP.Target, f: *Frame, el_id: []const u8) !u32 {
            const el = f.window._document.getElementById(el_id) orelse return error.NotFound;
            return (try t.node_registry.register(el.asNode())).id;
        }
    }.of;

    // Without interception, a click sends nothing.
    try click(&ctx, 1, 15);

    try ctx.processMessage(.{ .id = 3, .method = "Page.setInterceptFileChooserDialog", .params = .{ .enabled = true } });
    try ctx.expectSentResult(null, .{ .id = 3 });

    // A script's click() isn't the user's: nothing.
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.compileAndRun("document.getElementById('one').click()", null);
    }
    // Nor are its listeners for the page's own trusted events, or for the
    // pointer moving: nothing.
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.compileAndRun(
            \\window.picked = [];
            \\for (const type of ['DOMContentLoaded', 'mousemove']) {
            \\  document.addEventListener(type, () => {
            \\    picked.push(type);
            \\    document.getElementById('one').click();
            \\  }, { once: true });
            \\}
        , null);
        const event = try Event.initTrusted(.wrap("DOMContentLoaded"), .{ .bubbles = true }, frame.page);
        try frame._event_manager.dispatch(frame.document.asEventTarget(), event);
        try ctx.processMessage(.{ .id = 17, .method = "Input.dispatchMouseEvent", .params = .{ .type = "mouseMoved", .x = 100, .y = 300 } });
        try testing.expectEqual("DOMContentLoaded,mousemove", try (try ls.local.compileAndRun("picked.join()", null)).toStringSlice());
    }
    // A disabled input: nothing.
    try click(&ctx, 4, 215);

    try click(&ctx, 6, 15);
    try ctx.expectSentEvent("Page.fileChooserOpened", .{ .frameId = &id.toFrameId(frame._frame_id), .mode = "selectSingle", .backendNodeId = try backendNodeId(target, frame, "one") }, .{ .session_id = "SID-X" });
    try click(&ctx, 8, 65);
    try ctx.expectSentEvent("Page.fileChooserOpened", .{ .mode = "selectMultiple", .backendNodeId = try backendNodeId(target, frame, "many") }, .{ .session_id = "SID-X" });
    // Its label, and a button whose listener clicks a hidden input
    try click(&ctx, 10, 115);
    try ctx.expectSentEvent("Page.fileChooserOpened", .{ .mode = "selectSingle", .backendNodeId = try backendNodeId(target, frame, "hidden") }, .{ .session_id = "SID-X" });
    try click(&ctx, 12, 165);
    try ctx.expectSentEvent("Page.fileChooserOpened", .{ .mode = "selectSingle", .backendNodeId = try backendNodeId(target, frame, "hidden2") }, .{ .session_id = "SID-X" });

    var opened: usize = 0;
    for (ctx.received.items) |msg| {
        const method = msg.object.get("method") orelse continue;
        if (std.mem.eql(u8, method.string, "Page.fileChooserOpened")) opened += 1;
    }
    try testing.expectEqual(4, opened);

    // Interception off again: nothing.
    try ctx.processMessage(.{ .id = 14, .method = "Page.setInterceptFileChooserDialog", .params = .{ .enabled = false } });
    try ctx.expectSentResult(null, .{ .id = 14 });
    try click(&ctx, 15, 15);
    try ctx.expectSentResult(null, .{ .id = 16 });
    opened = 0;
    for (ctx.received.items) |msg| {
        const method = msg.object.get("method") orelse continue;
        if (std.mem.eql(u8, method.string, "Page.fileChooserOpened")) opened += 1;
    }
    try testing.expectEqual(4, opened);
}

test "cdp.page: close detaches the target like Target.closeTarget" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.processMessage(.{ .id = 2, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const target = try testing.firstTarget(bc);
    const target_id = target.target_id.?;
    const session_id = try testing.arena_allocator.dupe(u8, target.session_id.?);

    try ctx.processMessage(.{ .id = 3, .method = "Page.close", .sessionId = session_id });
    try ctx.expectSentResult(null, .{ .id = 3, .session_id = session_id });
    try ctx.expectSentEvent("Inspector.detached", .{ .reason = "Render process gone." }, .{ .session_id = session_id });
    try ctx.expectSentEvent("Target.detachedFromTarget", .{
        .targetId = target_id,
        .sessionId = session_id,
        .reason = "Render process gone.",
    }, .{});
    try ctx.expectSentEvent("Target.targetDestroyed", .{ .targetId = target_id }, .{});
    try testing.expectEqual(0, bc.targets.items.len);
    try testing.expectEqual(0, bc.attached_sessions.count());
}
test "cdp.frame: setup no-ops" {
    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.loadBrowserContext(.{ .id = "BID-NOOP" });

    try ctx.processMessage(.{ .id = 1, .method = "Page.setBypassCSP", .params = .{ .enabled = true } });
    try ctx.expectSentResult(null, .{ .id = 1 });

    try ctx.processMessage(.{ .id = 2, .method = "Page.bringToFront" });
    try ctx.expectSentResult(null, .{ .id = 2 });

    try ctx.processMessage(.{ .id = 3, .method = "Page.setInterceptFileChooserDialog", .params = .{ .enabled = true } });
    try ctx.expectSentResult(null, .{ .id = 3 });
}

test "cdp.frame: getFrameTree" {
    var ctx = try testing.context();
    defer ctx.deinit();

    {
        // no browser context - should return TID-STARTUP
        try ctx.processMessage(.{ .id = 1, .method = "Page.getFrameTree", .sessionId = "STARTUP" });
        try ctx.expectSentResult(.{
            .frameTree = .{
                .frame = .{
                    .id = "TID-STARTUP",
                    .loaderId = "LID-STARTUP",
                    .url = "about:blank",
                    .secureContextType = "Secure",
                },
            },
        }, .{ .id = 1, .session_id = "STARTUP" });
    }

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9", .url = "hi.html", .target_id = "FID-000000000X".* });
    const target = try testing.firstTarget(bc);
    const root = target.mainFrame() orelse unreachable;
    const root_id = id.toFrameId(root._frame_id);
    {
        try ctx.processMessage(.{ .id = 11, .method = "Page.getFrameTree" });
        try ctx.expectSentResult(.{
            .frameTree = .{
                .frame = .{
                    .id = &root_id,
                    .loaderId = "LID-0000000001",
                    .url = "http://127.0.0.1:9582/src/browser/tests/hi.html",
                    .domainAndRegistry = "",
                    .securityOrigin = root.origin orelse target.security_origin,
                    .mimeType = "text/html",
                    .adFrameStatus = .{
                        .adFrameType = "none",
                    },
                    .secureContextType = target.secure_context_type,
                    .crossOriginIsolatedContextType = "NotIsolated",
                    .gatedAPIFeatures = [_][]const u8{},
                },
            },
        }, .{ .id = 11 });
    }

    {
        // STARTUP session is handled when a broweser context and a target id exists.
        try ctx.processMessage(.{ .id = 12, .method = "Page.getFrameTree", .session_id = "STARTUP" });
        try ctx.expectSentResult(.{
            .frameTree = .{
                .frame = .{
                    .id = &root_id,
                    .loaderId = "LID-0000000001",
                    .url = "http://127.0.0.1:9582/src/browser/tests/hi.html",
                    .domainAndRegistry = "",
                    .securityOrigin = root.origin orelse target.security_origin,
                    .mimeType = "text/html",
                    .adFrameStatus = .{
                        .adFrameType = "none",
                    },
                    .secureContextType = target.secure_context_type,
                    .crossOriginIsolatedContextType = "NotIsolated",
                    .gatedAPIFeatures = [_][]const u8{},
                },
            },
        }, .{ .id = 12 });
    }
}

test "cdp.frame: createIsolatedWorld is idempotent per name" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9", .url = "hi.html", .target_id = "FID-000000000X".* });
    const target = try testing.firstTarget(bc);
    const root = target.mainFrame() orelse unreachable;
    const root_id = id.toFrameId(root._frame_id);

    try ctx.processMessage(.{ .id = 20, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &root_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    try testing.expectEqual(1, target.isolated_worlds.items.len);
    const world_context = target.isolated_worlds.items[0].contextFor(root).?;

    try ctx.processMessage(.{ .id = 21, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &root_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    try testing.expectEqual(1, target.isolated_worlds.items.len);
    try testing.expectEqual(world_context, target.isolated_worlds.items[0].contextFor(root).?);

    try ctx.processMessage(.{ .id = 22, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &root_id,
        .worldName = "other",
        .grantUniveralAccess = true,
    } });
    try testing.expectEqual(2, target.isolated_worlds.items.len);

    try ctx.processMessage(.{ .id = 23, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = "FID-4000000000",
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    try ctx.expectSentError(-32000, "Frame with the given id does not belong to the target.", .{ .id = 23 });
}

// #3347: a world requested for a child frame must evaluate against that
// frame's document, survive the root world, and follow the child across its
// re-navigation.
test "cdp.frame: createIsolatedWorld targets the requested frame" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-IW", .url = "cdp/isolated_world.html", .target_id = "FID-000000000X".* });
    const root = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    try testing.expectEqual(1, root.child_frames.items.len);
    const child = root.child_frames.items[0];
    const root_id = id.toFrameId(root._frame_id);
    const child_id = id.toFrameId(child._frame_id);

    try ctx.processMessage(.{ .id = 30, .method = "Runtime.enable", .sessionId = "SID-X" });

    try ctx.processMessage(.{ .id = 31, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &root_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    const root_ctx = try isolatedWorldContextId(bc, root);
    try ctx.expectSentResult(.{ .executionContextId = root_ctx }, .{ .id = 31 });

    try ctx.processMessage(.{ .id = 32, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &child_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    const child_ctx = try isolatedWorldContextId(bc, child);
    try testing.expect(child_ctx != root_ctx);
    try ctx.expectSentResult(.{ .executionContextId = child_ctx }, .{ .id = 32 });
    try ctx.expectSentEvent("Runtime.executionContextCreated", .{ .context = .{
        .id = child_ctx,
        .name = "utility",
        .auxData = .{ .isDefault = false, .type = "isolated", .frameId = &child_id },
    } }, .{ .session_id = "SID-X" });

    try ctx.processMessage(.{ .id = 33, .method = "Runtime.evaluate", .sessionId = "SID-X", .params = .{
        .expression = "document.title",
        .contextId = child_ctx,
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "Jobs page one" } }, .{ .id = 33 });

    // Navigate only the child. Its Frame is re-initialized in place: same
    // frame id, new document, and a new world context announced for it.
    try ctx.processMessage(.{ .id = 34, .method = "Runtime.evaluate", .sessionId = "SID-X", .params = .{
        .expression = "document.querySelector('iframe').src = 'isolated_world_two.html'",
    } });
    try testing.waitForPage(bc);
    try testing.expectEqual(child, root.child_frames.items[0]);
    try testing.expect(std.mem.endsWith(u8, child.url, "/cdp/isolated_world_two.html"));

    try ctx.expectSentEvent("Runtime.executionContextDestroyed", .{ .executionContextId = child_ctx }, .{ .session_id = "SID-X" });
    const child_ctx2 = try isolatedWorldContextId(bc, child);
    try testing.expect(child_ctx2 != child_ctx);
    try ctx.expectSentEvent("Runtime.executionContextCreated", .{ .context = .{
        .id = child_ctx2,
        .name = "utility",
        .auxData = .{ .isDefault = false, .type = "isolated", .frameId = &child_id },
    } }, .{ .session_id = "SID-X" });

    // A driver that re-requests the world gets the announced context.
    try ctx.processMessage(.{ .id = 35, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &child_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    try ctx.expectSentResult(.{ .executionContextId = child_ctx2 }, .{ .id = 35 });

    try ctx.processMessage(.{ .id = 36, .method = "Runtime.evaluate", .sessionId = "SID-X", .params = .{
        .expression = "document.title",
        .contextId = child_ctx2,
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "Jobs page two" } }, .{ .id = 36 });

    // The root world was untouched by the child navigation.
    try ctx.processMessage(.{ .id = 37, .method = "Runtime.evaluate", .sessionId = "SID-X", .params = .{
        .expression = "document.title",
        .contextId = root_ctx,
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "Parent jobs" } }, .{ .id = 37 });
}

// The child frame has no context in the world, so its Window isn't a context's
// global there: it's an object made from Window's template. It must have
// Window's members all the same.
test "cdp.frame: isolated world reads the window of a child frame outside the world" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-IW", .url = "cdp/isolated_world.html", .target_id = "FID-000000000X".* });
    const root = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    try testing.expectEqual(1, root.child_frames.items.len);

    try ctx.processMessage(.{ .id = 30, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &id.toFrameId(root._frame_id),
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    const root_ctx = try isolatedWorldContextId(bc, root);

    // Attributes, [LegacyUnforgeable] ones, operations, a fast accessor
    // and a member inherited from EventTarget.
    try ctx.processMessage(.{ .id = 31, .method = "Runtime.evaluate", .sessionId = "SID-X", .params = .{
        .expression =
        \\(() => {
        \\  const w = document.querySelector('iframe').contentWindow;
        \\  return [w.document?.title, w.parent === window, w.top === window, typeof w.location,
        \\    typeof w.setTimeout, typeof w.getComputedStyle, w.closed, typeof w.addEventListener].join();
        \\})()
        ,
        .contextId = root_ctx,
    } });
    try ctx.expectSentResult(.{ .result = .{
        .type = "string",
        .value = "Jobs page one,true,true,object,function,function,false,function",
    } }, .{ .id = 31 });
}

// Same, from the child: here the parent has no context in the world.
test "cdp.frame: isolated world reads the window of a parent frame outside the world" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-IW", .url = "cdp/isolated_world.html", .target_id = "FID-000000000X".* });
    const root = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    try testing.expectEqual(1, root.child_frames.items.len);
    const child = root.child_frames.items[0];

    try ctx.processMessage(.{ .id = 30, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &id.toFrameId(child._frame_id),
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    const child_ctx = try isolatedWorldContextId(bc, child);

    try ctx.processMessage(.{ .id = 31, .method = "Runtime.evaluate", .sessionId = "SID-X", .params = .{
        .expression =
        \\[parent === top, parent.document?.title, parent.window === parent, typeof top.location,
        \\  typeof parent.setTimeout, typeof parent.getComputedStyle, parent.closed, typeof parent.addEventListener].join()
        ,
        .contextId = child_ctx,
    } });
    try ctx.expectSentResult(.{ .result = .{
        .type = "string",
        .value = "true,Parent jobs,true,object,function,function,false,function",
    } }, .{ .id = 31 });
}

// A DOM change made from an isolated world queues the MutationObserver
// delivery while the world's context is the frame's current one. The
// main-world callbacks then call natives, and must not reset the frame's
// call_arena, which holds the delivery's snapshot of observers and records.
test "cdp.frame: isolated world mutation delivers main-world observers" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-IW", .url = "hi.html", .target_id = "FID-000000000X".* });
    const root = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    const root_id = id.toFrameId(root._frame_id);

    try ctx.processMessage(.{ .id = 1, .method = "Runtime.evaluate", .params = .{
        .expression =
        \\ window.calls = [];
        \\ for (const name of ['a', 'b', 'c']) {
        \\   new MutationObserver((records) => {
        \\     for (let i = 0; i < 50; i++) {
        \\       document.getElementById(name.repeat(64) + i);
        \\     }
        \\     calls.push(name + records.length);
        \\   }).observe(document.body, {attributes: true});
        \\ }
        ,
    } });

    try ctx.processMessage(.{ .id = 2, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &root_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    const world_ctx = try isolatedWorldContextId(bc, root);

    try ctx.processMessage(.{ .id = 3, .method = "Runtime.evaluate", .params = .{
        .expression = "document.body.setAttribute('data-x', '1')",
        .contextId = world_ctx,
    } });

    try ctx.processMessage(.{ .id = 4, .method = "Runtime.evaluate", .params = .{
        .expression = "calls.join(',')",
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "a1,b1,c1" } }, .{ .id = 4 });
}

// A fragment navigation from the client commits without a JS call on the stack:
// the microtasks run after each dispose event, before the next entry's.
test "cdp.frame: fragment navigation disposes every forward entry" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-D", .url = "hi.html", .target_id = "FID-000000000X".* });
    const target = try testing.firstTarget(bc);

    try ctx.processMessage(.{ .id = 1, .method = "Runtime.evaluate", .params = .{
        .expression =
        \\ window.disposed = [];
        \\ for (const name of ['a', 'b', 'c']) {
        \\   history.pushState(null, '', '?' + name);
        \\   navigation.currentEntry.addEventListener('dispose', () => {
        \\     disposed.push(name);
        \\     Promise.resolve().then(() => {
        \\       for (let i = 0; i < 50; i++) {
        \\         document.getElementById(name.repeat(64) + i);
        \\       }
        \\     });
        \\   });
        \\ }
        \\ history.go(-3);
        ,
    } });
    var runner = target.session.runner(.{});
    try runner.waitForFrame(target.frame_id.?, 2000, .{ .until = .done });

    try ctx.processMessage(.{ .id = 2, .method = "Page.navigate", .params = .{
        .url = "http://127.0.0.1:9582/src/browser/tests/hi.html#there",
    } });
    try runner.waitForFrame(target.frame_id.?, 2000, .{ .until = .done });

    try ctx.processMessage(.{ .id = 3, .method = "Runtime.evaluate", .params = .{
        .expression = "disposed.join(',') + ' ' + location.hash",
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "a,b,c #there" } }, .{ .id = 3 });
}

// An event caused from an isolated world reaches main-world listeners with
// main-world wrappers: page expandos on the target are visible.
test "cdp.frame: isolated world event reaches main-world listeners with main-world wrappers" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-IW", .url = "hi.html", .target_id = "FID-000000000X".* });
    const root = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    const root_id = id.toFrameId(root._frame_id);

    try ctx.processMessage(.{ .id = 1, .method = "Runtime.evaluate", .params = .{
        .expression =
        \\ window.seen = [];
        \\ const el = document.body.appendChild(document.createElement('input'));
        \\ el.marker = 'main';
        \\ const record = (kind) => (e) => seen.push(`${kind} ${e.type} ${e.target === el} ${e.target.marker}`);
        \\ el.addEventListener('focus', record('listener'));
        \\ el.setAttribute('onfocus', "seen.push(`attribute ${event.type} ${event.target === el} ${event.target.marker}`)");
        \\ el.addEventListener('click', { handleEvent: record('object') });
        \\ el.onclick = record('handler');
        ,
    } });

    try ctx.processMessage(.{ .id = 2, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &root_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    const world_ctx = try isolatedWorldContextId(bc, root);

    try ctx.processMessage(.{ .id = 3, .method = "Runtime.evaluate", .params = .{
        .expression = "const i = document.querySelector('input'); i.focus(); i.click();",
        .contextId = world_ctx,
    } });

    try ctx.processMessage(.{ .id = 4, .method = "Runtime.evaluate", .params = .{
        .expression = "seen.join(',')",
    } });
    try ctx.expectSentResult(.{ .result = .{
        .type = "string",
        .value = "listener focus true main,attribute focus true main,object click true main,handler click true main",
    } }, .{ .id = 4 });
}

// `navigator.locks` belongs to the main world of its window, whichever world
// reads it first: the requests made on it, and their promises, are that
// realm's.
test "cdp.frame: navigator.locks read from an isolated world belongs to the main world" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-IW", .url = "hi.html", .target_id = "FID-000000000X".* });
    const root = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    const root_id = id.toFrameId(root._frame_id);

    try ctx.processMessage(.{ .id = 1, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &root_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    const world_ctx = try isolatedWorldContextId(bc, root);

    try ctx.processMessage(.{ .id = 2, .method = "Runtime.evaluate", .params = .{
        .expression = "String(navigator.locks)",
        .contextId = world_ctx,
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "[object LockManager]" } }, .{ .id = 2 });

    try ctx.processMessage(.{ .id = 3, .method = "Runtime.evaluate", .params = .{
        .expression = "String(navigator.locks.request('isolated_world', () => {}) instanceof Promise)",
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "true" } }, .{ .id = 3 });
}

// The worlds of a frame share its Window, but each has its own realm.
test "cdp.frame: fetch from an isolated world resolves with a Response of that world" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-IW", .url = "hi.html", .target_id = "FID-000000000X".* });
    const root = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    const root_id = id.toFrameId(root._frame_id);

    try ctx.processMessage(.{ .id = 1, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &root_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    const world_ctx = try isolatedWorldContextId(bc, root);

    try ctx.processMessage(.{ .id = 2, .method = "Runtime.evaluate", .params = .{
        .expression = "fetch('/echo_method').then((r) => String(r instanceof Response))",
        .contextId = world_ctx,
        .awaitPromise = true,
    } });
    const client = &bc.cdp.browser.http_client;
    for (0..100) |_| {
        if (client.activity().http == 0) break;
        _ = try client.tick(20);
    }
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "true" } }, .{ .id = 2 });
}

test "cdp.frame: string timer of an isolated world runs in that world" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-IW", .url = "hi.html", .target_id = "FID-000000000X".* });
    const root = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    const root_id = id.toFrameId(root._frame_id);

    try ctx.processMessage(.{ .id = 1, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &root_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    const world_ctx = try isolatedWorldContextId(bc, root);

    try ctx.processMessage(.{ .id = 2, .method = "Runtime.evaluate", .params = .{
        .expression = "globalThis.marker = 'world'; new Promise((r) => { globalThis.done = r; setTimeout('globalThis.done?.(marker)', 0); setTimeout(() => r('main'), 100); })",
        .contextId = world_ctx,
        .awaitPromise = true,
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "world" } }, .{ .id = 2 });
}

// A script inserted from an isolated world runs in the main world, as
// Playwright's setContent (document.write from its utility world) expects.
test "cdp.frame: script inserted from an isolated world runs in the main world" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-IW", .url = "hi.html", .target_id = "FID-000000000X".* });
    const root = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    const root_id = id.toFrameId(root._frame_id);

    try ctx.processMessage(.{ .id = 1, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &root_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    const world_ctx = try isolatedWorldContextId(bc, root);

    try ctx.processMessage(.{ .id = 2, .method = "Runtime.evaluate", .params = .{
        .expression =
        \\ window.worldOnly = 1;
        \\ const s = document.createElement('script');
        \\ s.textContent = "window.appended = 'main ' + typeof window.worldOnly";
        \\ document.body.appendChild(s);
        ,
        .contextId = world_ctx,
    } });
    try ctx.processMessage(.{ .id = 3, .method = "Runtime.evaluate", .params = .{
        .expression = "String(window.appended)",
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "main undefined" } }, .{ .id = 3 });

    try ctx.processMessage(.{ .id = 4, .method = "Runtime.evaluate", .params = .{
        .expression = "document.open(); document.write('<script>window.written = 1<\\/script>'); document.close();",
        .contextId = world_ctx,
    } });
    try ctx.processMessage(.{ .id = 5, .method = "Runtime.evaluate", .params = .{
        .expression = "String(window.written)",
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "1" } }, .{ .id = 5 });
}

// Chrome only puts a world in a frame on an explicit trigger. A world the
// client asked for on the root must not appear in a sibling frame just
// because that frame navigated afterwards.
test "cdp.frame: an unseeded frame gets no isolated world context" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-IWS", .url = "cdp/isolated_world.html", .target_id = "FID-000000000X".* });
    const target = try testing.firstTarget(bc);
    const root = target.mainFrame() orelse unreachable;
    const child = root.child_frames.items[0];
    const root_id = id.toFrameId(root._frame_id);

    try ctx.processMessage(.{ .id = 30, .method = "Runtime.enable", .sessionId = "SID-X" });
    try ctx.processMessage(.{ .id = 31, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &root_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });

    const world = target.findIsolatedWorld("utility") orelse unreachable;
    try testing.expect(world.contextFor(root) != null);

    // Navigating the child is what used to create a context for it.
    try ctx.processMessage(.{ .id = 32, .method = "Runtime.evaluate", .sessionId = "SID-X", .params = .{
        .expression = "document.querySelector('iframe').src = 'isolated_world_two.html'",
    } });
    try testing.waitForPage(bc);

    try testing.expect(world.isSeeded(root._frame_id));
    try testing.expect(world.isSeeded(child._frame_id) == false);
    try testing.expect(world.contextFor(child) == null);
}

// A worldName preload script is the one trigger that reaches frames the client
// never named, matching blink's InjectScripts. Puppeteer relies on it to give
// dynamically-added iframes a utility world.
test "cdp.frame: a worldName preload script seeds every frame" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-IWP", .url = "cdp/isolated_world.html", .target_id = "FID-000000000X".* });
    const target = try testing.firstTarget(bc);
    const root = target.mainFrame() orelse unreachable;
    const child = root.child_frames.items[0];

    try ctx.processMessage(.{ .id = 30, .method = "Runtime.enable", .sessionId = "SID-X" });
    try ctx.processMessage(.{ .id = 31, .method = "Page.addScriptToEvaluateOnNewDocument", .params = .{
        .source = "globalThis.__seeded = 'yes';",
        .worldName = "utility",
    } });

    // Registering the script registers the world, but seeds nothing yet.
    const world = target.findIsolatedWorld("utility") orelse unreachable;
    try testing.expect(world.contextFor(child) == null);

    try ctx.processMessage(.{ .id = 32, .method = "Runtime.evaluate", .sessionId = "SID-X", .params = .{
        .expression = "document.querySelector('iframe').src = 'isolated_world_two.html'",
    } });
    try testing.waitForPage(bc);

    // The child was never named in a Page.createIsolatedWorld, but the script
    // seeded it on navigation.
    try testing.expect(world.isSeeded(child._frame_id));
    const child_ctx = try isolatedWorldContextId(bc, child);
    try ctx.processMessage(.{ .id = 33, .method = "Runtime.evaluate", .sessionId = "SID-X", .params = .{
        .expression = "__seeded",
        .contextId = child_ctx,
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "yes" } }, .{ .id = 33 });

    // ...and ran there, not in the main world.
    try ctx.processMessage(.{ .id = 34, .method = "Runtime.evaluate", .sessionId = "SID-X", .params = .{
        .expression = "typeof globalThis.__seeded",
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "undefined" } }, .{ .id = 34 });
}

// The initial about:blank is reported as loaded, but stays pristine.
test "cdp.page: setLifecycleEventsEnabled reports the initial about:blank as loaded" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.processMessage(.{ .id = 2, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const target = try testing.firstTarget(bc);
    const session_id = target.session_id.?;

    try ctx.processMessage(.{ .id = 3, .method = "Page.setLifecycleEventsEnabled", .sessionId = session_id, .params = .{ .enabled = true } });
    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "DOMContentLoaded", .frameId = target.target_id.? }, .{ .session_id = session_id });
    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "load", .frameId = target.target_id.? }, .{ .session_id = session_id });
    try testing.expectEqual(.waiting, target.mainFrame().?._load_state);
}

test "cdp.page: lifecycle settled follows load once the page's tracked work is done" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.processMessage(.{ .id = 2, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const session_id = (try testing.firstTarget(bc)).session_id.?;
    try ctx.processMessage(.{ .id = 3, .method = "Page.setLifecycleEventsEnabled", .sessionId = session_id, .params = .{ .enabled = true } });

    // Its load handler fetches, yields, fetches again and renders #settled.
    try ctx.processMessage(.{ .id = 4, .method = "Page.navigate", .sessionId = session_id, .params = .{
        .url = "http://127.0.0.1:9582/src/browser/tests/runner/settled.html",
    } });
    try ctx.processMessage(.{ .id = 5, .method = "LP.waitUntil", .sessionId = session_id, .params = .{ .until = "settled", .timeout = 3000 } });
    try ctx.expectSentResult(null, .{ .id = 5, .session_id = session_id });

    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "settled", .frameId = (try testing.firstTarget(bc)).target_id.? }, .{ .session_id = session_id });
    try testing.expect(try lastLifecycleIndex(&ctx, "load") < try lastLifecycleIndex(&ctx, "settled"));
    try testing.expect((try testing.firstTarget(bc)).mainFrame().?.document.getElementById("settled") != null);

    // Once per document: re-enabling doesn't replay it.
    const before = try lifecycleCount(&ctx, "settled");
    try ctx.processMessage(.{ .id = 6, .method = "Page.setLifecycleEventsEnabled", .sessionId = session_id, .params = .{ .enabled = true } });
    try ctx.expectSentResult(null, .{ .id = 6, .session_id = session_id });
    try testing.expectEqual(before, try lifecycleCount(&ctx, "settled"));
}

fn lastLifecycleIndex(ctx: *testing.TestContext, name: []const u8) !usize {
    var found: ?usize = null;
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |m| : (i += 1) {
        const method = m.object.get("method") orelse continue;
        if (!std.mem.eql(u8, method.string, "Page.lifecycleEvent")) continue;
        if (std.mem.eql(u8, m.object.get("params").?.object.get("name").?.string, name)) found = i;
    }
    return found orelse error.MissingLifecycleEvent;
}

fn lifecycleCount(ctx: *testing.TestContext, name: []const u8) !usize {
    var count: usize = 0;
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |m| : (i += 1) {
        const method = m.object.get("method") orelse continue;
        if (!std.mem.eql(u8, method.string, "Page.lifecycleEvent")) continue;
        if (std.mem.eql(u8, m.object.get("params").?.object.get("name").?.string, name)) count += 1;
    }
    return count;
}

fn eventCount(ctx: *testing.TestContext, method_name: []const u8) !usize {
    var count: usize = 0;
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |m| : (i += 1) {
        const method = m.object.get("method") orelse continue;
        if (std.mem.eql(u8, method.string, method_name)) count += 1;
    }
    return count;
}

// https://github.com/lightpanda-io/browser/issues/5331
test "cdp.page: empty iframe does not fire domContentEventFired or loadEventFired" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.processMessage(.{ .id = 2, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    bc.session.load_resources.iframe = false;
    const target = try testing.firstTarget(bc);
    const session_id = target.session_id.?;
    try ctx.processMessage(.{ .id = 3, .method = "Page.setLifecycleEventsEnabled", .sessionId = session_id, .params = .{ .enabled = true } });

    testing.base.hold_loads.store(true, .release);
    defer testing.base.hold_loads.store(false, .release);

    try ctx.processMessage(.{ .id = 4, .method = "Page.navigate", .sessionId = session_id, .params = .{
        .url = "http://127.0.0.1:9582/src/browser/tests/cdp/empty_iframe_slow_script.html",
    } });

    // The empty iframe finishes synchronously during parsing while the held
    // async script keeps the main document in "interactive".
    var runner = bc.session.runner(.{});
    try runner.waitForFrame(target.frame_id.?, 2000, .{ .until = .domcontentloaded });

    const root = target.mainFrame() orelse unreachable;
    try testing.expectEqual(.interactive, root.document._ready_state);
    try testing.expectEqual(1, root.child_frames.items.len);
    const child = root.child_frames.items[0];
    const root_id = id.toFrameId(root._frame_id);
    const root_loader_id = id.toLoaderId(root._loader_id);
    const child_id = id.toFrameId(child._frame_id);
    const child_loader_id = id.toLoaderId(child._loader_id);

    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "DOMContentLoaded", .frameId = &child_id, .loaderId = &child_loader_id }, .{ .session_id = session_id });
    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "load", .frameId = &child_id, .loaderId = &child_loader_id }, .{ .session_id = session_id });
    try ctx.expectSentEvent("Page.frameStoppedLoading", .{ .frameId = &child_id }, .{ .session_id = session_id });

    // Main frame DOMContentLoaded has fired once; loadEventFired must NOT
    // have fired prematurely for the empty iframe.
    try testing.expectEqual(1, try eventCount(&ctx, "Page.domContentEventFired"));
    try testing.expectEqual(0, try eventCount(&ctx, "Page.loadEventFired"));

    // Release the held async script so the main frame completes and emits
    // loadEventFired exactly once.
    testing.base.hold_loads.store(false, .release);
    try testing.waitForPage(bc);
    try testing.expectEqual(.complete, root.document._ready_state);
    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "DOMContentLoaded", .frameId = &root_id, .loaderId = &root_loader_id }, .{ .session_id = session_id });
    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "load", .frameId = &root_id, .loaderId = &root_loader_id }, .{ .session_id = session_id });
    try ctx.expectSentEvent("Page.frameStoppedLoading", .{ .frameId = &root_id }, .{ .session_id = session_id });
    try testing.expectEqual(1, try eventCount(&ctx, "Page.domContentEventFired"));
    try testing.expectEqual(1, try eventCount(&ctx, "Page.loadEventFired"));

    // Dynamically inserted empty iframes (e.g. ad/consent scripts) must not
    // re-emit Page.domContentEventFired or Page.loadEventFired either.
    {
        var ls: js.Local.Scope = undefined;
        root.js.localScope(&ls);
        defer ls.deinit();
        try ls.local.eval("document.body.appendChild(document.createElement('iframe'))", null);
    }
    try testing.expectEqual(2, root.child_frames.items.len);
    const dyn_child = root.child_frames.items[1];
    const dyn_child_id = id.toFrameId(dyn_child._frame_id);
    const dyn_child_loader_id = id.toLoaderId(dyn_child._loader_id);
    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "DOMContentLoaded", .frameId = &dyn_child_id, .loaderId = &dyn_child_loader_id }, .{ .session_id = session_id });
    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "load", .frameId = &dyn_child_id, .loaderId = &dyn_child_loader_id }, .{ .session_id = session_id });
    try ctx.expectSentEvent("Page.frameStoppedLoading", .{ .frameId = &dyn_child_id }, .{ .session_id = session_id });
    try testing.expectEqual(1, try eventCount(&ctx, "Page.domContentEventFired"));
    try testing.expectEqual(1, try eventCount(&ctx, "Page.loadEventFired"));
}

test "cdp.page: src and nested iframes do not fire domContentEventFired or loadEventFired" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.processMessage(.{ .id = 2, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const target = try testing.firstTarget(bc);
    const session_id = target.session_id.?;
    try ctx.processMessage(.{ .id = 3, .method = "Page.setLifecycleEventsEnabled", .sessionId = session_id, .params = .{ .enabled = true } });

    try ctx.processMessage(.{ .id = 4, .method = "Page.navigate", .sessionId = session_id, .params = .{
        .url = "http://127.0.0.1:9582/src/browser/tests/cdp/isolated_world.html",
    } });
    try testing.waitForPage(bc);

    const root = target.mainFrame() orelse unreachable;
    try testing.expectEqual(1, root.child_frames.items.len);
    const child = root.child_frames.items[0];
    const root_id = id.toFrameId(root._frame_id);
    const root_loader_id = id.toLoaderId(root._loader_id);
    const child_id = id.toFrameId(child._frame_id);
    const child_loader_id = id.toLoaderId(child._loader_id);

    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "DOMContentLoaded", .frameId = &child_id, .loaderId = &child_loader_id }, .{ .session_id = session_id });
    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "load", .frameId = &child_id, .loaderId = &child_loader_id }, .{ .session_id = session_id });
    try ctx.expectSentEvent("Page.frameStoppedLoading", .{ .frameId = &child_id }, .{ .session_id = session_id });
    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "DOMContentLoaded", .frameId = &root_id, .loaderId = &root_loader_id }, .{ .session_id = session_id });
    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "load", .frameId = &root_id, .loaderId = &root_loader_id }, .{ .session_id = session_id });
    try ctx.expectSentEvent("Page.frameStoppedLoading", .{ .frameId = &root_id }, .{ .session_id = session_id });
    try testing.expectEqual(1, try eventCount(&ctx, "Page.domContentEventFired"));
    try testing.expectEqual(1, try eventCount(&ctx, "Page.loadEventFired"));

    // Nested (grandchild) iframe must not emit top-level page events either.
    {
        var ls: js.Local.Scope = undefined;
        child.js.localScope(&ls);
        defer ls.deinit();
        try ls.local.eval("document.body.appendChild(document.createElement('iframe'))", null);
    }
    try testing.expectEqual(1, child.child_frames.items.len);
    const grandchild = child.child_frames.items[0];
    const grandchild_id = id.toFrameId(grandchild._frame_id);
    const grandchild_loader_id = id.toLoaderId(grandchild._loader_id);
    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "DOMContentLoaded", .frameId = &grandchild_id, .loaderId = &grandchild_loader_id }, .{ .session_id = session_id });
    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "load", .frameId = &grandchild_id, .loaderId = &grandchild_loader_id }, .{ .session_id = session_id });
    try ctx.expectSentEvent("Page.frameStoppedLoading", .{ .frameId = &grandchild_id }, .{ .session_id = session_id });
    try testing.expectEqual(1, try eventCount(&ctx, "Page.domContentEventFired"));
    try testing.expectEqual(1, try eventCount(&ctx, "Page.loadEventFired"));
}

// puppeteer: the utility world is created on the bootstrap about:blank and
// must be announced again for the first document, which navigates the
// pristine Frame in place (no teardown, no frame_destroyed).
test "cdp.frame: isolated world survives the in-place first navigation" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 40, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.processMessage(.{ .id = 41, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const target = try testing.firstTarget(bc);
    const session_id = target.session_id.?;
    const root = target.mainFrame() orelse unreachable;
    const root_id = id.toFrameId(root._frame_id);

    try ctx.processMessage(.{ .id = 42, .method = "Runtime.enable", .sessionId = session_id });
    try ctx.processMessage(.{ .id = 43, .method = "Page.createIsolatedWorld", .sessionId = session_id, .params = .{
        .frameId = &root_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    const blank_ctx = try isolatedWorldContextId(bc, root);

    try ctx.processMessage(.{ .id = 44, .method = "Page.navigate", .sessionId = session_id, .params = .{
        .url = "http://127.0.0.1:9582/src/browser/tests/cdp/isolated_world_one.html",
    } });
    try testing.waitForPage(bc);
    try testing.expectEqual(root, target.mainFrame().?);

    const page_ctx = try isolatedWorldContextId(bc, root);
    try testing.expect(page_ctx != blank_ctx);
    try ctx.expectSentEvent("Runtime.executionContextCreated", .{ .context = .{
        .id = page_ctx,
        .name = "utility",
        .auxData = .{ .isDefault = false, .type = "isolated", .frameId = &root_id },
    } }, .{ .session_id = session_id });

    try ctx.processMessage(.{ .id = 45, .method = "Runtime.evaluate", .sessionId = session_id, .params = .{
        .expression = "document.title",
        .contextId = page_ctx,
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "Jobs page one" } }, .{ .id = 45 });
}

// #1550: the kept context was created on the bootstrap about:blank and still
// carried its opaque origin after the in-place navigation. A world context
// shares its frame's Origin (same V8 security token, one Page.origins entry).
test "cdp.frame: isolated world follows the in-place first navigation's origin" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 40, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.processMessage(.{ .id = 41, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const target = try testing.firstTarget(bc);
    const session_id = target.session_id.?;
    const root = target.mainFrame() orelse unreachable;
    const root_id = id.toFrameId(root._frame_id);

    try ctx.processMessage(.{ .id = 42, .method = "Runtime.enable", .sessionId = session_id });
    try ctx.processMessage(.{ .id = 43, .method = "Page.createIsolatedWorld", .sessionId = session_id, .params = .{
        .frameId = &root_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    const world = target.isolated_worlds.items[0];

    // The bootstrap about:blank has an opaque origin: one Origin per context.
    try testing.expectEqual(null, root.origin);
    try testing.expect(world.contextFor(root).?.origin != root.js.origin);

    try ctx.processMessage(.{ .id = 44, .method = "Page.navigate", .sessionId = session_id, .params = .{
        .url = "http://127.0.0.1:9582/src/browser/tests/cdp/isolated_world_one.html",
    } });
    try testing.waitForPage(bc);
    try testing.expectEqual(root, target.mainFrame().?);
    try testing.expectEqualSlices(u8, "http://127.0.0.1:9582", root.origin.?);

    // Kept context, now on the navigated origin with the main world.
    const world_context = world.contextFor(root) orelse return error.ContextNotFound;
    try testing.expectEqual(root.js.origin, world_context.origin);
    try testing.expectEqualSlices(u8, "http://127.0.0.1:9582", world_context.origin.key);
}

// A child's world is created while its load is in flight (drivers do it on
// Page.frameAttached). A cross-origin redirect then moves frame.origin before
// frame_navigated: the kept context must follow, as the root's does.
test "cdp.frame: isolated world follows a child's redirected origin" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-IW4", .url = "hi.html", .target_id = "FID-000000000X".* });
    try ctx.processMessage(.{ .id = 70, .method = "Runtime.enable", .sessionId = "SID-X" });
    try ctx.processMessage(.{ .id = 71, .method = "Page.navigate", .sessionId = "SID-X", .params = .{
        .url = "http://127.0.0.1:9582/src/browser/tests/cdp/isolated_world_redirect.html",
    } });

    // The parent is parsed while the child's redirected, server-delayed
    // response has yet to arrive: the child exists on its request origin.
    var runner = bc.session.runner(.{});
    const target = try testing.firstTarget(bc);
    try runner.waitForFrame(target.frame_id.?, 2000, .{ .until = .domcontentloaded });
    const root = target.mainFrame() orelse unreachable;
    try testing.expectEqual(1, root.child_frames.items.len);
    const child = root.child_frames.items[0];
    const child_id = id.toFrameId(child._frame_id);
    try testing.expectEqualSlices(u8, "http://127.0.0.1:9582", child.origin.?);

    try ctx.processMessage(.{ .id = 72, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &child_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    const child_ctx = try isolatedWorldContextId(bc, child);
    const world = target.isolated_worlds.items[0];
    try testing.expectEqualSlices(u8, "http://127.0.0.1:9582", world.contextFor(child).?.origin.key);

    try testing.waitForPage(bc);
    try testing.expectEqual(child, root.child_frames.items[0]);
    try testing.expectEqualSlices(u8, "http://localhost:9582", child.origin.?);

    // Same context (the child keeps its id), now on the navigated origin.
    try testing.expectEqual(child_ctx, try isolatedWorldContextId(bc, child));
    const world_context = world.contextFor(child) orelse return error.ContextNotFound;
    try testing.expectEqual(child.js.origin, world_context.origin);
    try testing.expectEqualSlices(u8, "http://localhost:9582", world_context.origin.key);

    try ctx.processMessage(.{ .id = 73, .method = "Runtime.evaluate", .sessionId = "SID-X", .params = .{
        .expression = "document.title",
        .contextId = child_ctx,
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "Jobs page one" } }, .{ .id = 73 });
}

// A committed root navigation tears the old Page down later, with the same
// frame id as the live page. That teardown must not take the live page's
// world context with it.
test "cdp.frame: isolated world survives the old page's deferred teardown" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-IW2", .url = "cdp/isolated_world_one.html", .target_id = "FID-000000000X".* });
    const target = try testing.firstTarget(bc);
    const old_root = target.mainFrame() orelse unreachable;
    const old_frame_id = old_root._frame_id;
    const root_id = id.toFrameId(old_frame_id);

    try ctx.processMessage(.{ .id = 50, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &root_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    try testing.expect(target.isolated_worlds.items[0].contextFor(old_root) != null);

    try ctx.processMessage(.{ .id = 51, .method = "Page.navigate", .sessionId = "SID-X", .params = .{
        .url = "http://127.0.0.1:9582/src/browser/tests/cdp/isolated_world_two.html",
    } });
    try testing.waitForPage(bc);
    bc.session.processDestroyQueues();

    // old_root is freed now; only its address is compared.
    const root = target.mainFrame() orelse unreachable;
    try testing.expect(root != old_root);
    try testing.expectEqual(old_frame_id, root._frame_id);
    try testing.expectEqual(1, target.isolated_worlds.items[0].contexts.items.len);

    const page_ctx = try isolatedWorldContextId(bc, root);
    try ctx.processMessage(.{ .id = 52, .method = "Runtime.evaluate", .sessionId = "SID-X", .params = .{
        .expression = "document.title",
        .contextId = page_ctx,
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "Jobs page two" } }, .{ .id = 52 });
}

test "cdp.frame: isolated world contexts share their frame's origin token" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-IW3", .url = "cdp/isolated_world.html", .target_id = "FID-000000000X".* });
    const root = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    const child = root.child_frames.items[0];
    const root_id = id.toFrameId(root._frame_id);
    const child_id = id.toFrameId(child._frame_id);

    try ctx.processMessage(.{ .id = 60, .method = "Runtime.enable", .sessionId = "SID-X" });
    try ctx.processMessage(.{ .id = 61, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &root_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });
    try ctx.processMessage(.{ .id = 62, .method = "Page.createIsolatedWorld", .params = .{
        .frameId = &child_id,
        .worldName = "utility",
        .grantUniveralAccess = true,
    } });

    // frames[0] is the child's window in this world; same origin as the root,
    // so V8 must let the root's context through.
    try ctx.processMessage(.{ .id = 63, .method = "Runtime.evaluate", .sessionId = "SID-X", .params = .{
        .expression = "frames[0].document.title",
        .contextId = try isolatedWorldContextId(bc, root),
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "Jobs page one" } }, .{ .id = 63 });
}

fn isolatedWorldContextId(bc: *CDP.BrowserContext, frame: *const Frame) !i32 {
    const js_context = (try testing.firstTarget(bc)).isolated_worlds.items[0].contextFor(frame) orelse return error.ContextNotFound;
    var ls: js.Local.Scope = undefined;
    js_context.localScope(&ls);
    defer ls.deinit();
    return bc.inspector().getContextId(&ls.local);
}

test "cdp.frame: child frame metadata" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-FRAME", .url = "cdp/empty_iframe.html", .target_id = "FID-000000000X".* });
    const root = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    try testing.expectEqual(1, root.child_frames.items.len);
    const child = root.child_frames.items[0];

    const root_id = id.toFrameId(root._frame_id);
    const child_id = id.toFrameId(child._frame_id);
    const child_loader_id = id.toLoaderId(child._loader_id);

    try ctx.expectSentEvent("Page.frameNavigated", .{
        .frame = .{
            .id = &child_id,
            .parentId = &root_id,
            .loaderId = &child_loader_id,
            .url = "about:blank",
        },
    }, .{ .session_id = "SID-X" });

    try ctx.processMessage(.{ .id = 13, .method = "Page.getFrameTree" });
    try ctx.expectSentResult(.{
        .frameTree = .{
            .frame = .{ .id = &root_id },
            .childFrames = &.{.{
                .frame = .{
                    .id = &child_id,
                    .parentId = &root_id,
                    .loaderId = &child_loader_id,
                    .url = "about:blank",
                },
            }},
        },
    }, .{ .id = 13 });
}

test "cdp.frame: frameAttached" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "hi.html" });
    const parent_id = (try testing.firstTarget(bc)).frame_id.?;

    bc.notification.dispatch(.frame_child_frame_created, &.{
        .frame_id = parent_id + 1000,
        .parent_id = parent_id,
        .loader_id = 7,
        .timestamp_us = 0,
    });

    try ctx.expectSentEvent("Page.frameAttached", .{
        .frameId = &id.toFrameId(parent_id + 1000),
        .parentFrameId = &id.toFrameId(parent_id),
    }, .{ .session_id = "SID-X" });
}

test "cdp.frame: frameDetached" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .session_id = "SID-X", .url = "hi.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    try ls.local.eval(
        \\const f = document.createElement('iframe');
        \\document.body.appendChild(f);
        \\f.remove();
    , null);

    try ctx.expectSentEvent("Page.frameDetached", .{
        .frameId = &id.toFrameId(frame._frame_id + 1),
        .reason = "remove",
    }, .{ .session_id = "SID-X" });
}

test "cdp.frame: child navigation preserves node registry" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "hi.html" });
    const target = try testing.firstTarget(bc);
    const root_frame = target.mainFrame().?;
    const node = try target.node_registry.register(root_frame.window._document.asNode());
    const node_id = node.id;

    try frameNavigate(target, &.{
        .req_id = 1,
        .frame_id = root_frame._frame_id + 1,
        .loader_id = 2,
        .timestamp_us = 0,
        .url = "about:blank",
        .opts = .{},
    });
    try testing.expectEqual(node, target.node_registry.lookup_by_id.get(node_id).?);

    try frameNavigate(target, &.{
        .req_id = 2,
        .frame_id = root_frame._frame_id,
        .loader_id = 3,
        .timestamp_us = 0,
        .url = "about:blank",
        .opts = .{},
    });
    try testing.expectEqual(null, target.node_registry.lookup_by_id.get(node_id));
}

test "cdp.frame: captureScreenshot" {
    testing.silenceLog(&.{.not_implemented});

    var ctx = try testing.context();
    defer ctx.deinit();
    {
        try ctx.processMessage(.{ .id = 10, .method = "Page.captureScreenshot", .params = .{ .format = "jpg" } });
        try ctx.expectSentError(-32000, "unsupported screenshot format.", .{ .id = 10 });
    }

    _ = try ctx.loadBrowserContext(.{ .id = "BID-9", .url = "hi.html", .target_id = "FID-000000000X".* });

    // Keep the payload small: the test transport buffers 32KB frames.
    try ctx.processMessage(.{ .id = 10, .method = "Emulation.setDeviceMetricsOverride", .params = .{ .width = 400, .height = 300 } });

    {
        // Viewport-sized: the PNG header carries the size.
        try ctx.processMessage(.{ .id = 11, .method = "Page.captureScreenshot" });
        const png = try screenshotResult(&ctx, 11);
        try testing.expectEqual(400, std.mem.readInt(u32, png[16..20], .big));
        try testing.expectEqual(300, std.mem.readInt(u32, png[20..24], .big));
    }

    {
        // clip + scale crops after layout and scales the raster.
        try ctx.processMessage(.{ .id = 12, .method = "Page.captureScreenshot", .params = .{
            .clip = .{ .x = 0, .y = 0, .width = 100, .height = 40, .scale = 2 },
        } });
        const png = try screenshotResult(&ctx, 12);
        try testing.expectEqual(200, std.mem.readInt(u32, png[16..20], .big));
        try testing.expectEqual(80, std.mem.readInt(u32, png[20..24], .big));
    }

    try ctx.processMessage(.{ .id = 13, .method = "Emulation.setDeviceMetricsOverride", .params = .{
        .width = 200,
        .height = 100,
        .deviceScaleFactor = 2,
    } });

    {
        // deviceScaleFactor alone rasters at 2x; the viewport stays CSS px.
        try ctx.processMessage(.{ .id = 14, .method = "Page.captureScreenshot" });
        const png = try screenshotResult(&ctx, 14);
        try testing.expectEqual(400, std.mem.readInt(u32, png[16..20], .big));
        try testing.expectEqual(200, std.mem.readInt(u32, png[20..24], .big));
    }

    {
        // clip.scale is a zoom on top of it, not a replacement: 2 * 2 = 4x.
        try ctx.processMessage(.{ .id = 15, .method = "Page.captureScreenshot", .params = .{
            .clip = .{ .x = 0, .y = 0, .width = 50, .height = 20, .scale = 2 },
        } });
        const png = try screenshotResult(&ctx, 15);
        try testing.expectEqual(200, std.mem.readInt(u32, png[16..20], .big));
        try testing.expectEqual(80, std.mem.readInt(u32, png[20..24], .big));
    }

    {
        // A width/height of 0 keeps the current values, and so does a
        // deviceScaleFactor of 0.
        try ctx.processMessage(.{ .id = 16, .method = "Emulation.setDeviceMetricsOverride", .params = .{
            .width = 0,
            .height = 0,
            .deviceScaleFactor = 0,
        } });
        try ctx.processMessage(.{ .id = 17, .method = "Page.captureScreenshot" });
        const png = try screenshotResult(&ctx, 17);
        try testing.expectEqual(400, std.mem.readInt(u32, png[16..20], .big));
        try testing.expectEqual(200, std.mem.readInt(u32, png[20..24], .big));
    }
}

fn screenshotResult(ctx: *testing.TestContext, msg_id: i64) ![]const u8 {
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |msg| : (i += 1) {
        const obj = msg.object;
        const got = obj.get("id") orelse continue;
        if (got != .integer or got.integer != msg_id) continue;
        const data = obj.get("result").?.object.get("data").?.string;
        const decoder = std.base64.standard.Decoder;
        const out = try testing.arena_allocator.alloc(u8, try decoder.calcSizeForSlice(data));
        try decoder.decode(out, data);
        try testing.expectEqual("\x89PNG\r\n\x1a\n", out[0..8]);
        return out;
    }
    return error.ResultNotFound;
}

test "cdp.frame: printToPDF" {
    testing.silenceLog(&.{.not_implemented});

    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.loadBrowserContext(.{ .id = "BID-9", .url = "hi.html", .target_id = "FID-000000000X".* });

    {
        try ctx.processMessage(.{ .id = 10, .method = "Page.printToPDF", .params = .{ .scale = 5 } });
        try ctx.expectSentError(-32602, "invalid print parameters", .{ .id = 10 });

        // Chrome's three page-range errors.
        try ctx.processMessage(.{ .id = 20, .method = "Page.printToPDF", .params = .{ .pageRanges = "x" } });
        try ctx.expectSentError(-32000, "Invalid page range syntax", .{ .id = 20 });
        try ctx.processMessage(.{ .id = 21, .method = "Page.printToPDF", .params = .{ .pageRanges = "3-1" } });
        try ctx.expectSentError(-32000, "Invalid page range", .{ .id = 21 });
        try ctx.processMessage(.{ .id = 22, .method = "Page.printToPDF", .params = .{ .pageRanges = "9" } });
        try ctx.expectSentError(-32000, "Page range exceeds page count", .{ .id = 22 });
    }

    {
        // Inline base64, landscape: Letter swapped, in points.
        try ctx.processMessage(.{ .id = 11, .method = "Page.printToPDF", .params = .{ .landscape = true } });
        const pdf = try pdfResult(&ctx, 11);
        try testing.expectEqual(true, std.mem.find(u8, pdf, "/MediaBox [0 0 792.000 612.000]") != null);
    }

    {
        // The stream mode drivers use: a handle, then IO.read until eof.
        try ctx.processMessage(.{ .id = 12, .method = "Page.printToPDF", .params = .{ .transferMode = "ReturnAsStream" } });
        const handle = try streamHandle(&ctx, 12);

        try ctx.processMessage(.{ .id = 13, .method = "IO.read", .params = .{ .handle = handle, .size = 16 } });
        const head = try ioReadResult(&ctx, 13, false);
        try testing.expectEqual("%PDF-1.4\n", head[0..9]);

        try ctx.processMessage(.{ .id = 14, .method = "IO.read", .params = .{ .handle = handle } });
        const rest = try ioReadResult(&ctx, 14, true);
        try testing.expectEqual("%%EOF\n", rest[rest.len - 6 ..]);

        try ctx.processMessage(.{ .id = 15, .method = "IO.close", .params = .{ .handle = handle } });
        try ctx.expectSentResult(null, .{ .id = 15 });

        try ctx.processMessage(.{ .id = 16, .method = "IO.read", .params = .{ .handle = handle } });
        try ctx.expectSentError(-32000, "Invalid stream handle", .{ .id = 16 });
    }
}

fn pdfResult(ctx: *testing.TestContext, msg_id: i64) ![]const u8 {
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |msg| : (i += 1) {
        const obj = msg.object;
        const got = obj.get("id") orelse continue;
        if (got != .integer or got.integer != msg_id) continue;
        const data = obj.get("result").?.object.get("data").?.string;
        const decoder = std.base64.standard.Decoder;
        const out = try testing.arena_allocator.alloc(u8, try decoder.calcSizeForSlice(data));
        try decoder.decode(out, data);
        try testing.expectEqual("%PDF-1.4\n", out[0..9]);
        return out;
    }
    return error.ResultNotFound;
}

fn streamHandle(ctx: *testing.TestContext, msg_id: i64) ![]const u8 {
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |msg| : (i += 1) {
        const obj = msg.object;
        const got = obj.get("id") orelse continue;
        if (got != .integer or got.integer != msg_id) continue;
        const result = obj.get("result").?.object;
        try testing.expectEqual("", result.get("data").?.string);
        return try testing.arena_allocator.dupe(u8, result.get("stream").?.string);
    }
    return error.ResultNotFound;
}

fn ioReadResult(ctx: *testing.TestContext, msg_id: i64, expect_eof: bool) ![]const u8 {
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |msg| : (i += 1) {
        const obj = msg.object;
        const got = obj.get("id") orelse continue;
        if (got != .integer or got.integer != msg_id) continue;
        const result = obj.get("result").?.object;
        try testing.expectEqual(true, result.get("base64Encoded").?.bool);
        try testing.expectEqual(expect_eof, result.get("eof").?.bool);
        const data = result.get("data").?.string;
        const decoder = std.base64.standard.Decoder;
        const out = try testing.arena_allocator.alloc(u8, try decoder.calcSizeForSlice(data));
        try decoder.decode(out, data);
        return out;
    }
    return error.ResultNotFound;
}

test "cdp.frame: getLayoutMetrics" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .id = "BID-9", .url = "hi.html", .target_id = "FID-000000000X".* });

    const width = 1920;
    const height = 1080;

    try ctx.processMessage(.{ .id = 12, .method = "Page.getLayoutMetrics" });
    try ctx.expectSentResult(.{
        .layoutViewport = .{
            .pageX = 0,
            .pageY = 0,
            .clientWidth = width,
            .clientHeight = height,
        },
        .visualViewport = .{
            .offsetX = 0,
            .offsetY = 0,
            .pageX = 0,
            .pageY = 0,
            .clientWidth = width,
            .clientHeight = height,
            .scale = 1,
            .zoom = 1,
        },
        .contentSize = .{
            .x = 0,
            .y = 0,
            .width = width,
            .height = height,
        },
        .cssLayoutViewport = .{
            .pageX = 0,
            .pageY = 0,
            .clientWidth = width,
            .clientHeight = height,
        },
        .cssVisualViewport = .{
            .offsetX = 0,
            .offsetY = 0,
            .pageX = 0,
            .pageY = 0,
            .clientWidth = width,
            .clientHeight = height,
            .scale = 1,
            .zoom = 1,
        },
        .cssContentSize = .{
            .x = 0,
            .y = 0,
            .width = width,
            .height = height,
        },
    }, .{ .id = 12 });
}

test "cdp.frame: getLayoutMetrics reports the scroll" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom_location.html" });
    const target = try testing.firstTarget(bc);
    const frame = target.mainFrame().?;
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.compileAndRun("window.scrollTo(0, document.getElementById('b').offsetTop - 50)", null);
    }
    const scroll_y = frame.window.getScrollY();
    try testing.expect(scroll_y > 0);

    try ctx.processMessage(.{ .id = 1, .method = "Page.getLayoutMetrics" });
    try ctx.expectSentResult(.{
        .layoutViewport = .{ .pageX = 0, .pageY = scroll_y },
        .visualViewport = .{ .offsetX = 0, .offsetY = 0, .pageX = 0, .pageY = scroll_y },
        .cssLayoutViewport = .{ .pageX = 0, .pageY = scroll_y },
        .cssVisualViewport = .{ .offsetX = 0, .offsetY = 0, .pageX = 0, .pageY = scroll_y },
    }, .{ .id = 1 });

    // What agent-browser checks before a click: the center of the node's
    // viewport quad plus pageY is the document point DOM.getNodeForLocation
    // takes, and it must give back the node itself.
    const b = frame.document.getElementById("b").?;
    const node = try target.node_registry.register(b.asNode());
    const rect = b.boundingClientRectValues(frame);
    const x: i32 = @intFromFloat(rect.x + rect.width / 2);
    const y: i32 = @intFromFloat(rect.y + rect.height / 2 + @as(f64, @floatFromInt(scroll_y)));
    try ctx.processMessage(.{ .id = 2, .method = "DOM.getNodeForLocation", .params = .{ .x = x, .y = y } });
    try ctx.expectSentResult(.{ .backendNodeId = node.id }, .{ .id = 2 });
}

test "cdp.frame: reload" {
    var ctx = try testing.context();
    defer ctx.deinit();

    {
        // reload without browser context — should error
        try ctx.processMessage(.{ .id = 30, .method = "Page.reload" });
        try ctx.expectSentError(-31998, "BrowserContextNotLoaded", .{ .id = 30 });
    }

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9", .url = "hi.html", .target_id = "FID-000000000X".* });

    {
        // reload with no params — should not error (navigation is async,
        // so no result is sent synchronously; we just verify no error)
        try ctx.processMessage(.{ .id = 31, .method = "Page.reload" });
        try testing.waitForPage(bc);
    }

    {
        // reload with ignoreCache param
        try ctx.processMessage(.{ .id = 32, .method = "Page.reload", .params = .{ .ignoreCache = true } });
        try testing.waitForPage(bc);
    }
}

test "cdp.page: setDocumentContent replaces the document" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-SDC", .url = "hi.html", .target_id = "FID-000000000X".* });
    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    const frame_id = id.toFrameId(frame._frame_id);

    try ctx.processMessage(.{ .id = 60, .method = "Page.setDocumentContent", .params = .{
        .frameId = &frame_id,
        .html = "<html><body><p id=\"x\">hello</p><script>document.body.dataset.ran = '1'</script></body></html>",
    } });
    try ctx.expectSentResult(null, .{ .id = 60 });
    try testing.waitForPage(bc);

    {
        const f = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        f.js.localScope(&ls);
        defer ls.deinit();
        const v = try ls.local.exec(
            \\document.getElementById('x').textContent === 'hello' &&
            \\document.body.dataset.ran === '1' &&
            \\document.body.children.length === 2 &&
            \\document.readyState === 'complete'
        , null);
        try testing.expect(v.toBool());
    }

    // A second call replaces the first content rather than appending to it.
    try ctx.processMessage(.{ .id = 61, .method = "Page.setDocumentContent", .params = .{
        .frameId = &frame_id,
        .html = "<p id=\"y\">again</p>",
    } });
    try ctx.expectSentResult(null, .{ .id = 61 });
    try testing.waitForPage(bc);

    {
        const f = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        f.js.localScope(&ls);
        defer ls.deinit();
        const v = try ls.local.exec("document.getElementById('x') === null && document.getElementById('y').textContent === 'again'", null);
        try testing.expect(v.toBool());
    }

    try ctx.processMessage(.{ .id = 62, .method = "Page.setDocumentContent", .params = .{
        .frameId = "FID-4000000000",
        .html = "<p>nope</p>",
    } });
    try ctx.expectSentError(-32000, "No frame for given id found", .{ .id = 62 });
}

// A URL matches about:blank whatever its query and fragment:
// https://html.spec.whatwg.org/multipage/urls-and-fetching.html#matches-about:blank
test "cdp.page: navigate to about:blank with a query and a fragment" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-AB", .url = "hi.html", .target_id = "FID-000000000X".* });

    try ctx.processMessage(.{ .id = 2, .method = "Page.navigate", .params = .{ .url = "about:blank?new-document#x" } });
    try testing.waitForPage(bc);
    _ = try testing.sentResult(&ctx, 2);

    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    try testing.expectEqualSlices(u8, "about:blank?new-document#x", frame.url);

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const v = try ls.local.exec(
        \\location.href === 'about:blank?new-document#x' &&
        \\location.search === '?new-document' &&
        \\location.hash === '#x' &&
        \\document.URL === 'about:blank?new-document#x' &&
        \\document.readyState === 'complete'
    , null);
    try testing.expect(v.toBool());
}

test "cdp.page: setDocumentContent refuses while the document is still loading" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-SDC2", .session_id = "SID-SDC2", .target_id = "TID-SDC2-00000".* });
    _ = try bc.session.createPage();
    try ctx.processMessage(.{ .id = 70, .method = "Page.navigate", .params = .{ .url = "http://127.0.0.1:9582/stop_loading/streaming.html" } });

    // Tick until the first chunk has arrived; the server holds the rest back.
    var runner = bc.session.runner(.{});
    const page_frame_id = (try testing.firstTarget(bc)).frame_id.?;
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        _ = try runner.tickForFrame(page_frame_id, 20, .{});
        const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
        if (bc.session.browser.http_client.findTransfer(frame._req_id)) |transfer| {
            if (std.mem.find(u8, transfer.res.buffer.items(), "first") != null) {
                break;
            }
        }
        if (attempts == 200) {
            return error.FirstChunkNeverArrived;
        }
    }

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    const frame_id = id.toFrameId(frame._frame_id);
    try ctx.processMessage(.{ .id = 71, .method = "Page.setDocumentContent", .params = .{
        .frameId = &frame_id,
        .html = "<p id=\"x\">hello</p>",
    } });
    try ctx.expectSentError(-32000, "Document is still loading", .{ .id = 71 });

    // Don't wait out the server's held-back second chunk.
    try ctx.processMessage(.{ .id = 72, .method = "Page.stopLoading" });
    try ctx.expectSentResult(null, .{ .id = 72 });
    try testing.waitForPage(bc);
}

test "cdp.page: stopLoading finishes a streaming document with what has arrived" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-SL1", .session_id = "SID-SL1", .target_id = "TID-SL1-000000".* });
    _ = try bc.session.createPage();
    try ctx.processMessage(.{ .id = 40, .method = "Page.navigate", .params = .{ .url = "http://127.0.0.1:9582/stop_loading/streaming.html" } });

    // Tick until the first chunk has arrived; the server holds the rest back.
    var runner = bc.session.runner(.{});
    const target = try testing.firstTarget(bc);
    const frame_id = target.frame_id.?;
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        _ = try runner.tickForFrame(frame_id, 20, .{});
        const frame = target.mainFrame() orelse unreachable;
        if (bc.session.browser.http_client.findTransfer(frame._req_id)) |transfer| {
            if (std.mem.find(u8, transfer.res.buffer.items(), "first") != null) {
                break;
            }
        }
        if (attempts == 200) {
            return error.FirstChunkNeverArrived;
        }
    }

    try ctx.processMessage(.{ .id = 41, .method = "Page.stopLoading" });
    try ctx.expectSentResult(null, .{ .id = 41 });
    try testing.waitForPage(bc);

    // Blink semantics: the parser is cancelled, the document finishes with
    // what arrived, and load fires. No "Navigation failed" placeholder.
    const frame = target.mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const v = try ls.local.exec("document.readyState === 'complete' && document.getElementById('first') !== null && document.getElementById('second') === null && document.querySelector('h1') === null", null);
    try testing.expect(v.toBool());
}

test "cdp.page: stopLoading cancels an uncommitted root navigation" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-SL2", .session_id = "SID-SL2", .target_id = "TID-SL2-000000".*, .url = "hi.html" });
    const target = try testing.firstTarget(bc);
    const live = target.mainPage() orelse unreachable;

    // Slow origin: no headers arrive before we stop, so the navigation never commits.
    try ctx.processMessage(.{ .id = 50, .method = "Page.navigate", .params = .{ .url = "http://127.0.0.1:9582/src/browser/tests/hi.html?delay_ms=1000" } });
    try testing.expect(bc.session.replacementOf(live) != null);

    try ctx.processMessage(.{ .id = 51, .method = "Page.stopLoading" });
    // The pending Page.navigate is answered the way Chrome answers a stopped one...
    try ctx.expectSentResult(.{ .errorText = "net::ERR_ABORTED" }, .{ .id = 50, .session_id = "SID-SL2" });
    try ctx.expectSentResult(null, .{ .id = 51 });

    // ...and the live page is untouched and still scriptable.
    try testing.expectEqual(null, bc.session.replacementOf(live));
    try testing.expect(live == target.mainPage().?);
    const frame = target.mainFrame() orelse unreachable;
    try testing.expect(std.mem.endsWith(u8, frame.url, "/hi.html"));

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const v = try ls.local.exec("document.readyState === 'complete'", null);
    try testing.expect(v.toBool());
}

test "cdp.page: Fetch.failRequest on a script navigation" {
    testing.silenceLog(&.{.frame});

    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-FR", .session_id = "SID-FR", .target_id = "TID-FR-0000000".*, .url = "hi.html" });
    const target = try testing.firstTarget(bc);
    const live = target.mainPage() orelse unreachable;

    try ctx.processMessage(.{ .id = 1, .method = "Network.enable" });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try ctx.processMessage(.{ .id = 2, .method = "Fetch.enable", .sessionId = "SID-FR" });
    try ctx.expectSentResult(null, .{ .id = 2 });

    {
        // Aborted is a cancel: the live page stays.
        const frame = target.mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec("location.href = 'hi.html?aborted'", null);
    }
    try ctx.expectSentEvent("Fetch.requestPaused", .{ .requestId = "INT-0000000001" }, .{});
    try ctx.processMessage(.{ .id = 3, .method = "Fetch.failRequest", .sessionId = "SID-FR", .params = .{ .requestId = "INT-0000000001", .errorReason = "Aborted" } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.expectSentEvent("Network.loadingFailed", .{ .errorText = "net::ERR_ABORTED", .canceled = true }, .{});
    try testing.waitForPage(bc);
    try testing.expectEqual(null, bc.session.replacementOf(live));
    try testing.expect(live == target.mainPage().?);

    {
        const frame = target.mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec("location.href = 'hi.html?failed'", null);
    }
    try ctx.expectSentEvent("Fetch.requestPaused", .{ .requestId = "INT-0000000002" }, .{});
    try ctx.processMessage(.{ .id = 4, .method = "Fetch.failRequest", .sessionId = "SID-FR", .params = .{ .requestId = "INT-0000000002", .errorReason = "Failed" } });
    try ctx.expectSentResult(null, .{ .id = 4 });

    // Any other reason is a network error: like Chrome, an error document
    // commits, which a client waiting on the navigation sees.
    try ctx.expectSentEvent("Network.loadingFailed", .{ .errorText = "net::ERR_FAILED", .canceled = false }, .{});
    try ctx.expectSentEvent("Page.frameNavigated", .{ .frame = .{ .url = "http://127.0.0.1:9582/src/browser/tests/hi.html?failed" } }, .{});
}

test "cdp.frame: reload replays POST navigation" {
    var ctx = try testing.context();
    defer ctx.deinit();

    // Manually wire up the browser context: loadBrowserContext only does GET
    // navigations, but we need the first navigation to be POST.
    const cdp_inst = ctx.cdp();
    _ = try cdp_inst.createBrowserContext();
    var bc = &cdp_inst.browser_context.?;
    bc.id = "BID-A6";
    _ = try (try bc.createTarget()).attachPrimarySession("SID-X", &bc.cdp.link);
    const target = try testing.firstTarget(bc);
    target.target_id = "TID-A6-0000000".*;

    // First navigation: POST a form-style payload to /echo_method.
    {
        const page = try bc.session.createPage();
        try page.navigate("http://127.0.0.1:9582/echo_method", .{
            .method = .POST,
            .body = "key=value",
            .header = "Content-Type: application/x-www-form-urlencoded",
        });
        try testing.waitForPage(bc);
    }

    // Sanity: the body confirms a POST round-tripped.
    {
        const f = target.mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        f.js.localScope(&ls);
        defer ls.deinit();
        const v = try ls.local.exec("document.body.innerText.includes('method=POST')", null);
        try testing.expect(v.toBool());
    }

    // Trigger a CDP reload. With the fix in place, doReload captures the
    // prior POST method/body/header and replays them. Without it (regression
    // guard), the second request would silently fall back to GET.
    try ctx.processMessage(.{ .id = 50, .method = "Page.reload" });
    try testing.waitForPage(bc);

    {
        const f = target.mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        f.js.localScope(&ls);
        defer ls.deinit();
        const v = try ls.local.exec("document.body.innerText.includes('method=POST')", null);
        try testing.expect(v.toBool());
    }
}

test "cdp.frame: reload of a form POST keeps the Origin of its initiator" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RORI", .url = "hi.html", .target_id = "FID-000000RORI".* });
    const target = try testing.firstTarget(bc);

    const page = "http://localhost:9582/src/browser/tests/frames/support/form_post_origin.html?action=http://127.0.0.1:9582/echo_headers";
    const cases = [_]struct { url: []const u8, expected: [:0]const u8 }{
        .{ .url = page, .expected = "/^origin: http:\\/\\/localhost:9582$/im.test(document.body.textContent)" },
        // the reload doesn't reveal what the policy hid
        .{ .url = page ++ "&policy=no-referrer", .expected = "/^origin: null$/im.test(document.body.textContent)" },
    };
    for (cases) |case| {
        try ctx.processMessage(.{ .id = 1, .method = "Page.navigate", .params = .{ .url = case.url } });
        try testing.waitForPage(bc);

        for (0..2) |i| {
            if (i == 1) {
                try ctx.processMessage(.{ .id = 2, .method = "Page.reload" });
                try testing.waitForPage(bc);
            }
            const f = target.mainFrame() orelse unreachable;
            var ls: js.Local.Scope = undefined;
            f.js.localScope(&ls);
            defer ls.deinit();
            const v = try ls.local.exec(case.expected, null);
            try testing.expect(v.toBool());
        }
    }
}

test "cdp.frame: reload after POST→redirect drops the POST" {
    // RFC 7231 §6.4.3 / §6.4.4: 302 and 303 responses to a POST cause the
    // user agent to convert the followup request to GET. The page that
    // actually loaded did so via GET, so a later Page.reload must NOT replay
    // the original POST body to the redirect target.
    var ctx = try testing.context();
    defer ctx.deinit();

    const cdp_inst = ctx.cdp();
    _ = try cdp_inst.createBrowserContext();
    var bc = &cdp_inst.browser_context.?;
    bc.id = "BID-A6R";
    _ = try (try bc.createTarget()).attachPrimarySession("SID-XR", &bc.cdp.link);
    const target = try testing.firstTarget(bc);
    target.target_id = "TID-A6R-000000".*;

    // First navigation: POST /redirect_to_echo → 302 → GET /echo_method.
    {
        const page = try bc.session.createPage();
        try page.navigate("http://127.0.0.1:9582/redirect_to_echo", .{
            .method = .POST,
            .body = "key=value",
            .header = "Content-Type: application/x-www-form-urlencoded",
        });
        try testing.waitForPage(bc);
    }

    // Sanity: after the redirect, the loaded page is /echo_method via GET.
    {
        const f = target.mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        f.js.localScope(&ls);
        defer ls.deinit();
        const v = try ls.local.exec("document.body.innerText.includes('method=GET')", null);
        try testing.expect(v.toBool());
    }

    // Reload. The request that produced the current page was GET, so the
    // reload must also be GET — not a re-POST of the original form data.
    try ctx.processMessage(.{ .id = 60, .method = "Page.reload" });
    try testing.waitForPage(bc);

    {
        const f = target.mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        f.js.localScope(&ls);
        defer ls.deinit();
        const v = try ls.local.exec("document.body.innerText.includes('method=GET')", null);
        try testing.expect(v.toBool());
    }
}

test "cdp.frame: navigate inherits original fragment across redirect" {
    // RFC 7231 §7.1.2: when a 3xx Location header has no fragment, the redirect
    // inherits the fragment of the request URL.
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9", .url = "hi.html", .target_id = "FID-000000000X".* });
    const target = try testing.firstTarget(bc);

    {
        // Location: /redirect-target  (no fragment) — must inherit #myfrag.
        try ctx.processMessage(.{
            .id = 40,
            .method = "Page.navigate",
            .params = .{ .url = "http://127.0.0.1:9582/redirect-no-fragment#myfrag" },
        });
        try testing.waitForPage(bc);

        const frame = target.mainFrame() orelse unreachable;
        try testing.expectEqualSlices(u8, "http://127.0.0.1:9582/redirect-target#myfrag", frame.url);
    }

    {
        // Location: /redirect-target#target_fragment — target's fragment wins.
        try ctx.processMessage(.{
            .id = 41,
            .method = "Page.navigate",
            .params = .{ .url = "http://127.0.0.1:9582/redirect-with-fragment#requested" },
        });
        try testing.waitForPage(bc);

        const frame = target.mainFrame() orelse unreachable;
        try testing.expectEqualSlices(u8, "http://127.0.0.1:9582/redirect-target#target_fragment", frame.url);
    }

    {
        // No fragment on either side — final URL has no fragment.
        try ctx.processMessage(.{
            .id = 42,
            .method = "Page.navigate",
            .params = .{ .url = "http://127.0.0.1:9582/redirect-no-fragment" },
        });
        try testing.waitForPage(bc);

        const frame = target.mainFrame() orelse unreachable;
        try testing.expectEqualSlices(u8, "http://127.0.0.1:9582/redirect-target", frame.url);
    }
}

test "cdp.frame: navigate renders body of 3xx response without Location" {
    // RFC 9110 §15.4: a 3xx response without a Location header is not a
    // redirect — it's a final response whose body must be delivered, like
    // any other status. It must not abort the navigation.
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-3XX", .url = "hi.html", .target_id = "FID-0000003XX0".* });

    try ctx.processMessage(.{
        .id = 50,
        .method = "Page.navigate",
        .params = .{ .url = "http://127.0.0.1:9582/303-no-location" },
    });
    try testing.waitForPage(bc);

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    try testing.expectEqualSlices(u8, "http://127.0.0.1:9582/303-no-location", frame.url);

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const v = try ls.local.exec("document.title === 'landed' && document.body.innerText.includes('see other body')", null);
    try testing.expect(v.toBool());
}

test "cdp.frame: navigate does not follow Location on a non-redirect 3xx" {
    // The fetch standard's redirect statuses are exactly 301, 302, 303, 307
    // and 308. A 300 (Multiple Choices) may carry a Location header as a
    // preference hint, but it is not a redirect: the response itself must be
    // delivered and the Location must not be followed.
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-300L", .url = "hi.html", .target_id = "FID-0000003000".* });

    try ctx.processMessage(.{
        .id = 51,
        .method = "Page.navigate",
        .params = .{ .url = "http://127.0.0.1:9582/300-with-location" },
    });
    try testing.waitForPage(bc);

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    try testing.expectEqualSlices(u8, "http://127.0.0.1:9582/300-with-location", frame.url);

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const v = try ls.local.exec("document.title === 'choices' && document.body.innerText.includes('multiple choices body')", null);
    try testing.expect(v.toBool());
}

test "cdp.frame: navigate answers with errorText when the navigation fails" {
    testing.silenceLog(&.{.frame});

    // A root navigation that fails before commit (here: connection refused —
    // nothing listens on port 65534) must still answer the Page.navigate command.
    // Chrome resolves it with an errorText field ("present if and only if
    // navigation has failed"); leaving the command id unanswered forever
    // deadlocks clients that await the response.
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-NAVF", .url = "hi.html", .target_id = "FID-000000NAVF".* });

    try ctx.processMessage(.{
        .id = 52,
        .method = "Page.navigate",
        .params = .{ .url = "http://127.0.0.1:65534/unreachable" },
    });
    try testing.waitForPage(bc);

    try ctx.expectSentResult(.{
        .frameId = "FID-0000000001",
        .loaderId = "LID-0000000002",
        .errorText = "CouldntConnect",
    }, .{ .id = 52 });

    // As in Chrome, an error document replaces the active one, and committing
    // it doesn't answer the command a second time.
    try ctx.expectSentEvent("Page.frameNavigated", .{ .frame = .{ .url = "http://127.0.0.1:65534/unreachable", .loaderId = "LID-0000000002" } }, .{});
    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    try testing.expectEqualSlices(u8, "http://127.0.0.1:65534/unreachable", frame.url);

    // The error document's frameNavigated precedes the answer: a client that
    // navigates again on the answer must not take it for its own navigation.
    var answers: usize = 0;
    var navigated = false;
    for (ctx.received.items) |msg| {
        if (msg.object.get("method")) |method| {
            if (method == .string and std.mem.eql(u8, method.string, "Page.frameNavigated")) {
                const loader_id = msg.object.get("params").?.object.get("frame").?.object.get("loaderId").?;
                if (std.mem.eql(u8, loader_id.string, "LID-0000000002")) navigated = true;
            }
        }
        const msg_id = msg.object.get("id") orelse continue;
        if (msg_id == .integer and msg_id.integer == 52) {
            try testing.expect(navigated);
            answers += 1;
        }
    }
    try testing.expectEqual(1, answers);
}

test "cdp.frame: a failed script navigation commits an error document" {
    testing.silenceLog(&.{.frame});

    // A script navigation supersedes the current document, which then never
    // fires DOMContentLoaded or load. If the navigation fails, clients waiting
    // on lifecycle events only see them from the error document.
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-SNF", .session_id = "SID-SNF", .url = "hi.html", .target_id = "FID-0000000SNF".* });
    const target = try testing.firstTarget(bc);
    try ctx.processMessage(.{ .id = 1, .method = "Page.setLifecycleEventsEnabled", .sessionId = "SID-SNF", .params = .{ .enabled = true } });

    {
        const frame = target.mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec("location.assign('http://127.0.0.1:65534/unreachable')", null);
    }
    // Outside the scope: the navigation destroys the page it's entered on.
    try testing.waitForPage(bc);

    try ctx.expectSentEvent("Page.frameNavigated", .{ .frame = .{ .url = "http://127.0.0.1:65534/unreachable", .loaderId = "LID-0000000002" } }, .{ .session_id = "SID-SNF" });
    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "DOMContentLoaded", .loaderId = "LID-0000000002" }, .{ .session_id = "SID-SNF" });
    try ctx.expectSentEvent("Page.lifecycleEvent", .{ .name = "load", .loaderId = "LID-0000000002" }, .{ .session_id = "SID-SNF" });

    const frame = target.mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const v = try ls.local.exec("document.readyState === 'complete' && document.querySelector('h1')?.textContent === 'Navigation failed' && location.href === 'http://127.0.0.1:65534/unreachable'", null);
    try testing.expect(v.toBool());
}

test "cdp.frame: navigate to about:blank replaces a non-blank document" {
    // Regression test for #2363. Page.navigate("about:blank") issued against a
    // tab that already holds a real document must replace the active document
    // with a fresh about:blank page — not leave the previous page in place.
    // A synthetic (no-HTTP) navigation has no response-headers callback to
    // commit a pending Page, so it must swap the active Page immediately.
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-AB", .url = "hi.html", .target_id = "TID-AB-0000000".* });
    const target = try testing.firstTarget(bc);

    // Precondition: the tab is on a non-blank document.
    {
        const frame = target.mainFrame() orelse unreachable;
        try testing.expect(std.mem.endsWith(u8, frame.url, "/hi.html"));
    }

    try ctx.processMessage(.{ .id = 70, .method = "Page.navigate", .params = .{ .url = "about:blank" } });
    try testing.waitForPage(bc);

    // The active frame must now point at the replaced about:blank document.
    const frame = target.mainFrame() orelse unreachable;
    try testing.expectEqualSlices(u8, "about:blank", frame.url);

    // ...and the active page's JS context must agree — the exact symptom in the
    // bug report was window.location.href staying on the previous URL.
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const v = try ls.local.exec("window.location.href === 'about:blank'", null);
    try testing.expect(v.toBool());
}

// https://github.com/lightpanda-io/browser/issues/3215
test "cdp.frame: first navigation replaces the bootstrap about:blank global" {
    var ctx = try testing.context();
    defer ctx.deinit();

    // A fresh, attached target sitting on its bootstrap about:blank document.
    try ctx.processMessage(.{ .id = 69, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.processMessage(.{ .id = 70, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const target = try testing.firstTarget(bc);
    {
        const frame = target.mainFrame() orelse unreachable;
        try testing.expectEqualSlices(u8, "about:blank", frame.url);
    }

    // A client runs JS on the blank page before navigating. This must go
    // through the CDP Runtime domain: that is what marks the bootstrap main
    // world as touched and disables the in-place navigation fast path.
    try ctx.processMessage(.{
        .id = 71,
        .method = "Runtime.evaluate",
        .params = .{ .expression = "window.leak = 'set-on-about-blank'; window.leak" },
        .sessionId = target.session_id.?,
    });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "set-on-about-blank" } }, .{ .id = 71 });
    {
        const frame = target.mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        const v = try ls.local.exec("window.leak === 'set-on-about-blank'", null);
        try testing.expect(v.toBool());
    }

    // First real navigation. It must NOT inherit the about:blank global.
    try ctx.processMessage(.{
        .id = 72,
        .method = "Page.navigate",
        .params = .{ .url = "http://127.0.0.1:9582/src/browser/tests/cdp/dom1.html" },
        .sessionId = target.session_id.?,
    });
    try testing.waitForPage(bc);

    const frame = target.mainFrame() orelse unreachable;
    try testing.expect(std.mem.endsWith(u8, frame.url, "/cdp/dom1.html"));

    // The leaked global must be gone: the navigation created a fresh global.
    var ls2: js.Local.Scope = undefined;
    frame.js.localScope(&ls2);
    defer ls2.deinit();
    const v2 = try ls2.local.exec("window.leak === undefined", null);
    try testing.expect(v2.toBool());
}

test "cdp.frame: first navigation of a pristine bootstrap about:blank navigates in place" {
    // Counterpart of the #3215 test: with no client JS on the bootstrap page,
    // the first Page.navigate keeps the in-place fast path (no pending Page).
    var ctx = try testing.context();
    defer ctx.deinit();

    var bc = try ctx.loadBrowserContext(.{ .id = "BID-PRS", .target_id = "TID-PRS-000000".* });
    const target = try testing.firstTarget(bc);
    _ = try target.attachPrimarySession("SID-PRS", &bc.cdp.link);
    _ = try bc.session.createPage();
    const before = target.mainFrame() orelse unreachable;
    try testing.expectEqualSlices(u8, "about:blank", before.url);

    try ctx.processMessage(.{
        .id = 73,
        .method = "Page.navigate",
        .params = .{ .url = "http://127.0.0.1:9582/src/browser/tests/cdp/dom1.html" },
    });
    try testing.waitForPage(bc);

    const after = target.mainFrame() orelse unreachable;
    try testing.expect(before == after);
    try testing.expect(std.mem.endsWith(u8, after.url, "/cdp/dom1.html"));
}

test "cdp.frame: anchor click sends Referer matching the originating page" {
    // HTML Living Standard "navigate" algorithm + Fetch §4.5 "request's referrer":
    // when a navigation is initiated by a hyperlink click (or form submit, or
    // location.href assignment), the resulting request carries a Referer
    // header equal to the originating document's URL.
    var ctx = try testing.context();
    defer ctx.deinit();

    const cdp_inst = ctx.cdp();
    _ = try cdp_inst.createBrowserContext();
    var bc = &cdp_inst.browser_context.?;
    bc.id = "BID-A18";
    _ = try (try bc.createTarget()).attachPrimarySession("SID-A18", &bc.cdp.link);
    const target = try testing.firstTarget(bc);
    target.target_id = "TID-A18-000000".*;

    // Initial navigation to the page hosting the anchor — driven directly via
    // Frame.navigate(.address_bar), so this request itself has no Referer.
    {
        const page = try bc.session.createPage();
        try page.navigate("http://127.0.0.1:9582/referer_link.html", .{});
        try testing.waitForPage(bc);
    }

    // Click the anchor via JS. The click goes through Frame.scheduleNavigation
    // (.reason = .script), which must capture the originating frame's URL as
    // the Referer for the queued navigation.
    {
        const f = target.mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        f.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec("document.getElementById('link').click()", null);
    }
    // Outside the scope: the navigation destroys the page it's entered on.
    try testing.waitForPage(bc);

    // After the click navigation completes, the loaded page is /echo_referer
    // and its body echoes the Referer header the server actually saw.
    {
        const f = target.mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        f.js.localScope(&ls);
        defer ls.deinit();
        const v = try ls.local.exec(
            "document.body.innerText.includes('referer=http://127.0.0.1:9582/referer_link.html')",
            null,
        );
        try testing.expect(v.toBool());
    }
}

test "cdp.frame: address-bar Page.navigate sends no Referer" {
    // Regression guard: navigations initiated by the user agent itself (CDP
    // Page.navigate, address-bar typed URLs, Page.reload) must not leak the
    // previous page's URL as Referer. Matches Chrome.
    var ctx = try testing.context();
    defer ctx.deinit();

    const cdp_inst = ctx.cdp();
    _ = try cdp_inst.createBrowserContext();
    var bc = &cdp_inst.browser_context.?;
    bc.id = "BID-A18B";
    _ = try (try bc.createTarget()).attachPrimarySession("SID-A18B", &bc.cdp.link);
    const target = try testing.firstTarget(bc);
    target.target_id = "TID-A18B-00000".*;

    {
        const page = try bc.session.createPage();
        try page.navigate("http://127.0.0.1:9582/echo_referer", .{});
        try testing.waitForPage(bc);
    }

    {
        const f = target.mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        f.js.localScope(&ls);
        defer ls.deinit();
        const v = try ls.local.exec("document.body.innerText.includes('referer=NONE')", null);
        try testing.expect(v.toBool());
    }
}

test "cdp.frame: Page.navigate referrer goes through the referrer policy" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-NREF", .url = "hi.html", .target_id = "FID-000000NREF".* });

    const cases = [_]struct { referrer: [:0]const u8, policy: ?[]const u8, expected: []const u8 }{
        .{ .referrer = "http://ref.example/path?q=1", .policy = null, .expected = "referer=http://ref.example/" },
        .{ .referrer = "http://ref.example/path?q=1", .policy = "unsafeUrl", .expected = "referer=http://ref.example/path?q=1" },
        .{ .referrer = "http://127.0.0.1:9582/from?q=1", .policy = null, .expected = "referer=http://127.0.0.1:9582/from?q=1" },
        .{ .referrer = "http://ref.example/path", .policy = "noReferrer", .expected = "referer=NONE" },
        .{ .referrer = "https://ref.example/path", .policy = null, .expected = "referer=NONE" },
        .{ .referrer = "data:text/plain,hi", .policy = "unsafeUrl", .expected = "referer=NONE" },
    };

    for (cases, 0..) |case, i| {
        try ctx.processMessage(.{
            .id = 60 + i,
            .method = "Page.navigate",
            .params = .{ .url = "http://127.0.0.1:9582/echo_referer", .referrer = case.referrer, .referrerPolicy = case.policy },
        });
        try testing.waitForPage(bc);

        const f = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        f.js.localScope(&ls);
        defer ls.deinit();
        const v = try ls.local.exec("document.body.innerText", null);
        try testing.expectEqualSlices(u8, case.expected, try v.toStringSlice());
    }
}

test "cdp.frame: Page.navigate rejects an unknown referrerPolicy" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .id = "BID-NRP", .url = "hi.html", .target_id = "FID-0000000NRP".* });

    try ctx.processMessage(.{
        .id = 70,
        .method = "Page.navigate",
        .params = .{ .url = "http://127.0.0.1:9582/echo_referer", .referrerPolicy = "nope" },
    });
    try ctx.expectSentError(-32602, "Invalid referrerPolicy", .{ .id = 70 });
}

test "cdp.frame: addScriptToEvaluateOnNewDocument runImmediately evaluates in the current document" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RI", .url = "hi.html", .target_id = "FID-00000000RI".* });

    try ctx.processMessage(.{
        .id = 30,
        .method = "Page.addScriptToEvaluateOnNewDocument",
        .params = .{ .source = "window.__now = 1", .runImmediately = true },
    });
    try ctx.expectSentResult(.{ .identifier = "1" }, .{ .id = 30 });

    // Without the flag the script only runs on the next document.
    try ctx.processMessage(.{
        .id = 31,
        .method = "Page.addScriptToEvaluateOnNewDocument",
        .params = .{ .source = "window.__later = 1" },
    });
    try ctx.expectSentResult(.{ .identifier = "2" }, .{ .id = 31 });

    const f = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    f.js.localScope(&ls);
    defer ls.deinit();
    const v = try ls.local.exec("window.__now === 1 && window.__later === undefined", null);
    try testing.expect(v.toBool());
}

test "cdp.frame: addScriptToEvaluateOnNewDocument" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9", .url = "hi.html", .target_id = "FID-000000000X".* });

    {
        // Register a script — should return unique identifier "1"
        try ctx.processMessage(.{ .id = 20, .method = "Page.addScriptToEvaluateOnNewDocument", .params = .{ .source = "window.__test = 1" } });
        try ctx.expectSentResult(.{
            .identifier = "1",
        }, .{ .id = 20 });
    }

    {
        // Register another script — should return identifier "2"
        try ctx.processMessage(.{ .id = 21, .method = "Page.addScriptToEvaluateOnNewDocument", .params = .{ .source = "window.__test2 = 2" } });
        try ctx.expectSentResult(.{
            .identifier = "2",
        }, .{ .id = 21 });
    }

    {
        // Remove the first script — should succeed
        try ctx.processMessage(.{ .id = 22, .method = "Page.removeScriptToEvaluateOnNewDocument", .params = .{ .identifier = "1" } });
        try ctx.expectSentResult(null, .{ .id = 22 });
    }

    {
        // Remove a non-existent identifier — should succeed silently
        try ctx.processMessage(.{ .id = 23, .method = "Page.removeScriptToEvaluateOnNewDocument", .params = .{ .identifier = "999" } });
        try ctx.expectSentResult(null, .{ .id = 23 });
    }

    {
        try ctx.processMessage(.{ .id = 34, .method = "Page.reload" });
        // wait for this event, which is sent after we've run the registered scripts
        try ctx.expectSentEvent("Page.frameNavigated", .{
            .frame = .{ .loaderId = "LID-0000000002" },
        }, .{});

        const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;

        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        const test_val = try ls.local.exec("window.__test2", null);
        try testing.expectEqual(2, try test_val.toI32());
    }
}

test "cdp.frame: navigateToHistoryEntry restores an entry of the same document in place" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-B3", .url = "hi.html", .target_id = "TID-B3-0000000".* });
    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;

    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec(
            \\window.__marker = 'kept';
            \\window.__pops = [];
            \\addEventListener('popstate', (e) => __pops.push(location.pathname + ' ' + JSON.stringify(e.state)));
            \\history.pushState({n: 1}, '', '/next');
            \\navigation.addEventListener('navigate', (e) => __pops.push(e.navigationType + ' ' + e.destination.index));
            \\navigation.addEventListener('navigatesuccess', () => __pops.push('success'));
        , null);
    }

    // Entry 1 is hi.html, entry 2 the pushState one. Going back to entry 1
    // must not reload the document: like history.back(), it restores the
    // entry in place and fires popstate, then answers at once.
    try ctx.processMessage(.{
        .id = 50,
        .method = "Page.navigateToHistoryEntry",
        .params = .{ .entryId = 1 },
    });
    try ctx.expectSentResult(null, .{ .id = 50 });

    try testing.expectEqualSlices(u8, "http://127.0.0.1:9582/src/browser/tests/hi.html", frame.url);
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        const v = try ls.local.exec("window.__marker + '|' + __pops.join(',')", null);
        try testing.expectEqualSlices(u8, "kept|traverse 0,/src/browser/tests/hi.html null,success", try v.toStringSlice());
    }
}

test "cdp.frame: getNavigationHistory + navigateToHistoryEntry" {
    var ctx = try testing.context();
    defer ctx.deinit();

    {
        // No browser context — should error.
        try ctx.processMessage(.{ .id = 10, .method = "Page.getNavigationHistory" });
        try ctx.expectSentError(-31998, "BrowserContextNotLoaded", .{ .id = 10 });
    }
    {
        try ctx.processMessage(.{ .id = 11, .method = "Page.navigateToHistoryEntry", .params = .{ .entryId = 0 } });
        try ctx.expectSentError(-31998, "BrowserContextNotLoaded", .{ .id = 11 });
    }

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-B2", .url = "cdp/dom1.html", .target_id = "TID-B2-0000000".* });
    const target = try testing.firstTarget(bc);

    // Build up history: dom1.html (from loadBrowserContext) → dom2.html → dom3.html.
    {
        try ctx.processMessage(.{
            .id = 20,
            .method = "Page.navigate",
            .params = .{ .url = "http://127.0.0.1:9582/src/browser/tests/cdp/dom2.html" },
        });
        try testing.waitForPage(bc);
    }
    {
        try ctx.processMessage(.{
            .id = 21,
            .method = "Page.navigate",
            .params = .{ .url = "http://127.0.0.1:9582/src/browser/tests/cdp/dom3.html" },
        });
        try testing.waitForPage(bc);
    }

    // Three entries (ids 1, 2, 3) — id 0 was the synthetic initial
    // about:blank entry that loadBrowserContext's navigation to dom1.html
    // replaced. currentIndex points at the most-recent.
    {
        try ctx.processMessage(.{ .id = 30, .method = "Page.getNavigationHistory" });
        try ctx.expectSentResult(.{
            .currentIndex = 2,
            .entries = &[_]NavigationEntry{
                .{
                    .id = 1,
                    .url = "http://127.0.0.1:9582/src/browser/tests/cdp/dom1.html",
                    .userTypedURL = "http://127.0.0.1:9582/src/browser/tests/cdp/dom1.html",
                    .title = "",
                    .transitionType = "other",
                },
                .{
                    .id = 2,
                    .url = "http://127.0.0.1:9582/src/browser/tests/cdp/dom2.html",
                    .userTypedURL = "http://127.0.0.1:9582/src/browser/tests/cdp/dom2.html",
                    .title = "",
                    .transitionType = "other",
                },
                .{
                    .id = 3,
                    .url = "http://127.0.0.1:9582/src/browser/tests/cdp/dom3.html",
                    .userTypedURL = "http://127.0.0.1:9582/src/browser/tests/cdp/dom3.html",
                    .title = "",
                    .transitionType = "other",
                },
            },
        }, .{ .id = 30 });
    }

    // Traverse back to the first entry.
    {
        try ctx.processMessage(.{
            .id = 40,
            .method = "Page.navigateToHistoryEntry",
            .params = .{ .entryId = 1 },
        });
        try testing.waitForPage(bc);

        const f = target.mainFrame() orelse unreachable;
        try testing.expectEqualSlices(u8, "http://127.0.0.1:9582/src/browser/tests/cdp/dom1.html", f.url);
    }

    // Traverse forward to the middle entry.
    {
        try ctx.processMessage(.{
            .id = 41,
            .method = "Page.navigateToHistoryEntry",
            .params = .{ .entryId = 2 },
        });
        try testing.waitForPage(bc);

        const f = target.mainFrame() orelse unreachable;
        try testing.expectEqualSlices(u8, "http://127.0.0.1:9582/src/browser/tests/cdp/dom2.html", f.url);
    }

    // Unknown entryId — InvalidParams.
    {
        try ctx.processMessage(.{
            .id = 42,
            .method = "Page.navigateToHistoryEntry",
            .params = .{ .entryId = 9999 },
        });
        try ctx.expectSentError(-31998, "InvalidParams", .{ .id = 42 });
    }
}

test "cdp.frame: history.pushState emits Page.navigatedWithinDocument" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9", .url = "hi.html", .target_id = "FID-000000000X".* });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;

    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec("history.pushState({}, '', '/next')", null);
    }

    // Same-document navigation must surface as Page.navigatedWithinDocument
    // (not a full Page.frameNavigated), carrying the new URL and the
    // history-API navigation type. The main frame is assigned the internal
    // id FID-0000000001.
    try ctx.expectSentEvent("Page.navigatedWithinDocument", .{
        .frameId = "FID-0000000001",
        .navigationType = "historyApi",
        .url = "http://127.0.0.1:9582/next",
    }, .{});
}

test "cdp.frame: a fragment navigation emits Page.navigatedWithinDocument" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9", .url = "hi.html", .target_id = "FID-000000000X".* });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;

    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec("location.hash = 'a'", null);
    }

    // Chrome reports location.hash (and same-document anchor clicks) as a
    // "fragment" navigation.
    try ctx.expectSentEvent("Page.navigatedWithinDocument", .{
        .frameId = "FID-0000000001",
        .navigationType = "fragment",
        .url = "http://127.0.0.1:9582/src/browser/tests/hi.html#a",
    }, .{});
}

test "cdp.frame: a same-document history traversal emits Page.navigatedWithinDocument" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9", .url = "hi.html", .target_id = "FID-000000000X".* });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;

    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec("history.pushState({}, '', '/next'); history.back()", null);
    }

    try ctx.expectSentEvent("Page.navigatedWithinDocument", .{
        .frameId = "FID-0000000001",
        .navigationType = "historyApi",
        .url = "http://127.0.0.1:9582/next",
    }, .{});
    // Going back to the pushState entry stays in the document. Chrome reports
    // a traversal as "fragment" whatever the entry's URL.
    try ctx.expectSentEvent("Page.navigatedWithinDocument", .{
        .frameId = "FID-0000000001",
        .navigationType = "fragment",
        .url = "http://127.0.0.1:9582/src/browser/tests/hi.html",
    }, .{});
}

test "cdp.frame: a fragment navigation to the current URL emits Page.navigatedWithinDocument" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9", .url = "hi.html", .target_id = "FID-000000000X".* });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;

    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        // Setting location.hash to the current fragment doesn't navigate, but
        // navigating to the current URL does.
        _ = try ls.local.exec("location.hash = 'a'; location.hash = 'a'; location.href = '#a'", null);
    }

    try expectNavigatedWithinDocument(&ctx, &.{
        "http://127.0.0.1:9582/src/browser/tests/hi.html#a",
        "http://127.0.0.1:9582/src/browser/tests/hi.html#a",
    });
}

test "cdp.frame: Page.navigate to a new fragment of the current URL stays in the document" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-NF", .session_id = "SID-NF", .target_id = "TID-NF-0000000".*, .url = "hi.html" });
    const target = try testing.firstTarget(bc);
    const live = target.mainPage() orelse unreachable;

    {
        const frame = target.mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec("window.kept = 1", null);
    }

    try ctx.processMessage(.{ .id = 60, .method = "Page.navigate", .params = .{ .url = "http://127.0.0.1:9582/src/browser/tests/hi.html#a" } });

    // Chrome answers a same-document navigation without a loaderId.
    try ctx.expectSentResult(.{ .frameId = "FID-0000000001" }, .{ .id = 60 });
    try ctx.expectSentEvent("Page.navigatedWithinDocument", .{
        .frameId = "FID-0000000001",
        .navigationType = "fragment",
        .url = "http://127.0.0.1:9582/src/browser/tests/hi.html#a",
    }, .{ .session_id = "SID-NF" });

    // No new page: the document, and its script state, stay.
    try testing.expectEqual(null, bc.session.replacementOf(live));
    try testing.expect(live == target.mainPage().?);
    const frame = target.mainFrame() orelse unreachable;
    try testing.expect(std.mem.endsWith(u8, frame.url, "/hi.html#a"));

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const v = try ls.local.exec("window.kept === 1 && location.hash === '#a'", null);
    try testing.expect(v.toBool());
}

test "cdp.frame: Page.navigatedWithinDocument precedes navigations from listeners" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9", .url = "hi.html", .target_id = "FID-000000000X".* });

    const frame = (try testing.firstTarget(bc)).mainFrame() orelse unreachable;

    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec(
            \\navigation.addEventListener('currententrychange', () => {
            \\  if (location.hash === '#a') location.hash = 'b';
            \\});
            \\navigation.addEventListener('navigatesuccess', () => {
            \\  location.hash = 'd';
            \\}, { once: true });
            \\location.hash = 'a';
            \\navigation.navigate('#c');
        , null);
    }

    try expectNavigatedWithinDocument(&ctx, &.{
        "http://127.0.0.1:9582/src/browser/tests/hi.html#a",
        "http://127.0.0.1:9582/src/browser/tests/hi.html#b",
        "http://127.0.0.1:9582/src/browser/tests/hi.html#c",
        "http://127.0.0.1:9582/src/browser/tests/hi.html#d",
    });
}

// The subset matcher can't check order or count; look at the events directly.
fn expectNavigatedWithinDocument(ctx: *testing.TestContext, expected: []const []const u8) !void {
    try ctx.expectSentEvent("Page.navigatedWithinDocument", .{ .url = expected[expected.len - 1] }, .{});

    var i: usize = 0;
    for (ctx.received.items) |received| {
        const method = received.object.get("method") orelse continue;
        if (!std.mem.eql(u8, method.string, "Page.navigatedWithinDocument")) continue;
        try testing.expect(i < expected.len);
        const url = received.object.get("params").?.object.get("url").?.string;
        try testing.expectEqualSlices(u8, expected[i], url);
        i += 1;
    }
    try testing.expectEqual(expected.len, i);
}

test "cdp.page: Page events reach the other sessions that enabled Page" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-PE", .session_id = "SID-PE", .url = "hi.html", .target_id = "FID-00000000PE".* });
    const target = try testing.firstTarget(bc);
    _ = try bc.attachSession(target, "SID-ON", null, &bc.cdp.link);
    _ = try bc.attachSession(target, "SID-OFF", null, &bc.cdp.link);
    try ctx.processMessage(.{ .id = 1, .method = "Page.enable", .sessionId = "SID-ON" });
    try ctx.processMessage(.{ .id = 2, .method = "Page.enable", .sessionId = "SID-OFF" });
    try ctx.processMessage(.{ .id = 3, .method = "Page.disable", .sessionId = "SID-OFF" });
    try ctx.expectSentResult(null, .{ .id = 3, .session_id = "SID-OFF" });

    const before = lp.datetime.floatTimestamp(.boot);
    {
        const frame = target.mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec("location.assign('http://127.0.0.1:65534/unreachable')", null);
    }
    // Outside the scope: the navigation destroys the page it's entered on.
    try testing.waitForPage(bc);

    const navigated = .{ .frame = .{ .url = "http://127.0.0.1:65534/unreachable" } };
    try ctx.expectSentEvent("Page.frameNavigated", navigated, .{ .session_id = "SID-PE" });
    try ctx.expectSentEvent("Page.frameNavigated", navigated, .{ .session_id = "SID-ON" });
    try ctx.expectSentEvent("Page.loadEventFired", null, .{ .session_id = "SID-ON" });
    const after = lp.datetime.floatTimestamp(.boot);

    // Like Chrome, the timestamp is MonotonicTime: seconds with a fraction.
    // Whole seconds could put it before the navigation started. The last
    // load is this navigation's; earlier ones are hi.html's.
    const load = try testing.lastSentEvent(&ctx, "Page.loadEventFired");
    const last_load = try testing.jsonFloat(load.get("timestamp").?);
    try testing.expect(last_load >= before and last_load <= after);

    // the primary gets them without enabling Page, a disabled session doesn't
    for (ctx.received.items) |msg| {
        const session_id = msg.object.get("sessionId") orelse continue;
        try testing.expect(std.mem.eql(u8, session_id.string, "SID-OFF") == false or msg.object.get("method") == null);
    }
}

test "cdp.page: javascriptDialogClosed follows each dialog with its answer" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .session_id = "SID-X", .url = "cdp/dialog.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    const frame_id = id.toFrameId(frame._frame_id);

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    // No answer saved: confirm() gets false.
    try ls.local.eval("confirm('c1')", null);
    try expectDialogEvents(&ctx, &frame_id, "c1", "", false, "");

    try ctx.processMessage(.{ .id = 1, .method = "LP.handleJavaScriptDialog", .params = .{ .accept = true } });
    try ls.local.eval("confirm('c2')", null);
    try expectDialogEvents(&ctx, &frame_id, "c2", "", true, "");

    try ctx.processMessage(.{ .id = 2, .method = "LP.handleJavaScriptDialog", .params = .{ .accept = true, .promptText = "typed" } });
    try ls.local.eval("prompt('p1', 'default')", null);
    try expectDialogEvents(&ctx, &frame_id, "p1", "default", true, "typed");

    // Accepted without promptText: prompt() returns its default text.
    try ctx.processMessage(.{ .id = 3, .method = "LP.handleJavaScriptDialog", .params = .{ .accept = true } });
    try ls.local.eval("prompt('p2', 'default')", null);
    try expectDialogEvents(&ctx, &frame_id, "p2", "default", true, "default");

    try ls.local.eval("prompt('p3', 'default')", null);
    try expectDialogEvents(&ctx, &frame_id, "p3", "default", false, "");

    try ctx.processMessage(.{ .id = 4, .method = "LP.handleJavaScriptDialog", .params = .{ .accept = true } });
    try ls.local.eval("alert('a1')", null);
    try expectDialogEvents(&ctx, &frame_id, "a1", "", true, "");
}

// The dialog's two events are the last messages sent: opening, then closed.
fn expectDialogEvents(ctx: *testing.TestContext, frame_id: []const u8, message: []const u8, default_prompt: []const u8, result: bool, user_input: []const u8) !void {
    // Waits for the opening event, which also reads the closed one.
    try ctx.expectSentEvent("Page.javascriptDialogOpening", .{ .message = message }, .{ .session_id = "SID-X" });
    const received = ctx.received.items;
    try testing.expect(received.len >= 2);

    const opening = received[received.len - 2].object;
    try testing.expectEqualSlices(u8, "Page.javascriptDialogOpening", opening.get("method").?.string);
    const opening_params = opening.get("params").?.object;
    try testing.expectEqualSlices(u8, message, opening_params.get("message").?.string);
    try testing.expectEqualSlices(u8, default_prompt, opening_params.get("defaultPrompt").?.string);
    try testing.expectEqualSlices(u8, frame_id, opening_params.get("frameId").?.string);

    const closed = received[received.len - 1].object;
    try testing.expectEqualSlices(u8, "Page.javascriptDialogClosed", closed.get("method").?.string);
    try testing.expectEqualSlices(u8, "SID-X", closed.get("sessionId").?.string);
    const params = closed.get("params").?.object;
    try testing.expectEqualSlices(u8, frame_id, params.get("frameId").?.string);
    try testing.expectEqual(result, params.get("result").?.bool);
    try testing.expectEqualSlices(u8, user_input, params.get("userInput").?.string);
}

test "cdp.frame: HTTP 204 and 205 document navigation keeps live document intact" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-204", .session_id = "SID-204", .target_id = "TID-204-000000".*, .url = "hi.html" });
    const target = try testing.firstTarget(bc);

    // Mutate live DOM state so we can prove 204/205 preserves the exact live document.
    {
        const f = target.mainFrame() orelse unreachable;
        var ls: js.Local.Scope = undefined;
        f.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec("window.__kept = 42; document.body.dataset.live = 'yes';", null);
    }

    for ([_][]const u8{ "/download_tool/no_content", "/status/205" }) |url| {
        {
            const f = target.mainFrame() orelse unreachable;
            var ls: js.Local.Scope = undefined;
            f.js.localScope(&ls);
            defer ls.deinit();
            const expr = try std.fmt.allocPrint(testing.arena_allocator, "location.href = '{s}'", .{url});
            _ = try ls.local.exec(expr, null);
        }
        try testing.waitForPage(bc);

        const f = target.mainFrame() orelse unreachable;
        try std.testing.expectEqualStrings("http://127.0.0.1:9582/src/browser/tests/hi.html", f.url);
        var ls: js.Local.Scope = undefined;
        f.js.localScope(&ls);
        defer ls.deinit();
        const ok = try ls.local.exec("window.__kept === 42 && document.body.dataset.live === 'yes'", null);
        try testing.expect(ok.toBool());
    }
}
