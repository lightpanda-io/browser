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

const App = @import("../../App.zig");
const Inbox = @import("../../Inbox.zig");
const Notification = @import("../../Notification.zig");

const sys_net = @import("../../sys/net.zig");
const HttpClient = @import("../../network/HttpClient.zig");

const Frame = @import("../../browser/Frame.zig");
const Browser = @import("../../browser/Browser.zig");
const Session = @import("../../browser/Session.zig");

const WS = @import("../WS.zig");
const Link = @import("../Link.zig");
const json_input = @import("../json_input.zig");
const Incrementing = @import("id.zig").Incrementing;
pub const Target = @import("Target.zig");

const network_domain = @import("domains/network.zig");

const js = lp.js;
const log = lp.log;
const json = std.json;
const posix = std.posix;
const Allocator = std.mem.Allocator;

pub const URL_BASE = "chrome://newtab/";

const SessionIdGen = Incrementing(u32, "SID");
const BrowserSessionIdGen = Incrementing(u32, "BSID");
const BrowserContextIdGen = Incrementing(u32, "BID");
// webmcp tool invocation
pub const InvocationIdGen = Incrementing(u32, "INV");

// Generic so that we can inject mocks into it.
const CDP = @This();

app: *App,
browser: Browser,
allocator: Allocator,

// Needed by `--experimental-features sharedbrowser`. The connection that
// started the browser
link: Link,
// Needed by `--experimental-features sharedbrowser`. Connections which joined
// the existing browser
guests: std.ArrayList(*Link) = .empty,

// when true, any target creation must be attached.
target_auto_attach: bool = false,

// Target.setDiscoverTargets: when true, page target changes are reported
// via Target.targetInfoChanged.
target_discover: bool = false,
// Whether discovery has already announced the browser target.
browser_target_discover: bool = false,

// The placeholder page target Target.setAutoAttach announces (see
// dispatchStartupCommand). Once closed, it isn't announced again.
startup_target: enum { none, attached, closed } = .none,

session_id_gen: SessionIdGen = .{},
browser_session_id_gen: BrowserSessionIdGen = .{},
browser_context_id_gen: BrowserContextIdGen = .{},

// Sessions from Target.attachToBrowserTarget, one per call. Distinct from
// the page sessions (BrowserContext.attached_sessions) as they target the
// browser itself and outlive any browser context. The value is the session it
// was attached through, null for the connection itself.
browser_sessions: std.StringArrayHashMapUnmanaged(?[]const u8) = .empty,

// Owns the browser session ids, and their parents', until the connection
// closes: page sessions attached through a browser session, and the download
// events it asked for, keep its id after it detaches.
browser_session_arena: std.heap.ArenaAllocator,

browser_context: ?BrowserContext,
disable_set_cache_disabled: bool = false,

// Browser.setDownloadBehavior sent at the browser level before any context
// exists, as Playwright does once when it connects: like Chrome's default
// context, each context created after it takes it. Its path is in
// browser_session_arena.
default_download: ?DefaultDownload = null,

// Re-used arena for processing a message. Retained until the outermost message
// is processed.
message_depth: u32 = 0,
message_arena: std.heap.ArenaAllocator,

// Retained until the outermost notification handler returns.
notification_arena: std.heap.ArenaAllocator,
notification_depth: u32 = 0,

// Valid for the entire lifetime of the BrowserContext. Should minimize
// (or altogether eliminate) our use of this.
browser_context_arena: std.heap.ArenaAllocator,

// Files handed out as IO stream handles (Page.printToPDF ReturnAsStream).
streams: @import("domains/io.zig").Streams,
// A browser session's own Fetch.enable
browser_fetch: @import("domains/fetch.zig").BrowserFetch,

pub fn init(self: *CDP, app: *App, socket: posix.socket_t, inbox: *Inbox) !void {
    const allocator = app.allocator;
    {
        // this is documentation, and future-proofing, to show exactly where
        // the socket's ownership is
        errdefer sys_net.close(socket);

        self.* = .{
            .app = app,
            .link = undefined,
            .browser = undefined,
            .allocator = allocator,
            .browser_context = null,
            .message_arena = std.heap.ArenaAllocator.init(allocator),
            .notification_arena = std.heap.ArenaAllocator.init(allocator),
            .browser_context_arena = std.heap.ArenaAllocator.init(allocator),
            .browser_session_arena = std.heap.ArenaAllocator.init(allocator),
            .streams = .{ .allocator = allocator },
            .browser_fetch = .{ .intercept_state = try .init(allocator) },
        };
    }

    // takes ownership of the socket
    try self.link.init(app, socket, .cdp, inbox);
    errdefer self.link.deinit();

    try self.browser.init(app, .{ .env = .{ .with_inspector = true } });
}

pub fn deinit(self: *CDP) void {
    if (self.browser_context) |*bc| {
        bc.deinit();
    }

    for (self.guests.items) |guest| {
        guest.send(&WS.CLOSE_GOING_AWAY) catch {};
        guest.destroy();
    }

    // don't deinit, linkFor can still run while the browser is torn down.
    self.guests.clearAndFree(self.allocator);
    self.browser.deinit();
    self.message_arena.deinit();
    self.notification_arena.deinit();
    self.browser_context_arena.deinit();
    self.browser_fetch.deinit();
    self.browser_sessions.deinit(self.allocator);
    self.browser_session_arena.deinit();
    self.streams.deinit();
    self.link.deinit();
}
// Called by the Server run loop when readable bytes arrive on the CDP
// socket. Feeds them through the WS framer and pushes each parsed frame
// into the worker's inbox. Returns false if a close frame was seen (or a
// fatal frame error) so the loop drops the link from its poll set.
//
// Called in the Worker to dispatch a single CDP message bubbled up by
// Driver.drain. The Server run loop already parsed the JSON
// when it pushed the message to the inbox, so we skip straight to
// dispatchParsed without re-parsing. `c.raw` and `c.arena` outlive
// this call (they're owned by the inbox Message which the drain
// frees right after we return), so `c.input`'s string slices stay
// valid for the duration of dispatch.
pub fn onMessage(self: *CDP, c: *Inbox.Message.Cdp) anyerror!void {
    // Once a terminate is pending, don't dispatch
    if (self.browser.env.terminatePending()) {
        return;
    }

    const arena = self.acquireMessageArena();
    defer self.releaseMessageArena();
    return self.dispatchParsed(arena, .{ .link = c.link }, c.link, c.raw, c.input, null);
}

// A detach has to wait for the end of a sync wait: JS on the stack may be using
// the session. The wait can itself be for a request that session paused, so its
// Fetch ends now.
pub fn onDeferred(self: *CDP, msg: *const Inbox.Message) void {
    if (self.browser.env.terminatePending()) {
        return;
    }
    // no context, no paused request
    const bc = &(self.browser_context orelse return);
    switch (msg.payload) {
        .guest_gone => |gone| {
            // By index: releasing a request can run JS, which can open a page
            // and so attach a session.
            var i: usize = 0;
            while (i < bc.attached_sessions.count()) : (i += 1) {
                const attached = bc.attached_sessions.values()[i];
                if (attached.link == gone.link) {
                    attached.target.fetchDisableForSession(attached.id);
                }
            }
        },
        .cdp => |c| {
            if (std.mem.eql(u8, c.input.method, "Target.detachFromTarget") == false) {
                // currently we don't pre-handle any other message during a sync
                // request
                return;
            }
            if (c.input.sessionId) |session_id| {
                if (std.mem.eql(u8, session_id, "STARTUP") or self.canRouteTo(session_id, c.link) == false) {
                    return;
                }
            }
            // The message_arena can be in use by the command that's waiting.
            const arena = bc.acquireNotificationArena();
            defer bc.releaseNotificationArena();
            const command = self.newCommand(arena, .{ .link = c.link }, c.link, c.raw, c.input, null);
            @import("domains/target.zig").releaseDetachingFetch(&command);
        },
        else => {},
    }
}

// See Driver.runsDuringSync. The Fetch commands: they mutate transfer state via
// the interception gate, they don't touch page / session / V8 state.
pub fn runsDuringSync(c: *const Inbox.Message.Cdp) bool {
    const method = c.input.method;
    // If we're going to allow Fetch.disable (which we should), then we kind
    // of need to allow Fetch.enable to make sure they are processed in the
    // intended order.
    return std.mem.eql(u8, method, "Fetch.enable") or
        std.mem.eql(u8, method, "Fetch.disable") or
        std.mem.eql(u8, method, "Fetch.continueRequest") or
        std.mem.eql(u8, method, "Fetch.continueResponse") or
        std.mem.eql(u8, method, "Fetch.getResponseBody") or
        std.mem.eql(u8, method, "Fetch.failRequest") or
        std.mem.eql(u8, method, "Fetch.fulfillRequest") or
        std.mem.eql(u8, method, "Fetch.continueWithAuth");
}

