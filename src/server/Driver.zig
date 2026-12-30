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

const lp = @import("lightpanda");

const Inbox = @import("../Inbox.zig");
const Browser = @import("../browser/Browser.zig");
const Session = @import("../browser/Session.zig");

const WS = @import("WS.zig");
const Link = @import("Link.zig");

const CDP = @import("cdp/CDP.zig");
const BiDi = @import("bidi/BiDi.zig");
const http_command = @import("bidi/http_command.zig");

const log = lp.log;

// Parts of the driver are owned by the server loop, parts are owned by
// the worker thread. The run loop reads messages and pushes to the inbox,
// the worker mostly just writes to the socket.
const Driver = @This();

// Doubles as the metrics label
pub const Protocol = enum { cdp, bidi };

const Impl = union(Protocol) {
    cdp: *CDP,
    bidi: *BiDi,
};

impl: Impl,

browser: *Browser,

// The worker's mailbox, owned by the loop's connection slot (it outlives
// the link). The loop pushes, the worker's HttpClient drains through us.
inbox: *Inbox,

// The protocol's log scope, so shared code still logs as .cdp / .bidi.
scope: log.Scope,

pub fn init(impl: Impl, inbox: *Inbox) Driver {
    return switch (impl) {
        inline else => |d, tag| .{
            .impl = impl,
            .inbox = inbox,
            .browser = &d.browser, // browser will still be undefined at this point, but its address is known
            .scope = @field(log.Scope, @tagName(tag)), // The tag names line up with the log scopes of the same name.
        },
    };
}

// server loop. Whether losing the link ends the worker.
pub fn connectionScoped(self: *const Driver) bool {
    return switch (self.impl) {
        .cdp => true, // always true for CDP; CDP is WebSocket only
        .bidi => |bidi| bidi.mode == .bidi_only, // depends if this is BiDi-only WebDriver session
    };
}

// server loop. The loop shuts the link's read side itself (Server.Worker
// owns that pointer); this only stops the JS.
pub fn shutdown(self: *const Driver) void {
    self.browser.env.requestTerminate();
}

// server loop. Something was pushed to the inbox; wake the worker from its poll.
pub fn wakeup(self: *const Driver) void {
    self.browser.http_client.handles.wakeup() catch |err| {
        log.err(self.scope, "wakeup", .{ .err = err });
    };
}

// Worker thread. Note that (for bidi at least) the link can come and go
fn link(self: *const Driver) ?*Link {
    return switch (self.impl) {
        .cdp => |cdp| &cdp.link,
        .bidi => |bidi| bidi.link,
    };
}

// Worker thread. Dispatches everything in the inbox. Must not be called with JS
// on the stack, see drainSync.
pub fn drain(self: *const Driver) error{ClientDisconnected}!void {
    while (self.inbox.pop()) |msg| {
        defer msg.deinit();
        try self.dispatch(msg);
    }
}

// Worker thread. The drain of a synchronous fetch: what can't be dispatched with
// JS on the stack stays in the inbox for the next drain(). Can be re-entered: a
// command can fail a request, whose error callback starts another synchronous
// fetch.
pub fn drainSync(self: *const Driver) error{ClientDisconnected}!void {
    const inbox = self.inbox;

    // Resume from the last deferred message: a nested drain can remove any other.
    var last: ?*Inbox.Message = null;
    while (inbox.peekAfter(last)) |msg| {
        if (msg.deferred) {
            last = msg;
            continue;
        }
        if (runsDuringSync(msg) == false) {
            // set first, onDeferred can re-enter this drain
            msg.deferred = true;
            self.onDeferred(msg);
            last = msg;
            continue;
        }
        inbox.remove(msg);
        defer msg.deinit();
        try self.dispatch(msg);
    }
}

// Worker thread. The connection is going away and nothing else may be
// dispatched, but the peer still gets its close reason.
fn drainTerminal(self: *const Driver) error{ClientDisconnected}!void {
    while (self.inbox.popIf(isTerminal)) |msg| {
        defer msg.deinit();
        try self.dispatch(msg);
    }
}

fn isTerminal(msg: *Inbox.Message) bool {
    return switch (msg.payload) {
        .close, .disconnect, .quit => true,
        .ping, .cdp, .bidi, .link, .bidi_http, .guest_gone => false,
    };
}

fn dispatch(self: *const Driver, msg: *Inbox.Message) error{ClientDisconnected}!void {
    const done = switch (msg.payload) {
        .cdp, .bidi => blk: {
            self.onMessage(msg) catch |err| {
                // A single malformed/failed dispatch shouldn't poison
                // the rest of the batch — log and continue.
                log.err(.app, "client dispatch", .{ .err = err });
            };
            break :blk false;
        },
        .ping => |ping| blk: {
            self.onPing(ping);
            break :blk false;
        },
        .link => |l| blk: {
            self.onLink(l);
            break :blk false;
        },
        .bidi_http => |command| blk: {
            self.onHttp(command);
            break :blk false;
        },
        .guest_gone => |gone| blk: {
            self.onGuestGone(gone);
            break :blk false;
        },
        .quit => blk: {
            self.onQuit();
            break :blk true; // quit always shutsdown
        },
        .close => self.onClose(), // close is up to the driver if it shutsdown
        .disconnect => |err| self.onDisconnect(err), // same with disconnect
    };
    if (done) {
        self.browser.http_client.disconnected = true;
        return error.ClientDisconnected;
    }
}

