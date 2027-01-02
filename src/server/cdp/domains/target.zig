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

const id = @import("../id.zig");
const CDP = @import("../CDP.zig");
const Link = @import("../../Link.zig");

const URL = @import("../../../browser/URL.zig");
const js = @import("../../../browser/js/js.zig");

const log = lp.log;

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        getTargets,
        attachToTarget,
        attachToBrowserTarget,
        closeTarget,
        createBrowserContext,
        createTarget,
        detachFromTarget,
        disposeBrowserContext,
        getBrowserContexts,
        getTargetInfo,
        sendMessageToTarget,
        setAutoAttach,
        setDiscoverTargets,
        activateTarget,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .getTargets => return getTargets(cmd),
        .attachToTarget => return attachToTarget(cmd),
        .attachToBrowserTarget => return attachToBrowserTarget(cmd),
        .closeTarget => return closeTarget(cmd),
        .createBrowserContext => return createBrowserContext(cmd),
        .createTarget => return createTarget(cmd),
        .detachFromTarget => return detachFromTarget(cmd),
        .disposeBrowserContext => return disposeBrowserContext(cmd),
        .getBrowserContexts => return getBrowserContexts(cmd),
        .getTargetInfo => return getTargetInfo(cmd),
        .sendMessageToTarget => return sendMessageToTarget(cmd),
        .setAutoAttach => return setAutoAttach(cmd),
        .setDiscoverTargets => return setDiscoverTargets(cmd),
        .activateTarget => return cmd.sendResult(null, .{}),
    }
}

fn getTargets(cmd: *CDP.Command) !void {
    // If no context available, return an empty array.
    const bc = cmd.browser_context orelse {
        return cmd.sendResult(.{
            .targetInfos = [_]TargetInfo{},
        }, .{});
    };

    var infos: std.ArrayList(TargetInfo) = .empty;
    for (bc.targets.items) |target| {
        const info = targetInfo(target) orelse continue;
        try infos.append(cmd.arena, info);
    }
    return cmd.sendResult(.{ .targetInfos = infos.items }, .{});
}

fn targetInfo(target: *const CDP.Target) ?TargetInfo {
    const target_id = if (target.target_id) |*tid| tid else return null;
    const frame = target.mainFrame();
    return .{
        .targetId = target_id,
        .attached = target.session_id != null,
        .title = target.getTitle() orelse "",
        .url = target.getURL() orelse "about:blank",
        .browserContextId = target.bc.id,
        .openerId = if (target.opener_id) |*oid| oid else null,
        .openerFrameId = if (target.opener_frame_id) |*fid| fid else null,
        .canAccessOpener = if (frame) |f| f.window._opener != null else false,
    };
}

/// A popup a page opened. Drivers find the opener's page from openerId.
pub fn popupOpened(target: *CDP.Target) !void {
    const cdp = target.cdp;
    if (cdp.target_discover) {
        try cdp.sendEvent("Target.targetCreated", .{ .targetInfo = targetInfo(target).? }, .{});
    }
    if (cdp.target_auto_attach) {
        try doAttachtoTarget(cdp, target, &cdp.link);
    }
}

/// Clients such as Browser Use track a tab's URL and title only through this
/// event, as Chrome sends it whenever either changes.
pub fn sendTargetInfoChanged(target: *const CDP.Target, frame_id: u32) !void {
    if (!target.cdp.target_discover) return;
    const main = target.mainFrame() orelse return;
    if (main._frame_id != frame_id) return;
    const info = targetInfo(target) orelse return;
    try target.cdp.sendEvent("Target.targetInfoChanged", .{ .targetInfo = info }, .{});
}

fn getBrowserContexts(cmd: *CDP.Command) !void {
    var browser_context_ids: []const []const u8 = undefined;
    if (cmd.browser_context) |bc| {
        browser_context_ids = &.{bc.id};
    } else {
        browser_context_ids = &.{};
    }

    return cmd.sendResult(.{
        .browserContextIds = browser_context_ids,
    }, .{});
}

fn createBrowserContext(cmd: *CDP.Command) !void {
    const params = try cmd.params(struct {
        disposeOnDetach: bool = false,
        proxyServer: ?[:0]const u8 = null,
        proxyBypassList: ?[]const u8 = null,
        originsWithUniversalNetworkAccess: ?[]const []const u8 = null,
    });
    if (params) |p| {
        if (p.disposeOnDetach or p.proxyBypassList != null or p.originsWithUniversalNetworkAccess != null) {
            log.debug(.not_implemented, "Target.createBrowserContext", .{ .disposeOnDetach = p.disposeOnDetach, .has_proxyBypassList = p.proxyBypassList != null, .has_originsWithUniversalNetworkAccess = p.originsWithUniversalNetworkAccess != null });
        }
    }

    const bc = cmd.createBrowserContext() catch |err| switch (err) {
        error.AlreadyExists => return cmd.sendError(-32000, "Cannot have more than one browser context at a time", .{}),
        else => return err,
    };

    if (params) |p| {
        if (p.proxyServer) |proxy| {
            // For now the http client is not in the browser context so we assume there is just 1.
            try cmd.cdp.browser.http_client.changeProxy(proxy);
            bc.http_proxy_changed = true;
        }
    }

    return cmd.sendResult(.{
        .browserContextId = bc.id,
    }, .{});
}

fn disposeBrowserContext(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        browserContextId: []const u8,
    })) orelse return error.InvalidParams;

    const bc = cmd.browser_context orelse return sendContextNotFound(cmd, params.browserContextId);
    if (std.mem.eql(u8, bc.id, params.browserContextId) == false) {
        return sendContextNotFound(cmd, params.browserContextId);
    }

    // Disposing a context closes its targets; drivers wait on those events.
    // closeTarget removes the target from bc.targets.
    while (bc.targets.items.len > 0) {
        try bc.closeTarget(bc.targets.items[0]);
    }
    cmd.cdp.disposeBrowserContext();
    try cmd.sendResult(null, .{});
}

fn sendContextNotFound(cmd: *CDP.Command, context_id: []const u8) !void {
    const message = try std.fmt.allocPrint(cmd.arena, "Failed to find context with id {s}", .{context_id});
    return cmd.sendError(-32000, message, .{});
}

fn createTarget(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        url: [:0]const u8 = "about:blank",
        // width: ?u64 = null,
        // height: ?u64 = null,
        browserContextId: ?[]const u8 = null,
        // enableBeginFrameControl: bool = false,
        // newWindow: bool = false,
        // background: bool = false,
        // forTab: ?bool = null,
    })) orelse return error.InvalidParams;

    const bc = cmd.browser_context orelse cmd.createBrowserContext() catch |err| switch (err) {
        error.AlreadyExists => unreachable,
        else => return err,
    };

    if (params.browserContextId) |param_browser_context_id| {
        if (std.mem.eql(u8, param_browser_context_id, bc.id) == false) {
            return error.UnknownBrowserContextId;
        }
    }

    if (bc.targets.items.len >= CDP.Target.max_targets) {
        const message = try cmd.arena.print("Cannot have more than {d} targets at a time", .{CDP.Target.max_targets});
        return cmd.sendError(-32000, message, .{});
    }

    // Creating the page creates its target, see BrowserContext.onFrameCreated.
    const page = try bc.session.createPage();
    const frame = page.frame().?;
    const target = bc.findTargetByRootFrameId(page.frame_id) orelse {
        // TODO we keep the assert in release builds, but this should only fail on
        // OOM in BrowserContext.onFrameCreated (the notification dispatch logs its
        // error instead of returning it), and we generally don't handle OOMs. Move
        // it to debug builds only later; release would then close `page` and return
        // an error.
        lp.assert(false, "CDP.target.createTarget no target", .{ .frame_id = page.frame_id });
    };

    // the target_id == the frame_id of the "root" frame
    target.target_id = id.toFrameId(page.frame_id);
    const target_id = &target.target_id.?;
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        const aux_data = try cmd.arena.print("{{\"isDefault\":true,\"type\":\"default\",\"frameId\":\"{s}\"}}", .{target_id});
        try bc.inspector().contextCreated(
            target.group_id,
            &ls.local,
            "",
            "", // @ZIGDOM
            // try frame.origin(arena),
            aux_data,
            true,
        );
    }

    // change CDP state
    target.security_origin = "://";
    target.secure_context_type = "InsecureScheme";

    // send targetCreated event
    // TODO: should this only be sent when Target.setDiscoverTargets
    // has been enabled?
    try cmd.sendEvent("Target.targetCreated", .{
        .targetInfo = TargetInfo{
            .attached = false,
            .targetId = target_id,
            .title = "",
            .browserContextId = bc.id,
            .url = "about:blank",
        },
    }, .{});

    // attach to the target only if auto attach is set (by the browser's own
    // connection, whoever created the target)
    if (cmd.cdp.target_auto_attach) {
        try doAttachtoTarget(cmd.cdp, target, &cmd.cdp.link);
    }

    // The new page is already at about:blank. Navigate for any other URL,
    // including about:blank with a query or a fragment.
    if (std.mem.eql(u8, "about:blank", params.url) == false) {
        const encoded_url = try URL.resolveNavigation(cmd.arena, params.url, .{});
        try frame.navigate(
            encoded_url,
            .{ .reason = .address_bar, .kind = .{ .push = null } },
        );
    }

    try cmd.sendResult(.{
        .targetId = target_id,
    }, .{});
}

// The target the client knows by `target_id`. When there's none, the error
// is the one of the single-target code: TargetNotLoaded when no target was
// reported to the client yet, else UnknownTargetId.
fn resolveTarget(bc: *const CDP.BrowserContext, target_id: []const u8) !*CDP.Target {
    if (bc.findTarget(target_id)) |target| {
        return target;
    }
    for (bc.targets.items) |target| {
        if (target.target_id != null) {
            return error.UnknownTargetId;
        }
    }
    return error.TargetNotLoaded;
}

fn attachToTarget(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        targetId: []const u8,
        flatten: bool = true,
    })) orelse return error.InvalidParams;

    // Puppeteer attaches to the discovered browser by targetId, rather than
    // using Target.attachToBrowserTarget as Playwright does.
    if (std.mem.eql(u8, params.targetId, browser_target_id)) {
        return attachToBrowserTarget(cmd);
    }

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const target = try resolveTarget(bc, params.targetId);

    // The first attach becomes the page's primary session, which all
    // Page/Network/... events are emitted to. Later attaches — e.g.
    // Playwright's browserContext.newCDPSession(page), sent through its
    // browser session while the page session is live — get a distinct
    // auxiliary session so they don't collide with the primary one.
    if (target.session_id == null) {
        try doAttachtoTarget(cmd.cdp, target, cmd.link);
        return cmd.sendResult(.{ .sessionId = target.session_id }, .{});
    }

    // attachedToTarget is sent to the parent session. Use the message's own
    // sessionId, not cmd.routing_session_id: a message wrapped by
    // Target.sendMessageToTarget has none, so the event is sent with no
    // sessionId, where that client reads it. Events are never wrapped, so
    // an event with the wrapped session's id would be missed.
    const parent_id = if (cmd.input.session_id) |session_id|
        cmd.cdp.resolveSessionId(session_id) orelse return error.UnknownSessionId
    else
        null;
    const session = try bc.attachSession(target, cmd.cdp.session_id_gen.next(), parent_id, cmd.link);

    try cmd.sendEvent("Target.attachedToTarget", AttachToTarget{
        .sessionId = session.id,
        .targetInfo = targetInfo(target).?,
    }, .{ .session_id = parent_id, .link = cmd.link });

    return cmd.sendResult(.{ .sessionId = session.id }, .{});
}