// See Driver.interruptsSync.
pub fn interruptsSync(c: *const Inbox.Message.Cdp) bool {
    const method = c.input.method;
    const teardown = std.mem.eql(u8, method, "Target.closeTarget") or
        std.mem.eql(u8, method, "Target.disposeBrowserContext") or
        std.mem.eql(u8, method, "Page.close");
    // a guest's is refused (guest_commands): it mustn't cut a fetch short
    return teardown and c.link.guest == false;
}

// Parse + dispatch a raw JSON CDP message. Used by tests (which
// don't go through the Network thread / inbox pipeline) and by any
// caller that has bytes rather than a pre-parsed InputMessage.
pub fn processMessage(self: *CDP, msg: []const u8) !void {
    const arena = self.acquireMessageArena();
    defer self.releaseMessageArena();
    return self.dispatch(arena, .{ .link = &self.link }, &self.link, msg, null);
}

fn acquireMessageArena(self: *CDP) Allocator {
    self.message_depth += 1;
    return self.message_arena.allocator();
}

fn releaseMessageArena(self: *CDP) void {
    self.message_depth -= 1;
    if (self.message_depth == 0) {
        _ = self.message_arena.reset(.{ .retain_with_limit = 1024 * 16 });
    }
}

// The worker adopts a connection that joined its browser.
pub fn addGuest(self: *CDP, guest: *Link) void {
    self.guests.append(self.allocator, guest) catch |err| switch (err) {
        error.OutOfMemory => @panic("OOM"),
    };
    log.info(.cdp, "guest joined", .{ .guests = self.guests.items.len });
}

// A guest's connection is gone and the loop stopped reading it. `err` is why
// the loop dropped it, null when the peer left.
pub fn removeGuest(self: *CDP, guest: *Link, err: ?anyerror) void {
    if (self.browser_context) |*bc| {
        var i: usize = 0;
        while (i < bc.attached_sessions.count()) {
            const attached = bc.attached_sessions.values()[i];
            if (attached.link != guest) {
                i += 1;
                continue;
            }
            const target = attached.target;
            // target.session_id is the primary's own id slice
            const was_primary = if (target.session_id) |primary| primary.ptr == attached.id.ptr else false;
            target.fetchDisableForSession(attached.id);
            _ = bc.detachSession(attached.id);
            if (was_primary) {
                // The guest attached first. The next session on the target
                // takes over, else its page events would stop: the handlers
                // need a primary.
                for (bc.attached_sessions.values()) |other| {
                    if (other.target == target and other.link != guest) {
                        target.session_id = other.id;
                        break;
                    }
                }
            }
        }
    }
    if (std.mem.findScalar(*Link, self.guests.items, guest)) |i| {
        _ = self.guests.swapRemove(i);
    }
    const close_frame = if (err) |e| WS.errorReply(e) orelse &WS.CLOSE_NORMAL else &WS.CLOSE_NORMAL;
    guest.send(close_frame) catch {};
    guest.destroy();
    log.info(.cdp, "guest left", .{ .guests = self.guests.items.len, .err = err });
}

pub const SendJSONOpts = struct {
    size_hint: usize = 0,
    session_id: ?[]const u8 = null,
};
pub fn sendJSON(self: *CDP, message: anytype, opts: SendJSONOpts) !void {
    return sendTo(self.linkFor(opts.session_id), message, opts.size_hint);
}

fn sendTo(link: *Link, message: anytype, size_hint: usize) !void {
    try link.sendJSON(message, .{
        .size_hint = size_hint,
        .stringify = .{ .emit_null_optional_fields = false },
    });
}

// The connection that attached `session_id`. The browser's own one for
// anything a guest didn't attach (the browser session, STARTUP, no session).
pub fn linkFor(self: *CDP, session_id: ?[]const u8) *Link {
    if (self.guests.items.len == 0) {
        return &self.link;
    }
    const id = session_id orelse return &self.link;
    const bc = &(self.browser_context orelse return &self.link);
    const attached = bc.attached_sessions.get(id) orelse return &self.link;
    return attached.link;
}

// Parse-then-dispatch entry point. Used by:
//   - CDP.processMessage (tests, and any other caller that hands us
//     raw JSON bytes).
//   - Target.sendMessageToTarget (a CDP command that wraps another
//     CDP message as a string parameter and forwards it through the
//     dispatch table).
// The normal Network-thread path doesn't go through here — it parses
// once on the Network thread and reaches dispatchParsed directly via
// onMessage.
// `target_session_id` routes a page command that has no sessionId of its own
// (Target.sendMessageToTarget wraps one).
pub fn dispatch(self: *CDP, arena: Allocator, sender: Command.Sender, link: *Link, str: []const u8, target_session_id: ?[]const u8) !void {
    var raw = str;
    const input = json_input.parseLeaky(InputMessage, arena, &raw, .{
        .ignore_unknown_fields = true,
    }) catch return error.InvalidJSON;
    return self.dispatchParsed(arena, sender, link, raw, input, target_session_id);
}

// Dispatch a pre-parsed CDP message. The caller is responsible for
// keeping `str` and the backing storage for `input`'s string slices
// alive for the duration of the call.
fn dispatchParsed(self: *CDP, arena: Allocator, sender: Command.Sender, link: *Link, str: []const u8, input: InputMessage, target_session_id: ?[]const u8) !void {
    lp.metrics.serve_commands.incr(.cdp);

    var command = self.newCommand(arena, sender, link, str, input, target_session_id);

    if (link != &self.link and self.guestAllowed(&command, input.method) == false) {
        return command.sendError(-32000, "Not allowed on a connection that joined the browser", .{});
    }

    // See dispatchStartupCommand for more info on this.
    var is_startup = false;
    if (input.sessionId) |input_session_id| {
        if (std.mem.eql(u8, input_session_id, "STARTUP")) {
            is_startup = true;
        } else if (self.canRouteTo(input_session_id, link) == false) {
            // as in Chrome, a connection only reaches the sessions it attached
            return command.sendError(-32001, "Unknown sessionId", .{});
        }
    }

    if (is_startup) {
        dispatchStartupCommand(&command, input.method) catch |err| {
            command.sendError(-31999, @errorName(err), .{}) catch return err;
        };
    } else {
        dispatchCommand(&command, input.method) catch |err| {
            switch (err) {
                error.InvalidMethod, error.UnknownDomain, error.UnknownMethod => {
                    lp.metrics.serve_unknown_commands.incr(.cdp);
                    // Chrome's code and wording; drivers feature-detect on it.
                    const message = command.arena.print("'{s}' wasn't found", .{input.method}) catch return err;
                    command.sendError(-32601, message, .{}) catch return err;
                },
                else => command.sendError(-31998, @errorName(err), .{}) catch return err,
            }
        };
    }
}

fn newCommand(self: *CDP, arena: Allocator, sender: Command.Sender, link: *Link, str: []const u8, input: InputMessage, target_session_id: ?[]const u8) Command {
    return .{
        .input = .{
            .json = str,
            .id = input.id,
            .action = "",
            .params = input.params,
            .session_id = input.sessionId,
        },
        .cdp = self,
        .link = link,
        .arena = arena,
        .sender = sender,
        .browser_context = if (self.browser_context) |*bc| bc else null,
        .routing_session_id = input.sessionId orelse target_session_id,
    };
}

fn canRouteTo(self: *const CDP, session_id: []const u8, link: *const Link) bool {
    return self.isValidSessionId(session_id) and self.attachedElsewhere(session_id, link) == false;
}