// Worker thread. We're processing messages from the inbox.
fn onMessage(self: *const Driver, msg: *Inbox.Message) anyerror!void {
    return switch (self.impl) {
        .cdp => |cdp| cdp.onMessage(&msg.payload.cdp),
        .bidi => |bidi| bidi.onMessage(&msg.payload.bidi),
    };
}

// Worker thread. A synchronous fetch leaves `msg` in the inbox for the next full
// drain. Called once per message.
fn onDeferred(self: *const Driver, msg: *const Inbox.Message) void {
    switch (self.impl) {
        .cdp => |cdp| cdp.onDeferred(msg),
        .bidi => {},
    }
}

// Whether a message can be dispatched from inside a synchronous fetch, so with JS
// on the stack: it must not reach any code path that frees
// Page/Session/Frame/Worker state the unwinding eval frame will dereference.
fn runsDuringSync(msg: *Inbox.Message) bool {
    return switch (msg.payload) {
        // about the connection, not the page
        .ping, .close, .disconnect, .quit, .link => true,
        .cdp => |*c| CDP.runsDuringSync(c),
        .bidi => |*b| BiDi.runsDuringSync(b),
        // HTTP WebDriver has no request interception.
        .bidi_http => false,
        // detaches the guest's sessions, which JS on the stack may be using
        // (see CDP.onDeferred)
        .guest_gone => false,
    };
}

// True for inbox messages that mean "this page/connection is going away".
// submitSync uses this to bail out of a blocking wait promptly, rather than
// holding the worker for the per-request timeout while a teardown command that
// runsDuringSync refuses sits in the inbox. Called with the inbox locked.
pub fn interruptsSync(msg: *Inbox.Message) bool {
    return switch (msg.payload) {
        .close, .disconnect, .quit => true,
        .ping, .link, .guest_gone => false,
        .cdp => |*c| CDP.interruptsSync(c),
        .bidi => |*b| BiDi.interruptsSync(b),
        // DELETE /session arrives as .quit.
        .bidi_http => |command| command == .close_window,
    };
}

// Worker Thread. We're processing messages from the inbox.
fn onPing(self: *const Driver, ping: Inbox.Message.Ping) void {
    ping.link.sendPong(ping.body) catch |err| {
        log.debug(self.scope, "pong", .{ .err = err });
    };
}

// Worker Thread. The worker is being given a link: BiDi's replaces the one it
// had, CDP's is a connection joining its browser (sharedbrowser).
fn onLink(self: *const Driver, l: *Link) void {
    switch (self.impl) {
        .cdp => |cdp| cdp.addGuest(l),
        .bidi => |bidi| bidi.adoptLink(l),
    }
}

// Worker Thread. A guest left; the worker carries on.
fn onGuestGone(self: *const Driver, gone: Inbox.Message.GuestGone) void {
    switch (self.impl) {
        .cdp => |cdp| cdp.removeGuest(gone.link, gone.err),
        .bidi => {
            if (comptime lp.IS_DEBUG) {
                lp.assert(false, "Driver.onGuestGone bidi", .{});
            }
        },
    }
}

// Worker Thread. An HTTP WebDriver command; its connection waits on our answer.
fn onHttp(self: *const Driver, command: http_command.Command) void {
    switch (self.impl) {
        .bidi => |bidi| bidi.onHttpCommand(command),
        .cdp => {
            if (comptime lp.IS_DEBUG) {
                lp.assert(false, "Driver.onHttp cdp", .{});
            }
        },
    }
}

// Worker Thread. The websocket is closing. Should we kill the worker? That's
// up to the implementation (hint: for CDP, it's always "yes" and for WebDriver
// it's "yes" for a BiDi-only session)
fn onClose(self: *const Driver) bool {
    if (self.link()) |l| {
        l.send(&WS.CLOSE_NORMAL) catch |err| {
            log.debug(self.scope, "close reply", .{ .err = err });
        };
    }
    return self.onDisconnect(null);
}

// Worker Thread. Unlike onClose, this is an unconditional termination.
// (Currently only comes from WebDriver endpoints (HTTP or WS))
fn onQuit(self: *const Driver) void {
    if (self.link()) |l| {
        l.send(&WS.CLOSE_NORMAL) catch |err| {
            log.debug(self.scope, "quit close", .{ .err = err });
        };
    }
    log.info(self.scope, "session ended", .{});
}

// Worker Thread. Returns true when the worker is done.
fn onDisconnect(self: *const Driver, err: ?anyerror) bool {
    if (err) |e| {
        if (WS.errorReply(e)) |close_frame| {
            if (self.link()) |l| {
                l.send(close_frame) catch {};
            }
        }
    }
    log.info(self.scope, "disconnect", .{ .err = err });
    return switch (self.impl) {
        .cdp => true,
        .bidi => |bidi| bidi.onLinkGone(),
    };
}