fn attachToBrowserTarget(cmd: *CDP.Command) !void {
    const cdp = cmd.cdp;
    // As in Chrome, each call opens a session of its own. Browser-target
    // sessions are independent from page-target sessions and can be created
    // before a browser context exists.
    const arena = cdp.browser_session_arena.allocator();
    const session_id = try arena.dupe(u8, cdp.browser_session_id_gen.next());
    const parent_id = if (cmd.input.session_id) |parent| try arena.dupe(u8, parent) else null;
    try cdp.browser_sessions.put(cdp.allocator, session_id, parent_id);

    try cmd.sendEvent("Target.attachedToTarget", AttachToTarget{
        .sessionId = session_id,
        .targetInfo = browserTargetInfo(),
    }, .{ .session_id = parent_id, .link = cmd.link });

    return cmd.sendResult(.{ .sessionId = session_id }, .{});
}

fn closeTarget(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        targetId: []const u8,
    })) orelse return error.InvalidParams;

    if (cmd.cdp.startup_target == .attached and std.mem.eql(u8, params.targetId, startup_target_id)) {
        return closeStartupTarget(cmd, .{ .success = true });
    }

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const target = try resolveTarget(bc, params.targetId);

    try cmd.sendResult(.{ .success = true }, .{});
    try bc.closeTarget(target);
}

const startup_target_id = "TID-STARTUP";

/// Closes the STARTUP placeholder page, which Playwright lists as the first
/// page of its default context: page.close() settles on its detach, as for
/// a real target (see Target.close). Target.closeTarget and Page.close on
/// the STARTUP session, each answered with its own `result`.
pub fn closeStartupTarget(cmd: *CDP.Command, result: anytype) !void {
    const cdp = cmd.cdp;
    if (cdp.startup_target != .attached) {
        return error.TargetNotLoaded;
    }
    cdp.startup_target = .closed;

    try cmd.sendResult(result, .{});
    try cmd.sendEvent("Target.detachedFromTarget", .{
        .targetId = startup_target_id,
        .sessionId = "STARTUP",
    }, .{});
    try cmd.sendEvent("Target.targetDestroyed", .{ .targetId = startup_target_id }, .{});
}

fn getTargetInfo(cmd: *CDP.Command) !void {
    const Params = struct {
        targetId: ?[]const u8 = null,
    };
    const params = (try cmd.params(Params)) orelse Params{};

    if (params.targetId) |param_target_id| {
        if (std.mem.eql(u8, param_target_id, browser_target_id)) {
            return cmd.sendResult(.{ .targetInfo = browserTargetInfo() }, .{});
        }
        const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
        const target = try resolveTarget(bc, param_target_id);
        return cmd.sendResult(.{ .targetInfo = targetInfo(target).? }, .{});
    }

    // Like Chrome, describe the target of the session the command came
    // through. Clients such as Playwright's CDPSession find their page this way.
    if (cmd.browser_context) |bc| {
        if (cmd.routing_session_id) |session_id| {
            if (bc.attached_sessions.get(session_id)) |attached| {
                return cmd.sendResult(.{ .targetInfo = targetInfo(attached.target).? }, .{});
            }
        }
    }

    return cmd.sendResult(.{ .targetInfo = browserTargetInfo() }, .{});
}

fn sendMessageToTarget(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        message: []const u8,
        sessionId: []const u8,
    })) orelse return error.InvalidParams;

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    if (bc.targets.items.len == 0) {
        return error.TargetNotLoaded;
    }
    if (bc.attached_sessions.contains(params.sessionId) == false) {
        return error.UnknownSessionId;
    }

    var aw = std.Io.Writer.Allocating.init(cmd.arena);
    cmd.cdp.dispatch(cmd.arena, .{ .capture = &aw.writer }, cmd.link, params.message, params.sessionId) catch |err| {
        log.debug(.cdp, "internal dispatch error", .{ .err = err, .id = cmd.input.id, .message = params.message });
        return err;
    };

    try cmd.sendEvent("Target.receivedMessageFromTarget", .{
        .message = aw.written(),
        .sessionId = params.sessionId,
    }, .{ .link = cmd.link });
}

// The session a Target.detachFromTarget is for.
const DetachSession = union(enum) {
    // its id
    browser: []const u8,
    page: *CDP.BrowserContext.AttachedSession,
};

fn detachSession(cmd: *const CDP.Command) !?DetachSession {
    const Params = struct {
        sessionId: ?[]const u8 = null,
        targetId: ?[]const u8 = null,
    };
    const params = (try cmd.params(Params)) orelse Params{};

    if (params.sessionId) |session_id| {
        if (cmd.cdp.browser_sessions.getKey(session_id)) |key| {
            return .{ .browser = key };
        }
    }

    const bc = cmd.browser_context orelse return null;

    // Without a sessionId, detach the target's primary session (if any).
    // Without a targetId either, the target is the command's: the one of
    // the session it was sent through, else the first one.
    const requested = blk: {
        // params.sessionId is set, ignore targetId.
        if (params.sessionId) |session_id| {
            break :blk session_id;
        }

        if (params.targetId) |target_id| {
            const target = try resolveTarget(bc, target_id);
            break :blk target.session_id;
        }

        const target = cmd.target() catch break :blk null;
        break :blk target.session_id;
    } orelse return null;

    const session = bc.attached_sessions.get(requested) orelse return error.UnknownSessionId;
    if (session.link != cmd.link) {
        // another connection's (via -experimental-features sharedbrowser)
        return error.UnknownSessionId;
    }
    return .{ .page = session };
}

fn detachFromTarget(cmd: *CDP.Command) !void {
    const detaching = (try detachSession(cmd)) orelse return cmd.sendResult(null, .{});
    switch (detaching) {
        // A browser session detaches alone: the other sessions keep working.
        .browser => |session_id| {
            cmd.cdp.browser_fetch.disableForSession(session_id);
            const kv = cmd.cdp.browser_sessions.fetchSwapRemove(session_id).?;
            try cmd.sendEvent("Target.detachedFromTarget", .{
                .sessionId = session_id,
            }, .{ .session_id = kv.value, .link = cmd.link });
        },
        .page => |session| {
            const session_id = session.id;
            session.target.fetchDisableForSession(session_id);
            try cmd.sendEvent("Target.detachedFromTarget", .{
                .sessionId = session_id,
            }, .{ .session_id = session.parent_id, .link = session.link });
            _ = cmd.browser_context.?.detachSession(session_id);
        },
    }
    return cmd.sendResult(null, .{});
}

// The part of a detachFromTarget that can run during a sync wait, see
// CDP.onDeferred.
pub fn releaseDetachingFetch(cmd: *const CDP.Command) void {
    // an error is the client's to get, when the command runs
    const detaching = (detachSession(cmd) catch return) orelse return;
    switch (detaching) {
        .browser => |session_id| cmd.cdp.browser_fetch.disableForSession(session_id),
        .page => |session| session.target.fetchDisableForSession(session.id),
    }
}

fn setDiscoverTargets(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        discover: bool,
        filter: ?[]const TargetFilter = null,
    })) orelse return error.InvalidParams;

    cmd.cdp.target_discover = params.discover and filterIncludesPage(params.filter);
    // The default CDP filter excludes browser targets. An explicit filter
    // such as Puppeteer's [{}] can opt in to the browser, even before a
    // context exists.
    const discover_browser = params.discover and if (params.filter) |filter| filterIncludes(filter, "browser") else false;
    if (discover_browser and !cmd.cdp.browser_target_discover) {
        try cmd.sendEvent("Target.targetCreated", .{ .targetInfo = browserTargetInfo() }, .{ .session_id = cmd.input.session_id, .link = cmd.link });
    }
    cmd.cdp.browser_target_discover = discover_browser;
    return cmd.sendResult(null, .{});
}

/// One entry of Target.setAutoAttach's `filter`: `type`
/// selects the target type it matches (absent matches any
/// type), `exclude` turns the entry into an exclusion.
const TargetFilter = struct {
    type: ?[]const u8 = null,
    exclude: bool = false,
};

/// Does the client's target filter include page targets?
/// Entries are checked in order: the first entry matching the
/// target type decides; an absent type matches any type.
fn filterIncludesPage(filter: ?[]const TargetFilter) bool {
    return filterIncludes(filter orelse return true, "page");
}

fn filterIncludes(filter: []const TargetFilter, target_type: []const u8) bool {
    for (filter) |f| {
        const t = f.type orelse return !f.exclude;
        if (std.mem.eql(u8, t, target_type)) return !f.exclude;
    }
    return false;
}

fn setAutoAttach(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        autoAttach: bool,
        waitForDebuggerOnStart: bool,
        flatten: bool = true,
        filter: ?[]const TargetFilter = null,
    })) orelse return error.InvalidParams;

    // Sent on a page session, it's about the page's own children (iframes,
    // workers), which aren't targets here. Only the browser-level call
    // decides whether new pages are auto-attached: chromedp sends it on its
    // first tab, then attaches each new tab itself.
    if (cmd.routing_session_id) |session_id| {
        if (cmd.browser_context) |bc| {
            if (bc.attached_sessions.contains(session_id)) {
                return cmd.sendResult(null, .{});
            }
        }
    }

    // set a flag to send Target.attachedToTarget events
    cmd.cdp.target_auto_attach = params.autoAttach;

    if (cmd.cdp.target_auto_attach == false) {
        // detach from all currently attached targets.
        if (cmd.browser_context) |bc| {
            for (bc.targets.items) |target| {
                const session_id = target.session_id orelse continue;
                target.fetchDisableForSession(session_id);
                try cmd.sendEvent("Target.detachedFromTarget", .{
                    .sessionId = session_id,
                }, .{ .link = cmd.cdp.linkFor(session_id) });
                _ = bc.detachSession(session_id);
            }
        }
        try cmd.sendResult(null, .{});
        return;
    }

    // autoAttach is set to true, we must attach to all existing targets.
    if (cmd.browser_context) |bc| {
        for (bc.targets.items) |target| {
            if (target.target_id != null) {
                continue;
            }
            if (target.mainFrame()) |frame| {
                // the target_id == the frame_id of the "root" frame
                target.target_id = id.toFrameId(frame._frame_id);
                try doAttachtoTarget(cmd.cdp, target, cmd.link);
            }
        }
        try cmd.sendResult(null, .{});
        return;
    }

    // This is a hack. Puppeteer, and probably others, expect the Browser to
    // automatically started creating targets. Things like an empty tab, or
    // a blank frame. And they block until this happens. So we send an event
    // telling them that they've been attached to our Browser. Hopefully, the
    // first thing they'll do is create a real BrowserContext and progress from
    // there.
    // This hack requires the main cdp dispatch handler to special case
    // messages from this "STARTUP" session.
    //
    // A client that excluded page targets from auto-attach
    // (puppeteer does) must not hear about this placeholder:
    // navigating it would land on the page-less STARTUP session.
    //
    // Once the client closed the placeholder, it stays closed.
    if (filterIncludesPage(params.filter) and cmd.cdp.startup_target != .closed) {
        cmd.cdp.startup_target = .attached;
        try cmd.sendEvent("Target.attachedToTarget", AttachToTarget{
            .sessionId = "STARTUP",
            .targetInfo = TargetInfo{
                .type = "page",
                .targetId = startup_target_id,
                .title = "",
                .url = "about:blank",
                .browserContextId = "BID-STARTUP",
            },
        }, .{});
    }

    try cmd.sendResult(null, .{});
}

// Attaches `link`, the connection that asked or the one auto-attaching.
fn doAttachtoTarget(cdp: *CDP, target: *CDP.Target, link: *Link) !void {
    const parent_id = target.session_id;

    if (target.session_id == null) {
        // extra_headers should not be kept on a new frame or tab
        target.extra_headers.clearRetainingCapacity();
        _ = try target.attachPrimarySession(cdp.session_id_gen.next(), link);
    }

    try cdp.sendEvent("Target.attachedToTarget", AttachToTarget{
        .sessionId = target.session_id.?,
        .targetInfo = targetInfo(target).?,
    }, .{ .session_id = parent_id, .link = link });
}