// A CDP session isn't 100% fully driven by the driver. There's are
// independent actions that the browser is expected to take. For example
// Puppeteer expects the browser to startup a tab and thus have existing
// targets.
// To this end, we create a [very] dummy BrowserContext, Target and
// Session. There isn't actually a BrowserContext, just a special id.
// When messages are received with the "STARTUP" sessionId, we do
// "special" handling - the bare minimum we need to do until the driver
// switches to a real BrowserContext.
// (I can imagine this logic will become driver-specific)
fn dispatchStartupCommand(command: *Command, method: []const u8) !void {
    // Stagehand parses the response and error if we don't return a
    // correct one for Page.getFrameTree on startup call.
    if (std.mem.eql(u8, method, "Page.getFrameTree")) {
        // The Page.getFrameTree handles startup response gracefully.
        return dispatchCommand(command, method);
    }

    // Drivers wait for the target's detach after asking to close it.
    if (std.mem.eql(u8, method, "Page.close")) {
        return @import("domains/target.zig").closeStartupTarget(command, null);
    }

    // The placeholder session has no page behind it: an empty
    // result would look like success while nothing happened.
    // Say so, and point at the way to get a real target.
    const page_needed = blk: {
        if (std.mem.eql(u8, method, "Page.navigate")) {
            break :blk true;
        }

        const i = std.mem.findScalar(u8, method, '.') orelse break :blk false;
        const action = method[i + 1 ..];
        if (std.mem.eql(u8, action, "enable") or std.mem.eql(u8, action, "disable")) {
            break :blk false;
        }
        const startup_page_domains = std.StaticStringMap(void).initComptime(.{
            .{ "DOM", {} },
            .{ "CSS", {} },
            .{ "Accessibility", {} },
            .{ "Input", {} },
        });
        break :blk startup_page_domains.has(method[0..i]);
    };

    if (page_needed) {
        return command.sendError(-32000, "No page on the STARTUP session; create a real target with Target.createTarget", .{});
    }

    return command.sendResult(null, .{});
}

fn dispatchCommand(command: *Command, method: []const u8) !void {
    const domain = blk: {
        const i = std.mem.findScalarPos(u8, method, 0, '.') orelse {
            return error.InvalidMethod;
        };
        command.input.action = method[i + 1 ..];
        break :blk method[0..i];
    };

    switch (domain.len) {
        2 => switch (@as(u16, @bitCast(domain[0..2].*))) {
            asUint(u16, "LP") => return @import("domains/lp.zig").processMessage(command),
            asUint(u16, "IO") => return @import("domains/io.zig").processMessage(command),
            else => {},
        },
        3 => switch (@as(u24, @bitCast(domain[0..3].*))) {
            asUint(u24, "DOM") => return @import("domains/dom.zig").processMessage(command),
            asUint(u24, "Log") => return @import("domains/log.zig").processMessage(command),
            asUint(u24, "CSS") => return @import("domains/css.zig").processMessage(command),
            else => {},
        },
        4 => switch (@as(u32, @bitCast(domain[0..4].*))) {
            asUint(u32, "Page") => return @import("domains/page.zig").processMessage(command),
            else => {},
        },
        5 => switch (@as(u40, @bitCast(domain[0..5].*))) {
            asUint(u40, "Fetch") => return @import("domains/fetch.zig").processMessage(command),
            asUint(u40, "Input") => return @import("domains/input.zig").processMessage(command),
            else => {},
        },
        6 => switch (@as(u48, @bitCast(domain[0..6].*))) {
            asUint(u48, "Target") => return @import("domains/target.zig").processMessage(command),
            asUint(u48, "Audits") => return @import("domains/audits.zig").processMessage(command),
            asUint(u48, "WebMCP") => return @import("domains/webmcp.zig").processMessage(command),
            else => {},
        },
        7 => switch (@as(u56, @bitCast(domain[0..7].*))) {
            asUint(u56, "Browser") => return @import("domains/browser.zig").processMessage(command),
            asUint(u56, "Runtime") => return @import("domains/runtime.zig").processMessage(command),
            asUint(u56, "Network") => return network_domain.processMessage(command),
            asUint(u56, "Storage") => return @import("domains/storage.zig").processMessage(command),
            asUint(u56, "Console") => return @import("domains/console.zig").processMessage(command),
            else => {},
        },
        8 => switch (@as(u64, @bitCast(domain[0..8].*))) {
            asUint(u64, "Security") => return @import("domains/security.zig").processMessage(command),
            asUint(u64, "Debugger") => return @import("domains/debugger.zig").processMessage(command),
            else => {},
        },
        9 => switch (@as(u72, @bitCast(domain[0..9].*))) {
            asUint(u72, "Emulation") => return @import("domains/emulation.zig").processMessage(command),
            asUint(u72, "Inspector") => return @import("domains/inspector.zig").processMessage(command),
            else => {},
        },
        10 => switch (@as(u80, @bitCast(domain[0..10].*))) {
            asUint(u80, "DOMStorage") => return @import("domains/dom_storage.zig").processMessage(command),
            else => {},
        },
        11 => switch (@as(u88, @bitCast(domain[0..11].*))) {
            asUint(u88, "Performance") => return @import("domains/performance.zig").processMessage(command),
            else => {},
        },
        13 => switch (@as(u104, @bitCast(domain[0..13].*))) {
            asUint(u104, "Accessibility") => return @import("domains/accessibility.zig").processMessage(command),
            else => {},
        },

        else => {},
    }

    return error.UnknownDomain;
}

pub fn resolveSessionId(self: *const CDP, input_session_id: []const u8) ?[]const u8 {
    if (self.browser_sessions.getKey(input_session_id)) |browser_session_id| {
        return browser_session_id;
    }
    const browser_context = if (self.browser_context) |*bc| bc else return null;
    return browser_context.attached_sessions.getKey(input_session_id);
}

fn isValidSessionId(self: *const CDP, input_session_id: []const u8) bool {
    return self.resolveSessionId(input_session_id) != null;
}

// What a connection that joined the browser (sharedbrowser) may send.
// Much of the state is the target's or the browser's, not the session's (e.g.
// Network.enable, the UA override, auto-attach): a guest changing it would
// change it for the browser's own connection. So a guest gets what Hermes'
// supervisor uses, plus what only reads or only touches its own session.
// Fetch.enable is the exception: interception is the target's, so a guest's
// takes it over (Hermes' dialog bridge needs it).
const GuestScope = enum {
    any,
    // Only on one of its own page sessions. Without one, the command lands on
    // the first target and the owner's session: its events (requestPaused
    // too) go to the owner, and an interception the guest enabled outlives it.
    page_session,
};
const guest_commands = std.StaticStringMap(GuestScope).initComptime(.{
    .{ "Browser.getVersion", .any },
    .{ "Target.getTargets", .any },
    .{ "Target.getTargetInfo", .any },
    .{ "Target.createTarget", .any },
    .{ "Target.attachToTarget", .any },
    .{ "Target.attachToBrowserTarget", .any },
    .{ "Target.detachFromTarget", .any },
    .{ "Target.setAutoAttach", .page_session },
    .{ "Runtime.enable", .page_session },
    .{ "Runtime.disable", .page_session },
    .{ "Runtime.evaluate", .page_session },
    .{ "Page.enable", .page_session },
    .{ "Page.disable", .page_session },
    .{ "Page.getFrameTree", .page_session },
    .{ "Page.addScriptToEvaluateOnNewDocument", .page_session },
    .{ "Page.handleJavaScriptDialog", .page_session },
    .{ "Input.insertText", .page_session },
    .{ "Fetch.enable", .page_session },
    .{ "Fetch.disable", .page_session },
    .{ "Fetch.continueRequest", .page_session },
    .{ "Fetch.fulfillRequest", .page_session },
});

fn guestAllowed(self: *const CDP, cmd: *const Command, method: []const u8) bool {
    return switch (guest_commands.get(method) orelse return false) {
        .any => true,
        .page_session => blk: {
            const session_id = cmd.routing_session_id orelse break :blk false;
            const bc = &(self.browser_context orelse break :blk false);
            break :blk bc.attached_sessions.contains(session_id);
        },
    };
}

// Whether `session_id` is a page session another connection attached.
fn attachedElsewhere(self: *const CDP, session_id: []const u8, link: *const Link) bool {
    if (self.guests.items.len == 0) {
        return false;
    }
    const bc = &(self.browser_context orelse return false);
    const attached = bc.attached_sessions.get(session_id) orelse return false;
    return attached.link != link;
}

/// Browser.setDownloadBehavior's config, see default_download
pub const DefaultDownload = struct {
    behavior: Session.DownloadBehavior,
    path: ?[]const u8,
    events_enabled: bool,
};

pub fn createBrowserContext(self: *CDP) ![]const u8 {
    if (self.browser_context != null) {
        return error.AlreadyExists;
    }
    const id = self.browser_context_id_gen.next();

    self.browser_context = @as(BrowserContext, undefined);
    const browser_context = &self.browser_context.?;

    try BrowserContext.init(browser_context, id, self);
    if (self.default_download) |download| {
        try browser_context.setDownload(download, null);
    }
    return id;
}

pub fn disposeBrowserContext(self: *CDP) void {
    const bc = &(self.browser_context orelse return);
    bc.deinit();
    self.browser.closeSession();
    self.browser_context = null;
    _ = self.browser_context_arena.reset(.{ .retain_with_limit = 1024 * 16 });
}