// Worker thread.
pub fn run(self: *const Driver) void {
    self.attach(); // make HttpClient aware of our inbox
    defer self.detach(); // make HttpClient forget our inbox
    while (true) {
        const alive = self.tick() catch |err| {
            log.err(self.scope, "tick", .{ .err = err });
            return;
        };
        if (alive == false) {
            return;
        }
    }
}

// Worker thread. Tell the http_client about us (so it can monitor our inbox)
pub fn attach(self: *const Driver) void {
    self.browser.http_client.driver = self.*;
}

// Worker thread.
pub fn detach(self: *const Driver) void {
    self.browser.http_client.driver = null;
}

// One iteration of the worker loop. Returns false to disconnect.
fn tick(self: *const Driver) !bool {
    if (self.browser.env.terminatePending()) {
        // Our own requestTerminate from Server.dropWebSocket: the peer is gone or
        // sent garbage. Report it with its own close code, nothing to warn
        // about. Pops close/disconnect only: nothing else may be dispatched
        // in a shutting-down state.
        self.drainTerminal() catch |err| switch (err) {
            error.ClientDisconnected => return false,
        };

        // Anything else means someone decided this browser must die (e.g.
        // shutdown, or the heap limit was reached).
        log.warn(self.scope, "closing connection", .{ .reason = "pending terminate" });
        // The worker thread is the sole writer of this socket, so sending
        // the close frame here can't interleave with another write.
        if (self.link()) |l| {
            l.send(&WS.CLOSE_GOING_AWAY) catch |err| {
                log.debug(self.scope, "terminate close", .{ .err = err });
            };
        }
        return false;
    }

    // Liveness is enforced by TCP keepalive configured in
    // Server.configureSocket; the wakeup lets V8 run or terminate.
    const wait_ms: u32 = 1000; // 1s

    if (self.pageWait()) |wait| {
        var runner = wait.session.runner(.{});
        runner.waitForFrameCDP(wait.frame_id, wait_ms, .done) catch |err| switch (err) {
            error.ClientDisconnected => return false,
            else => return err,
        };
        return true;
    }

    // No active page yet (or a teardown is in flight). Fall back to ticking
    // the http client directly so commands still get dispatched.
    _ = self.browser.http_client.tick(wait_ms) catch |err| switch (err) {
        error.ClientDisconnected => return false,
        else => {
            log.err(self.scope, "http tick", .{ .err = err });
            return false;
        },
    };
    return true;
}

const PageWait = struct {
    session: *Session,
    frame_id: u32,
};

// The page this connection's tick should wait on, null when there isn't one.
fn pageWait(self: *const Driver) ?PageWait {
    switch (self.impl) {
        .cdp => |cdp| {
            // Any page: the runner ticks every page of the session.
            const bc = &(cdp.browser_context orelse return null);
            for (bc.targets.items) |target| {
                const page = target.pageHandle() orelse continue;
                return .{ .session = bc.session, .frame_id = page.frame_id };
            }
            return null;
        },
        .bidi => |bidi| {
            const context = bidi.browsing_context orelse return null;
            return .{ .session = bidi.user_context.session, .frame_id = context.frame_id };
        },
    }
}

const testing = @import("../testing.zig");
test "Driver: runsDuringSync" {
    const test_arena = try testing.test_app.arena_factory.acquire("Driver test");
    defer test_arena.release();

    const cases = [_]struct { Inbox.Message.Payload, bool }{
        .{ .close, true },
        .{ .quit, true },
        .{ .{ .disconnect = null }, true },
        .{ .{ .disconnect = error.PeerClosed }, true },
        .{ .{ .ping = .{ .link = undefined, .body = "" } }, true },
        .{ .{ .guest_gone = .{ .link = undefined, .err = null } }, false },
        .{ .{ .bidi_http = .close_window }, false },
    };
    for (cases) |case| {
        var msg = Inbox.Message{ .arena = test_arena, .payload = case[0] };
        try testing.expectEqual(case[1], runsDuringSync(&msg));
    }
}

test "Driver: interruptsSync" {
    const test_arena = try testing.test_app.arena_factory.acquire("Driver test");
    defer test_arena.release();

    const cases = [_]struct { Inbox.Message.Payload, bool }{
        .{ .close, true },
        .{ .quit, true },
        .{ .{ .disconnect = null }, true },
        .{ .{ .disconnect = error.PeerClosed }, true },
        .{ .{ .ping = .{ .link = undefined, .body = "" } }, false },
        // HTTP WebDriver: closing the window does, other commands don't.
        .{ .{ .bidi_http = .close_window }, true },
        .{ .{ .bidi_http = .get_title }, false },
    };
    for (cases) |case| {
        var msg = Inbox.Message{ .arena = test_arena, .payload = case[0] };
        try testing.expectEqual(case[1], interruptsSync(&msg));
    }
}