const AttachToTarget = struct {
    sessionId: []const u8,
    targetInfo: TargetInfo,
    waitingForDebugger: bool = false,
};

const browser_target_id = "browser";

fn browserTargetInfo() TargetInfo {
    return .{
        .targetId = browser_target_id,
        .title = "",
        .url = "",
        .type = "browser",
    };
}

const TargetInfo = struct {
    url: []const u8,
    title: []const u8,
    targetId: []const u8,
    attached: bool = true,
    type: []const u8 = "page",
    canAccessOpener: bool = false,
    openerId: ?[]const u8 = null,
    openerFrameId: ?[]const u8 = null,
    browserContextId: ?[]const u8 = null,
};

const testing = @import("../testing.zig");
test "cdp.target: getBrowserContexts" {
    var ctx = try testing.context();
    defer ctx.deinit();

    // {
    //     // no browser context
    //     try ctx.processMessage(.{.id = 4, .method = "Target.getBrowserContexts"});

    //     try ctx.expectSentResult(.{
    //         .browserContextIds = &.{},
    //     }, .{ .id = 4, .session_id = null });
    // }

    {
        // with a browser context
        _ = try ctx.loadBrowserContext(.{ .id = "BID-X" });
        try ctx.processMessage(.{ .id = 5, .method = "Target.getBrowserContexts" });

        try ctx.expectSentResult(.{
            .browserContextIds = &.{"BID-X"},
        }, .{ .id = 5, .session_id = null });
    }
}

test "cdp.target: createBrowserContext" {
    var ctx = try testing.context();
    defer ctx.deinit();

    {
        try ctx.processMessage(.{ .id = 4, .method = "Target.createBrowserContext" });
        try ctx.expectSentResult(.{
            .browserContextId = ctx.cdp().browser_context.?.id,
        }, .{ .id = 4, .session_id = null });
    }

    {
        // we already have one now
        try ctx.processMessage(.{ .id = 5, .method = "Target.createBrowserContext" });
        try ctx.expectSentError(-32000, "Cannot have more than one browser context at a time", .{ .id = 5 });
    }
}

test "cdp.target: disposeBrowserContext" {
    var ctx = try testing.context();
    defer ctx.deinit();

    {
        try ctx.processMessage(.{ .id = 7, .method = "Target.disposeBrowserContext" });
        try ctx.expectSentError(-31998, "InvalidParams", .{ .id = 7 });
    }

    {
        try ctx.processMessage(.{
            .id = 8,
            .method = "Target.disposeBrowserContext",
            .params = .{ .browserContextId = "BID-10" },
        });
        try ctx.expectSentError(-32000, "Failed to find context with id BID-10", .{ .id = 8 });
    }

    {
        _ = try ctx.loadBrowserContext(.{ .id = "BID-20" });
        try ctx.processMessage(.{
            .id = 9,
            .method = "Target.disposeBrowserContext",
            .params = .{ .browserContextId = "BID-20" },
        });
        try ctx.expectSentResult(null, .{ .id = 9 });
        try testing.expectEqual(null, ctx.cdp().browser_context);
    }
}