const SendEventOpts = struct {
    session_id: ?[]const u8 = null,
    // The connection to send it on, else finds it based on session_id
    link: ?*Link = null,
};
pub fn sendEvent(self: *CDP, method: []const u8, p: anytype, opts: SendEventOpts) !void {
    return sendTo(opts.link orelse self.linkFor(opts.session_id), .{
        .method = method,
        .params = if (comptime @typeInfo(@TypeOf(p)) == .null) struct {}{} else p,
        .sessionId = opts.session_id,
    }, 0);
}

pub const BrowserContext = struct {
    // A CDP session attached to a page target. Each owns a V8 inspector
    // session; V8 keeps `Runtime.enable` state and remote object ids per
    // session, so a command is answered on the session it was sent through
    // and a session only gets the inspector events it enabled.
    pub const AttachedSession = struct {
        id: []const u8,
        parent_id: ?[]const u8,
        target: *Target,
        // The connection that attached it, which gets its events.
        link: *Link,
        inspector_session: js.Inspector.Session,
        page_enabled: bool = false,
        // The domains this session enabled. As in Chrome, a domain's events
        // go to each session that enabled it.
        domains: std.EnumSet(Domain) = .empty,

        pub const Domain = enum { log, network, runtime };

        /// V8 -> this session. Stamp OUR id on responses and events.
        pub fn onInspectorResponse(ctx: *anyopaque, _: u32, msg: []const u8) void {
            const self: *AttachedSession = @ptrCast(@alignCast(ctx));
            sendInspectorMessage(self.link, msg, self.id) catch |err| {
                log.debug(.cdp, "send inspector response", .{ .err = err });
            };
        }

        pub fn onInspectorEvent(ctx: *anyopaque, msg: []const u8) void {
            const self: *AttachedSession = @ptrCast(@alignCast(ctx));
            if (log.enabled(.cdp, .debug)) {
                // msg should be {"method":<method>,...
                lp.assert(std.mem.startsWith(u8, msg, "{\"method\":"), "onInspectorEvent prefix", .{});
                const method_end = std.mem.findScalar(u8, msg, ',') orelse {
                    log.err(.cdp, "invalid inspector event", .{ .msg = msg });
                    return;
                };
                const method = msg[10..method_end];
                log.debug(.cdp, "inspector event", .{ .method = method, .session_id = self.id });
            }

            sendInspectorMessage(self.link, msg, self.id) catch |err| {
                log.debug(.cdp, "send inspector event", .{ .err = err });
            };
        }
    };
    id: []const u8,
    cdp: *CDP,

    // Represents the browser session. There is no equivalent in CDP. For
    // all intents and purpose, from CDP's point of view our Browser and
    // our Session more or less maps to a BrowserContext. THIS HAS ZERO
    // RELATION TO SESSION_ID
    session: *Session,

    // Tied to the lifetime of the BrowserContext
    arena: Allocator,

    // From the parent's notification_arena.allocator(). Most of the CDP
    // code paths deal with a cmd which has its own arena (from the
    // message_arena). But notifications happen outside of the typical CDP
    // request->response, and thus don't have a cmd and don't have an arena.
    notification_arena: Allocator,

    // The page targets, in creation order. Each maps to one top-level Page
    // of `session`.
    targets: std.ArrayList(*Target) = .empty,

    // Inspector context group of the next target. Never 0.
    next_group_id: js.Inspector.GroupId = 1,

    // Every session attached to a page target, by session id.
    // Insertion-ordered so detach events come out in attach order.
    //
    // Request with a session id that isn't there is rejected.
    attached_sessions: std.StringArrayHashMapUnmanaged(*AttachedSession) = .empty,

    http_proxy_changed: bool = false,
    user_agent_changed: bool = false,
    blocked_urls_changed: bool = false,

    download_session_id: ?[]const u8 = null,

    notification: *Notification,

    // webmcp tool invocation
    invocation_id_gen: CDP.InvocationIdGen = .{},
    // WebMCP domain state. Populated when `WebMCP.enable` is received.
    webmcp_invocations: std.AutoHashMapUnmanaged(u32, *@import("domains/webmcp.zig").Invocation) = .empty,

    fn init(self: *BrowserContext, id: []const u8, cdp: *CDP) !void {
        const allocator = cdp.allocator;

        // Create notification for this BrowserContext
        const notification = try Notification.init(allocator);
        errdefer notification.deinit();

        const session = try cdp.browser.newSession(notification);
        if (cdp.app.config.cookieFile()) |cookie_path| {
            lp.cookies.loadFromFile(session, cookie_path);
        }

        self.* = .{
            .id = id,
            .cdp = cdp,
            .session = session,
            .arena = cdp.browser_context_arena.allocator(),
            .notification_arena = cdp.notification_arena.allocator(),
            .notification = notification,
        };
        errdefer self.deinit();

        try notification.register(.frame_remove, self, onFrameRemove);
        try notification.register(.frame_created, self, onFrameCreated);
        try notification.register(.popup_opened, self, onPopupOpened);
        try notification.register(.frame_navigate, self, onFrameNavigate);
        try notification.register(.frame_navigated, self, onFrameNavigated);
        try notification.register(.frame_navigated_within_document, self, onFrameNavigatedWithinDocument);
        try notification.register(.frame_navigate_failed, self, onFrameNavigateFailed);
        try notification.register(.frame_child_frame_created, self, onFrameChildFrameCreated);
        try notification.register(.frame_child_frame_detached, self, onFrameChildFrameDetached);
        try notification.register(.frame_destroyed, self, onFrameDestroyed);
        try notification.register(.frame_dom_content_loaded, self, onFrameDOMContentLoaded);
        try notification.register(.frame_loaded, self, onFrameLoaded);
        try notification.register(.file_chooser_opening, self, onFileChooserOpening);
        try notification.register(.javascript_dialog_opening, self, onJavascriptDialogOpening);
        try notification.register(.javascript_dialog_closed, self, onJavascriptDialogClosed);
        try cdp.browser_fetch.register(notification);
    }

    pub fn deinit(self: *BrowserContext) void {
        const browser = &self.cdp.browser;
        const allocator = self.cdp.allocator;

        // resetContextGroup detach the inspector from all contexts.
        // It appends async tasks, so we make sure we run the message loop
        // before deinit it.
        for (self.targets.items) |target| {
            self.inspector().resetContextGroup(target.group_id);
        }
        self.detachAllSessions();

        // Before closeSession: the targets must not process any new
        // notification, and their isolated world contexts must go before
        // the page contexts they're nested in. Each target leaves the list
        // before it's freed: its deinit can run callbacks (e.g. an aborted
        // transfer) that look up the other targets.
        while (self.targets.pop()) |target| {
            target.deinit();
        }
        self.targets.deinit(allocator);

        self.cdp.browser_fetch.contextClosing(self.notification);
        self.notification.unregisterAll(self);

        if (self.cdp.app.config.cookieJarFile()) |cookie_jar_path| {
            lp.cookies.saveToFile(&self.session.cookie_jar, cookie_jar_path);
        }

        browser.closeSession();

        self.attached_sessions.deinit(allocator);

        // Session.deinit (called via closeSession above) already cleared this
        // notification off any ownerless CorsGate/RobotsGate transfers.
        self.notification.deinit();

        if (self.http_proxy_changed) {
            // has to be called after browser.closeSession, since it won't
            // work if there are active connections.
            browser.http_client.changeProxy(null) catch |err| {
                log.warn(.http, "changeProxy", .{ .err = err });
            };
        }
        if (self.user_agent_changed) {
            browser.http_client.clearUserAgentOverride();
        }
        browser.http_client.clearAcceptLanguageOverride();
        browser.http_client.offline = false;
        browser.http_client.disableCache(false);
        if (self.blocked_urls_changed) {
            browser.http_client.resetBlockedUrls() catch |err| {
                log.warn(.http, "resetBlockedUrls", .{ .err = err });
            };
        }
        browser.clearPermissions();
    }

    // A new target, not bound to a page yet: the next page created in the
    // session gets it (see onFrameCreated).
    pub fn createTarget(self: *BrowserContext) !*Target {
        const target = try Target.init(self, self.next_group_id);
        errdefer target.deinit();
        try self.targets.append(self.cdp.allocator, target);
        self.next_group_id += 1;
        return target;
    }

    // Closes `target` and its page, then frees it.
    pub fn closeTarget(self: *BrowserContext, target: *Target) !void {
        defer self.removeTarget(target);
        try target.close();
    }

    // Frees `target`, which must be closed (see Target.close).
    fn removeTarget(self: *BrowserContext, target: *Target) void {
        if (std.mem.findScalar(*Target, self.targets.items, target)) |i| {
            // Ordered: commands with no session go to targets.items[0] (see
            // Command.target), which stays the oldest target when another one
            // closes.
            _ = self.targets.orderedRemove(i);
        }
        target.deinit();
    }

    // The target the client knows by `target_id`.
    pub fn findTarget(self: *const BrowserContext, target_id: []const u8) ?*Target {
        for (self.targets.items) |target| {
            const tid = target.target_id orelse continue;
            if (std.mem.eql(u8, &tid, target_id)) {
                return target;
            }
        }
        return null;
    }

    // The target whose page has `root_frame_id` as root frame. Unlike
    // targetForFrame, a child frame doesn't match.
    pub fn findTargetByRootFrameId(self: *const BrowserContext, root_frame_id: u32) ?*Target {
        for (self.targets.items) |target| {
            if (target.frame_id == root_frame_id) {
                return target;
            }
        }
        return null;
    }

    // The target whose page `frame_id` belongs to: its root frame or a child
    // frame.
    pub fn targetForFrame(self: *const BrowserContext, frame_id: u32) ?*Target {
        if (self.findTargetByRootFrameId(frame_id)) |target| {
            return target;
        }
        const frame = self.session.findFrameByFrameId(frame_id) orelse return null;
        return self.findTargetByRootFrameId(frame.page.frame._frame_id);
    }

    fn onFrameRemove(ctx: *anyopaque, event: Notification.FrameRemove) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        const target = self.findTargetByRootFrameId(event.frame_id) orelse return;
        @import("domains/page.zig").frameRemove(target);
        if (event.closing and !target.closing) {
            // Closed by its page's script (window.close), or with its opener:
            // not through closeTarget, which would free it.
            defer self.removeTarget(target);
            try target.destroyed();
        }
    }

    fn onPopupOpened(ctx: *anyopaque, event: *const Notification.PopupOpened) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        const target = self.findTargetByRootFrameId(event.popup._frame_id) orelse return;
        const toFrameId = @import("id.zig").toFrameId;
        target.target_id = toFrameId(event.popup._frame_id);
        if (self.targetForFrame(event.opener._frame_id)) |opener| {
            target.opener_id = opener.target_id;
        }
        target.opener_frame_id = toFrameId(event.opener._frame_id);
        return @import("domains/target.zig").popupOpened(target);
    }

    // A new top-level Page, or the replacement of one after a root
    // navigation (same frame id). A new page binds the target created for
    // it (Target.createTarget) or, created another way, gets its own:
    // reported when it's a popup (onPopupOpened), else on Target.setAutoAttach.
    fn onFrameCreated(ctx: *anyopaque, frame: *Frame) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        const target = self.findTargetByRootFrameId(frame._frame_id) orelse blk: {
            for (self.targets.items) |target| {
                if (target.frame_id == null) {
                    break :blk target;
                }
            }
            break :blk try self.createTarget();
        };
        target.frame_id = frame._frame_id;
        return @import("domains/page.zig").frameCreated(target);
    }

    fn onFrameNavigate(ctx: *anyopaque, msg: *const Notification.FrameNavigate) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        const target = self.targetForFrame(msg.frame_id) orelse return;
        return @import("domains/page.zig").frameNavigate(target, msg);
    }

    fn onFrameNavigated(ctx: *anyopaque, msg: *const Notification.FrameNavigated) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        const target = self.targetForFrame(msg.frame_id) orelse return;
        const arena = self.acquireNotificationArena();
        defer self.releaseNotificationArena();
        return @import("domains/page.zig").frameNavigated(arena, target, msg);
    }

    fn onFrameNavigateFailed(ctx: *anyopaque, msg: *const Notification.FrameNavigateFailed) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        const target = self.targetForFrame(msg.frame_id) orelse return;
        return @import("domains/page.zig").frameNavigateFailed(target, msg);
    }

    fn onFrameNavigatedWithinDocument(ctx: *anyopaque, msg: *const Notification.FrameNavigatedWithinDocument) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        const target = self.targetForFrame(msg.frame_id) orelse return;
        return @import("domains/page.zig").frameNavigatedWithinDocument(target, msg);
    }

    fn onFrameDestroyed(ctx: *anyopaque, frame: *const Frame) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        const target = self.findTargetByRootFrameId(frame.page.frame._frame_id) orelse return;
        @import("domains/page.zig").frameDestroyed(target, frame);
    }

    fn onFrameChildFrameCreated(ctx: *anyopaque, msg: *const Notification.FrameChildFrameCreated) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        const target = self.targetForFrame(msg.parent_id) orelse return;
        return @import("domains/page.zig").frameChildFrameCreated(target, msg);
    }

    fn onFrameChildFrameDetached(ctx: *anyopaque, msg: *const Notification.FrameChildFrameDetached) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        const target = self.targetForFrame(msg.parent_id) orelse return;
        return @import("domains/page.zig").frameChildFrameDetached(target, msg);
    }

    fn onFrameDOMContentLoaded(ctx: *anyopaque, msg: *const Notification.FrameDOMContentLoaded) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        const target = self.targetForFrame(msg.frame_id) orelse return;
        return @import("domains/page.zig").frameDOMContentLoaded(target, msg);
    }

    fn onFrameLoaded(ctx: *anyopaque, msg: *const Notification.FrameLoaded) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        const target = self.targetForFrame(msg.frame_id) orelse return;
        return @import("domains/page.zig").frameLoaded(target, msg);
    }

    fn onFileChooserOpening(ctx: *anyopaque, msg: *const Notification.FileChooserOpening) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        const target = self.targetForFrame(msg.frame_id) orelse return;
        return @import("domains/page.zig").fileChooserOpening(target, msg);
    }

    fn onJavascriptDialogOpening(ctx: *anyopaque, msg: *const Notification.JavascriptDialogOpening) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        const target = self.targetForFrame(msg.frame_id) orelse return;
        return @import("domains/page.zig").javascriptDialogOpening(target, msg);
    }

    fn onJavascriptDialogClosed(ctx: *anyopaque, msg: *const Notification.JavascriptDialogClosed) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        const target = self.targetForFrame(msg.frame_id) orelse return;
        return @import("domains/page.zig").javascriptDialogClosed(target, msg);
    }

    // Browser.setDownloadBehavior's config, the events going to `session_id`
    // (sessionless when null, as asked at the browser level).
    pub fn setDownload(self: *BrowserContext, download: DefaultDownload, session_id: ?[]const u8) !void {
        const session = self.session;
        session.download_behavior = download.behavior;
        // Frame reads the path on later navigations: it lives in the
        // session's arena
        session.download_path = if (download.path) |p| try session.arena.dupe(u8, p) else null;
        session.download_events_enabled = download.events_enabled;
        self.download_session_id = session_id;
        if (download.events_enabled) {
            try self.downloadEventsEnable();
        } else {
            self.downloadEventsDisable();
        }
    }

    // Registers for the download notifications dispatched by Frame when a
    // navigation is treated as a file download. Idempotent. See issue #2701.
    // Browser-level events: not tied to a target.
    pub fn downloadEventsEnable(self: *BrowserContext) !void {
        try self.notification.register(.download_will_begin, self, onDownloadWillBegin);
        try self.notification.register(.download_progress, self, onDownloadProgress);
        try self.notification.register(.download_data, self, onDownloadData);
    }

    pub fn downloadEventsDisable(self: *BrowserContext) void {
        self.notification.unregister(.download_will_begin, self);
        self.notification.unregister(.download_progress, self);
        self.notification.unregister(.download_data, self);
    }

    fn onDownloadWillBegin(ctx: *anyopaque, msg: *const Notification.DownloadWillBegin) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        return @import("domains/browser.zig").downloadWillBegin(self, msg);
    }

    fn onDownloadProgress(ctx: *anyopaque, msg: *const Notification.DownloadProgress) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        return @import("domains/browser.zig").downloadProgress(self, msg);
    }

    fn onDownloadData(ctx: *anyopaque, msg: *const Notification.DownloadData) !void {
        const self: *BrowserContext = @ptrCast(@alignCast(ctx));
        return @import("domains/lp.zig").downloadData(self, msg);
    }

    pub fn acquireNotificationArena(self: *BrowserContext) Allocator {
        self.cdp.notification_depth += 1;
        return self.notification_arena;
    }

    pub fn releaseNotificationArena(self: *BrowserContext) void {
        self.cdp.notification_depth -= 1;
        if (self.cdp.notification_depth == 0) {
            _ = self.cdp.notification_arena.reset(.{ .retain_with_limit = 1024 * 64 });
        }
    }

    pub inline fn inspector(self: *const BrowserContext) *js.Inspector {
        return self.cdp.browser.env.inspector.?;
    }

    /// Attaches `session_id` to `target` with its own inspector session.
    /// The id is copied into the context's arena.
    pub fn attachSession(self: *BrowserContext, target: *Target, session_id: []const u8, parent_id: ?[]const u8, link: *Link) !*AttachedSession {
        if (self.attached_sessions.contains(session_id)) {
            return error.SessionAlreadyAttached;
        }
        const allocator = self.cdp.allocator;

        const attached = try allocator.create(AttachedSession);
        errdefer allocator.destroy(attached);

        attached.* = .{
            .id = try self.arena.dupe(u8, session_id),
            .parent_id = parent_id,
            .target = target,
            .link = link,
            .inspector_session = undefined,
        };
        attached.inspector_session.init(self.inspector(), target.group_id, attached);
        errdefer attached.inspector_session.deinit();

        try self.attached_sessions.put(allocator, attached.id, attached);
        return attached;
    }

    /// Stops the session's inspector session and forgets it.
    /// Returns false when no such session is attached.
    pub fn detachSession(self: *BrowserContext, session_id: []const u8) bool {
        const kv = self.attached_sessions.fetchOrderedRemove(session_id) orelse return false;
        const target = kv.value.target;
        if (target.session_id) |primary| {
            if (std.mem.eql(u8, primary, session_id)) {
                target.session_id = null;
            }
        }
        if (kv.value.domains.contains(.network)) {
            target.networkDisable(kv.value);
        }
        if (kv.value.domains.contains(.runtime)) {
            target.runtimeDisable(kv.value);
        }
        self.destroySession(kv.value);
        return true;
    }

    // Detaches every session attached to `target`.
    pub fn detachTargetSessions(self: *BrowserContext, target: *Target) void {
        var i: usize = 0;
        while (i < self.attached_sessions.count()) {
            const attached = self.attached_sessions.values()[i];
            if (attached.target != target) {
                i += 1;
                continue;
            }
            self.attached_sessions.orderedRemoveAt(i);
            self.destroySession(attached);
        }
        target.session_id = null;
    }

    pub fn detachAllSessions(self: *BrowserContext) void {
        for (self.attached_sessions.values()) |attached| {
            self.destroySession(attached);
        }
        self.attached_sessions.clearRetainingCapacity();
        for (self.targets.items) |target| {
            target.session_id = null;
        }
    }

    fn destroySession(self: *BrowserContext, attached: *AttachedSession) void {
        if (self.download_session_id) |download_session_id| {
            if (std.mem.eql(u8, download_session_id, attached.id)) {
                // Like Chrome, the download behavior goes away with the
                // session that set it.
                self.download_session_id = null;
                self.session.download_behavior = .deny;
                self.session.download_events_enabled = false;
                self.downloadEventsDisable();
            }
        }
        self.notification.unregisterAll(attached);
        attached.inspector_session.deinit();
        self.cdp.allocator.destroy(attached);
    }

    // This is hacky x 2. First, we create the JSON payload by gluing the
    // session_id onto it. Second, we're much more client/websocket aware than
    // we should be.
    fn sendInspectorMessage(link: *Link, msg: []const u8, session_id: []const u8) !void {
        const allocator = link.acquireSendArena();
        defer link.releaseSendArena();

        const field = ",\"sessionId\":\"";

        // + 1 for the closing quote after the session id
        // + 10 for the max websocket header
        const message_len = msg.len + session_id.len + 1 + field.len + 10;

        var buf: std.ArrayList(u8) = .empty;
        buf.ensureTotalCapacityPrecise(allocator, message_len) catch |err| {
            log.err(.cdp, "inspector buffer", .{ .err = err });
            return;
        };

        // reserve 10 bytes for websocket header
        buf.appendSliceAssumeCapacity(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });

        // -1  because we don't want the closing brace '}'
        buf.appendSliceAssumeCapacity(msg[0 .. msg.len - 1]);
        buf.appendSliceAssumeCapacity(field);
        buf.appendSliceAssumeCapacity(session_id);
        buf.appendSliceAssumeCapacity("\"}");
        if (comptime lp.IS_DEBUG) {
            std.debug.assert(buf.items.len == message_len);
        }

        try link.sendJSONRaw(buf);
    }
};