test "cdp.target: disposeBrowserContext detaches target sessions" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.processMessage(.{ .id = 2, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const target = try testing.firstTarget(bc);
    const target_id = target.target_id.?;
    const context_id = try testing.arena_allocator.dupe(u8, bc.id);
    const primary_id = try testing.arena_allocator.dupe(u8, target.session_id.?);
    try ctx.processMessage(.{ .id = 3, .method = "Target.attachToBrowserTarget" });
    try ctx.processMessage(.{
        .id = 4,
        .method = "Target.attachToTarget",
        .sessionId = "BSID-1",
        .params = .{ .targetId = target_id },
    });
    // the primary is attached first, the auxiliary session after it
    try testing.expectEqual(2, bc.attached_sessions.count());
    const auxiliary_id = try testing.arena_allocator.dupe(u8, bc.attached_sessions.keys()[1]);

    try ctx.processMessage(.{
        .id = 5,
        .method = "Target.disposeBrowserContext",
        .params = .{ .browserContextId = context_id },
    });
    // Playwright waits for detachedFromTarget to resolve Page.closedPromise,
    // even if Target.disposeBrowserContext itself has already replied.
    try ctx.expectSentEvent("Target.detachedFromTarget", .{
        .targetId = target_id,
        .sessionId = auxiliary_id,
        .reason = "Render process gone.",
    }, .{ .session_id = "BSID-1" });
    try ctx.expectSentEvent("Target.detachedFromTarget", .{
        .targetId = target_id,
        .sessionId = primary_id,
        .reason = "Render process gone.",
    }, .{});
    try ctx.expectSentEvent("Target.targetDestroyed", .{ .targetId = target_id }, .{});
    try ctx.expectSentResult(null, .{ .id = 5 });
    try testing.expectEqual(null, ctx.cdp().browser_context);

    // The connection remains usable; stale target/session IDs are not reused.
    try ctx.processMessage(.{ .id = 6, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const new_target = try testing.firstTarget(&ctx.cdp().browser_context.?);
    try testing.expect(!std.mem.eql(u8, &target_id, &new_target.target_id.?));
    try testing.expect(!std.mem.eql(u8, primary_id, new_target.session_id.?));
}

test "cdp.target: disposeBrowserContext destroys an unattached target" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const target = try testing.firstTarget(bc);
    const target_id = target.target_id.?;
    const context_id = try testing.arena_allocator.dupe(u8, bc.id);

    // An invalid context ID must leave the live target untouched.
    try ctx.processMessage(.{ .id = 2, .method = "Target.disposeBrowserContext", .params = .{ .browserContextId = "BID-UNKNOWN" } });
    try ctx.expectSentError(-32000, "Failed to find context with id BID-UNKNOWN", .{ .id = 2 });
    try ctx.expectSentCount(3);
    try testing.expectEqual(&target_id, target.target_id.?);

    try ctx.processMessage(.{ .id = 3, .method = "Target.disposeBrowserContext", .params = .{ .browserContextId = context_id } });
    try ctx.expectSentEvent("Target.targetDestroyed", .{ .targetId = target_id }, .{ .index = 3 });
    try ctx.expectSentResult(null, .{ .id = 3, .index = 4 });
    try ctx.expectSentCount(5);
}

test "cdp.target: disposeBrowserContext after closeTarget does not repeat events" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const target_id = (try testing.firstTarget(bc)).target_id.?;
    const context_id = try testing.arena_allocator.dupe(u8, bc.id);

    try ctx.processMessage(.{ .id = 2, .method = "Target.closeTarget", .params = .{ .targetId = target_id } });
    try ctx.expectSentEvent("Target.targetDestroyed", .{ .targetId = target_id }, .{ .index = 3 });
    try ctx.expectSentCount(4);
    try ctx.processMessage(.{ .id = 3, .method = "Target.disposeBrowserContext", .params = .{ .browserContextId = context_id } });
    try ctx.expectSentResult(null, .{ .id = 3, .index = 4 });
    try ctx.expectSentCount(5);
}

// Issue #2472: CDP target IDs (`FID-{d:0>10}`) must stay unique for the
// lifetime of a CDP connection. Before the fix, `Session.frame_id_gen`
// reset to 0 on `tearDownActivePage` AND fresh sessions also started
// from 0, so the second `Target.createTarget` after a dispose re-issued
// the same `FID-0000000001` and Playwright clients tripped on
// `Duplicate target FID-...`. The counter now lives on `Browser` and is
// monotonic across BrowserContexts.
test "cdp.target: createTarget assigns unique IDs across BrowserContexts (issue #2472)" {
    var ctx = try testing.context();
    defer ctx.deinit();

    // Cycle 1: create context + target, capture the assigned target_id.
    try ctx.processMessage(.{
        .id = 1,
        .method = "Target.createTarget",
        .params = .{ .url = "about:blank" },
    });
    const target_id_1 = (try testing.firstTarget(&ctx.cdp().browser_context.?)).target_id.?;
    const bc_id_1 = ctx.cdp().browser_context.?.id;

    // Dispose the first context.
    try ctx.processMessage(.{
        .id = 2,
        .method = "Target.disposeBrowserContext",
        .params = .{ .browserContextId = bc_id_1 },
    });
    try testing.expectEqual(null, ctx.cdp().browser_context);

    // Cycle 2: create another context + target. The new target_id must
    // differ from cycle 1's -- duplicates here are exactly what Playwright
    // asserts on with `Duplicate target FID-...`.
    try ctx.processMessage(.{
        .id = 3,
        .method = "Target.createTarget",
        .params = .{ .url = "about:blank" },
    });
    const target_id_2 = (try testing.firstTarget(&ctx.cdp().browser_context.?)).target_id.?;

    try testing.expect(!std.mem.eql(u8, &target_id_1, &target_id_2));
}

test "cdp.target: createTarget" {
    {
        var ctx = try testing.context();
        defer ctx.deinit();
        try ctx.processMessage(.{ .id = 10, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });

        // should create a browser context
        const bc = &ctx.cdp().browser_context.?;
        try ctx.expectSentEvent("Target.targetCreated", .{ .targetInfo = .{ .url = "about:blank", .title = "", .attached = false, .type = "page", .canAccessOpener = false, .browserContextId = bc.id, .targetId = (try testing.firstTarget(bc)).target_id.? } }, .{});
    }

    {
        var ctx = try testing.context();
        defer ctx.deinit();
        // active auto attach to get the Target.attachedToTarget event.
        try ctx.processMessage(.{ .id = 9, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
        try ctx.processMessage(.{ .id = 10, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });

        // should create a browser context
        const bc = &ctx.cdp().browser_context.?;
        const target = try testing.firstTarget(bc);
        try ctx.expectSentEvent("Target.targetCreated", .{ .targetInfo = .{ .url = "about:blank", .title = "", .attached = false, .type = "page", .canAccessOpener = false, .browserContextId = bc.id, .targetId = target.target_id.? } }, .{});
        try ctx.expectSentEvent("Target.attachedToTarget", .{ .sessionId = target.session_id.?, .targetInfo = .{ .url = "about:blank", .title = "", .attached = true, .type = "page", .canAccessOpener = false, .browserContextId = bc.id, .targetId = target.target_id.? } }, .{});
    }

    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9" });
    {
        try ctx.processMessage(.{ .id = 10, .method = "Target.createTarget", .params = .{ .browserContextId = "BID-8" } });
        try ctx.expectSentError(-31998, "UnknownBrowserContextId", .{ .id = 10 });
    }

    {
        try ctx.processMessage(.{ .id = 10, .method = "Target.createTarget", .params = .{ .browserContextId = "BID-9" } });
        const target = try testing.firstTarget(bc);
        try testing.expectEqual(true, target.target_id != null);
        try ctx.expectSentResult(.{ .targetId = target.target_id.? }, .{ .id = 10 });
        try ctx.expectSentEvent("Target.targetCreated", .{ .targetInfo = .{ .url = "about:blank", .title = "", .attached = false, .type = "page", .canAccessOpener = false, .browserContextId = "BID-9", .targetId = target.target_id.? } }, .{});
    }
}

// A freshly created blank target (the default CDP Target.createTarget) is
// left unnavigated until a real navigation happens, so Navigation._entries
// is empty. Reading history.state/navigation.currentEntry there used to hit
// the hard `lp.assert(len > 0, ...)` in Navigation.getCurrentEntry and crash
// the whole process instead of just failing the one command.
test "cdp.target: history.state on freshly created blank target doesn't crash" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 40, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.processMessage(.{ .id = 41, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const session_id = (try testing.firstTarget(bc)).session_id.?;

    try ctx.processMessage(.{ .id = 42, .method = "Runtime.enable", .sessionId = session_id });
    try ctx.processMessage(.{ .id = 43, .method = "Runtime.evaluate", .sessionId = session_id, .params = .{
        .expression = "history.state",
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "object", .subtype = "null", .value = null } }, .{ .id = 43 });
}

test "cdp.target: navigation.currentEntry on freshly created blank target doesn't crash" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 40, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.processMessage(.{ .id = 41, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const session_id = (try testing.firstTarget(bc)).session_id.?;

    try ctx.processMessage(.{ .id = 42, .method = "Runtime.enable", .sessionId = session_id });
    try ctx.processMessage(.{ .id = 43, .method = "Runtime.evaluate", .sessionId = session_id, .params = .{
        .expression = "navigation.currentEntry.url",
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "about:blank" } }, .{ .id = 43 });
}

test "cdp.target: discover browser target respects filters and does not repeat" {
    var ctx = try testing.context();
    defer ctx.deinit();

    // The CDP default filter excludes browser targets.
    try ctx.processMessage(.{ .id = 1, .method = "Target.setDiscoverTargets", .params = .{ .discover = true } });
    try ctx.expectSentResult(null, .{ .id = 1, .index = 0 });

    try ctx.processMessage(.{ .id = 2, .method = "Target.setDiscoverTargets", .params = .{
        .discover = true,
        .filter = [_]TargetFilter{ .{ .type = "browser", .exclude = true }, .{} },
    } });
    try ctx.expectSentResult(null, .{ .id = 2, .index = 1 });

    // Puppeteer opts into every target type with filter: [{}].
    const all = [_]TargetFilter{.{}};
    const info = .{ .targetId = "browser", .type = "browser", .title = "", .url = "", .attached = true, .canAccessOpener = false };
    try ctx.processMessage(.{ .id = 3, .method = "Target.setDiscoverTargets", .params = .{ .discover = true, .filter = all } });
    try ctx.expectSentEvent("Target.targetCreated", .{ .targetInfo = info }, .{ .index = 2 });
    try ctx.expectSentResult(null, .{ .id = 3, .index = 3 });

    try ctx.processMessage(.{ .id = 4, .method = "Target.setDiscoverTargets", .params = .{ .discover = true, .filter = all } });
    try ctx.expectSentResult(null, .{ .id = 4, .index = 4 });

    try ctx.processMessage(.{ .id = 5, .method = "Target.setDiscoverTargets", .params = .{ .discover = false } });
    try ctx.expectSentResult(null, .{ .id = 5, .index = 5 });
    try ctx.processMessage(.{ .id = 6, .method = "Target.setDiscoverTargets", .params = .{ .discover = true, .filter = all } });
    try ctx.expectSentResult(null, .{ .id = 6, .index = 7 });
    const recreated = (try ctx.getSentMessage(6)).?;
    try testing.expectEqualSlices(u8, "Target.targetCreated", recreated.object.get("method").?.string);
}

test "cdp.target: attach to discovered browser target before creating context" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.attachToTarget", .params = .{ .targetId = "browser", .flatten = true } });
    try ctx.expectSentEvent("Target.attachedToTarget", .{ .sessionId = "BSID-1", .targetInfo = .{ .targetId = "browser", .type = "browser" } }, .{});
    try ctx.expectSentResult(.{ .sessionId = "BSID-1" }, .{ .id = 1 });
    try testing.expectEqual(null, ctx.cdp().browser_context);

    try ctx.processMessage(.{ .id = 2, .method = "Target.attachToBrowserTarget" });
    try ctx.expectSentResult(.{ .sessionId = "BSID-2" }, .{ .id = 2 });
    try ctx.processMessage(.{ .id = 3, .method = "Browser.getVersion", .sessionId = "BSID-1" });
    try ctx.expectSentResult(.{ .protocolVersion = "1.3" }, .{ .id = 3, .session_id = "BSID-1" });
    try ctx.processMessage(.{ .id = 4, .method = "Target.detachFromTarget", .params = .{ .sessionId = "BSID-1" } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try ctx.processMessage(.{ .id = 5, .method = "Browser.getVersion", .sessionId = "BSID-2" });
    try ctx.expectSentResult(.{ .protocolVersion = "1.3" }, .{ .id = 5, .session_id = "BSID-2" });
}

// A browser-target session (Target.attachToBrowserTarget) is distinct from
// the page-target session. It used to be stored in bc.session_id, which broke
// the "no target => no session_id" invariant asserted in createTarget.
test "cdp.target: attachToBrowserTarget then createTarget" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.attachToBrowserTarget" });
    try ctx.expectSentEvent("Target.attachedToTarget", .{ .sessionId = "BSID-1", .targetInfo = .{ .targetId = "browser", .title = "", .url = "", .attached = true, .type = "browser", .canAccessOpener = false } }, .{});
    try ctx.expectSentResult(.{ .sessionId = "BSID-1" }, .{ .id = 1 });
    try testing.expectEqual(null, ctx.cdp().browser_context);

    try ctx.processMessage(.{ .id = 2, .method = "Target.createBrowserContext" });
    const bc = &ctx.cdp().browser_context.?;
    try ctx.expectSentResult(.{ .browserContextId = bc.id }, .{ .id = 2 });
    try testing.expectEqual(0, bc.targets.items.len);

    {
        try ctx.processMessage(.{ .id = 3, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
        try ctx.expectSentResult(.{ .targetId = (try testing.firstTarget(bc)).target_id.? }, .{ .id = 3 });
    }

    {
        // the browser session id is valid on subsequent commands
        try ctx.processMessage(.{ .id = 4, .method = "Target.setDiscoverTargets", .sessionId = "BSID-1", .params = .{ .discover = true } });
        try ctx.expectSentResult(null, .{ .id = 4, .session_id = "BSID-1" });
    }

    {
        // unknown session ids are still rejected
        try ctx.processMessage(.{ .id = 5, .method = "Target.setDiscoverTargets", .sessionId = "SID-NOPE", .params = .{ .discover = true } });
        try ctx.expectSentError(-32001, "Unknown sessionId", .{ .id = 5 });
    }
}

// Playwright attaches one browser session for context.newCDPSession and one
// more per browser.newBrowserCDPSession, then detaches each on its own. As in
// Chrome, every Target.attachToBrowserTarget opens a session of its own.
test "cdp.target: each attachToBrowserTarget opens its own session" {
    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.loadBrowserContext(.{
        .id = "BID-9",
        .session_id = "SID-PRIMARY",
        .target_id = "TID-000000000B".*,
    });

    try ctx.processMessage(.{ .id = 1, .method = "Target.attachToBrowserTarget" });
    try ctx.expectSentResult(.{ .sessionId = "BSID-1" }, .{ .id = 1 });
    try ctx.processMessage(.{
        .id = 2,
        .method = "Target.attachToTarget",
        .sessionId = "BSID-1",
        .params = .{ .targetId = "TID-000000000B" },
    });
    try ctx.expectSentEvent("Target.attachedToTarget", .{ .targetInfo = .{ .targetId = "TID-000000000B" } }, .{ .session_id = "BSID-1" });

    try ctx.processMessage(.{ .id = 3, .method = "Target.attachToBrowserTarget" });
    try ctx.expectSentResult(.{ .sessionId = "BSID-2" }, .{ .id = 3 });

    // each session answers on its own id
    try ctx.processMessage(.{ .id = 4, .method = "Target.getBrowserContexts", .sessionId = "BSID-1" });
    try ctx.expectSentResult(.{ .browserContextIds = &.{"BID-9"} }, .{ .id = 4, .session_id = "BSID-1" });
    try ctx.processMessage(.{ .id = 5, .method = "Target.getBrowserContexts", .sessionId = "BSID-2" });
    try ctx.expectSentResult(.{ .browserContextIds = &.{"BID-9"} }, .{ .id = 5, .session_id = "BSID-2" });

    // detaching one leaves the other attached
    try ctx.processMessage(.{ .id = 6, .method = "Target.detachFromTarget", .params = .{ .sessionId = "BSID-2" } });
    try ctx.expectSentEvent("Target.detachedFromTarget", .{ .sessionId = "BSID-2" }, .{});
    try ctx.expectSentResult(null, .{ .id = 6 });

    try ctx.processMessage(.{ .id = 7, .method = "Target.getBrowserContexts", .sessionId = "BSID-2" });
    try ctx.expectSentError(-32001, "Unknown sessionId", .{ .id = 7 });
    try ctx.processMessage(.{ .id = 8, .method = "Target.detachFromTarget", .params = .{ .sessionId = "BSID-2" } });
    try ctx.expectSentError(-31998, "UnknownSessionId", .{ .id = 8 });

    try ctx.processMessage(.{ .id = 9, .method = "Target.getBrowserContexts", .sessionId = "BSID-1" });
    try ctx.expectSentResult(.{ .browserContextIds = &.{"BID-9"} }, .{ .id = 9, .session_id = "BSID-1" });
    try ctx.processMessage(.{
        .id = 10,
        .method = "Target.attachToTarget",
        .sessionId = "BSID-1",
        .params = .{ .targetId = "TID-000000000B" },
    });
    try ctx.expectSentResult(.{ .sessionId = "SID-2" }, .{ .id = 10, .session_id = "BSID-1" });
}

test "cdp.target: a browser session's attach and detach go to its parent session" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.attachToBrowserTarget" });
    try ctx.expectSentResult(.{ .sessionId = "BSID-1" }, .{ .id = 1 });

    try ctx.processMessage(.{ .id = 2, .method = "Target.attachToBrowserTarget", .sessionId = "BSID-1" });
    try ctx.expectSentEvent("Target.attachedToTarget", .{ .sessionId = "BSID-2" }, .{ .session_id = "BSID-1" });
    try ctx.processMessage(.{ .id = 3, .method = "Target.attachToTarget", .sessionId = "BSID-1", .params = .{ .targetId = "browser" } });
    try ctx.expectSentEvent("Target.attachedToTarget", .{ .sessionId = "BSID-3" }, .{ .session_id = "BSID-1" });

    try ctx.processMessage(.{ .id = 4, .method = "Target.detachFromTarget", .sessionId = "BSID-1", .params = .{ .sessionId = "BSID-2" } });
    try ctx.expectSentEvent("Target.detachedFromTarget", .{ .sessionId = "BSID-2" }, .{ .session_id = "BSID-1" });
    try ctx.expectSentResult(null, .{ .id = 4, .session_id = "BSID-1" });
}

test "cdp.target: detaching a browser session disables its Fetch" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{
        .id = "BID-9",
        .session_id = "SID-PRIMARY",
        .target_id = "TID-000000000B".*,
    });
    const target = bc.targets.items[0];

    try ctx.processMessage(.{ .id = 1, .method = "Target.attachToBrowserTarget" });
    try ctx.processMessage(.{ .id = 2, .method = "Target.attachToBrowserTarget" });
    try ctx.processMessage(.{ .id = 3, .method = "Fetch.enable", .sessionId = "BSID-1" });
    try ctx.expectSentResult(null, .{ .id = 3, .session_id = "BSID-1" });
    // the browser session's own Fetch, not the page's
    const browser_fetch = &ctx.cdp().browser_fetch;
    try testing.expectEqualSlices(u8, "BSID-1", browser_fetch.session_id.?);
    try testing.expectEqual(null, target.fetch_session_id);

    // another browser session's detach leaves it enabled
    try ctx.processMessage(.{ .id = 4, .method = "Target.detachFromTarget", .params = .{ .sessionId = "BSID-2" } });
    try testing.expectEqualSlices(u8, "BSID-1", browser_fetch.session_id.?);

    try ctx.processMessage(.{ .id = 5, .method = "Target.detachFromTarget", .params = .{ .sessionId = "BSID-1" } });
    try ctx.expectSentResult(null, .{ .id = 5 });
    try testing.expectEqual(false, browser_fetch.enabled);
}

test "cdp.target: closeTarget" {
    var ctx = try testing.context();
    defer ctx.deinit();

    {
        try ctx.processMessage(.{ .id = 10, .method = "Target.closeTarget", .params = .{ .targetId = "X" } });
        try ctx.expectSentError(-31998, "BrowserContextNotLoaded", .{ .id = 10 });
    }

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9" });
    {
        try ctx.processMessage(.{ .id = 10, .method = "Target.closeTarget", .params = .{ .targetId = "TID-8" } });
        try ctx.expectSentError(-31998, "TargetNotLoaded", .{ .id = 10 });
    }

    // pretend we createdTarget first
    _ = try bc.session.createPage();
    (try testing.firstTarget(bc)).target_id = "TID-000000000A".*;
    {
        try ctx.processMessage(.{ .id = 10, .method = "Target.closeTarget", .params = .{ .targetId = "TID-8" } });
        try ctx.expectSentError(-31998, "UnknownTargetId", .{ .id = 10 });
    }

    {
        try ctx.processMessage(.{ .id = 11, .method = "Target.closeTarget", .params = .{ .targetId = "TID-000000000A" } });
        try ctx.expectSentResult(.{ .success = true }, .{ .id = 11 });
        try testing.expectEqual(false, bc.session.hasPage());
        try testing.expectEqual(0, bc.targets.items.len);
    }
}

test "cdp.target: attachToTarget" {
    var ctx = try testing.context();
    defer ctx.deinit();

    {
        try ctx.processMessage(.{ .id = 10, .method = "Target.attachToTarget", .params = .{ .targetId = "X" } });
        try ctx.expectSentError(-31998, "BrowserContextNotLoaded", .{ .id = 10 });
    }

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9" });
    {
        try ctx.processMessage(.{ .id = 10, .method = "Target.attachToTarget", .params = .{ .targetId = "TID-8" } });
        try ctx.expectSentError(-31998, "TargetNotLoaded", .{ .id = 10 });
    }

    // pretend we createdTarget first
    _ = try bc.session.createPage();
    const target = try testing.firstTarget(bc);
    target.target_id = "TID-000000000B".*;
    {
        try ctx.processMessage(.{ .id = 10, .method = "Target.attachToTarget", .params = .{ .targetId = "TID-8" } });
        try ctx.expectSentError(-31998, "UnknownTargetId", .{ .id = 10 });
    }

    {
        // the first attach becomes the primary session
        try ctx.processMessage(.{ .id = 11, .method = "Target.attachToTarget", .params = .{ .targetId = "TID-000000000B" } });
        const session_id = target.session_id.?;
        try ctx.expectSentResult(.{ .sessionId = session_id }, .{ .id = 11 });
        try ctx.expectSentEvent("Target.attachedToTarget", .{ .sessionId = session_id, .targetInfo = .{ .url = "about:blank", .title = "", .attached = true, .type = "page", .canAccessOpener = false, .browserContextId = "BID-9", .targetId = target.target_id.? } }, .{});
        try testing.expectEqual(1, bc.attached_sessions.count());
        try testing.expect(bc.attached_sessions.contains(session_id));
    }
}

test "cdp.target: auxiliary session is unique and routed through its parent" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{
        .id = "BID-9",
        .session_id = "SID-PRIMARY",
        .target_id = "TID-000000000B".*,
    });

    try ctx.processMessage(.{ .id = 1, .method = "Target.attachToBrowserTarget" });
    try ctx.processMessage(.{
        .id = 2,
        .method = "Target.attachToTarget",
        .sessionId = "BSID-1",
        .params = .{ .targetId = "TID-000000000B" },
    });

    // the primary is attached first, the auxiliary session after it
    try testing.expectEqual(2, bc.attached_sessions.count());
    const session_id = bc.attached_sessions.keys()[1];
    try testing.expect(!std.mem.eql(u8, session_id, (try testing.firstTarget(bc)).session_id.?));
    try ctx.expectSentEvent("Target.attachedToTarget", .{
        .sessionId = session_id,
        .targetInfo = .{
            .url = "about:blank",
            .title = "",
            .attached = true,
            .type = "page",
            .canAccessOpener = false,
            .browserContextId = "BID-9",
            .targetId = "TID-000000000B",
        },
    }, .{ .index = 2, .session_id = "BSID-1" });
    try ctx.expectSentResult(.{ .sessionId = session_id }, .{
        .id = 2,
        .session_id = "BSID-1",
    });
}

test "cdp.target: getTargetInfo" {
    var ctx = try testing.context();
    defer ctx.deinit();

    {
        const info = .{ .targetId = "browser", .type = "browser", .title = "", .url = "", .attached = true, .canAccessOpener = false };
        try ctx.processMessage(.{ .id = 8, .method = "Target.getTargetInfo" });
        try ctx.expectSentResult(.{ .targetInfo = info }, .{ .id = 8 });
        try ctx.processMessage(.{ .id = 9, .method = "Target.getTargetInfo", .params = .{ .targetId = "browser" } });
        try ctx.expectSentResult(.{ .targetInfo = info }, .{ .id = 9 });
    }

    {
        try ctx.processMessage(.{ .id = 10, .method = "Target.getTargetInfo", .params = .{ .targetId = "X" } });
        try ctx.expectSentError(-31998, "BrowserContextNotLoaded", .{ .id = 10 });
    }

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9" });
    {
        try ctx.processMessage(.{ .id = 10, .method = "Target.getTargetInfo", .params = .{ .targetId = "TID-8" } });
        try ctx.expectSentError(-31998, "TargetNotLoaded", .{ .id = 10 });
    }

    // pretend we createdTarget first
    _ = try bc.session.createPage();
    (try testing.firstTarget(bc)).target_id = "TID-000000000C".*;
    {
        try ctx.processMessage(.{ .id = 10, .method = "Target.getTargetInfo", .params = .{ .targetId = "TID-8" } });
        try ctx.expectSentError(-31998, "UnknownTargetId", .{ .id = 10 });
    }

    {
        try ctx.processMessage(.{ .id = 11, .method = "Target.getTargetInfo", .params = .{ .targetId = "TID-000000000C" } });
        try ctx.expectSentResult(.{
            .targetInfo = .{
                .targetId = "TID-000000000C",
                .type = "page",
                .title = "",
                .url = "about:blank",
                // no session attached to it, as in Chrome
                .attached = false,
                .canAccessOpener = false,
            },
        }, .{ .id = 11 });
    }
}

test "cdp.target: getTargetInfo without targetId describes the session's target" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const targets = try createTargets(&ctx, 2);
    for (targets, 0..) |target, i| {
        try ctx.processMessage(.{ .id = 10 + i, .method = "Target.getTargetInfo", .sessionId = target.session_id.? });
        try ctx.expectSentResult(.{ .targetInfo = .{ .targetId = target.target_id.?, .type = "page" } }, .{ .id = 10 + i, .session_id = target.session_id.? });
    }

    // Playwright's newCDPSession(page) attaches through its browser session.
    const page = targets[1];
    try ctx.processMessage(.{ .id = 20, .method = "Target.attachToBrowserTarget" });
    try ctx.processMessage(.{ .id = 21, .method = "Target.attachToTarget", .sessionId = "BSID-1", .params = .{ .targetId = page.target_id.?, .flatten = true } });
    const session_id = (try sentResult(&ctx, 21)).?.object.get("sessionId").?.string;
    try ctx.processMessage(.{ .id = 22, .method = "Target.getTargetInfo", .sessionId = session_id });
    try ctx.expectSentResult(.{ .targetInfo = .{ .targetId = page.target_id.?, .type = "page" } }, .{ .id = 22, .session_id = session_id });

    // The browser connection and the browser session describe the browser.
    try ctx.processMessage(.{ .id = 23, .method = "Target.getTargetInfo" });
    try ctx.expectSentResult(.{ .targetInfo = .{ .type = "browser" } }, .{ .id = 23 });
    try ctx.processMessage(.{ .id = 24, .method = "Target.getTargetInfo", .sessionId = "BSID-1" });
    try ctx.expectSentResult(.{ .targetInfo = .{ .type = "browser" } }, .{ .id = 24, .session_id = "BSID-1" });
}

test "cdp.target: issue#474: attach to just created target" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9" });
    {
        try ctx.processMessage(.{ .id = 10, .method = "Target.createTarget", .params = .{ .browserContextId = "BID-9" } });
        const target = try testing.firstTarget(bc);
        try testing.expectEqual(true, target.target_id != null);
        try ctx.expectSentResult(.{ .targetId = target.target_id.? }, .{ .id = 10 });

        try ctx.processMessage(.{ .id = 11, .method = "Target.attachToTarget", .params = .{ .targetId = target.target_id.? } });
        const session_id = target.session_id.?;
        try ctx.expectSentResult(.{ .sessionId = session_id }, .{ .id = 11 });
    }
}