/// see: https://chromium.googlesource.com/chromium/src/+/master/third_party/blink/renderer/bindings/core/v8/V8BindingDesign.md#world
/// The current understanding. An isolated world lives in the same isolate, but a separated context.
/// Clients create this to be able to create variables and run code without interfering with the
/// normal namespace and values of the webframe. Similar to the main context we need to pretend to recreate it after
/// a executionContextsCleared event which happens when navigating to a new frame. A client can have a command be executed
/// An isolated world is identified by its name and has one V8::Context per
/// frame it has been seeded into. A world enters a frame on an explicit
/// trigger: Page.createIsolatedWorld or, or a preload script which is seeded
/// into every frame. Once seeded, the frame's context is rebuilt on every
/// navigation with no further client involvement.
/// Frame ids are stable across a child frame's re-navigation (the Frame is
/// torn down and re-initialized in place), so a per-frame context is removed
/// on frame_destroyed and created again on the frame's next frame_navigated.
pub const IsolatedWorld = struct {
    arena: *lp.Arena,
    browser: *Browser,
    name: []const u8,
    grant_universal_access: bool,
    contexts: std.ArrayList(FrameContext) = .empty,

    // Frames this world has been seeded into, by frame id.
    seeded_frames: std.ArrayList(u32) = .empty,

    // Identity tracking for this isolated world (separate from main world).
    // Shared by all of the world's frame contexts, like the main world shares
    // Page.identity across frames, and reset with them on root teardown.
    identity: js.Identity,

    const FrameContext = struct {
        frame: *const Frame,
        context: *js.Context,
    };

    pub fn deinit(self: *IsolatedWorld) void {
        self.removeAllContexts();
        self.arena.release();
    }

    pub fn seed(self: *IsolatedWorld, frame_id: u32) !void {
        if (self.isSeeded(frame_id)) {
            return;
        }
        return self.seeded_frames.append(self.arena.allocator(), frame_id);
    }

    pub fn isSeeded(self: *const IsolatedWorld, frame_id: u32) bool {
        return std.mem.findScalar(u32, self.seeded_frames.items, frame_id) != null;
    }

    // Keyed by Frame, not frame id: a retired root Page keeps its frame id
    // while its deferred teardown is pending, and that teardown must not
    // touch the live page's context.
    pub fn contextFor(self: *const IsolatedWorld, frame: *const Frame) ?*js.Context {
        for (self.contexts.items) |fc| {
            if (fc.frame == frame) {
                return fc.context;
            }
        }
        return null;
    }

    // Callers must register the returned context with the inspector
    pub fn createContext(self: *IsolatedWorld, frame: *Frame) !*js.Context {
        lp.assert(self.contextFor(frame) == null, "IsolatedWorld.createContext duplicate", .{ .frame_id = frame._frame_id });

        const browser = self.browser;
        const ctx = try browser.env.createContext(frame, .{
            .identity = &self.identity,
            .identity_arena = self.arena.allocator(),
            .debug_name = "IsolatedContext",
            .main_world = frame.main_js,
        });
        errdefer browser.env.destroyContext(ctx);
        try ctx.setOrigin(frame.origin);

        try self.contexts.append(self.arena.allocator(), .{
            .frame = frame,
            .context = ctx,
        });
        return ctx;
    }

    pub fn removeContext(self: *IsolatedWorld, frame: *const Frame) void {
        for (self.contexts.items, 0..) |fc, i| {
            if (fc.frame == frame) {
                self.browser.env.destroyContext(fc.context);
                _ = self.contexts.swapRemove(i);
                return;
            }
        }
    }

    pub fn removeAllContexts(self: *IsolatedWorld) void {
        for (self.contexts.items) |fc| {
            self.browser.env.destroyContext(fc.context);
        }
        self.contexts.clearRetainingCapacity();

        // The page's objects are going away with the root frame; wrappers
        // keyed by their addresses must not survive to alias a new page's.
        self.identity.deinit();
    }
};

// This is a generic because when we send a result we have two different
// behaviors. Normally, we're sending the result to the client. But in some cases
// we want to capture the result. So we want the command.sendResult to be
// generic.
pub const Command = struct {
    // A misc arena that can be used for any allocation for processing
    // the message
    arena: Allocator,

    // reference to our CDP instance
    cdp: *CDP,

    // The connection the command came from: sessions it attaches are its.
    link: *Link,

    // The browser context this command targets
    browser_context: ?*BrowserContext,

    // The session the command is routed through: its own sessionId, else the
    // one of the Target.sendMessageToTarget that wraps it (see dispatch).
    // Replies and events keep input.session_id.
    routing_session_id: ?[]const u8 = null,

    // The command input (the id, optional session_id, params, ...)
    input: Input,

    // In most cases, Sender is the connection the command came from. We'll call
    // sender.sendJSON() and the reply goes to that client. But some
    // commands are dispatched internally, in which cases the Sender will
    // be code to capture the data that we were "sending".
    sender: Sender,

    const Sender = union(enum) {
        link: *Link,
        capture: *std.Io.Writer,

        pub fn sendJSON(self: Sender, message: anytype, opts: SendJSONOpts) !void {
            switch (self) {
                .link => |link| return sendTo(link, message, opts.size_hint),
                .capture => |writer| {
                    return std.json.Stringify.value(message, .{
                        .emit_null_optional_fields = false,
                    }, writer);
                },
            }
        }
    };

    pub fn params(self: *const Command, comptime T: type) !?T {
        if (self.input.params) |p| {
            return try json.parseFromSliceLeaky(
                T,
                self.arena,
                p.raw,
                .{ .ignore_unknown_fields = true },
            );
        }
        return null;
    }

    // The page target the command is for: the one of the session it was sent
    // through, else the first one, for clients that send page commands with
    // no session.
    pub fn target(self: *const Command) !*Target {
        const bc = self.browser_context orelse return error.BrowserContextNotLoaded;
        if (self.routing_session_id) |session_id| {
            if (bc.attached_sessions.get(session_id)) |attached| {
                return attached.target;
            }
        }
        return if (bc.targets.items.len > 0) bc.targets.items[0] else error.TargetNotLoaded;
    }

    // The page session the command was sent through, else its target's
    // first session. Null without a page target or session.
    pub fn attachedSession(self: *const Command) ?*BrowserContext.AttachedSession {
        const bc = self.browser_context orelse return null;
        const t = self.target() catch return null;
        const session_id = self.routing_session_id orelse t.session_id orelse return null;
        return bc.attached_sessions.get(session_id);
    }

    pub fn createBrowserContext(self: *Command) !*BrowserContext {
        _ = try self.cdp.createBrowserContext();
        self.browser_context = &(self.cdp.browser_context.?);
        return self.browser_context.?;
    }

    const SendResultOpts = struct {
        size_hint: usize = 0, // hint about the final serialized size
    };
    pub fn sendResult(self: *Command, result: anytype, opts: SendResultOpts) !void {
        return self.sender.sendJSON(.{
            .id = self.input.id,
            .result = if (comptime @typeInfo(@TypeOf(result)) == .null) struct {}{} else result,
            .sessionId = self.input.session_id,
        }, .{ .size_hint = opts.size_hint });
    }

    pub fn sendEvent(self: *Command, method: []const u8, p: anytype, opts: SendEventOpts) !void {
        // Events ALWAYS go to the client. self.sender should not be used
        return self.cdp.sendEvent(method, p, opts);
    }

    const SendErrorOpts = struct {};
    pub fn sendError(self: *Command, code: i32, message: []const u8, _: SendErrorOpts) !void {
        return self.sender.sendJSON(.{
            .id = self.input.id,
            .@"error" = .{ .code = code, .message = message },
            .sessionId = self.input.session_id,
        }, .{});
    }

    const Input = struct {
        // When we reply to a message, we echo back the message id
        id: ?i64,

        // The "action" of the message.Given a method of "LOG.enable", the
        // action is "enable"
        action: []const u8,

        // See notes in BrowserContext about session_id
        session_id: ?[]const u8,

        // Unparsed / untyped input.params.
        params: ?InputParams,

        // The full raw json input
        json: []const u8,
    };
};