test "cdp.target: detachFromTarget" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9" });
    try ctx.processMessage(.{ .id = 10, .method = "Target.createTarget", .params = .{ .browserContextId = "BID-9" } });
    const target = try testing.firstTarget(bc);
    try ctx.processMessage(.{ .id = 11, .method = "Target.attachToTarget", .params = .{ .targetId = target.target_id.? } });
    const session_id = target.session_id.?;

    try ctx.processMessage(.{ .id = 12, .method = "Target.detachFromTarget", .params = .{ .sessionId = session_id } });

    try ctx.expectSentEvent("Target.detachedFromTarget", .{ .sessionId = session_id }, .{});
    try testing.expectEqual(null, target.session_id);
    try ctx.expectSentResult(null, .{ .id = 12 });

    try ctx.processMessage(.{ .id = 13, .method = "Target.attachToTarget", .params = .{ .targetId = target.target_id.? } });
    try testing.expect(!std.mem.eql(u8, session_id, target.session_id.?));
    try ctx.expectSentResult(.{ .sessionId = target.session_id.? }, .{ .id = 13 });
}

test "cdp.target: detachFromTarget auxiliary session" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{
        .id = "BID-9",
        .session_id = "SID-PRIMARY",
        .target_id = "TID-000000000B".*,
    });

    try ctx.processMessage(.{ .id = 10, .method = "Target.attachToTarget", .params = .{ .targetId = "TID-000000000B" } });
    try testing.expectEqual(2, bc.attached_sessions.count());
    const session_id = bc.attached_sessions.keys()[1];
    const target = try testing.firstTarget(bc);
    try testing.expect(!std.mem.eql(u8, session_id, target.session_id.?));

    try ctx.processMessage(.{ .id = 11, .method = "Target.detachFromTarget", .params = .{ .sessionId = session_id } });
    try ctx.expectSentEvent("Target.detachedFromTarget", .{ .sessionId = session_id }, .{});
    try testing.expectEqual(1, bc.attached_sessions.count());
    try testing.expectEqual(true, target.session_id != null);
    try ctx.expectSentResult(null, .{ .id = 11 });
}

// A detached session's inspector session goes with it: commands on the old
// id are rejected up front and the primary is unaffected.
test "cdp.target: detachFromTarget releases the auxiliary session's inspector session" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{
        .id = "BID-9",
        .url = "hi.html",
        .session_id = "SID-PRIMARY",
        .target_id = "TID-000000000B".*,
    });
    _ = try bc.attachSession(try testing.firstTarget(bc), "SID-AUX", null, &bc.cdp.link);

    try ctx.processMessage(.{ .id = 10, .method = "Runtime.evaluate", .sessionId = "SID-AUX", .params = .{ .expression = "1 + 1", .returnByValue = true } });
    try ctx.expectSentResult(.{ .result = .{ .type = "number", .value = 2 } }, .{ .id = 10, .session_id = "SID-AUX" });

    try ctx.processMessage(.{ .id = 11, .method = "Target.detachFromTarget", .params = .{ .sessionId = "SID-AUX" } });
    try ctx.expectSentEvent("Target.detachedFromTarget", .{ .sessionId = "SID-AUX" }, .{});
    try ctx.expectSentResult(null, .{ .id = 11 });
    try testing.expectEqual(1, bc.attached_sessions.count());

    try ctx.processMessage(.{ .id = 12, .method = "Runtime.evaluate", .sessionId = "SID-AUX", .params = .{ .expression = "1 + 1", .returnByValue = true } });
    try ctx.expectSentError(-32001, "Unknown sessionId", .{ .id = 12 });

    try ctx.processMessage(.{ .id = 13, .method = "Runtime.evaluate", .sessionId = "SID-PRIMARY", .params = .{ .expression = "2 + 2", .returnByValue = true } });
    try ctx.expectSentResult(.{ .result = .{ .type = "number", .value = 4 } }, .{ .id = 13, .session_id = "SID-PRIMARY" });
}

// Stopping an inspector session fails its pending evaluations. The client was
// already told the session is detached, so, like Chrome, nothing more is sent.
test "cdp.target: detachFromTarget drops the auxiliary session's pending responses" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{
        .id = "BID-9",
        .url = "hi.html",
        .session_id = "SID-PRIMARY",
        .target_id = "TID-000000000B".*,
    });
    _ = try bc.attachSession(try testing.firstTarget(bc), "SID-AUX", null, &bc.cdp.link);

    try ctx.processMessage(.{ .id = 10, .method = "Runtime.enable", .sessionId = "SID-AUX" });
    try ctx.expectSentResult(null, .{ .id = 10, .session_id = "SID-AUX" });
    try ctx.processMessage(.{ .id = 11, .method = "Runtime.evaluate", .sessionId = "SID-AUX", .params = .{ .expression = "({a: 1})" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "object" } }, .{ .id = 11, .session_id = "SID-AUX" });
    try ctx.processMessage(.{ .id = 12, .method = "Runtime.evaluate", .sessionId = "SID-AUX", .params = .{ .expression = "new Promise(() => {})", .awaitPromise = true } });

    try ctx.processMessage(.{ .id = 13, .method = "Target.detachFromTarget", .params = .{ .sessionId = "SID-AUX" } });
    try ctx.expectSentEvent("Target.detachedFromTarget", .{ .sessionId = "SID-AUX" }, .{});
    try ctx.expectSentResult(null, .{ .id = 13 });

    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |msg| : (i += 1) {
        const msg_id = msg.object.get("id") orelse continue;
        try testing.expect(msg_id != .integer or msg_id.integer != 12);
    }

    try ctx.processMessage(.{ .id = 14, .method = "Runtime.evaluate", .sessionId = "SID-PRIMARY", .params = .{ .expression = "2 + 2", .returnByValue = true } });
    try ctx.expectSentResult(.{ .result = .{ .type = "number", .value = 4 } }, .{ .id = 14, .session_id = "SID-PRIMARY" });
}

test "cdp.target: detachFromTarget without session" {
    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.loadBrowserContext(.{ .id = "BID-9" });
    {
        // detach when no session is attached should not send event
        try ctx.processMessage(.{ .id = 10, .method = "Target.detachFromTarget" });
        try ctx.expectSentResult(null, .{ .id = 10 });
        try ctx.expectSentCount(1);
    }
}

test "cdp.target: detachFromTarget without params detaches the target of its session" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const targets = try createTargets(&ctx, 2);
    const a = targets[0];
    const b = targets[1];
    const a_session_id = a.session_id.?;
    const b_session_id = b.session_id.?;

    try ctx.processMessage(.{ .id = 2, .method = "Target.detachFromTarget", .sessionId = b_session_id });
    try ctx.expectSentEvent("Target.detachedFromTarget", .{ .sessionId = b_session_id }, .{});
    try testing.expectEqual(null, b.session_id);
    try testing.expectEqual(a_session_id, a.session_id.?);
}

test "cdp.target: setAutoAttach false sends detachedFromTarget" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .id = "BID-9" });
    try ctx.processMessage(.{ .id = 10, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.processMessage(.{ .id = 11, .method = "Target.createTarget", .params = .{ .browserContextId = "BID-9" } });
    const target = try testing.firstTarget(bc);
    const session_id = target.session_id.?;

    try ctx.processMessage(.{ .id = 12, .method = "Target.setAutoAttach", .params = .{ .autoAttach = false, .waitForDebuggerOnStart = false } });

    try ctx.expectSentEvent("Target.detachedFromTarget", .{ .sessionId = session_id }, .{});
    try testing.expectEqual(null, target.session_id);
    try ctx.expectSentResult(null, .{ .id = 12 });
}

test "cdp.target: targetInfoChanged reports the page's URL and title" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.setDiscoverTargets", .params = .{ .discover = true } });
    try ctx.expectSentResult(null, .{ .id = 1 });

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-TIC", .url = "cdp/accname.html", .target_id = "FID-000000000I".* });
    const target = try testing.firstTarget(bc);
    try ctx.expectSentEvent("Target.targetInfoChanged", .{ .targetInfo = .{
        .targetId = &target.target_id.?,
        .url = target.getURL().?,
        .title = "AccName Fixture",
        .browserContextId = "BID-TIC",
    } }, .{});
}

test "cdp.target: targetInfoChanged requires setDiscoverTargets" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .url = "cdp/accname.html" });
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |msg| : (i += 1) {
        const method = msg.object.get("method") orelse continue;
        try testing.expect(!std.mem.eql(u8, method.string, "Target.targetInfoChanged"));
    }
    try testing.expect(i > 0);
}

test "cdp.target: setAutoAttach with page-exclude filter sends no attachedToTarget" {
    var ctx = try testing.context();
    defer ctx.deinit();

    // Puppeteer's filter: exclude page targets, include the rest.
    try ctx.processMessage(.{
        .id = 1,
        .method = "Target.setAutoAttach",
        .params = .{
            .autoAttach = true,
            .waitForDebuggerOnStart = false,
            .filter = [_]TargetFilter{
                .{ .type = "page", .exclude = true },
                .{},
            },
        },
    });
    try ctx.expectSentResult(null, .{ .id = 1 });
    // The STARTUP placeholder is a page target: with pages
    // excluded, only the result may be sent.
    try ctx.expectSentCount(1);
}

test "cdp.target: setAutoAttach without filter still sends startup attachedToTarget" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Target.setAutoAttach",
        .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false },
    });
    try ctx.expectSentEvent("Target.attachedToTarget", .{
        .sessionId = "STARTUP",
        .targetInfo = .{
            .targetId = "TID-STARTUP",
            .type = "page",
            .title = "",
            .url = "about:blank",
            .browserContextId = "BID-STARTUP",
        },
    }, .{ .index = 0 });
    try ctx.expectSentResult(null, .{ .id = 1, .index = 1 });
    try ctx.expectSentCount(2);
}

// Creates `count` targets with auto-attach on, returning them in order.
fn createTargets(ctx: *testing.TestContext, count: usize) ![]*CDP.Target {
    try ctx.processMessage(.{ .id = 1, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    for (0..count) |i| {
        try ctx.processMessage(.{ .id = 100 + i, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
        // Read what's sent, or the test socket's buffer fills up
        _ = try ctx.getSentMessage(std.math.maxInt(usize));
    }
    const bc = &ctx.cdp().browser_context.?;
    try testing.expectEqual(count, bc.targets.items.len);
    return bc.targets.items;
}

fn navigateTarget(ctx: *testing.TestContext, target: *CDP.Target, msg_id: usize, comptime path: []const u8) !void {
    try ctx.processMessage(.{ .id = msg_id, .method = "Page.navigate", .sessionId = target.session_id.?, .params = .{
        .url = "http://127.0.0.1:9582/src/browser/tests/" ++ path,
    } });
    var runner = target.session.runner(.{});
    try runner.waitForFrame(target.frame_id.?, 2000, .{ .until = .done });
}

// The result of the command `msg_id`, if received.
fn sentResult(ctx: *testing.TestContext, msg_id: i64) !?std.json.Value {
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |msg| : (i += 1) {
        const msg_id_value = msg.object.get("id") orelse continue;
        if (msg_id_value.integer == msg_id) {
            return msg.object.get("result");
        }
    }
    return null;
}

// Every message of `method` received so far.
fn sentEvents(ctx: *testing.TestContext, method: []const u8) ![]std.json.Value {
    var events: std.ArrayList(std.json.Value) = .empty;
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |msg| : (i += 1) {
        const m = msg.object.get("method") orelse continue;
        if (std.mem.eql(u8, m.string, method)) {
            try events.append(testing.arena_allocator, msg);
        }
    }
    return events.items;
}

test "cdp.target: startup wait reports the explicit blank target as waiting" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{});
    try ctx.processMessage(.{ .id = 1, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = true } });
    try ctx.processMessage(.{ .id = 2, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });

    const events = try sentEvents(&ctx, "Target.attachedToTarget");
    try testing.expectEqual(1, events.len);
    try testing.expectEqual(true, events[0].object.get("params").?.object.get("waitingForDebugger").?.bool);
}

test "cdp.target: startup wait holds Page.navigate from an untouched blank target" {
    try startupNavigation(true, .navigate, false);
}

test "cdp.target: startup wait allows evaluate but holds Page.navigate" {
    try startupNavigation(true, .navigate, true);
}

test "cdp.target: startup wait holds location.assign from a blank target" {
    try startupNavigation(true, .location, true);
}

test "cdp.target: startup wait false allows Page.navigate before resume" {
    try startupNavigation(false, .navigate, false);
}

test "cdp.target: startup wait false allows location.assign before resume" {
    try startupNavigation(false, .location, true);
}

fn startupNavigation(wait: bool, via: enum { navigate, location }, evaluate_before: bool) !void {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{});
    try ctx.processMessage(.{ .id = 1, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = wait } });
    try ctx.processMessage(.{ .id = 2, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const target = try testing.firstTarget(&ctx.cdp().browser_context.?);
    const sid = target.session_id.?;
    const frame_id = target.frame_id.?;

    try ctx.processMessage(.{ .id = 3, .method = "Network.enable", .sessionId = sid });
    try ctx.processMessage(.{ .id = 4, .method = "Page.enable", .sessionId = sid });
    try ctx.processMessage(.{ .id = 5, .method = "Page.addScriptToEvaluateOnNewDocument", .sessionId = sid, .params = .{
        .source = "globalThis.startupConfigured = true",
    } });
    try testing.expect((try sentResult(&ctx, 5)) != null);
    if (evaluate_before) {
        try ctx.processMessage(.{ .id = 6, .method = "Runtime.evaluate", .sessionId = sid, .params = .{ .expression = "location.href" } });
        try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "about:blank" } }, .{ .id = 6 });
    }

    const url = "http://127.0.0.1:9582/src/browser/tests/cdp/startup_navigation.html";
    switch (via) {
        .navigate => try ctx.processMessage(.{ .id = 7, .method = "Page.navigate", .sessionId = sid, .params = .{ .url = url } }),
        .location => {
            try ctx.processMessage(.{ .id = 7, .method = "Runtime.evaluate", .sessionId = sid, .params = .{
                .expression = "location.assign('" ++ url ++ "'); 'scheduled'",
            } });
            try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "scheduled" } }, .{ .id = 7 });
        },
    }

    // A runner tick processes queued JS navigation before polling HTTP.
    var runner = target.session.runner(.{});
    _ = try runner.tickForFrame(frame_id, 20, .{ .until = .done });
    if (wait) {
        try testing.expectEqual(0, (try sentEvents(&ctx, "Network.requestWillBeSent")).len);
        try testing.expectEqual(0, (try sentEvents(&ctx, "Page.frameNavigated")).len);
        if (via == .navigate) try testing.expect((try sentResult(&ctx, 7)) == null);
        try ctx.processMessage(.{ .id = 8, .method = "Runtime.evaluate", .sessionId = sid, .params = .{ .expression = "location.href" } });
        try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "about:blank" } }, .{ .id = 8 });
    } else {
        try runner.waitForFrame(frame_id, 2000, .{ .until = .done });
        try testing.expectEqual(1, (try sentEvents(&ctx, "Network.requestWillBeSent")).len);
        try testing.expect((try sentResult(&ctx, 7)) != null);
    }

    try ctx.processMessage(.{ .id = 9, .method = "Runtime.runIfWaitingForDebugger", .sessionId = sid });
    try ctx.expectSentResult(null, .{ .id = 9, .session_id = sid });
    try runner.waitForFrame(frame_id, 2000, .{ .until = .done });
    try testing.expectEqual(1, (try sentEvents(&ctx, "Network.requestWillBeSent")).len);
    try testing.expect((try sentResult(&ctx, 7)) != null);
    try ctx.processMessage(.{ .id = 10, .method = "Runtime.evaluate", .sessionId = sid, .params = .{
        .expression = "document.title + ':' + globalThis.startupRuns",
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "configured:1" } }, .{ .id = 10 });
}