// When we parse a JSON message from the client, this is the structure
// we always expect. Parsed on the Network thread inside
// Link.handleMessage; the slices reference the raw JSON bytes
// (or arena allocations for fields that needed unescaping). Both
// outlive the InputMessage for the inbox message's lifetime.
pub const InputMessage = struct {
    id: ?i64 = null,
    method: []const u8,
    params: ?InputParams = null,
    sessionId: ?[]const u8 = null,
};

// The JSON "params" field changes based on the "method". Initially, we just
// capture the raw json object (including the opening and closing braces).
// Then, when we're processing the message, and we know what type it is, we
// can parse it (in Disaptch(T).params).
const InputParams = struct {
    raw: []const u8,

    pub fn jsonParse(
        _: Allocator,
        scanner: *json.Scanner,
        _: json.ParseOptions,
    ) !InputParams {
        const height = scanner.stackHeight();

        const start = scanner.cursor;
        if (try scanner.next() != .object_begin) {
            return error.UnexpectedToken;
        }
        try scanner.skipUntilStackHeight(height);
        const end = scanner.cursor;

        return .{ .raw = scanner.input[start..end] };
    }
};

fn asUint(comptime T: type, comptime string: []const u8) T {
    return @bitCast(string[0..string.len].*);
}

const testing = @import("testing.zig");
test "cdp: invalid json" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try testing.expectError(error.InvalidJSON, ctx.processMessage("invalid"));

    // method is required
    try testing.expectError(error.InvalidJSON, ctx.processMessage(.{}));

    try ctx.processMessage(.{
        .method = "Target",
    });
    try ctx.expectSentError(-32601, "'Target' wasn't found", .{});

    try ctx.processMessage(.{
        .method = "Unknown.domain",
    });
    try ctx.expectSentError(-32601, "'Unknown.domain' wasn't found", .{});

    try ctx.processMessage(.{
        .method = "Target.over9000",
    });
    try ctx.expectSentError(-32601, "'Target.over9000' wasn't found", .{});
}

test "cdp: message with a lone surrogate escape" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage("{\"id\":1,\"method\":\"Target.over9000\",\"params\":{\"text\":\"\\ud800\"}}");
    try ctx.expectSentError(-32601, "'Target.over9000' wasn't found", .{});
}

test "cdp: invalid sessionId" {
    var ctx = try testing.context();
    defer ctx.deinit();

    {
        // we have no browser context
        try ctx.processMessage(.{ .method = "Hi", .sessionId = "nope" });
        try ctx.expectSentError(-32001, "Unknown sessionId", .{});
    }

    {
        // we have a browser context but no session_id
        _ = try ctx.loadBrowserContext(.{});
        try ctx.processMessage(.{ .method = "Hi", .sessionId = "BC-Has-No-SessionId" });
        try ctx.expectSentError(-32001, "Unknown sessionId", .{});
    }

    {
        // we have a browser context with a different session_id
        _ = try ctx.loadBrowserContext(.{ .session_id = "SESS-2" });
        try ctx.processMessage(.{ .method = "Hi", .sessionId = "SESS-1" });
        try ctx.expectSentError(-32001, "Unknown sessionId", .{});
    }
}

test "cdp: STARTUP sessionId" {
    var ctx = try testing.context();
    defer ctx.deinit();

    {
        // we have no browser context
        try ctx.processMessage(.{ .id = 2, .method = "Hi", .sessionId = "STARTUP" });
        try ctx.expectSentResult(null, .{ .id = 2, .index = 0, .session_id = "STARTUP" });
    }

    {
        // we have a browser context but no session_id
        _ = try ctx.loadBrowserContext(.{});
        try ctx.processMessage(.{ .id = 3, .method = "Hi", .sessionId = "STARTUP" });
        try ctx.expectSentResult(null, .{ .id = 3, .index = 1, .session_id = "STARTUP" });
    }

    {
        // we have a browser context with a different session_id
        _ = try ctx.loadBrowserContext(.{ .session_id = "SESS-2" });
        try ctx.processMessage(.{ .id = 4, .method = "Hi", .sessionId = "STARTUP" });
        try ctx.expectSentResult(null, .{ .id = 4, .index = 2, .session_id = "STARTUP" });
    }
}

test "cdp: Page.navigate on the STARTUP session returns -32000" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{
        .id = 1,
        .method = "Page.navigate",
        .sessionId = "STARTUP",
        .params = .{ .url = "https://example.com" },
    });
    try ctx.expectSentError(-32000, "No page on the STARTUP session; create a real target with Target.createTarget", .{ .id = 1 });
}