test "cdp.target: several targets in one browser context" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const targets = try createTargets(&ctx, 2);
    const a = targets[0];
    const b = targets[1];
    try testing.expect(!std.mem.eql(u8, &a.target_id.?, &b.target_id.?));
    try testing.expect(!std.mem.eql(u8, a.session_id.?, b.session_id.?));
    try testing.expect(a.group_id != b.group_id);

    try ctx.processMessage(.{ .id = 2, .method = "Target.getTargets" });
    const result = (try sentResult(&ctx, 2)).?;
    try testing.expectEqual(2, result.object.get("targetInfos").?.array.items.len);

    try navigateTarget(&ctx, a, 3, "cdp/dom1.html");
    try navigateTarget(&ctx, b, 4, "cdp/dom2.html");

    // Each session evaluates in its own page.
    try ctx.processMessage(.{ .id = 5, .method = "Runtime.evaluate", .sessionId = a.session_id.?, .params = .{ .expression = "location.pathname" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "/src/browser/tests/cdp/dom1.html" } }, .{ .id = 5 });
    try ctx.processMessage(.{ .id = 6, .method = "Runtime.evaluate", .sessionId = b.session_id.?, .params = .{ .expression = "location.pathname" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "/src/browser/tests/cdp/dom2.html" } }, .{ .id = 6 });

    // Each page has its own history: the navigation replaced the initial
    // about:blank entry.
    try ctx.processMessage(.{ .id = 7, .method = "Runtime.evaluate", .sessionId = a.session_id.?, .params = .{ .expression = "history.length" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "number", .value = 1 } }, .{ .id = 7 });
    try ctx.processMessage(.{ .id = 9, .method = "Runtime.evaluate", .sessionId = b.session_id.?, .params = .{ .expression = "history.length" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "number", .value = 1 } }, .{ .id = 9 });

    // DOM node ids belong to their target.
    try ctx.processMessage(.{ .id = 8, .method = "DOM.getDocument", .sessionId = a.session_id.? });
    try ctx.expectSentResult(null, .{ .id = 8, .session_id = a.session_id.? });
    try testing.expect(a.node_registry.lookup_by_id.count() > 0);
    try testing.expectEqual(0, b.node_registry.lookup_by_id.count());
}

test "cdp.target: page events go to the session of their target" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const targets = try createTargets(&ctx, 2);
    const a = targets[0];
    const b = targets[1];

    try ctx.processMessage(.{ .id = 2, .method = "Network.enable", .sessionId = a.session_id.? });
    try ctx.processMessage(.{ .id = 3, .method = "Network.enable", .sessionId = b.session_id.? });
    try ctx.processMessage(.{ .id = 4, .method = "Runtime.enable", .sessionId = a.session_id.? });

    try navigateTarget(&ctx, b, 5, "cdp/dom2.html");

    const requests = try sentEvents(&ctx, "Network.requestWillBeSent");
    try testing.expect(requests.len > 0);
    for (requests) |msg| {
        try testing.expectEqual(b.session_id.?, msg.object.get("sessionId").?.string);
    }

    // Runtime is enabled on A only, which must not see B's contexts.
    const b_frame_id = &id.toFrameId(b.frame_id.?);
    for (try sentEvents(&ctx, "Runtime.executionContextCreated")) |msg| {
        const aux_data = msg.object.get("params").?.object.get("context").?.object.get("auxData").?;
        try testing.expect(!std.mem.eql(u8, b_frame_id, aux_data.object.get("frameId").?.string));
    }

    // Page events too.
    for (try sentEvents(&ctx, "Page.frameNavigated")) |msg| {
        try testing.expectEqual(b.session_id.?, msg.object.get("sessionId").?.string);
    }
}

test "cdp.target: closing a target keeps the others" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const targets = try createTargets(&ctx, 2);
    const a = targets[0];
    const b = targets[1];
    const a_target_id = a.target_id.?;
    const b_session_id = b.session_id.?;

    try ctx.processMessage(.{ .id = 2, .method = "Target.closeTarget", .params = .{ .targetId = &a_target_id } });
    try ctx.expectSentResult(.{ .success = true }, .{ .id = 2 });
    try ctx.expectSentEvent("Target.targetDestroyed", .{ .targetId = &a_target_id }, .{});

    const bc = &ctx.cdp().browser_context.?;
    try testing.expectEqual(1, bc.targets.items.len);
    try testing.expectEqual(b, try testing.firstTarget(bc));

    try navigateTarget(&ctx, b, 3, "cdp/dom1.html");
    try ctx.processMessage(.{ .id = 4, .method = "Runtime.evaluate", .sessionId = b_session_id, .params = .{ .expression = "location.pathname" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "/src/browser/tests/cdp/dom1.html" } }, .{ .id = 4 });

    try ctx.processMessage(.{ .id = 5, .method = "Target.closeTarget", .params = .{ .targetId = &a_target_id } });
    try ctx.expectSentError(-31998, "UnknownTargetId", .{ .id = 5 });
}

test "cdp.target: a page with a popup navigates in place, and closing it closes the popup" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const a = (try createTargets(&ctx, 1))[0];
    const a_target_id = a.target_id.?;
    const session_id = a.session_id.?;
    const bc = &ctx.cdp().browser_context.?;
    try navigateTarget(&ctx, a, 2, "cdp/dom1.html");

    try ctx.processMessage(.{ .id = 3, .method = "Runtime.evaluate", .sessionId = session_id, .params = .{ .expression = "window.w = window.open('about:blank', 'p'); 1" } });
    try testing.expectEqual(2, bc.targets.items.len);
    const popup_target_id = bc.targets.items[1].target_id.?;

    // Shared with the popup, the page navigates in place. Page.navigate's url
    // and referrer must outlive the old frame.
    try ctx.processMessage(.{ .id = 4, .method = "Page.navigate", .sessionId = session_id, .params = .{
        .url = "http://127.0.0.1:9582/src/browser/tests/cdp/dom2.html",
        .referrer = "http://127.0.0.1:9582/src/browser/tests/cdp/dom1.html",
    } });
    var runner = a.session.runner(.{});
    try runner.waitForFrame(a.frame_id.?, 2000, .{ .until = .done });
    try ctx.processMessage(.{ .id = 5, .method = "Runtime.evaluate", .sessionId = session_id, .params = .{ .expression = "location.pathname + ' ' + document.referrer + ' ' + (window.open('', 'p').opener === window)" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "/src/browser/tests/cdp/dom2.html http://127.0.0.1:9582/src/browser/tests/cdp/dom1.html true" } }, .{ .id = 5 });

    // The popup and its target go with the page.
    try ctx.processMessage(.{ .id = 6, .method = "Target.closeTarget", .params = .{ .targetId = &a_target_id } });
    try ctx.expectSentResult(.{ .success = true }, .{ .id = 6 });
    try ctx.expectSentEvent("Target.targetDestroyed", .{ .targetId = &popup_target_id }, .{});
    try testing.expectEqual(0, bc.targets.items.len);
    try testing.expectEqual(0, bc.session.pages.items.len);
}

test "cdp.target: a popup is reported and attached, and window.close() destroys its target" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const a = (try createTargets(&ctx, 1))[0];
    const a_target_id = a.target_id.?;
    const a_frame_id = id.toFrameId(a.frame_id.?);
    const session_id = a.session_id.?;
    const bc = &ctx.cdp().browser_context.?;
    try ctx.processMessage(.{ .id = 2, .method = "Target.setDiscoverTargets", .params = .{ .discover = true } });
    try navigateTarget(&ctx, a, 3, "cdp/dom1.html");

    try ctx.processMessage(.{ .id = 4, .method = "Runtime.evaluate", .sessionId = session_id, .params = .{ .expression = "window.w = window.open('about:blank'); 1" } });
    try testing.expectEqual(2, bc.targets.items.len);
    const popup = bc.targets.items[1];
    const popup_target_id = popup.target_id.?;
    const popup_session_id = popup.session_id.?;

    var info: TargetInfo = .{
        .url = "about:blank",
        .title = "",
        .targetId = &popup_target_id,
        .attached = false,
        .canAccessOpener = true,
        .openerId = &a_target_id,
        .openerFrameId = &a_frame_id,
        .browserContextId = bc.id,
    };
    try ctx.expectSentEvent("Target.targetCreated", .{ .targetInfo = info }, .{});
    info.attached = true;
    try ctx.expectSentEvent("Target.attachedToTarget", AttachToTarget{ .sessionId = popup_session_id, .targetInfo = info }, .{});

    // The popup's session reaches the popup's page, the opener's its own.
    try ctx.processMessage(.{ .id = 5, .method = "Runtime.evaluate", .sessionId = popup_session_id, .params = .{ .expression = "location.href + ' ' + (window.opener === null)" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "about:blank false" } }, .{ .id = 5 });

    try ctx.processMessage(.{ .id = 6, .method = "Runtime.evaluate", .sessionId = popup_session_id, .params = .{ .expression = "window.close(); 1" } });
    _ = try a.session.processQueuedNavigation();
    try ctx.expectSentEvent("Target.detachedFromTarget", .{
        .targetId = &popup_target_id,
        .sessionId = popup_session_id,
        .reason = "Render process gone.",
    }, .{});
    try ctx.expectSentEvent("Target.targetDestroyed", .{ .targetId = &popup_target_id }, .{});
    try testing.expectEqual(1, bc.targets.items.len);
    try testing.expectEqual(1, bc.attached_sessions.count());

    try ctx.processMessage(.{ .id = 7, .method = "Runtime.evaluate", .sessionId = session_id, .params = .{ .expression = "w.closed" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "boolean", .value = true } }, .{ .id = 7 });
}

// Closed over CDP (Playwright's popup.close()), a popup is closed as by
// window.close(): the opener's reference to it stays usable.
test "cdp.target: closeTarget on a popup leaves the opener's window reference closed" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const a = (try createTargets(&ctx, 1))[0];
    const session_id = a.session_id.?;
    const bc = &ctx.cdp().browser_context.?;
    try navigateTarget(&ctx, a, 2, "cdp/dom1.html");

    try ctx.processMessage(.{ .id = 3, .method = "Runtime.evaluate", .sessionId = session_id, .params = .{ .expression = "window.w = window.open('about:blank'); window.d = w.document; 1" } });
    const popup_target_id = bc.targets.items[1].target_id.?;
    try ctx.processMessage(.{ .id = 4, .method = "Target.closeTarget", .params = .{ .targetId = &popup_target_id } });
    try ctx.expectSentResult(.{ .success = true }, .{ .id = 4 });
    try ctx.expectSentEvent("Target.targetDestroyed", .{ .targetId = &popup_target_id }, .{});
    try testing.expectEqual(1, bc.targets.items.len);
    try testing.expectEqual(1, bc.session.pages.items.len);
    // what the server loop does between messages
    bc.session.processDestroyQueues();

    try ctx.processMessage(.{ .id = 5, .method = "Runtime.evaluate", .sessionId = session_id, .params = .{ .expression = "w.close(); w.closed + ' ' + d.childNodes.length" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "true 1" } }, .{ .id = 5 });
}

// Between the opener's w.close() and the session removing the popup, the
// popup's session can't navigate it back open.
test "cdp.target: a popup closed by its opener refuses Page.navigate" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const a = (try createTargets(&ctx, 1))[0];
    const session_id = a.session_id.?;
    const bc = &ctx.cdp().browser_context.?;
    try navigateTarget(&ctx, a, 2, "cdp/dom1.html");

    try ctx.processMessage(.{ .id = 3, .method = "Runtime.evaluate", .sessionId = session_id, .params = .{ .expression = "window.w = window.open('about:blank'); w.close(); 1" } });
    const popup = bc.targets.items[1];
    try ctx.processMessage(.{ .id = 4, .method = "Page.navigate", .sessionId = popup.session_id.?, .params = .{ .url = "http://127.0.0.1:9582/src/browser/tests/cdp/dom2.html" } });
    try ctx.expectSentError(-31998, "TargetClosed", .{ .id = 4 });

    _ = try a.session.processQueuedNavigation();
    try testing.expectEqual(1, bc.targets.items.len);
    try ctx.processMessage(.{ .id = 5, .method = "Runtime.evaluate", .sessionId = session_id, .params = .{ .expression = "w.closed" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "boolean", .value = true } }, .{ .id = 5 });
}

test "cdp.target: a popup attached after it loaded has its context" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.setDiscoverTargets", .params = .{ .discover = true } });
    try ctx.processMessage(.{ .id = 2, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const a = bc.targets.items[0];
    const a_target_id = a.target_id.?;
    try ctx.processMessage(.{ .id = 3, .method = "Target.attachToTarget", .params = .{ .targetId = &a_target_id, .flatten = true } });
    try navigateTarget(&ctx, a, 4, "cdp/dom1.html");

    try ctx.processMessage(.{ .id = 5, .method = "Runtime.evaluate", .sessionId = a.session_id.?, .params = .{ .expression = "window.open('dom2.html'); 1" } });
    try testing.expectEqual(2, bc.targets.items.len);
    const popup = bc.targets.items[1];
    const popup_target_id = popup.target_id.?;
    var runner = popup.session.runner(.{});
    try runner.waitForFrame(popup.frame_id.?, 2000, .{ .until = .done });
    try testing.expectEqual(null, popup.session_id);

    try ctx.expectSentEvent("Target.targetInfoChanged", .{ .targetInfo = TargetInfo{
        .url = "http://127.0.0.1:9582/src/browser/tests/cdp/dom2.html",
        .title = "",
        .targetId = &popup_target_id,
        .attached = false,
        .canAccessOpener = true,
        .openerId = &a_target_id,
        .openerFrameId = &id.toFrameId(a.frame_id.?),
        .browserContextId = bc.id,
    } }, .{});

    try ctx.processMessage(.{ .id = 6, .method = "Target.attachToTarget", .params = .{ .targetId = &popup_target_id, .flatten = true } });
    const popup_session_id = popup.session_id.?;
    try ctx.processMessage(.{ .id = 7, .method = "Runtime.evaluate", .sessionId = popup_session_id, .params = .{ .expression = "location.pathname" } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "/src/browser/tests/cdp/dom2.html" } }, .{ .id = 7 });
}

// Like Chrome, a noopener popup still names its opener, which it can't reach.
// One opened by a child frame names that frame.
test "cdp.target: a noopener popup's opener, and a child frame's" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const a = (try createTargets(&ctx, 1))[0];
    const a_target_id = a.target_id.?;
    const session_id = a.session_id.?;
    const bc = &ctx.cdp().browser_context.?;
    try navigateTarget(&ctx, a, 2, "cdp/dom1.html");

    try ctx.processMessage(.{ .id = 3, .method = "Runtime.evaluate", .sessionId = session_id, .params = .{ .expression = "window.open('about:blank', '', 'noopener')" } });
    try testing.expectEqual(2, bc.targets.items.len);
    const noopener = bc.targets.items[1];
    try ctx.expectSentEvent("Target.attachedToTarget", AttachToTarget{ .sessionId = noopener.session_id.?, .targetInfo = .{
        .url = "about:blank",
        .title = "",
        .targetId = &noopener.target_id.?,
        .canAccessOpener = false,
        .openerId = &a_target_id,
        .openerFrameId = &id.toFrameId(a.frame_id.?),
        .browserContextId = bc.id,
    } }, .{});

    const expression = "const f = document.createElement('iframe'); document.body.appendChild(f); f.contentWindow.open('about:blank'); 1";
    try ctx.processMessage(.{ .id = 4, .method = "Runtime.evaluate", .sessionId = session_id, .params = .{ .expression = expression } });
    try testing.expectEqual(3, bc.targets.items.len);
    const child_frame_id = a.mainFrame().?.child_frames.items[0]._frame_id;
    const from_child = bc.targets.items[2];
    try testing.expectEqualSlices(u8, &a_target_id, &from_child.opener_id.?);
    try testing.expectEqualSlices(u8, &id.toFrameId(child_frame_id), &from_child.opener_frame_id.?);
}

// A target's state (node registry, isolated worlds) is cleaned up with its
// own page only, so it must not take in another page's frames.
test "cdp.target: a frame id of another target is rejected" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const targets = try createTargets(&ctx, 2);
    const a = targets[0];
    const b = targets[1];
    const a_frame_id = &id.toFrameId(a.frame_id.?);
    const b_frame_id = &id.toFrameId(b.frame_id.?);

    try ctx.processMessage(.{ .id = 2, .method = "Page.createIsolatedWorld", .sessionId = a.session_id.?, .params = .{ .frameId = b_frame_id, .worldName = "utility" } });
    try ctx.expectSentError(-32000, "Frame with the given id does not belong to the target.", .{ .id = 2 });
    try testing.expectEqual(0, a.isolated_worlds.items.len);

    try ctx.processMessage(.{ .id = 3, .method = "Accessibility.getFullAXTree", .sessionId = a.session_id.?, .params = .{ .frameId = b_frame_id } });
    try ctx.expectSentError(-32000, "Frame with the given id does not belong to the target.", .{ .id = 3 });

    // The target's own frame still works.
    try ctx.processMessage(.{ .id = 4, .method = "Page.createIsolatedWorld", .sessionId = a.session_id.?, .params = .{ .frameId = a_frame_id, .worldName = "utility" } });
    try testing.expect(try sentResult(&ctx, 4) != null);
    try testing.expectEqual(1, a.isolated_worlds.items.len);
}

test "cdp.target: createTarget keeps the about:blank query and fragment" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.createTarget", .params = .{ .url = "about:blank?a#b" } });
    const bc = &ctx.cdp().browser_context.?;
    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    try testing.expectEqualSlices(u8, "about:blank?a#b", frame.url);
}

test "cdp.target: createTarget is capped" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try createTargets(&ctx, CDP.Target.max_targets);
    try ctx.processMessage(.{ .id = 2, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    try ctx.expectSentError(-32000, "Cannot have more than 32 targets at a time", .{ .id = 2 });
}

// chromedp's flow: auto-attach set on the first tab's session, then each new
// tab created and attached explicitly. Each tab must get one session, which
// receives its page's events.
test "cdp.target: setAutoAttach on a page session doesn't attach new pages" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const bc = &ctx.cdp().browser_context.?;
    const first = try testing.firstTarget(bc);
    try ctx.processMessage(.{ .id = 2, .method = "Target.attachToTarget", .params = .{ .targetId = &first.target_id.? } });
    const first_session_id = first.session_id.?;

    try ctx.processMessage(.{ .id = 3, .method = "Target.setAutoAttach", .sessionId = first_session_id, .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false, .flatten = true } });
    try ctx.expectSentResult(null, .{ .id = 3, .session_id = first_session_id });
    try testing.expectEqual(false, ctx.cdp().target_auto_attach);

    try ctx.processMessage(.{ .id = 4, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    const second = bc.targets.items[1];
    try testing.expectEqual(null, second.session_id);

    try ctx.processMessage(.{ .id = 5, .method = "Target.attachToTarget", .params = .{ .targetId = &second.target_id.? } });
    try ctx.expectSentResult(.{ .sessionId = second.session_id.? }, .{ .id = 5 });
    try testing.expectEqual(2, bc.attached_sessions.count());
}

test "cdp.target: closeTarget closes the STARTUP placeholder" {
    var ctx = try testing.context();
    defer ctx.deinit();

    // Not announced yet: there's nothing to close.
    try ctx.processMessage(.{ .id = 1, .method = "Target.closeTarget", .params = .{ .targetId = "TID-STARTUP" } });
    try ctx.expectSentError(-31998, "BrowserContextNotLoaded", .{ .id = 1 });

    try ctx.processMessage(.{ .id = 2, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.expectSentCount(3);

    // Playwright's page.close() on browser.contexts()[0].pages()[0].
    try ctx.processMessage(.{ .id = 3, .method = "Target.closeTarget", .params = .{ .targetId = "TID-STARTUP" } });
    try ctx.expectSentResult(.{ .success = true }, .{ .id = 3, .index = 3 });
    try ctx.expectSentEvent("Target.detachedFromTarget", .{ .targetId = "TID-STARTUP", .sessionId = "STARTUP" }, .{ .index = 4 });
    try ctx.expectSentEvent("Target.targetDestroyed", .{ .targetId = "TID-STARTUP" }, .{ .index = 5 });
    try ctx.expectSentCount(6);

    // Closed for good: not announced again, not closed twice.
    try ctx.processMessage(.{ .id = 4, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.expectSentResult(null, .{ .id = 4, .index = 6 });
    try ctx.expectSentCount(7);
    try ctx.processMessage(.{ .id = 5, .method = "Target.closeTarget", .params = .{ .targetId = "TID-STARTUP" } });
    try ctx.expectSentError(-31998, "BrowserContextNotLoaded", .{ .id = 5 });

    // Real targets are unaffected.
    try ctx.processMessage(.{ .id = 6, .method = "Target.createTarget", .params = .{ .url = "about:blank" } });
    try testing.expectEqual(1, ctx.cdp().browser_context.?.targets.items.len);
}

test "cdp.target: Page.close on the STARTUP session closes the placeholder" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "Target.setAutoAttach", .params = .{ .autoAttach = true, .waitForDebuggerOnStart = false } });
    try ctx.expectSentCount(2);

    try ctx.processMessage(.{ .id = 2, .method = "Page.close", .sessionId = "STARTUP" });
    try ctx.expectSentResult(null, .{ .id = 2, .index = 2, .session_id = "STARTUP" });
    try ctx.expectSentEvent("Target.detachedFromTarget", .{ .targetId = "TID-STARTUP", .sessionId = "STARTUP" }, .{ .index = 3 });
    try ctx.expectSentEvent("Target.targetDestroyed", .{ .targetId = "TID-STARTUP" }, .{ .index = 4 });
    try ctx.expectSentCount(5);

    try ctx.processMessage(.{ .id = 3, .method = "Page.close", .sessionId = "STARTUP" });
    try ctx.expectSentError(-31999, "TargetNotLoaded", .{ .id = 3 });
}