test "cdp: page-only domains on the STARTUP session return -32000" {
    var ctx = try testing.context();
    defer ctx.deinit();

    // #4682: patchright dereferences DOM.getDocument's `root`; an error
    // takes its `_sendMayFail` early return instead.
    try ctx.processMessage(.{ .id = 1, .method = "DOM.getDocument", .sessionId = "STARTUP" });
    try ctx.expectSentError(-32000, "No page on the STARTUP session; create a real target with Target.createTarget", .{ .id = 1 });

    try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchMouseEvent", .sessionId = "STARTUP" });
    try ctx.expectSentError(-32000, "No page on the STARTUP session; create a real target with Target.createTarget", .{ .id = 2 });

    // enable/disable still succeed so attaching to the placeholder works.
    try ctx.processMessage(.{ .id = 3, .method = "DOM.enable", .sessionId = "STARTUP" });
    try ctx.expectSentResult(null, .{ .id = 3, .session_id = "STARTUP" });

    try ctx.processMessage(.{ .id = 4, .method = "Runtime.enable", .sessionId = "STARTUP" });
    try ctx.expectSentResult(null, .{ .id = 4, .session_id = "STARTUP" });
}

test "cdp: disconnect latches so the worker keeps exiting" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const client = &ctx.cdp().browser.http_client;

    // Simulate the Server run loop delivering a peer disconnect into the
    // worker's inbox — the dropLink(notify=true) path used on peer EOF and,
    // since #2510, on shutdown via shutdownLinks.
    {
        const arena = try client.arena_factory.acquire("test disconnect");
        ctx.inbox.push(arena, .{ .disconnect = null });
    }

    // First tick drains the .disconnect and tears the link down.
    try testing.expectError(error.ClientDisconnected, client.tick(0));

    // The inbox is now empty. Without the latch this second tick would fall
    // through to perform/poll with no producer left to wake it, so the worker
    // would never exit and Server.deinit() would spin on active_threads
    // (#2510). The latch keeps the terminal state sticky so the worker exits.
    try testing.expectError(error.ClientDisconnected, client.tick(0));
}

test "cdp: run sends a close frame on pending terminate" {
    testing.expectLog(&.{.cdp});

    var ctx = try testing.context();
    defer ctx.deinit();

    const cdp = ctx.cdp();
    cdp.browser.env.requestTerminate();
    // Clear the pending terminate so deinit's V8 calls don't trip over the
    // terminating-state asserts.
    defer cdp.browser.env.cancelTerminate();

    // The pending terminate makes the first tick the last one, so run returns.
    ctx.driver.run();

    // The client should receive a close frame (code 1001, going away), not
    // just an abrupt socket close.
    var buf: [WS.CLOSE_GOING_AWAY.len]u8 = undefined;
    const n = try posix.read(ctx.socket, &buf);
    try testing.expectEqualSlices(u8, &WS.CLOSE_GOING_AWAY, buf[0..n]);
}

test "cdp: a disconnect drained by a pending terminate latches" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const cdp = ctx.cdp();
    const client = &cdp.browser.http_client;
    {
        const arena = try client.arena_factory.acquire("test disconnect");
        ctx.inbox.push(arena, .{ .disconnect = null });
    }
    cdp.browser.env.requestTerminate();
    // see "run sends a close frame on pending terminate"
    defer cdp.browser.env.cancelTerminate();

    ctx.driver.run();
    try testing.expectError(error.ClientDisconnected, client.tick(0));
}

test "cdp: syncRequest short-circuits after disconnect" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const client = &ctx.cdp().browser.http_client;

    // Latch disconnected via a drained disconnect (as above).
    {
        const arena = try client.arena_factory.acquire("test disconnect");
        ctx.inbox.push(arena, .{ .disconnect = null });
    }
    try testing.expectError(error.ClientDisconnected, client.tick(0));

    // A synchronous fetch attempted after the latch returns ClientDisconnected
    // without starting the request: syncRequest consumes (deinits) the
    // transfer on the early-return path, before any of the callbacks are
    // installed. The latch check runs before any req field is read, so the
    // rest are placeholders.
    const transfer = try client.newRequest(.{
        .method = .GET,
        .url = "http://127.0.0.1:9582/",
        .origin = null,
        .credentials_mode = .omit,
        .request_mode = .no_cors,
        .resource_type = .fetch,
        .shutdown_callback = HttpClient.noopShutdown,
    }, null);
    try testing.expectError(error.ClientDisconnected, transfer.submitSync(.{}));
}

test "cdp: runsDuringSync" {
    for ([_][]const u8{
        "Fetch.enable",
        "Fetch.disable",
        "Fetch.continueRequest",
        "Fetch.continueResponse",
        "Fetch.getResponseBody",
        "Fetch.failRequest",
        "Fetch.fulfillRequest",
        "Fetch.continueWithAuth",
    }) |method| {
        try testing.expectEqual(true, runsDuringSync(&.{ .raw = "", .input = .{ .method = method }, .link = undefined }));
    }

    for ([_][]const u8{
        "",
        "Page.navigate",
        "Runtime.evaluate",
        "Target.createTarget",
        "Target.detachFromTarget",
        // strict-equality check: a prefix of a valid name, trailing space
        "Fetch.continueReq",
        "Fetch.continueRequest ",
    }) |method| {
        try testing.expectEqual(false, runsDuringSync(&.{ .raw = "", .input = .{ .method = method }, .link = undefined }));
    }
}

test "cdp: interruptsSync" {
    // only its guest flag is read
    var link: Link = undefined;

    for ([_]struct { []const u8, bool }{
        .{ "Target.closeTarget", true },
        .{ "Target.disposeBrowserContext", true },
        .{ "Page.close", true },
        .{ "Page.navigate", false },
        .{ "Runtime.evaluate", false },
        .{ "Target.createTarget", false },
        .{ "Fetch.continueRequest", false },
        .{ "", false },
    }) |case| {
        const c: Inbox.Message.Cdp = .{ .raw = "", .input = .{ .method = case[0] }, .link = &link };
        link.guest = false;
        try testing.expectEqual(case[1], interruptsSync(&c));
        // a guest's is refused, so it doesn't interrupt
        link.guest = true;
        try testing.expectEqual(false, interruptsSync(&c));
    }
}

test "cdp: a sync drain leaves what it can't handle in the inbox, in order" {
    var ctx = try testing.context();
    defer ctx.deinit();
    _ = try ctx.loadBrowserContext(.{ .id = "BID-SD", .session_id = "SID-SD" });
    const client = &ctx.cdp().browser.http_client;

    try ctx.queueMessage(.{ .id = 1, .method = "Target.getTargets" });
    try ctx.queueMessage(.{ .id = 2, .method = "Fetch.disable", .sessionId = "SID-SD" });
    {
        const arena = try client.arena_factory.acquire("test ping");
        ctx.inbox.push(arena, .{ .ping = .{ .link = &ctx.cdp().link, .body = "" } });
    }
    try ctx.queueMessage(.{ .id = 3, .method = "Target.getBrowserContexts" });
    {
        const arena = try client.arena_factory.acquire("test disconnect");
        ctx.inbox.push(arena, .{ .disconnect = null });
    }

    try testing.expectError(error.ClientDisconnected, client._tick(0, .sync_wait));

    for ([_][]const u8{ "Target.getTargets", "Target.getBrowserContexts" }) |method| {
        const msg = ctx.inbox.pop().?;
        defer msg.deinit();
        try testing.expectEqualSlices(u8, method, msg.payload.cdp.input.method);
    }
    try testing.expectEqual(true, ctx.inbox.isEmpty());
    try testing.expectEqual(0, ctx.inbox.queuedBytes());
}

test "cdp: --cookie-jar saves on dispose and --cookie loads it back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testing.tmpPath(&tmp, "cookies.json");

    const opts = &testing.base.test_config.mode.serve;
    defer {
        opts.cookie = null;
        opts.cookie_jar = null;
    }
    opts.cookie = path;
    opts.cookie_jar = path;

    var ctx = try testing.context();
    defer ctx.deinit();

    {
        // no file yet: the context starts with an empty jar
        const bc = try ctx.loadBrowserContext(.{});
        try testing.expectEqual(0, bc.session.cookie_jar.len);
        try bc.session.cookie_jar.populateFromResponse("https://example.com/", "sid=abc; Path=/; Max-Age=3600; HttpOnly");
        ctx.cdp().disposeBrowserContext();
    }

    // a new context (a reconnect, or a restart) starts logged in
    const bc = try ctx.loadBrowserContext(.{});
    const jar = &bc.session.cookie_jar;
    try testing.expectEqual(1, jar.len);
    var it = jar.iterator();
    try testing.expectEqualSlices(u8, "abc", it.next().?.value);
}
