// Copyright (C) 2023-2026 Lightpanda (Selecy SAS)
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
const builtin = @import("builtin");
const is_windows = builtin.os.tag == .windows;

const App = @import("../App.zig");
const Config = @import("../Config.zig");
const sys_net = @import("../sys/net.zig");

const CDP = @import("cdp/CDP.zig");
const BiDi = @import("bidi/BiDi.zig");

const WS = @import("WS.zig");
const http = @import("http.zig");
const Link = @import("Link.zig");
const Driver = @import("Driver.zig");

const Inbox = @import("../Inbox.zig");
const http_command = @import("bidi/http_command.zig");
const repeat = @import("../string.zig").repeat;

const log = lp.log;
const posix = std.posix;
const Connection = http.Connection;
const Allocator = std.mem.Allocator;
const DoublyLinkedList = std.DoublyLinkedList;

// Which protocol-specific routes we serve
const Protocols = struct {
    cdp: bool = false,
    webdriver: bool = false,
};

const Server = @This();

// fds the process needs beyond client connections and the HTTP client's
const FD_HEADROOM = 128;

// How much one readable websocket may pull in per loop iteration; sized so a
// large driver message (Playwright sends ~400KB) takes a couple of turns
// rather than dozens, without starving the other connections.
const WS_READ_BUDGET = 256 * 1024;

app: *App,
io_engine: IOEngine,
listener: posix.socket_t,
unix_path: ?[:0]const u8,

listener_paused: bool,

// # of client connections we can have alive. Not --cdp-max-connections which
// limits drivers (which cost a lot of memory). We need a higher limit to support
// keepalive and hits to /json/version,  /metrics, etc.
max_connections: usize,

advertise_host: ?[]const u8,
remote_allow_origins: []const []const u8,

// the protocols (cdp/bidi) we support
protocols: Protocols,

// Live connections still in the HTTP phase, ordered by deadline
http_connections: DoublyLinkedList,
http_connection_pool: Connection.Pool,

// Live workers, attached or not
workers: DoublyLinkedList,
worker_pool: Worker.Pool,

// Connections that join a browser as a guest (`--experimental-features
// sharedbrowser`), still count against the connection limit.
guest_count: usize = 0,
shared_browser: bool,

// HTTP sessions by id, what /session/{id} resolves. Sized to the pool at
// init, so no allocation per request.
sessions: std.AutoHashMapUnmanaged([36]u8, *Worker),

// HTTP sessions with no link, ordered by deadline: every deadline is
// now + session_timeout_ms, so appending keeps the order (the same trick
// as http_connections), reaping pops the head and the wait timeout is a
// head read.
idle_sessions: DoublyLinkedList,

// --http-session-timeout, see Worker.deadline. Null disables the reaper.
session_timeout_ms: ?u64,

// Worker communicates with the main loop through this queue, protected by the
// mutex.
worker_mutex: std.Io.Mutex,
worker_queue: std.ArrayList(WorkerRequest),
// the queue is a double-buffer so that we don't have to hold worker_mutex while
// draining it, just need to swap the two.
worker_drain: std.ArrayList(WorkerRequest),

// A shutdown has been signaled AND the loop has started to process it
shutdown_begun: bool,

// Will block on this until all workers are shutdown
worker_wg: lp.WaitGroup,

// Dynamic responses (/metrics, ...) are built here. If they can't be written
// immediately, it will be copied to the Connection's pending
scratch: std.Io.Writer.Allocating,

// Request-scoped allocations (parsed bodies, ...), handed to handlers as
// Request.arena and reset once the request is answered.
request_arena: std.heap.ArenaAllocator,

// ws://host:port/session/ — what POST /session advertises, the id goes on the end
bidi_session_url: []const u8,

json_version_response: []const u8,

pub const Address = union(enum) {
    ip: sys_net.IpAddress,
    unix: [:0]const u8, // Absolute path, validated by Config
};

pub fn init(app: *App, address: Address) !*Server {
    const config = app.config;
    const allocator = app.allocator;

    var io_engine = try IOEngine.init(allocator);
    errdefer io_engine.deinit();

    var scratch = try std.Io.Writer.Allocating.initCapacity(allocator, 8192);
    errdefer scratch.deinit();

    const max_connections = fdBudget(config);

    const listener = switch (address) {
        .ip => |ip| try listenIp(ip, config.maxPendingConnections()),
        .unix => |path| try listenUnix(path, config.maxPendingConnections()),
    };
    const unix_path: ?[:0]const u8 = switch (address) {
        .ip => null,
        .unix => |path| path,
    };
    errdefer closeListener(listener, unix_path);

    const ws_url = switch (address) {
        .ip => try allocator.print("ws://{s}:{d}/", .{ config.advertiseHost(), (try sys_net.boundAddress(listener)).getPort() }),
        .unix => |path| try allocator.print("ws+unix://{s}:/", .{path}),
    };
    defer allocator.free(ws_url);

    const json_version_response = try http.buildJSONVersionResponse(app, ws_url);
    errdefer allocator.free(json_version_response);

    const bidi_session_url = try allocator.print("{s}session/", .{ws_url});
    errdefer allocator.free(bidi_session_url);

    switch (address) {
        .ip => log.note(.note, "server running", .{
            .address = try sys_net.boundAddress(listener),
            .max_connections = max_connections,
            .max_browser_connections = config.maxConnections(),
        }),
        .unix => |path| log.note(.note, "server running", .{
            .path = path,
            .max_connections = max_connections,
            .max_browser_connections = config.maxConnections(),
        }),
    }

    var http_connection_pool = try Connection.Pool.init(app);
    errdefer http_connection_pool.deinit();

    var protocols: Protocols = .{};
    for (config.protocols()) |p| switch (p) {
        .cdp => protocols.cdp = true,
        .webdriver => protocols.webdriver = true,
    };

    const request_capacity = 3 * config.maxConnections();
    var worker_queue: std.ArrayList(WorkerRequest) = try .initCapacity(allocator, request_capacity);
    errdefer worker_queue.deinit(allocator);

    var worker_drain: std.ArrayList(WorkerRequest) = try .initCapacity(allocator, request_capacity);
    errdefer worker_drain.deinit(allocator);

    var worker_pool = try Worker.Pool.init(allocator, config.maxConnections());
    errdefer worker_pool.deinit(allocator);

    var sessions: std.AutoHashMapUnmanaged([36]u8, *Worker) = .empty;
    if ((comptime lp.IS_TEST) or protocols.webdriver) {
        // only used for http sessions
        try sessions.ensureTotalCapacity(allocator, config.maxConnections());
    }
    errdefer sessions.deinit(allocator);

    const self = try allocator.create(Server);
    errdefer allocator.destroy(self);

    self.* = .{
        .app = app,
        .io_engine = io_engine,
        .listener = listener,
        .unix_path = unix_path,
        .listener_paused = false,
        .scratch = scratch,
        .request_arena = std.heap.ArenaAllocator.init(allocator),
        .protocols = protocols,
        .http_connections = .{},
        .http_connection_pool = http_connection_pool,
        .json_version_response = json_version_response,
        .bidi_session_url = bidi_session_url,
        .max_connections = max_connections,
        .workers = .{},
        .worker_pool = worker_pool,
        .sessions = sessions,
        .idle_sessions = .{},
        .session_timeout_ms = config.httpSessionTimeout(),
        .worker_mutex = .init,
        .worker_queue = worker_queue,
        .worker_drain = worker_drain,
        .shutdown_begun = false,
        .worker_wg = .{},
        .shared_browser = config.experimentalFeatures().sharedbrowser,
        .advertise_host = config.explicitAdvertiseHost(),
        .remote_allow_origins = config.remoteAllowOrigins(),
    };
    return self;
}

const windows = std.os.windows;

fn listenIp(address: sys_net.IpAddress, backlog: u31) !posix.socket_t {
    switch (builtin.os.tag) {
        .windows => {
            const flags = ws2_32.WSA_FLAG_NO_HANDLE_INHERIT;
            const maybe_listener = ws2_32.WSASocketW(
                windows.ws2_32.AF.INET,
                windows.ws2_32.SOCK.STREAM,
                windows.ws2_32.IPPROTO.TCP,
                null,
                0,
                flags,
            );
            if (maybe_listener == ws2_32.INVALID_SOCKET) {
                return error.InvalidSocket;
            }
            const l = maybe_listener;
            var nonblocking: windows.ULONG = 1;
            if (ws2_32.ioctlsocket(l, ws2_32.FIONBIO, &nonblocking) == ws2_32.SOCKET_ERROR) {
                return error.SocketNonBlocking;
            }

            const sa = sys_net.sockaddrFromAddress(&address);
            _ = ws2_32.bind(l, sa.ptr(), sa.len);
            _ = ws2_32.listen(l, backlog);
            return l;
        },
        else => {
            const flags = posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK;
            const l = try sys_net.socket(sys_net.family(&address), flags, posix.IPPROTO.TCP);
            errdefer sys_net.close(l);

            try posix.setsockopt(l, posix.SOL.SOCKET, posix.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)));
            if (@hasDecl(posix.TCP, "NODELAY")) {
                try posix.setsockopt(l, posix.IPPROTO.TCP, posix.TCP.NODELAY, &std.mem.toBytes(@as(c_int, 1)));
            }

            const sa = sys_net.sockaddrFromAddress(&address);
            try sys_net.bind(l, sa.ptr(), sa.len);
            try sys_net.listen(l, backlog);
            return l;
        },
    }
}

// An existing file at `path` fails the bind with AddressInUse: it may be
// another server's socket, so it is never removed.
fn listenUnix(path: [:0]const u8, backlog: u31) !posix.socket_t {
    // FIXME: Microsoft introduced native AF_UNIX at Win10. Implement this!
    if (is_windows) unreachable;
    var sa = std.mem.zeroes(posix.sockaddr.un);
    lp.assert(path.len < sa.path.len, "unix socket path too long", .{ .len = path.len });
    sa.family = posix.AF.UNIX;
    @memcpy(sa.path[0..path.len], path);

    const flags = posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK;
    const l = try sys_net.socket(posix.AF.UNIX, flags, 0);
    errdefer sys_net.close(l);

    try sys_net.bind(l, @ptrCast(&sa), @intCast(@offsetOf(posix.sockaddr.un, "path") + path.len + 1));
    errdefer std.Io.Dir.cwd().deleteFile(lp.io, path) catch {};

    // Not atomic with the bind, but connecting needs write permission,
    // which a umask rarely grants to anyone but the owner.
    if (std.c.chmod(path.ptr, 0o600) != 0) {
        return error.SocketPermissions;
    }
    try sys_net.listen(l, backlog);
    return l;
}

fn closeListener(listener: posix.socket_t, unix_path: ?[:0]const u8) void {
    sys_net.close(listener);
    if (unix_path) |path| {
        std.Io.Dir.cwd().deleteFile(lp.io, path) catch {};
    }
}

pub fn deinit(self: *Server) void {
    const allocator = self.app.allocator;

    self.worker_wg.wait();
    lp.assert(self.workers.first == null, "Server.deinit workers", .{});
    while (self.http_connections.first) |node| {
        http.disconnect(self, @fieldParentPtr("node", node));
    }

    self.scratch.deinit();
    self.request_arena.deinit();
    self.worker_pool.deinit(allocator);
    self.sessions.deinit(allocator);
    self.worker_queue.deinit(allocator);
    self.worker_drain.deinit(allocator);
    self.http_connection_pool.deinit();
    allocator.free(self.json_version_response);
    allocator.free(self.bidi_session_url);
    closeListener(self.listener, self.unix_path);
    self.io_engine.deinit();
    allocator.destroy(self);
}

// Any thread (signal handler, mcp).
pub fn shutdown(self: *Server) void {
    self.io_engine.stop();
}

// blocks the caller
pub fn run(self: *Server) void {
    self.io_engine.monitorListener(self.listener) catch |err| {
        log.fatal(.serve, "io listen", .{ .err = err });
        return;
    };

    while (self.runOnce()) {}
}

fn runOnce(self: *Server) bool {
    const timeout: ?u64 = if (self.nextDeadline()) |deadline| deadline -| lp.datetime.milliTimestamp(.boot) else null;

    var events = self.io_engine.wait(timeout);
    const now = lp.datetime.milliTimestamp(.boot);

    var pending_accept = false;
    var pending_signal = false;
    var pending_shutdown = false;
    while (events.next()) |event| {
        switch (event) {
            .accept => pending_accept = true,
            .read_write => |rw| switch (rw.target) {
                .http => |conn| http.processEvent(self, conn, rw, now),
                .worker => |worker| self.processWebSocketEvent(worker, rw),
                .guest => |guest| self.processGuestEvent(guest, rw),
            },
            .signal => pending_signal = true,
            .shutdown => pending_shutdown = true,
        }
    }

    // signal first: a worker that released frees a slot the accept can use.
    if (pending_signal) {
        self.drainWorkerQueue(now);
    }
    if (pending_accept) {
        self.accept(now) catch |err| log.err(.serve, "accept", .{ .err = err });
    }
    // shutdown last: it's terminal, and draining the queue first keeps it from
    // walking a websocket whose worker has already gone.
    if (pending_shutdown) {
        self.beginShutdown();
    }

    // evict http connections that have passed their deadline
    while (self.http_connections.first) |node| {
        const conn: *Connection = @fieldParentPtr("node", node);
        if (conn.deadline > now) {
            // self.http_connections is ordered by deadline, so as soon as we find one
            // that hasn't reach its deadline, none of the ones after can.
            break;
        }
        lp.metrics.serve_http_evictions.incr();
        http.disconnect(self, conn);
    }
    self.reapSessions(now);

    if (self.shutdown_begun and self.worker_pool.live == 0) {
        return false;
    }
    return true;
}

fn accept(self: *Server, now: u64) !void {
    if (self.liveConnections() >= self.max_connections) {
        return self.saturated();
    }

    while (true) {
        var address: posix.sockaddr.storage = undefined;
        var address_len: posix.socklen_t = @sizeOf(posix.sockaddr.storage);
        const socket = sys_net.accept(self.listener, @ptrCast(&address), &address_len, sys_net.NONBLOCK) catch |err| {
            switch (err) {
                error.WouldBlock => break,
                error.ConnectionAborted => {
                    log.debug(.serve, "accept connection aborted", .{});
                    continue;
                },
                error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => {
                    log.warn(.serve, "accept fd limit", .{ .err = err });
                    return self.saturated();
                },
                else => {
                    log.err(.serve, "accept error", .{ .err = err });
                    continue;
                },
            }
        };
        errdefer sys_net.close(socket);
        // A Unix socket has neither TCP options nor a peer IP.
        var peer: sys_net.IpAddress = .{ .ip4 = .unspecified(0) };
        if (self.unix_path == null) {
            configureSocket(socket);
            peer = sys_net.addressFromSockaddr(@ptrCast(&address));
        }
        if (comptime lp.IS_DEBUG) {
            log.debug(.serve, "client connected", .{ .address = peer });
        }

        const conn = try self.http_connection_pool.acquire();
        errdefer self.http_connection_pool.release(conn);
        conn.socket = socket;
        conn.address = peer;

        try self.io_engine.monitorHTTP(conn);
        conn.deadline = now + http.IDLE_TIMEOUT_MS;
        self.http_connections.append(&conn.node);

        if (self.liveConnections() == self.max_connections) {
            return;
        }
    }
}

// A peer that goes away without a FIN (a killed VM, a NAT timeout) leaves an
// upgraded connection holding a worker, a browser and a --cdp-max-connections
// slot; nothing above the socket notices. Keepalive is what ends it, and
// Driver.tick's wait cadence is built on that. Best effort: a socket we can't
// configure is still a usable socket.
fn configureSocket(socket: posix.socket_t) void {
    setSocketOption(socket, posix.SOL.SOCKET, posix.SO.KEEPALIVE, @as(c_int, 1), "SO_KEEPALIVE");

    const idle_opt = switch (builtin.target.os.tag) {
        // On Windows TCP_KEEPIDLE is 3 as well, which std names KEEPALIVE.
        .macos, .ios, .windows => posix.TCP.KEEPALIVE,
        else => posix.TCP.KEEPIDLE,
    };
    setSocketOption(socket, posix.IPPROTO.TCP, idle_opt, Config.CDP_KEEPALIVE_IDLE_S, "TCP_KEEPIDLE");
    setSocketOption(socket, posix.IPPROTO.TCP, posix.TCP.KEEPINTVL, Config.CDP_KEEPALIVE_INTVL_S, "TCP_KEEPINTVL");
    setSocketOption(socket, posix.IPPROTO.TCP, posix.TCP.KEEPCNT, Config.CDP_KEEPALIVE_CNT, "TCP_KEEPCNT");

    if (comptime builtin.target.os.tag == .linux) {
        setSocketOption(socket, posix.IPPROTO.TCP, std.os.linux.TCP.USER_TIMEOUT, Config.CDP_TCP_USER_TIMEOUT_MS, "TCP_USER_TIMEOUT");
    }
}

fn setSocketOption(socket: posix.socket_t, level: i32, option: u32, value: anytype, comptime name: []const u8) void {
    sys_net.setsockopt(socket, level, option, &std.mem.toBytes(value)) catch |err| {
        log.warn(.serve, "setsockopt", .{ .err = err, .option = name });
    };
}

fn liveConnections(self: *const Server) usize {
    return self.http_connection_pool.live + self.worker_pool.live + self.guest_count;
}

// We want to accept a connection, but have reached the connection limit. See
// If there is any we can disconnect.
fn saturated(self: *Server) !void {
    lp.metrics.serve_connection_limit.incr();
    var node = self.http_connections.first;
    while (node) |n| : (node = n.next) {
        const conn: *Connection = @fieldParentPtr("node", n);
        if (conn.isIdle()) {
            // we found an idle connection, bye.
            http.disconnect(self, conn);
            return;
        }
    }

    // there isn't an available slot, we need to pause the listener (so that
    // new connections sit in the OS backlog)
    if (self.listener_paused) {
        // ...we already did that
        return;
    }
    try self.io_engine.pauseListener(self.listener);
    self.listener_paused = true;
}

fn processWebSocketEvent(self: *Server, worker: *Worker, rw: IOEvent.ReadWrite) void {
    if (worker.monitored == false) {
        // only monitorLink puts a websocket in the poll set; an unmonitored
        // slot has no business here.
        return;
    }

    const link = worker.link orelse {
        lp.assert(false, "Server.processWebSocketEvent link", .{});
        unreachable;
    };

    if (rw.readable) {
        const read = link.readAvailable(WS_READ_BUDGET) catch |err| switch (err) {
            error.Closed => return self.dropWebSocket(worker, null, true), // peer EOF
            // read error or fatal framing error: the worker doesn't know, so notify
            else => return self.dropWebSocket(worker, err, true),
        };
        if (read.pushed) {
            // before the attach there's nobody to wake; the first tick drains
            if (worker.driver) |driver| {
                driver.wakeup();
            }
        }
        if (read.keep == false) {
            // Close frame consumed: the framer already pushed .close, the
            // worker will reply and let go of the link itself.
            return self.dropWebSocket(worker, null, false);
        }
    } else if (rw.hangup) {
        return self.dropWebSocket(worker, null, true);
    }
}

pub fn slotFreed(self: *Server) void {
    if (self.listener_paused and !self.shutdown_begun) {
        // the listener was paused (since we had no free slots)
        // unpause it (we now have a free slot).
        self.io_engine.monitorListener(self.listener) catch |err| {
            // the next recycle retries
            log.err(.serve, "resume listener", .{ .err = err });
            return;
        };
        self.listener_paused = false;
    }
}

// An HTTP connection is being upgraded to a WebSocket connection for use with
// a new Worker. CDP goes this route as do some WebDriver libraries.
pub fn upgradeConnection(self: *Server, conn: *Connection, protocol: Driver.Protocol) void {
    self.detachConnection(conn); // removes from the loop, will get re-added
    _ = self.spawnWorker(protocol, .{ .socket = conn.socket }) catch |err| {
        log.err(.serve, "worker spawn", .{ .err = err });
        sys_net.close(conn.socket);
    };
}

// The worker whose browser a new CDP connection joins (via sharedbrowser).
// null if there isn't one to join, in which case the connection will start it.
pub fn sharedWorker(self: *Server) ?*Worker {
    if (self.shutdown_begun) {
        return null;
    }
    var node = self.workers.first;
    while (node) |n| : (node = n.next) {
        const worker: *Worker = @fieldParentPtr("node", n);
        if (worker.protocol != .cdp) {
            continue;
        }
        // Not attached yet: its own link comes with the attach, a guest's
        // .link waits in the inbox (attachWorker wakes it, a failed init
        // destroys it). Else, not when it's ending with its own connection.
        if (worker.driver == null or (worker.link != null and worker.linkDropping() == false)) {
            return worker;
        }
    }
    return null;
}

// --cdp-max-connections caps the websockets, the guests included.
pub fn webSocketsFull(self: *const Server) bool {
    return self.worker_pool.live + self.guest_count >= self.worker_pool.slab.len;
}

// An HTTP connection is being upgraded to a CDP connection that joins a
// running worker's browser (--experimental-features sharedbrowser).
pub fn attachGuest(self: *Server, worker: *Worker, conn: *Connection) void {
    self.detachConnection(conn); // removes from the loop, the guest re-adds it

    const allocator = self.app.allocator;
    const guest = allocator.create(Guest) catch |err| {
        log.err(.serve, "guest create", .{ .err = err });
        sys_net.close(conn.socket);
        return;
    };
    const link = Link.create(self.app, conn.socket, .cdp, &worker.inbox) catch |err| {
        // create closed the socket
        log.err(.serve, "link create", .{ .err = err });
        allocator.destroy(guest);
        return;
    };

    // the inbox belongs to the main connection, we limit how much a guest can
    // add to it.
    link.max_inbox_backlog /= 2;
    link.guest = true;
    guest.* = .{ .worker = worker, .link = link };

    self.io_engine.monitorGuest(guest) catch |err| {
        log.err(.serve, "guest monitor", .{ .err = err });
        link.destroy();
        allocator.destroy(guest);
        return;
    };
    worker.guests.append(&guest.node);
    self.guest_count += 1;
    lp.metrics.serve_connections.incr(.cdp);
    self.push(worker, .{ .link = link });
}

fn processGuestEvent(self: *Server, guest: *Guest, rw: IOEvent.ReadWrite) void {
    if (rw.readable) {
        const read = guest.link.readAvailable(WS_READ_BUDGET) catch |err| {
            // EOF, a read error, bad framing, bad JSON or a backlog: only
            // this guest goes
            return self.dropGuest(guest, if (err == error.Closed) null else err);
        };
        if (read.pushed) {
            if (guest.worker.driver) |driver| {
                driver.wakeup();
            }
        }
        if (read.keep == false) {
            // a close frame
            return self.dropGuest(guest, null);
        }
    } else if (rw.hangup) {
        return self.dropGuest(guest, null);
    }
}

// The loop lets go of a guest and tells the worker, which destroys the link.
fn dropGuest(self: *Server, guest: *Guest, err: ?anyerror) void {
    const worker = guest.worker;
    const link = guest.link;
    self.forgetGuest(guest);
    self.push(worker, .{ .guest_gone = .{ .link = link, .err = err } });
    self.slotFreed();
}

// The worker is ending, stop reading its guests.
fn releaseGuests(self: *Server, worker: *Worker) void {
    while (worker.guests.first) |node| {
        self.forgetGuest(@fieldParentPtr("node", node));
    }
}

fn forgetGuest(self: *Server, guest: *Guest) void {
    self.io_engine.remove(guest.link.socket);
    guest.worker.guests.remove(&guest.node);
    self.app.allocator.destroy(guest);
    self.guest_count -= 1;
}

// An HTTP connection is being upgraded to a WebSocket connection for use with
// a *EXISTING* Worker. Some WebDrivers (e.g. Selenium) go this route.
pub fn attachConnection(self: *Server, worker: *Worker, conn: *Connection) void {
    self.detachConnection(conn); // removes from the loop, will get re-added

    lp.assert(worker.link == null, "Server.deliverLink held", .{});
    const link = Link.create(self.app, conn.socket, worker.protocol, &worker.inbox) catch |err| {
        log.err(.serve, "link create", .{ .err = err });
        return;
    };

    // precedes anything read off the socket
    self.push(worker, .{ .link = link });
    worker.link = link;
    self.clearIdle(worker);
    self.monitorLink(worker);
}

fn detachConnection(self: *Server, conn: *Connection) void {
    self.io_engine.remove(conn.socket);
    self.http_connections.remove(&conn.node);
}

// Takes a slot and starts the thread.
pub fn spawnWorker(self: *Server, protocol: Driver.Protocol, origin: Worker.Origin) !*Worker {
    const worker = self.worker_pool.acquire() catch |err| {
        if (comptime lp.IS_DEBUG) {
            // should not be reachable, callers check isFull()
            unreachable;
        }
        // but, let's be safe..
        return err;
    };

    worker.* = .{
        .node = .{},
        .server = self,
        .protocol = protocol,
        .session_id = switch (origin) {
            .socket => null,
            .session => |session| session.id,
        },
    };
    self.workers.append(&worker.node);
    if (origin == .session) {
        lp.assert(self.protocols.webdriver, "spawnWorker session without webdriver", .{});
        // because we sized self.sessions to config.maxConnections()
        self.sessions.putAssumeCapacityNoClobber(origin.session.id, worker);
    }

    lp.metrics.serve_connections.incr(protocol);
    lp.metrics.serve_active_connections.incr(protocol);

    self.worker_wg.start();
    const thread = std.Thread.spawn(.{}, Worker.start, .{ worker, origin }) catch |err| {
        // cleanup what we just did prior to spawning.
        self.worker_wg.finish();
        self.releaseWorkerSlot(worker);
        return err;
    };
    thread.detach();
    return worker;
}

// Find an HTTP session by ID
pub fn findSession(self: *Server, id: *const [36]u8) ?*Worker {
    return self.sessions.get(id.*);
}

// Ends an HTTP session: DELETE /session/{id}, or the idle reaper.
pub fn quitSession(self: *Server, worker: *Worker) void {
    self.forgetSession(worker);
    self.push(worker, .quit);
    if (worker.driver) |driver| {
        // the message is in the inbox before the flag is observed
        driver.browser.env.requestTerminate();
    } else {
        // What if there's no driver? It means it's still starting up or that
        // we haven't processed it's attach message yet. Either way, we've
        // queued the .quit message. Attach will send a .wakeup() so that it
        // gets picked up promptly.
    }
}

// An HTTP command for a session's worker. We need to park the connection, push
// the request to the worker, and park the connection until we get the response
// to send back as the HTTP response.
pub fn parkRequest(self: *Server, worker: *Worker, conn: *Connection, keepalive: bool, arena: *lp.Arena, command: http_command.Command) void {
    if (comptime lp.IS_DEBUG) {
        lp.assert(worker.http_request == null, "Server.parkRequest busy", .{});
    }

    // stop monitoring the socket
    self.detachConnection(conn);

    worker.http_request = .{ .conn = conn, .keepalive = keepalive };
    // a session with a command in flight isn't idle, whatever its link
    self.clearIdle(worker);
    // the command lives in arena, which the message now owns
    worker.inbox.push(arena, .{ .bidi_http = command });
    if (worker.driver) |driver| {
        driver.wakeup();
    }
}

fn deliverResponse(self: *Server, worker: *Worker, response: Connection.Writing.Pooled, now: u64) void {
    const parked = worker.http_request orelse {
        // the worker answers only what it was sent, once
        if (comptime lp.IS_DEBUG) {
            lp.assert(false, "Server.deliverResponse unparked", .{});
        }
        response.arena.release();
        return;
    };
    worker.http_request = null;
    http.resumeParked(self, parked.conn, parked.keepalive, .{ .pooled = response }, now);
    if (worker.link == null) {
        self.markIdle(worker, now);
    }
}

// Into the worker's mailbox.
fn push(self: *Server, worker: *Worker, payload: Inbox.Message.Payload) void {
    const arena = self.app.arena_factory.acquire("worker push") catch |err| switch (err) {
        error.OutOfMemory => @panic("OOM"),
    };
    worker.inbox.push(arena, payload);
    if (worker.driver) |driver| {
        driver.wakeup();
    }
}

fn monitorLink(self: *Server, worker: *Worker) void {
    self.io_engine.monitorWebSocket(worker) catch |err| {
        log.err(.serve, "ws monitor", .{ .err = err });
        // never monitored, so this only tells the worker
        return self.dropWebSocket(worker, err, true);
    };
    worker.monitored = true;
}

fn drainWorkerQueue(self: *Server, now: u64) void {
    self.worker_mutex.lockUncancelable(lp.io);
    std.mem.swap(std.ArrayList(WorkerRequest), &self.worker_queue, &self.worker_drain);
    self.worker_mutex.unlock(lp.io);

    for (self.worker_drain.items) |request| {
        switch (request.op) {
            .attach => |attach| self.attachWorker(request.worker, attach.driver, attach.link, now),
            .release_link => |notify| self.releaseLink(request.worker, notify, now),
            .release => |notify| self.releaseWorker(request.worker, notify, now),
            .respond => |response| self.deliverResponse(request.worker, response, now),
        }
    }
    self.worker_drain.clearRetainingCapacity();
}

// The Worker is spawned, the Driver is setup. It has signaled us that it's
// ready to receive messages and given us the driver to associate to the
// connection.
fn attachWorker(self: *Server, worker: *Worker, driver: Driver, link: ?*Link, now: u64) void {
    if (comptime lp.IS_DEBUG) {
        // a worker attaches exactly once
        lp.assert(worker.driver == null, "Server.attachWorker attached", .{});
    }
    worker.driver = driver;

    if (worker.inbox.isEmpty() == false) {
        // we might have pushed message before we had the driver, so we weren't
        // able to wakeup the worker.
        driver.wakeup();
    }

    // The worker's own link (cdp, bidi-only); an HTTP session's may already
    // be here, delivered while the worker was starting up.
    if (link) |l| {
        lp.assert(worker.link == null, "Server.attachWorker link", .{});
        worker.link = l;
        self.monitorLink(worker);
    }

    if (self.shutdown_begun) {
        driver.shutdown();
        if (worker.link) |l| {
            l.shutdown();
        }
    }

    if (worker.link == null) {
        // This is an HTTP session, we need to watch it and reap it if it
        // stays idle too long.
        self.markIdle(worker, now);
    }
}

// A HTTP session without a link: the reaper's clock starts.
fn markIdle(self: *Server, worker: *Worker, now: u64) void {
    if (worker.session_id == null) {
        // ending already (or never a HTTP session)
        return;
    }

    if (worker.http_request != null) {
        // waiting for a response, not idle, once we [start] to deliver the
        // response, then the clock will start ticking again.
        return;
    }

    const timeout = self.session_timeout_ms orelse {
        // reaping disabled: the session lives until DELETE /session/{id}
        return;
    };

    lp.assert(worker.deadline == null, "Server.markIdle idle", .{});
    worker.deadline = now + timeout;
    self.idle_sessions.append(&worker.idle_node);
}

fn clearIdle(self: *Server, worker: *Worker) void {
    if (worker.deadline != null) {
        worker.deadline = null;
        self.idle_sessions.remove(&worker.idle_node);
    }
}

// The session id stops resolving; the worker may still be running.
fn forgetSession(self: *Server, worker: *Worker) void {
    self.clearIdle(worker);
    if (worker.session_id) |id| {
        worker.session_id = null;
        _ = self.sessions.remove(id);
    }
}

fn releaseLink(self: *Server, worker: *Worker, notify: *std.Io.Event, now: u64) void {
    self.unmonitorLink(worker);
    worker.link = null;
    self.markIdle(worker, now);
    // The worker is free to destroy the link from here.
    notify.set(lp.io);
}

fn releaseWorker(self: *Server, worker: *Worker, notify: *std.Io.Event, now: u64) void {
    self.unmonitorLink(worker);
    worker.link = null;
    self.releaseGuests(worker);
    if (worker.http_request) |parked| {
        // the worker stopped without answering (DELETE, shutdown, a failed init)
        worker.http_request = null;
        http.resumeParked(self, parked.conn, false, .{ .static = http.session_ended_response }, now);
    }
    self.releaseWorkerSlot(worker);
    // The worker is free to deinit its driver and close the fd from here.
    notify.set(lp.io);
}

fn unmonitorLink(self: *Server, worker: *Worker) void {
    if (worker.monitored) {
        worker.monitored = false;
        self.io_engine.remove(worker.link.?.socket);
    }
}

// Frees the slot once the loop is done with the fd. The fd itself is closed
// by whoever owns the end of its life: the worker after its driver's deinit,
// or the inbox's deinit for a link the worker never adopted.
fn releaseWorkerSlot(self: *Server, worker: *Worker) void {
    // still registered when the worker ended on its own (session.end, a
    // failed init)
    self.forgetSession(worker);
    self.workers.remove(&worker.node);
    worker.driver = null;
    worker.inbox.deinit();
    lp.metrics.serve_active_connections.decr(worker.protocol);
    self.worker_pool.release(worker);
    self.slotFreed();
}

// unlike close above, this stops the polling on the socket and, optionally,
// informs the Worker that it should let go of the link. Ultimately, when it
// does, releaseLink or releaseWorker above will be called.
fn dropWebSocket(self: *Server, worker: *Worker, err: ?anyerror, notify: bool) void {
    // only turned on in monitorLink, so it'll never be turned on again
    // until the worker has released this link
    self.unmonitorLink(worker);

    if (notify) {
        // Some closes the drivers knows about, some it doesn't. But the driver
        // is always the final authority on cleanup, so we always inform it of
        // the close.
        self.push(worker, .{ .disconnect = err });
        if (worker.driver) |driver| {
            if (driver.connectionScoped()) {
                // nobody is left to hear the result of whatever is running;
                // the message is in the inbox before the flag is observed
                driver.browser.env.requestTerminate();
            }
        }
    }
}

fn beginShutdown(self: *Server) void {
    if (self.shutdown_begun) {
        return;
    }
    self.shutdown_begun = true;

    if (!self.listener_paused) {
        self.io_engine.pauseListener(self.listener) catch {};
        self.listener_paused = true;
    }
    while (self.http_connections.first) |node| {
        http.disconnect(self, @fieldParentPtr("node", node));
    }

    var node = self.workers.first;
    while (node) |n| : (node = n.next) {
        const worker: *Worker = @fieldParentPtr("node", n);
        // not attached yet: attachWorker terminates it on arrival
        const driver = worker.driver orelse continue;
        driver.shutdown();
        if (worker.link) |link| {
            link.shutdown();
        }
        var guest_node = worker.guests.first;
        while (guest_node) |gn| : (guest_node = gn.next) {
            const guest: *Guest = @fieldParentPtr("node", gn);
            guest.link.shutdown();
        }
    }
}

// HTTP sessions nobody has talked to for --session-timeout.
fn reapSessions(self: *Server, now: u64) void {
    while (self.idle_sessions.first) |node| {
        const worker: *Worker = @fieldParentPtr("idle_node", node);
        if (worker.deadline.? > now) {
            // ordered by deadline: none after this one is due either
            return;
        }
        log.info(.serve, "session timeout", .{ .id = &worker.session_id.? });
        lp.metrics.serve_session_timeouts.incr();
        self.quitSession(worker);
    }
}

// The earliest of the http connections' idle deadline and the idle
// sessions' reap deadline; null when there's nothing to wait for. Both
// lists are ordered, so this is two head reads.
fn nextDeadline(self: *const Server) ?u64 {
    var next: ?u64 = null;
    if (self.http_connections.first) |node| {
        const conn: *Connection = @fieldParentPtr("node", node);
        next = conn.deadline;
    }
    if (self.idle_sessions.first) |node| {
        const worker: *Worker = @fieldParentPtr("idle_node", node);
        const deadline = worker.deadline.?;
        next = @min(next orelse deadline, deadline);
    }
    return next;
}

fn fdBudget(config: *const Config) usize {
    const reserve: usize = @as(usize, config.httpMaxConcurrent()) + config.wsMaxConcurrent() + FD_HEADROOM;
    // Windows has no limit on open sockets to ask for; only the ceiling below
    // applies there.
    const soft: u64 = if (is_windows) std.math.maxInt(u64) else blk: {
        const limit = posix.getrlimit(.NOFILE) catch |err| {
            log.warn(.serve, "getrlimit", .{ .err = err });
            break :blk 1024;
        };
        break :blk limit.cur;
    };
    // put some limit incase of a unlimited or very large rlimit. A connection
    // only commits INITIAL_BUFFER_SIZE up front
    const ceiling = (64 * 1024 * 1024) / http.INITIAL_BUFFER_SIZE;
    const budget = @min(soft, ceiling) -| reserve;
    return @intCast(@max(budget, 8));
}

const IOEngine = switch (builtin.target.os.tag) {
    .linux => EPoll,
    .macos, .ios, .tvos, .watchos, .freebsd, .netbsd, .dragonfly, .openbsd => KQueue,
    .windows => WSAPoll,
    else => unreachable,
};

// Abstraction over an EPoll or KQueue event
pub const IOEvent = union(enum) {
    accept: void,
    signal: void,
    shutdown: void,
    read_write: ReadWrite,

    pub const ReadWrite = struct {
        target: union(enum) {
            worker: *Worker,
            guest: *Guest,
            http: *Connection,
        },
        hangup: bool,
        readable: bool,
        writable: bool,
    };
};

const EPoll = struct {
    fd: posix.socket_t,
    close_fd: posix.socket_t, // to signal shutdown
    signal_fd: posix.socket_t, // to signal external
    event_list: [128]EpollEvent,

    const linux = std.os.linux;
    const EpollEvent = linux.epoll_event;

    fn init(_: Allocator) !EPoll {
        const fd = try sys_net.epoll_create1(0);
        errdefer sys_net.close(fd);

        const close_fd = try sys_net.eventfd(0, std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK);
        errdefer sys_net.close(close_fd);

        const signal_fd = try sys_net.eventfd(0, std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK);
        errdefer sys_net.close(signal_fd);

        // Both eventfds are edge-triggered and never read: every write is its
        // own edge, and one delivery services everything that arrived.
        {
            var event = linux.epoll_event{
                .data = .{ .ptr = 1 },
                .events = linux.EPOLL.IN | linux.EPOLL.ET,
            };
            try sys_net.epoll_ctl(fd, linux.EPOLL.CTL_ADD, close_fd, &event);
        }

        {
            var event = linux.epoll_event{
                .data = .{ .ptr = 2 },
                .events = linux.EPOLL.IN | linux.EPOLL.ET,
            };
            try sys_net.epoll_ctl(fd, linux.EPOLL.CTL_ADD, signal_fd, &event);
        }

        return .{
            .fd = fd,
            .close_fd = close_fd,
            .signal_fd = signal_fd,
            .event_list = undefined,
        };
    }

    fn deinit(self: *EPoll) void {
        sys_net.close(self.close_fd);
        sys_net.close(self.signal_fd);
        sys_net.close(self.fd);
    }

    fn stop(self: *const EPoll) void {
        const increment: u64 = 1;
        _ = sys_net.write(self.close_fd, std.mem.asBytes(&increment)) catch |err| {
            log.fatal(.serve, "network close", .{ .err = err, .type = "epoll" });
        };
    }

    fn signal(self: *const EPoll) void {
        const increment: u64 = 1;
        _ = sys_net.write(self.signal_fd, std.mem.asBytes(&increment)) catch |err| {
            log.err(.serve, "network signal", .{ .err = err, .type = "epoll" });
        };
    }

    fn monitorListener(self: *const EPoll, fd: posix.fd_t) !void {
        var event = linux.epoll_event{ .events = linux.EPOLL.IN | linux.EPOLL.EXCLUSIVE, .data = .{ .ptr = 0 } };
        return sys_net.epoll_ctl(self.fd, linux.EPOLL.CTL_ADD, fd, &event);
    }

    fn pauseListener(self: *const EPoll, fd: posix.fd_t) !void {
        return sys_net.epoll_ctl(self.fd, linux.EPOLL.CTL_DEL, fd, null);
    }

    const READ_EVENTS = linux.EPOLL.IN | linux.EPOLL.RDHUP;

    // No RDHUP while writing: it's level-triggered, so a half-closed peer
    // would wake us continuously while the send buffer is full. A gone peer
    // surfaces as a write error instead.
    const WRITE_EVENTS = linux.EPOLL.OUT;

    // Poll data carries the owner: an http Connection as-is, a Worker with
    // the low bit set, a Guest with the next one (all are word-aligned, so
    // both bits are free).
    const WS_TAG: usize = 1;
    const GUEST_TAG: usize = 2;
    const TAGS: usize = WS_TAG | GUEST_TAG;

    pub fn monitorHTTP(self: *const EPoll, conn: *Connection) !void {
        var event = linux.epoll_event{
            .data = .{ .ptr = @intFromPtr(conn) },
            .events = READ_EVENTS,
        };
        return sys_net.epoll_ctl(self.fd, linux.EPOLL.CTL_ADD, conn.socket, &event);
    }

    fn monitorWebSocket(self: *const EPoll, worker: *Worker) !void {
        return self.monitorRead(worker.link.?.socket, @intFromPtr(worker) | WS_TAG);
    }

    fn monitorGuest(self: *const EPoll, guest: *Guest) !void {
        return self.monitorRead(guest.link.socket, @intFromPtr(guest) | GUEST_TAG);
    }

    fn monitorRead(self: *const EPoll, socket: posix.socket_t, data: usize) !void {
        var event = linux.epoll_event{
            .data = .{ .ptr = data },
            .events = READ_EVENTS,
        };
        return sys_net.epoll_ctl(self.fd, linux.EPOLL.CTL_ADD, socket, &event);
    }

    pub fn waitWritable(self: *const EPoll, conn: *Connection) !void {
        return self.modify(conn, WRITE_EVENTS);
    }

    pub fn waitReadable(self: *const EPoll, conn: *Connection) !void {
        return self.modify(conn, READ_EVENTS);
    }

    fn modify(self: *const EPoll, conn: *Connection, events: u32) !void {
        var event = linux.epoll_event{
            .data = .{ .ptr = @intFromPtr(conn) },
            .events = events,
        };
        return sys_net.epoll_ctl(self.fd, linux.EPOLL.CTL_MOD, conn.socket, &event);
    }

    pub fn remove(self: *const EPoll, socket: posix.socket_t) void {
        sys_net.epoll_ctl(self.fd, linux.EPOLL.CTL_DEL, socket, null) catch {};
    }

    // null blocks until an event arrives
    fn wait(self: *EPoll, timeout_ms: ?u64) Iterator {
        const event_list = &self.event_list;
        const timeout: i32 = if (timeout_ms) |ms| @intCast(@min(ms, std.math.maxInt(i32))) else -1;

        const event_count = sys_net.epoll_wait(self.fd, event_list, timeout);
        return .{
            .index = 0,
            .events = event_list[0..event_count],
        };
    }

    const Iterator = struct {
        index: usize,
        events: []EpollEvent,

        fn next(self: *Iterator) ?IOEvent {
            const index = self.index;
            const events = self.events;
            if (index == events.len) {
                return null;
            }
            self.index = index + 1;

            const event = &events[index];
            switch (event.data.ptr) {
                0 => return .{ .accept = {} },
                1 => return .{ .shutdown = {} },
                2 => return .{ .signal = {} },
                else => |nptr| {
                    const flags = event.events;
                    return .{ .read_write = .{
                        .target = switch (nptr & TAGS) {
                            WS_TAG => .{ .worker = @ptrFromInt(nptr & ~TAGS) },
                            GUEST_TAG => .{ .guest = @ptrFromInt(nptr & ~TAGS) },
                            else => .{ .http = @ptrFromInt(nptr) },
                        },
                        .readable = flags & linux.EPOLL.IN != 0,
                        .writable = flags & linux.EPOLL.OUT != 0,
                        .hangup = flags & (linux.EPOLL.RDHUP | linux.EPOLL.HUP | linux.EPOLL.ERR) != 0,
                    } };
                },
            }
        }
    };
};

const KQueue = struct {
    fd: i32,
    event_list: [128]Kevent,

    const EV = std.c.EV;
    const NOTE = std.c.NOTE;
    const EVFILT = std.c.EVFILT;
    const Kevent = std.c.Kevent;

    // Poll data carries the owner: an http Connection as-is, a Worker with
    // the low bit set, a Guest with the next one (all are word-aligned, so
    // both bits are free).
    const WS_TAG: usize = 1;
    const GUEST_TAG: usize = 2;
    const TAGS: usize = WS_TAG | GUEST_TAG;

    // The listener carries 0. The two wake channels are EVFILT_USER events,
    // whose ident only has to be unique amongst user events, so it doubles as
    // the udata sentinel.
    const LISTENER: usize = 0;
    const SHUTDOWN: usize = 1;
    const SIGNAL: usize = 2;

    fn init(_: Allocator) !KQueue {
        const fd = try sys_net.kqueue();
        errdefer sys_net.close(fd);

        var self = KQueue{ .fd = fd, .event_list = undefined };

        // Both wake channels are edge-triggered and never drained: every
        // NOTE_TRIGGER is its own edge, EV_CLEAR resets the event as it is
        // delivered, and one delivery services everything that arrived.
        try self.change(&.{
            userEvent(SHUTDOWN, EV.ADD | EV.CLEAR, 0),
            userEvent(SIGNAL, EV.ADD | EV.CLEAR, 0),
        });

        return self;
    }

    fn deinit(self: *KQueue) void {
        sys_net.close(self.fd);
    }

    fn stop(self: *const KQueue) void {
        self.change(&.{userEvent(SHUTDOWN, 0, NOTE.TRIGGER)}) catch |err| {
            log.fatal(.serve, "network close", .{ .err = err, .type = "kqueue" });
        };
    }

    fn signal(self: *const KQueue) void {
        self.change(&.{userEvent(SIGNAL, 0, NOTE.TRIGGER)}) catch |err| {
            log.err(.serve, "network signal", .{ .err = err, .type = "kqueue" });
        };
    }

    fn monitorListener(self: *const KQueue, fd: posix.fd_t) !void {
        return self.monitor(fd, EVFILT.READ, LISTENER);
    }

    fn pauseListener(self: *const KQueue, fd: posix.fd_t) !void {
        return self.change(&.{socketEvent(fd, EVFILT.READ, EV.DELETE, 0)});
    }

    pub fn monitorHTTP(self: *const KQueue, conn: *Connection) !void {
        return self.monitor(conn.socket, EVFILT.READ, @intFromPtr(conn));
    }

    fn monitorWebSocket(self: *const KQueue, worker: *Worker) !void {
        return self.monitor(worker.link.?.socket, EVFILT.READ, @intFromPtr(worker) | WS_TAG);
    }

    fn monitorGuest(self: *const KQueue, guest: *Guest) !void {
        return self.monitor(guest.link.socket, EVFILT.READ, @intFromPtr(guest) | GUEST_TAG);
    }

    // A socket only ever has one of the two filters registered, so flipping is
    // a delete plus an add. The callers only ever flip a connection that is
    // registered for the filter being dropped, so the delete can't fail and
    // abort the rest of the list.
    pub fn waitWritable(self: *const KQueue, conn: *Connection) !void {
        return self.flip(conn, EVFILT.READ, EVFILT.WRITE);
    }

    pub fn waitReadable(self: *const KQueue, conn: *Connection) !void {
        return self.flip(conn, EVFILT.WRITE, EVFILT.READ);
    }

    fn flip(self: *const KQueue, conn: *Connection, from: i16, to: i16) !void {
        return self.change(&.{
            socketEvent(conn.socket, from, EV.DELETE, 0),
            socketEvent(conn.socket, to, EV.ADD | EV.ENABLE, @intFromPtr(conn)),
        });
    }

    pub fn remove(self: *const KQueue, socket: posix.socket_t) void {
        // We don't track which of the two a socket is registered for, and it
        // might not be registered at all.
        self.unmonitor(socket, EVFILT.READ);
        self.unmonitor(socket, EVFILT.WRITE);
    }

    // No EV_CLEAR, no EV_DISPATCH: socket filters stay level-triggered, the
    // loop relies on an unread remainder waking us again.
    fn monitor(self: *const KQueue, socket: posix.socket_t, filter: i16, udata: usize) !void {
        return self.change(&.{socketEvent(socket, filter, EV.ADD | EV.ENABLE, udata)});
    }

    fn unmonitor(self: *const KQueue, socket: posix.socket_t, filter: i16) void {
        self.change(&.{socketEvent(socket, filter, EV.DELETE, 0)}) catch {};
    }

    // Registrations go through their own kevent call rather than riding along
    // with the next wait: an empty event list makes kqueue report a bad change
    // through errno, so the callers above can keep an honest error union.
    fn change(self: *const KQueue, changes: []const Kevent) !void {
        var none: [0]Kevent = .{};
        _ = try sys_net.kevent(self.fd, changes, &none, null);
    }

    fn userEvent(ident: usize, flags: u16, fflags: u32) Kevent {
        return .{
            .ident = ident,
            .filter = EVFILT.USER,
            .flags = flags,
            .fflags = fflags,
            .data = 0,
            .udata = ident,
        };
    }

    fn socketEvent(socket: posix.socket_t, filter: i16, flags: u16, udata: usize) Kevent {
        return .{
            .ident = @intCast(socket),
            .filter = filter,
            .flags = flags,
            .fflags = 0,
            .data = 0,
            .udata = udata,
        };
    }

    // null blocks until an event arrives
    fn wait(self: *KQueue, timeout_ms: ?u64) Iterator {
        const event_list = &self.event_list;

        var ts: std.c.timespec = undefined;
        const timeout: ?*const std.c.timespec = if (timeout_ms) |ms| blk: {
            ts = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
            break :blk &ts;
        } else null;

        // With no changes to apply, only programmer errors are possible.
        const event_count = sys_net.kevent(self.fd, &.{}, event_list, timeout) catch unreachable;
        return .{
            .index = 0,
            .events = event_list[0..event_count],
        };
    }

    const Iterator = struct {
        index: usize,
        events: []Kevent,

        fn next(self: *Iterator) ?IOEvent {
            const index = self.index;
            const events = self.events;
            if (index == events.len) {
                return null;
            }
            self.index = index + 1;

            const event = &events[index];
            switch (event.udata) {
                LISTENER => return .{ .accept = {} },
                SHUTDOWN => return .{ .shutdown = {} },
                SIGNAL => return .{ .signal = {} },
                else => |nptr| {
                    return .{
                        .read_write = .{
                            .target = switch (nptr & TAGS) {
                                WS_TAG => .{ .worker = @ptrFromInt(nptr & ~TAGS) },
                                GUEST_TAG => .{ .guest = @ptrFromInt(nptr & ~TAGS) },
                                else => .{ .http = @ptrFromInt(nptr) },
                            },
                            .readable = event.filter == EVFILT.READ,
                            .writable = event.filter == EVFILT.WRITE,
                            // EV_EOF on a read filter can still come with buffered
                            // bytes; readers deal with the two together.
                            .hangup = event.flags & (EV.EOF | EV.ERROR) != 0,
                        },
                    };
                },
            }
        }
    };
};

const win = @import("../sys/win.zig");
const ws2_32 = win.ws2_32;

/// Windows implementation is based off of `WSAPoll`. Designed after `EPoll`
/// backend.
const WSAPoll = struct {
    allocator: Allocator,
    close_socket: ws2_32.SOCKET, // to signal shutdown
    signal_socket: ws2_32.SOCKET, // to signal external
    /// File descriptors + userdata contexts.
    entries: EntryList,
    /// The next entry `Iterator` looks at. Lives here, not in `Iterator`, so
    /// that `remove` can rewind it while an iteration is in progress.
    cursor: usize = 0,

    /// Where `monitorListener` and `pauseListener` mutate, after the two wake
    /// sockets. We also assume `init` will allocate space for this.
    const LISTENER_INDEX: usize = 2;

    /// `WSAPoll` don't have a field for context pointer in `WSAPOLLFD` struct.
    /// `MultiArrayList` allow us to update two lists together; one for
    /// `WSAPOLLFD` structure and one for context pointer.
    ///
    /// `udata` is tagged the same as `EPoll` and `KQueue` implementations.
    const EntryList = std.MultiArrayList(struct { pollfd: ws2_32.WSAPOLLFD, udata: usize });

    /// This implementation requires `Allocator` sadly to maintain `entries`.
    fn init(allocator: Allocator) !WSAPoll {
        var entries = try EntryList.initCapacity(allocator, 128);
        errdefer entries.deinit(allocator);

        const close_socket = try sys_net.wakeSocket();
        errdefer sys_net.close(close_socket);

        const signal_socket = try sys_net.wakeSocket();
        errdefer sys_net.close(signal_socket);

        // Monitored from here on, so a write that comes before `run` isn't
        // lost.
        entries.appendAssumeCapacity(.{
            .pollfd = .{ .fd = close_socket, .events = ws2_32.POLLRDNORM, .revents = 0 },
            .udata = 1,
        });
        entries.appendAssumeCapacity(.{
            .pollfd = .{ .fd = signal_socket, .events = ws2_32.POLLRDNORM, .revents = 0 },
            .udata = 2,
        });

        return .{
            .allocator = allocator,
            .close_socket = close_socket,
            .signal_socket = signal_socket,
            .entries = entries,
        };
    }

    fn deinit(self: *WSAPoll) void {
        sys_net.close(self.close_socket);
        sys_net.close(self.signal_socket);
        self.entries.deinit(self.allocator);
    }

    fn stop(self: *const WSAPoll) void {
        _ = sys_net.write(self.close_socket, "w") catch |err| {
            log.fatal(.serve, "network close", .{ .err = err, .type = "wsapoll" });
        };
    }

    fn signal(self: *const WSAPoll) void {
        _ = sys_net.write(self.signal_socket, "w") catch |err| {
            log.err(.serve, "network signal", .{ .err = err, .type = "wsapoll" });
        };
    }

    /// Unlike the eventfds, a wake socket is level-triggered: it has to be
    /// emptied, before what it was written for is looked at.
    fn drain(socket: ws2_32.SOCKET) void {
        var byte: [1]u8 = undefined;
        while (sys_net.read(socket, &byte)) |_| {} else |_| {}
    }

    /// Assumes that this will be called at the very beginning of `run` since
    /// it doesn't grow `entries`.
    fn monitorListener(self: *WSAPoll, fd: ws2_32.SOCKET) !void {
        // Nothing but the wake sockets is in the interest list yet.
        if (self.entries.len == LISTENER_INDEX) {
            // `init` reserved room for this.
            return self.entries.appendAssumeCapacity(.{
                .pollfd = .{ .fd = fd, .events = ws2_32.POLLIN, .revents = 0 },
                .udata = 0,
            });
        }
        // Meaning this being called a second time; just update events.
        self.entries.items(.pollfd)[LISTENER_INDEX].events = ws2_32.POLLIN;
    }

    /// Pauses the listener by resetting its interest list.
    fn pauseListener(self: *WSAPoll, _: ws2_32.SOCKET) !void {
        const listener = &self.entries.items(.pollfd)[LISTENER_INDEX];
        listener.events = 0;
        listener.revents = 0; // Won't hurt.
    }

    pub fn monitorHTTP(self: *WSAPoll, conn: *Connection) !void {
        return self.entries.append(self.allocator, .{
            .pollfd = .{ .fd = conn.socket, .events = ws2_32.POLLRDNORM, .revents = 0 },
            .udata = @intFromPtr(conn),
        });
    }

    fn monitorWebSocket(self: *WSAPoll, worker: *Worker) !void {
        return self.monitorRead(worker.link.?.socket, @intFromPtr(worker) | EPoll.WS_TAG);
    }

    fn monitorGuest(self: *WSAPoll, guest: *Guest) !void {
        return self.monitorRead(guest.link.socket, @intFromPtr(guest) | EPoll.GUEST_TAG);
    }

    fn monitorRead(self: *WSAPoll, socket: ws2_32.SOCKET, data: usize) !void {
        return self.entries.append(self.allocator, .{
            .pollfd = .{ .fd = socket, .events = ws2_32.POLLRDNORM, .revents = 0 },
            .udata = data,
        });
    }

    pub fn waitWritable(self: *WSAPoll, conn: *Connection) !void {
        const entry_index = self.indexOf(conn.socket) orelse return error.NotMonitored;
        self.entries.items(.pollfd)[entry_index].events = ws2_32.POLLOUT;
    }

    pub fn waitReadable(self: *WSAPoll, conn: *Connection) !void {
        const entry_index = self.indexOf(conn.socket) orelse return error.NotMonitored;
        self.entries.items(.pollfd)[entry_index].events = ws2_32.POLLRDNORM;
    }

    /// Returns `entries` index by given `socket`.
    fn indexOf(self: *const WSAPoll, socket: ws2_32.SOCKET) ?usize {
        // It sucks that this happens in O(n) time, but we don't have many
        // pollables anyway.
        for (self.entries.items(.pollfd), 0..) |pollfd, i| {
            if (pollfd.fd == socket) {
                return i;
            }
        }
        return null;
    }

    pub fn remove(self: *WSAPoll, socket: ws2_32.SOCKET) void {
        // It might not be monitored at all; the other backends don't mind
        // either.
        const index = self.indexOf(socket) orelse return;
        lp.assert(index > LISTENER_INDEX, "WSAPoll.remove listener", .{});

        // The last entry takes the place of the removed one.
        self.entries.swapRemove(index);
        // If `Iterator` is already past that place, send it back there, or
        // it would miss the entry that moved in. The ones it walks over
        // again are skipped: their `revents` got cleared the first time.
        if (index < self.cursor) {
            self.cursor = index;
        }
    }

    /// `null` blocks until an event arrives.
    fn wait(self: *WSAPoll, timeout_ms: ?u64) Iterator {
        const pollfds = self.entries.items(.pollfd);
        const timeout: i32 = if (timeout_ms) |ms| @intCast(@min(ms, std.math.maxInt(i32))) else -1;

        const rc = ws2_32.WSAPoll(pollfds.ptr, @intCast(pollfds.len), timeout);
        if (rc == ws2_32.SOCKET_ERROR) {
            log.err(.serve, "network poll", .{ .code = @backingInt(std.os.windows.GetLastError()), .type = "wsapoll" });
        }

        // Nothing to report after a timeout or a failure; skip the scan.
        self.cursor = if (rc > 0) 0 else pollfds.len;
        return .{ .engine = self };
    }

    /// Unlike epoll and kqueue, there's no list of ready events to walk;
    /// this scans `entries` for the ones `WSAPoll` has set `revents` of.
    ///
    /// Entries can be added and removed while iterating, so nothing of
    /// `entries` is held across calls to `next`.
    const Iterator = struct {
        engine: *WSAPoll,

        fn next(self: *Iterator) ?IOEvent {
            const engine = self.engine;
            while (engine.cursor < engine.entries.len) {
                const index = engine.cursor;
                engine.cursor = index + 1;

                const pollfd = &engine.entries.items(.pollfd)[index];
                const flags = pollfd.revents;
                if (flags == 0) {
                    continue;
                }
                // Consumed; see `remove`.
                pollfd.revents = 0;

                switch (engine.entries.items(.udata)[index]) {
                    0 => return .{ .accept = {} },
                    1 => {
                        drain(pollfd.fd);
                        return .{ .shutdown = {} };
                    },
                    2 => {
                        drain(pollfd.fd);
                        return .{ .signal = {} };
                    },
                    else => |nptr| {
                        return .{
                            .read_write = .{
                                .target = switch (nptr & EPoll.TAGS) {
                                    EPoll.WS_TAG => .{ .worker = @ptrFromInt(nptr & ~EPoll.TAGS) },
                                    EPoll.GUEST_TAG => .{ .guest = @ptrFromInt(nptr & ~EPoll.TAGS) },
                                    else => .{ .http = @ptrFromInt(nptr) },
                                },
                                .readable = flags & ws2_32.POLLRDNORM != 0,
                                .writable = flags & ws2_32.POLLWRNORM != 0,
                                // These are reported whether asked for or not.
                                // POLLHUP alone is a peer that's done sending,
                                // which can still come with buffered bytes;
                                // readers deal with the two together.
                                .hangup = flags & (ws2_32.POLLHUP | ws2_32.POLLERR | ws2_32.POLLNVAL) != 0,
                            },
                        };
                    },
                }
            }
            return null;
        }
    };
};

// One thread driving a Browser. Once the thread spawns, this will get
// associated with a Driver (CDP or WebDriver) and optionally a Link which is
// the Worker's side of the WebSocket connection. A worker can be Linkless, in
// the case of an HTTP Session, though that Link could be attached at some point
// in the future.
pub const Worker = struct {
    server: *Server,
    // threads `workers` while live, the pool's free list otherwise
    node: DoublyLinkedList.Node,
    protocol: Driver.Protocol,

    // The worker's mailbox, how the loop talks to it. Alive from spawn, so
    // the loop can push before the worker has attached (it drains on its
    // first tick); deinit'd with the slot, after the worker released it.
    inbox: Inbox = .{},

    // null until the worker thread attaches
    driver: ?Driver = null,

    // The WebSocket connection, null for HTTP sessions (which can be upgraded
    // in which case the link is set)
    link: ?*Link = null,

    // whether link's socket is in the poll set. Makes sure we don't double-remove
    monitored: bool = false,

    // CDP connections that joined this worker's browser (Guest.node)
    guests: DoublyLinkedList = .{},

    // HTTP WebDriver session id, null for cdp and bidi-only workers.
    session_id: ?[36]u8 = null,

    // A HTTP session without a link is reaped at this time, and threads
    // `idle_sessions` until then. Null while a link is attached (TCP
    // keepalive covers a dead peer then).
    deadline: ?u64 = null,
    idle_node: DoublyLinkedList.Node = .{},

    // The HTTP WebDriver command the worker is answering.
    http_request: ?ParkedRequest = null,

    const ParkedRequest = struct {
        conn: *Connection,
        keepalive: bool,
    };

    const Pool = struct {
        slab: []Worker,
        free: DoublyLinkedList,
        live: usize, // acquired and not yet released

        fn init(allocator: Allocator, capacity: usize) !Pool {
            const slab = try allocator.alloc(Worker, capacity);
            var free: DoublyLinkedList = .{};
            for (slab) |*worker| {
                worker.node = .{};
                free.append(&worker.node);
            }
            return .{ .slab = slab, .free = free, .live = 0 };
        }

        fn deinit(self: *Pool, allocator: Allocator) void {
            allocator.free(self.slab);
        }

        fn acquire(self: *Pool) !*Worker {
            const node = self.free.popFirst() orelse return error.NoWorkerSlot;
            self.live += 1;
            return @fieldParentPtr("node", node);
        }

        pub fn isFull(self: *const Pool) bool {
            return self.live == self.slab.len;
        }

        fn release(self: *Pool, worker: *Worker) void {
            self.live -= 1;
            worker.node = .{};
            self.free.append(&worker.node);
        }
    };

    // What a worker is born from: the upgraded socket, or an HTTP session
    // whose websocket, if any, comes later (see attachConnection).
    pub const Origin = union(enum) {
        socket: posix.socket_t,
        session: Session,

        pub const Session = struct {
            id: [36]u8,
            accept_insecure_certs: bool,
        };
    };

    pub fn linkDropping(self: *const Worker) bool {
        // There's a window where the loop has stopped reading the link but the
        // worker hasn't handed it back yet. A driver that tries to re-establish
        // the link will get an error and will have to retry.
        return self.monitored == false and self.link != null;
    }

    // -- Worker thread from here down --

    // The origin travels as an argument: the loop owns session_id and may
    // clear it while the thread starts up.
    fn start(self: *Worker, origin: Origin) void {
        defer self.server.worker_wg.finish();
        self._start(origin) catch |err| {
            log.err(.serve, "worker init", .{ .err = err });
            self.releaseConnection();
        };
        // The connection's browser, pages and isolate are freed: hand that
        // memory back, or the process keeps its largest page's footprint.
        lp.malloc_tuning.trim();
    }

    fn _start(self: *Worker, origin: Origin) !void {
        const server = self.server;
        const allocator = server.app.allocator;
        switch (self.protocol) {
            .cdp => {
                // only WebDriver has HTTP sessions
                const socket = switch (origin) {
                    .socket => |socket| socket,
                    .session => return error.NoSocket,
                };
                const cdp = try allocator.create(CDP);
                defer allocator.destroy(cdp);
                try cdp.init(server.app, socket, &self.inbox);
                defer cdp.deinit();
                self.run(.init(.{ .cdp = cdp }, &self.inbox), &cdp.link);
            },
            .bidi => {
                const bidi = try allocator.create(BiDi);
                defer allocator.destroy(bidi);
                try bidi.init(server.app, &self.inbox, switch (origin) {
                    .socket => |socket| .{ .socket = socket },
                    .session => |session| .{ .session = .{
                        .id = session.id,
                        .worker = self,
                        .accept_insecure_certs = session.accept_insecure_certs,
                    } },
                });
                defer bidi.deinit();
                self.run(.init(.{ .bidi = bidi }, &self.inbox), bidi.link);
            },
        }
    }

    fn run(self: *Worker, driver: Driver, link: ?*Link) void {
        self.notifyLoop(.{ .attach = .{ .driver = driver, .link = link } });
        driver.run();
        // Release first: until the loop has let go of this worker it can
        // still drop the link, and dropWebSocket requests a terminate.
        self.releaseConnection();

        // CDP/BiDi close the session before Browser.deinit, so disarm now.
        driver.browser.prepareForTeardown();
    }

    // Worker -> loop: synchronous release. Blocks until the loop has dropped the
    // fd and won't read it again, so the caller can safely deinit the driver
    // (which frees the link).
    fn releaseConnection(self: *Worker) void {
        var notify: std.Io.Event = .unset;
        self.notifyLoop(.{ .release = &notify });
        notify.waitUncancelable(lp.io);
    }

    // Worker -> loop: the worker is dropping its link but carrying on
    // (a HTTP session whose BiDi client went away). Blocks until the
    // loop has stopped reading from it, so the caller can destroy it.
    pub fn releaseLink(self: *Worker) void {
        var notify: std.Io.Event = .unset;
        self.notifyLoop(.{ .release_link = &notify });
        notify.waitUncancelable(lp.io);
    }

    // Worker -> loop: the answer to http_request, a complete HTTP response in
    // a pooled arena. The loop releases it once it's written.
    pub fn respond(self: *Worker, response: Connection.Writing.Pooled) void {
        self.notifyLoop(.{ .respond = response });
    }

    fn notifyLoop(self: *Worker, op: WorkerRequest.Op) void {
        const server = self.server;
        server.worker_mutex.lockUncancelable(lp.io);
        server.worker_queue.appendAssumeCapacity(.{ .worker = self, .op = op });
        server.worker_mutex.unlock(lp.io);
        server.io_engine.signal();
    }
};

// The loop's side of a CDP connection that joined another connection's worker
// (--experimental-features sharedbrowser). The loop reads its socket into the
// worker's inbox; the worker adopts the link (CDP.guests), answers on it and
// destroys it.
pub const Guest = struct {
    worker: *Worker,
    link: *Link,
    // threads Worker.guests
    node: DoublyLinkedList.Node = .{},
};

// Worker -> loop request, see worker_queue.
const WorkerRequest = struct {
    op: Op,
    worker: *Worker,

    const Op = union(enum) {
        release: *std.Io.Event,
        release_link: *std.Io.Event,
        attach: struct { driver: Driver, link: ?*Link },
        respond: Connection.Writing.Pooled,
    };
};

const testing = @import("../testing.zig");
test "server: buildJSONVersionResponse" {
    const res = try http.buildJSONVersionResponse(testing.test_app, "ws://127.0.0.1:9222/");
    defer testing.test_app.allocator.free(res);

    // The response includes the build version, so check structure rather than exact bytes.
    try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.find(u8, res, "Content-Type: application/json") != null);
    // HTTP connections are kept alive now
    try testing.expect(std.mem.find(u8, res, "Connection: Close") == null);

    // Verify all required JSON fields are present in the body
    try testing.expect(std.mem.find(u8, res, "\"Browser\": \"Lightpanda/") != null);
    try testing.expect(std.mem.find(u8, res, "\"Protocol-Version\": \"1.3\"") != null);
    try testing.expect(std.mem.find(u8, res, "\"User-Agent\": \"Lightpanda/") != null);
    try testing.expect(std.mem.find(u8, res, "\"Lightpanda-Version\": \"" ++ lp.build_config.version ++ "\"") != null);
    try testing.expect(std.mem.find(u8, res, "\"webSocketDebuggerUrl\": \"ws://127.0.0.1:9222/\"") != null);

    const unix = try http.buildJSONVersionResponse(testing.test_app, "ws+unix:///tmp/a\"b.sock:/");
    defer testing.test_app.allocator.free(unix);
    try testing.expect(std.mem.find(u8, unix, "\"webSocketDebuggerUrl\": \"ws+unix:///tmp/a\\\"b.sock:/\"}") != null);
}

test "Client: http header past the initial buffer" {
    var c = try createTestClient();
    defer c.deinit();

    // A header this size doesn't fit the buffer a connection starts with; it
    // grows to take it rather than rejecting the request.
    const res = try c.httpRequest("GET /over/9000 HTTP/1.1\r\n" ++ "Header: " ++ (repeat("a", 4100)) ++ "\r\n\r\n");
    try testing.expectEqual("HTTP/1.1 404 \r\n" ++
        "Connection: Close\r\n" ++
        "Content-Length: 9\r\n\r\n" ++
        "Not found", res);
}

test "Client: http request past the limit" {
    var c = try createTestClient();
    defer c.deinit();

    // The body never arrives: Content-Length alone is enough to turn it down,
    // so we never read (or make room for) any of it.
    var buf: [128]u8 = undefined;
    const request = try std.mem.print(&buf, "POST /session HTTP/1.1\r\nContent-Length: {d}\r\n\r\n", .{
        @as(u64, testing.test_app.config.cdpMaxHTTPMessageSize()) + 1,
    });
    const res = try c.httpRequest(request);
    try testing.expectEqual("HTTP/1.1 413 \r\n" ++
        "Connection: Close\r\n" ++
        "Content-Length: 17\r\n\r\n" ++
        "Request too large", res);
}

test "Client: http invalid handshake" {
    try assertHTTPError(
        400,
        "Invalid request",
        "\r\n\r\n",
    );

    try assertHTTPError(
        404,
        "Not found",
        "GET /over/9000 HTTP/1.1\r\n\r\n",
    );

    // A known path with the wrong method is a 405 now (it used to 404).
    try assertHTTPError(
        405,
        "Method not allowed",
        "POST / HTTP/1.1\r\n\r\n",
    );

    try assertHTTPError(
        400,
        "Invalid HTTP protocol",
        "GET / HTTP/1.0\r\n\r\n",
    );

    try assertHTTPError(
        400,
        "Missing required header",
        "GET / HTTP/1.1\r\n\r\n",
    );

    try assertHTTPError(
        400,
        "Missing required header",
        "GET / HTTP/1.1\r\nConnection:  upgrade\r\n\r\n",
    );

    try assertHTTPError(
        400,
        "Missing required header",
        "GET / HTTP/1.1\r\nConnection: upgrade\r\nUpgrade: websocket\r\n\r\n",
    );

    try assertHTTPError(
        400,
        "Missing required header",
        "GET / HTTP/1.1\r\nConnection: upgrade\r\nUpgrade: websocket\r\nsec-websocket-version:13\r\n\r\n",
    );
}

test "Client: http handshake origin" {
    testing.expectLog(&.{ .serve, .serve, .serve, .serve });

    const with_origin =
        "GET / HTTP/1.1\r\n" ++
        "Connection: upgrade\r\n" ++
        "Upgrade: websocket\r\n" ++
        "sec-websocket-version:13\r\n" ++
        "sec-websocket-key: this is my key\r\n" ++
        "Origin: {s}\r\n\r\n";

    for ([_][]const u8{
        "https://evil.com",
        // Being served from loopback yourself doesn't make you trusted.
        "http://127.0.0.1:8080",
        "http://localhost:8080",
        // Sandboxed iframes and data: URLs.
        "null",
    }) |origin| {
        var c = try createTestClient();
        defer c.deinit();

        var buf: [256]u8 = undefined;
        const res = try c.httpRequest(try std.mem.print(&buf, with_origin, .{origin}));
        try testing.expectEqual("HTTP/1.1 403 \r\n" ++
            "Connection: Close\r\n" ++
            "Content-Length: 18\r\n\r\n" ++
            "Origin not allowed", res);
    }

    // A second one can't ride along unchecked: the request is malformed.
    try assertHTTPError(
        400,
        "Invalid request",
        "GET / HTTP/1.1\r\n" ++
            "Connection: upgrade\r\n" ++
            "Upgrade: websocket\r\n" ++
            "sec-websocket-version:13\r\n" ++
            "sec-websocket-key: this is my key\r\n" ++
            "Origin: https://evil.com\r\n" ++
            "Origin: https://evil.com\r\n\r\n",
    );
}

test "Client: http handshake host" {
    testing.expectLog(&.{ .serve, .serve, .serve, .serve });

    // Any name in Host means something resolved to us that shouldn't
    // have (rebinding); only an IP literal gets through.
    const with_host =
        "GET / HTTP/1.1\r\n" ++
        "Connection: upgrade\r\n" ++
        "Upgrade: websocket\r\n" ++
        "sec-websocket-version:13\r\n" ++
        "sec-websocket-key: this is my key\r\n" ++
        "Host: {s}\r\n\r\n";

    for ([_][]const u8{
        "rebind.evil.com:9583",
        // Only the exact `localhost:<port>` form is allowed.
        "localhost",
        "LOCALHOST:9583",
        "localhost.evil.com:9583",
    }) |host| {
        var buf: [256]u8 = undefined;
        try assertHTTPError(
            403,
            "Host not allowed",
            try std.mem.print(&buf, with_host, .{host}),
        );
    }

    // `localhost:<port>` is hardwired to loopback by browsers, no DNS
    // lookup involved, so it gets through like an IP literal.
    {
        var c = try createTestClient();
        defer c.deinit();
        var buf: [256]u8 = undefined;
        const res = try c.httpRequest(try std.mem.print(&buf, with_host, .{"localhost:9583"}));
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 101 Switching Protocols\r\n"));
    }
}

// --cdp-max-connections caps websockets only. Drivers (chromedp, for one) hit
// /json/version on a keepalive connection and then upgrade on a fresh one;
// with a single shared pool, X drivers needed 2X slots and the Xth upgrade
// was refused.
test "Client: idle http connections don't consume websocket slots" {
    const cap: usize = testing.test_app.config.maxConnections();
    const idle = try testing.allocator.alloc(TestClient, cap + 4);
    defer testing.allocator.free(idle);

    var opened: usize = 0;
    defer for (idle[0..opened]) |*c| c.deinit();
    for (idle) |*c| {
        c.* = try createTestClient();
        opened += 1;
        const res = try c.httpRequest("GET /json/version HTTP/1.1\r\n\r\n");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 200 OK\r\n"));
    }

    // more idle http connections than the websocket cap, and the upgrade
    // still goes through
    var ws = try createTestClient();
    defer ws.deinit();
    try ws.handshake("/");
}

test "server: bidi session lifecycle" {
    var c = try createTestClient();
    defer c.deinit();
    try c.handshake("/session");

    try c.bidiCommand("{\"id\":1,\"method\":\"session.status\"}");
    try assertBidiMessage(&c, .{ .type = "success", .id = 1, .result = .{ .ready = true, .message = "" } });

    // capture the sessionId from session.new by hand — it's random
    try c.bidiCommand("{\"id\":2,\"method\":\"session.new\",\"params\":{\"capabilities\":{}}}");
    {
        const msg = try c.readWebsocketMessage() orelse return error.NoMessage;
        defer if (msg.cleanup_fragment) c.reader.cleanup();

        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, msg.data, .{});
        defer parsed.deinit();

        const obj = parsed.value.object;
        try testing.expectEqual("success", obj.get("type").?.string);
        try testing.expectEqual(2, obj.get("id").?.integer);

        const result = obj.get("result").?.object;
        try testing.expectEqual(36, result.get("sessionId").?.string.len);

        const capabilities = result.get("capabilities").?.object;
        try testing.expectEqual("Lightpanda", capabilities.get("browserName").?.string);
        try testing.expectEqual(lp.build_config.version, capabilities.get("browserVersion").?.string);
        try testing.expectEqual(false, capabilities.get("acceptInsecureCerts").?.bool);
    }

    try c.bidiCommand("{\"id\":3,\"method\":\"session.status\"}");
    try assertBidiMessage(&c, .{ .type = "success", .id = 3, .result = .{ .ready = false, .message = "session already started" } });

    try c.bidiCommand("{\"id\":4,\"method\":\"session.new\"}");
    try assertBidiMessage(&c, .{ .type = "error", .id = 4, .@"error" = "session not created", .message = "session already exists" });

    try c.bidiCommand("{\"id\":5,\"method\":\"session.subscribe\",\"params\":{\"events\":[\"log.entryAdded\"]}}");
    {
        // the subscription id is random
        const msg = try c.readWebsocketMessage() orelse return error.NoMessage;
        defer if (msg.cleanup_fragment) c.reader.cleanup();

        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, msg.data, .{});
        defer parsed.deinit();
        try testing.expectEqual("success", parsed.value.object.get("type").?.string);
        try testing.expectEqual(36, parsed.value.object.get("result").?.object.get("subscription").?.string.len);
    }

    try c.bidiCommand("{\"id\":6,\"method\":\"session.unsubscribe\",\"params\":{\"events\":[\"log.entryAdded\"]}}");
    // an empty result must serialize as {}, not [] — struct {}{} on the
    // expected side asserts the object-ness
    try assertBidiMessage(&c, .{ .type = "success", .id = 6, .result = struct {}{} });

    try c.bidiCommand("{\"id\":7,\"method\":\"session.end\"}");
    try assertBidiMessage(&c, .{ .type = "success", .id = 7, .result = struct {}{} });

    // ending the session closes the connection
    {
        const msg = try c.readWebsocketMessage() orelse return error.NoMessage;
        defer if (msg.cleanup_fragment) c.reader.cleanup();
        try testing.expectEqual(.close, msg.type);
    }
}

test "server: bidi errors" {
    var c = try createTestClient();
    defer c.deinit();
    try c.handshake("/session");

    try c.bidiCommand("this is not json");
    try assertBidiMessage(&c, .{ .type = "error", .id = null, .@"error" = "invalid argument", .message = "invalid JSON message" });

    try c.bidiCommand("{\"method\":\"session.status\"}");
    try assertBidiMessage(&c, .{ .type = "error", .id = null, .@"error" = "invalid argument", .message = "missing command id" });

    try c.bidiCommand("{\"id\":1}");
    try assertBidiMessage(&c, .{ .type = "error", .id = 1, .@"error" = "invalid argument", .message = "missing command method" });

    try c.bidiCommand("{\"id\":2,\"method\":\"browsingContext.getTree\"}");
    try assertBidiMessage(&c, .{ .type = "error", .id = 2, .@"error" = "invalid session id", .message = "no active session" });

    // session-scoped commands before session.new
    try c.bidiCommand("{\"id\":3,\"method\":\"session.subscribe\"}");
    try assertBidiMessage(&c, .{ .type = "error", .id = 3, .@"error" = "invalid session id", .message = "no active session" });

    try c.bidiCommand("{\"id\":4,\"method\":\"session.end\"}");
    try assertBidiMessage(&c, .{ .type = "error", .id = 4, .@"error" = "invalid session id", .message = "no active session" });

    // an unknown command is reported as such even before session.new; only
    // known commands in known modules reach the session gate
    try c.bidiCommand("{\"id\":5,\"method\":\"session.over9000\"}");
    try assertBidiMessage(&c, .{ .type = "error", .id = 5, .@"error" = "unknown command", .message = "session.over9000" });

    try c.bidiCommand("{\"id\":6,\"method\":\"bluetooth.simulateAdapter\"}");
    try assertBidiMessage(&c, .{ .type = "error", .id = 6, .@"error" = "unknown command", .message = "bluetooth.simulateAdapter" });

    try c.bidiCommand("{\"id\":7,\"method\":\"nodothere\"}");
    try assertBidiMessage(&c, .{ .type = "error", .id = 7, .@"error" = "unknown command", .message = "nodothere" });
}

test "server: bidi browsingContext" {
    testing.silenceLog(&.{.not_implemented});

    var c = try createTestClient();
    defer c.deinit();
    try c.handshake("/session");

    try c.bidiCommand("{\"id\":1,\"method\":\"session.new\",\"params\":{\"capabilities\":{}}}");
    try discardBidiMessage(&c); // response shape covered by the lifecycle test

    var context_id: [36]u8 = undefined;
    try c.bidiCommand("{\"id\":2,\"method\":\"browsingContext.create\",\"params\":{\"type\":\"tab\"}}");
    {
        const msg = try c.readWebsocketMessage() orelse return error.NoMessage;
        defer if (msg.cleanup_fragment) c.reader.cleanup();

        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, msg.data, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try testing.expectEqual("success", obj.get("type").?.string);
        const context = obj.get("result").?.object.get("context").?.string;
        try testing.expectEqual(36, context.len);
        @memcpy(&context_id, context);
    }

    try c.bidiCommand("{\"id\":3,\"method\":\"browsingContext.getTree\"}");
    try assertBidiMessage(&c, .{ .type = "success", .id = 3, .result = .{ .contexts = .{.{
        .context = &context_id,
        .url = "about:blank",
        .userContext = "default",
        .originalOpener = null,
        .children = .{},
    }} } });

    try c.bidiCommand("{\"id\":4,\"method\":\"session.subscribe\",\"params\":{\"events\":[\"browsingContext.domContentLoaded\",\"browsingContext.load\"]}}");
    try discardBidiMessage(&c);

    const url = "http://127.0.0.1:9582/src/browser/tests/cdp/dom2.html";
    var buf: [256]u8 = undefined;
    try c.bidiCommand(try std.mem.print(
        &buf,
        "{{\"id\":5,\"method\":\"browsingContext.navigate\",\"params\":{{\"context\":\"{s}\",\"url\":\"" ++ url ++ "\",\"wait\":\"complete\"}}}}",
        .{&context_id},
    ));
    try assertBidiEvent(&c, "browsingContext.domContentLoaded", &context_id, url);
    try assertBidiEvent(&c, "browsingContext.load", &context_id, url);
    {
        const msg = try c.readWebsocketMessage() orelse return error.NoMessage;
        defer if (msg.cleanup_fragment) c.reader.cleanup();

        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, msg.data, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try testing.expectEqual("success", obj.get("type").?.string);
        try testing.expectEqual(5, obj.get("id").?.integer);
        const result = obj.get("result").?.object;
        try testing.expectEqual(url, result.get("url").?.string);
        try testing.expectEqual(36, result.get("navigation").?.string.len);
    }

    try c.bidiCommand("{\"id\":6,\"method\":\"browsingContext.navigate\",\"params\":{\"context\":\"00000000-0000-0000-0000-000000000000\",\"url\":\"about:blank\"}}");
    try assertBidiMessage(&c, .{ .type = "error", .id = 6, .@"error" = "no such frame", .message = "unknown context" });

    try c.bidiCommand("{\"id\":7,\"method\":\"browsingContext.create\",\"params\":{\"type\":\"tab\"}}");
    try assertBidiMessage(&c, .{ .type = "error", .id = 7, .@"error" = "unsupported operation" });

    try c.bidiCommand(try std.mem.print(
        &buf,
        "{{\"id\":8,\"method\":\"browsingContext.close\",\"params\":{{\"context\":\"{s}\"}}}}",
        .{&context_id},
    ));
    try assertBidiMessage(&c, .{ .type = "success", .id = 8, .result = struct {}{} });

    try c.bidiCommand("{\"id\":9,\"method\":\"browsingContext.getTree\"}");
    try assertBidiMessage(&c, .{ .type = "success", .id = 9, .result = .{ .contexts = .{} } });
}

test "server: HTTP session bootstrap" {
    // What Selenium does before it speaks BiDi: a POST /session
    // that hands back the websocket URL, then a DELETE on quit.
    const session_id = try createHTTPSession("{\"capabilities\":{\"firstMatch\":[{}],\"alwaysMatch\":{\"browserName\":\"firefox\",\"webSocketUrl\":true}}}", true);
    errdefer deleteHTTPSession(&session_id, true) catch {};

    var c = try createTestClient();
    defer c.deinit();
    {
        // The session already exists on the advertised URL: no session.new
        // needed (or possible), everything else works as usual.
        var path_buf: [64]u8 = undefined;
        try c.handshake(try std.mem.print(&path_buf, "/session/{s}", .{&session_id}));

        try c.bidiCommand("{\"id\":1,\"method\":\"session.status\"}");
        try assertBidiMessage(&c, .{ .type = "success", .id = 1, .result = .{ .ready = false, .message = "session already started" } });

        try c.bidiCommand("{\"id\":2,\"method\":\"session.new\",\"params\":{\"capabilities\":{}}}");
        try assertBidiMessage(&c, .{ .type = "error", .id = 2, .@"error" = "session not created", .message = "session already exists" });

        try c.bidiCommand("{\"id\":3,\"method\":\"browsingContext.getTree\"}");
        try assertBidiMessage(&c, .{ .type = "success", .id = 3, .result = .{ .contexts = .{} } });
    }

    // one websocket per session
    {
        var c2 = try createTestClient();
        defer c2.deinit();
        var path_buf: [64]u8 = undefined;
        const res = try c2.upgradeRequest(try std.mem.print(&path_buf, "/session/{s}", .{&session_id}));
        try testing.expectEqual("HTTP/1.1 409 \r\nConnection: Close\r\nContent-Length: 25\r\n\r\nSession already connected", res);
    }

    try deleteHTTPSession(&session_id, true);

    // ending the session closes the websocket
    {
        const msg = try c.readWebsocketMessage() orelse return error.NoMessage;
        defer if (msg.cleanup_fragment) c.reader.cleanup();
        try testing.expectEqual(.close, msg.type);
    }

    // and it's gone
    try deleteHTTPSession(&session_id, false);
    {
        var c2 = try createTestClient();
        defer c2.deinit();
        var path_buf: [64]u8 = undefined;
        const res = try c2.upgradeRequest(try std.mem.print(&path_buf, "/session/{s}", .{&session_id}));
        try testing.expectEqual("HTTP/1.1 404 \r\nConnection: Close\r\nContent-Length: 9\r\n\r\nNot found", res);
    }
}

test "server: HTTP session acceptInsecureCerts" {
    const cases = [_]struct { []const u8, bool }{
        .{ "{\"capabilities\":{\"alwaysMatch\":{\"acceptInsecureCerts\":true}}}", true },
        .{ "{\"capabilities\":{\"alwaysMatch\":{\"acceptInsecureCerts\":false}}}", false },
        .{ "{\"capabilities\":{\"firstMatch\":[{\"acceptInsecureCerts\":true},{}]}}", true },
        // only the first firstMatch is the one we match
        .{ "{\"capabilities\":{\"firstMatch\":[{},{\"acceptInsecureCerts\":true}]}}", false },
        // alwaysMatch wins
        .{ "{\"capabilities\":{\"alwaysMatch\":{\"acceptInsecureCerts\":false},\"firstMatch\":[{\"acceptInsecureCerts\":true}]}}", false },
    };
    for (cases) |case| {
        const session = try postHTTPSession(case[0]);
        defer deleteHTTPSession(&session.id, true) catch |err| @panic(@errorName(err));
        testing.expectEqual(case[1], session.capabilities.get("acceptInsecureCerts").?.bool) catch |err| {
            std.debug.print("body: {s}\n", .{case[0]});
            return err;
        };
    }
}

test "server: HTTP session outlives its websocket" {
    // Without webSocketUrl the session is driven over HTTP alone; asking for
    // it later still works, and closing the websocket doesn't end the session.
    const session_id = try createHTTPSession("{\"capabilities\":{\"alwaysMatch\":{\"browserName\":\"chrome\"}}}", false);
    defer deleteHTTPSession(&session_id, true) catch |err| @panic(@errorName(err));

    var path_buf: [64]u8 = undefined;
    const path = try std.mem.print(&path_buf, "/session/{s}", .{&session_id});

    {
        var c = try createTestClient();
        defer c.deinit();
        try c.handshake(path);

        try c.bidiCommand("{\"id\":1,\"method\":\"browsingContext.create\",\"params\":{\"type\":\"tab\"}}");
        try discardBidiMessage(&c);

        // a client-initiated close is answered and the session carries on
        try sys_net.writeAll(c.socket, &[_]u8{ 136, 128, 0, 0, 0, 0 });
        const msg = try c.readWebsocketMessage() orelse return error.NoMessage;
        defer if (msg.cleanup_fragment) c.reader.cleanup();
        try testing.expectEqual(.close, msg.type);
    }

    // The worker lets go of its link right after replying; the loop learns
    // of it a moment later, and asks for a retry (429, not the 409 of a
    // session someone else is actually connected to) until then.
    var c = try createTestClient();
    defer c.deinit();
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        const res = try c.upgradeRequest(path);
        if (std.mem.startsWith(u8, res, "HTTP/1.1 101 ")) {
            break;
        }
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 429 "));
        try testing.expect(attempts < 100);
        c.deinit();
        c = try createTestClient();
        lp.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }

    // same worker: the context created over the first websocket is there
    try c.bidiCommand("{\"id\":2,\"method\":\"browsingContext.getTree\"}");
    const res = try c.readWebsocketMessage() orelse return error.NoMessage;
    defer if (res.cleanup_fragment) c.reader.cleanup();
    try testing.expect(std.mem.find(u8, res.data, "\"url\":\"about:blank\"") != null);
}

test "server: HTTP session idle timeout" {
    const server = try testing.cdpServer();
    const original = server.session_timeout_ms;
    defer server.session_timeout_ms = original;
    server.session_timeout_ms = 50;

    const session_id = try createHTTPSession("{\"capabilities\":{}}", false);

    // reaped: the DELETE has nothing to find
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        var c = try createTestClient();
        defer c.deinit();
        var request_buf: [128]u8 = undefined;
        const res = try c.httpRequest(try std.mem.print(&request_buf, "DELETE /session/{s} HTTP/1.1\r\nContent-Length: 0\r\n\r\n", .{&session_id}));
        if (std.mem.startsWith(u8, res, "HTTP/1.1 404 ")) {
            break;
        }
        // DELETE on a live session ends it, which is what the reaper was
        // about to do: only a still-running session can answer 200 here
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 200 "));
        try testing.expect(attempts == 0);
        lp.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
}

test "server: HTTP session idle timeout disabled" {
    const server = try testing.cdpServer();
    const original = server.session_timeout_ms;
    defer server.session_timeout_ms = original;
    // what --http-session-timeout 0 gives us
    server.session_timeout_ms = null;

    const session_id = try createHTTPSession("{\"capabilities\":{}}", false);
    errdefer deleteHTTPSession(&session_id, true) catch {};

    // never idle-listed, so nothing reaps it: it's still there to DELETE
    lp.io.sleep(.fromMilliseconds(50), .awake) catch {};
    try deleteHTTPSession(&session_id, true);
}

test "server: HTTP session ended before its worker attached" {
    // The mailbox is alive from spawn: a DELETE that lands while the worker
    // is still starting up is a plain push, drained on its first tick.
    // A deleted session's worker exits after the 200, so an earlier test's
    // can still be winding down: a snapshot of the gauge would count it.
    try waitForNoWorkers(.bidi);

    const session_id = try createHTTPSession("{\"capabilities\":{}}", false);
    try deleteHTTPSession(&session_id, true);

    // the worker exited and gave its slot back
    try waitForNoWorkers(.bidi);
}

/// worker_pool.live is the loop's; the gauge is the cross-thread view of it.
fn waitForNoWorkers(protocol: Driver.Protocol) !void {
    const gauge = &lp.metrics.serve_active_connections;
    var attempts: usize = 0;
    while (gauge.get(protocol) != 0) : (attempts += 1) {
        try testing.expect(attempts < 200);
        lp.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
}

test "server: HTTP session bootstrap errors" {
    {
        var c = try createTestClient();
        defer c.deinit();
        const res = try c.httpRequest("POST /session HTTP/1.1\r\nContent-Length: 8\r\n\r\nnot json");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 400 Bad Request\r\n"));
        try testing.expect(std.mem.endsWith(u8, res, "{\"value\":{\"error\":\"invalid argument\",\"message\":\"invalid JSON body\",\"stacktrace\":\"\"}}"));
    }

    try assertHTTPError(404, "Not found", "POST /session/abc HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
    // the path exists (POST), the method doesn't
    try assertHTTPError(405, "Method not allowed", "DELETE /session HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
    // a websocket upgrade on /session/<id> needs a real session id
    try assertHTTPError(404, "Not found", "GET /session/abc HTTP/1.1\r\n\r\n");
    try assertHTTPError(404, "Not found", "GET /session/00000000-0000-4000-8000-000000000000 HTTP/1.1\r\n" ++
        "Connection: upgrade\r\nUpgrade: websocket\r\nsec-websocket-version:13\r\nsec-websocket-key: k\r\n\r\n");
    try deleteHTTPSession("00000000-0000-4000-8000-000000000000", false);
}

test "server: HTTP navigate" {
    const session_id = try createHTTPSession("{\"capabilities\":{}}", false);
    defer deleteHTTPSession(&session_id, true) catch |err| @panic(@errorName(err));

    // One keepalive connection throughout: an answered command's connection
    // is back on the loop, ready for the next.
    var c = try createTestClient();
    defer c.deinit();
    {
        const res = try sessionCommand(&c, "POST", &session_id, "/url", "not json");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 400 Bad Request\r\n"));
        try testing.expect(std.mem.endsWith(u8, res, "{\"value\":{\"error\":\"invalid argument\",\"message\":\"invalid body\",\"stacktrace\":\"\"}}"));
    }

    const url = "http://127.0.0.1:9582/src/browser/tests/cdp/dom2.html";
    {
        const res = try sessionCommand(&c, "POST", &session_id, "/url", "{\"url\":\"" ++ url ++ "\"}");
        try testing.expectEqual("HTTP/1.1 200 OK\r\n" ++
            "Content-Length: 14\r\n" ++
            "Content-Type: application/json; charset=UTF-8\r\n\r\n" ++
            "{\"value\":null}", res);
    }

    // it's the browsing context a websocket on the session sees
    var ws = try createTestClient();
    defer ws.deinit();
    var path_buf: [64]u8 = undefined;
    try ws.handshake(try std.mem.print(&path_buf, "/session/{s}", .{&session_id}));
    try ws.bidiCommand("{\"id\":1,\"method\":\"browsingContext.getTree\"}");
    const msg = try ws.readWebsocketMessage() orelse return error.NoMessage;
    defer if (msg.cleanup_fragment) ws.reader.cleanup();
    try testing.expect(std.mem.find(u8, msg.data, "\"url\":\"" ++ url ++ "\"") != null);
}

test "server: HTTP page commands" {
    const session_id = try createHTTPSession("{\"capabilities\":{}}", false);
    defer deleteHTTPSession(&session_id, true) catch |err| @panic(@errorName(err));

    var c = try createTestClient();
    defer c.deinit();

    // the browsing context is opened by the first command that needs it
    try testing.expectEqual("{\"value\":\"about:blank\"}", responseBody(try sessionCommand(&c, "GET", &session_id, "/url", "")));

    const handle = blk: {
        const body = responseBody(try sessionCommand(&c, "GET", &session_id, "/window", ""));
        try testing.expect(std.mem.startsWith(u8, body, "{\"value\":\""));
        break :blk try testing.arena_allocator.dupe(u8, body[10..46]);
    };
    {
        const body = responseBody(try sessionCommand(&c, "GET", &session_id, "/window/handles", ""));
        try testing.expectEqual(try testing.arena_allocator.print("{{\"value\":[\"{s}\"]}}", .{handle}), body);
    }

    // The W3C switch-to-window command accepts only the existing handle.
    const select_current = try testing.arena_allocator.print("{{\"handle\":\"{s}\"}}", .{handle});
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/window", select_current)));
    // A wrong handle must not create or switch to a new context.
    const bad = try sessionCommand(&c, "POST", &session_id, "/window", "{\"handle\":\"not-a-window\"}");
    try testing.expect(std.mem.startsWith(u8, bad, "HTTP/1.1 404 Not Found\r\n"));
    try testing.expect(std.mem.find(u8, responseBody(bad), "\"no such window\"") != null);
    try testing.expectEqual(try testing.arena_allocator.print("{{\"value\":\"{s}\"}}", .{handle}), responseBody(try sessionCommand(&c, "GET", &session_id, "/window", "")));

    const url = "http://127.0.0.1:9582/src/browser/tests/bidi/input.html";
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/url", "{\"url\":\"" ++ url ++ "\"}")));
    try testing.expectEqual("{\"value\":\"" ++ url ++ "\"}", responseBody(try sessionCommand(&c, "GET", &session_id, "/url", "")));
    try testing.expectEqual("{\"value\":\"bidi input\"}", responseBody(try sessionCommand(&c, "GET", &session_id, "/title", "")));
    {
        const body = responseBody(try sessionCommand(&c, "GET", &session_id, "/source", ""));
        try testing.expect(std.mem.startsWith(u8, body, "{\"value\":\"<!DOCTYPE html>\\n<html><head><title>bidi input</title>"));
    }
    {
        const res = try c.httpRequestAlloc(try testing.arena_allocator.print("GET /session/{s}/screenshot HTTP/1.1\r\n\r\n", .{&session_id}));
        defer testing.allocator.free(res);
        // base64 of the PNG signature
        try testing.expect(std.mem.startsWith(u8, responseBody(res), "{\"value\":\"iVBORw0KGgo"));
    }

    // a click on the button, then a held key. The element origin is
    // resolved after the pause parks the actions.
    {
        const actions = "{\"actions\":[" ++
            "{\"type\":\"pointer\",\"id\":\"mouse\",\"parameters\":{\"pointerType\":\"mouse\"},\"actions\":[" ++
            "{\"type\":\"pause\",\"duration\":20}," ++
            "{\"type\":\"pointerMove\",\"x\":0,\"y\":0,\"origin\":{\"" ++ http_command.element_key ++ "\":\"1\"}}," ++
            "{\"type\":\"pointerDown\",\"button\":0},{\"type\":\"pointerUp\",\"button\":0}]}," ++
            "{\"type\":\"key\",\"id\":\"kb\",\"actions\":[{\"type\":\"pause\"},{\"type\":\"pause\"},{\"type\":\"pause\"},{\"type\":\"keyDown\",\"value\":\"a\"}]}]}";

        // an element reference is a sharedId, so take #btn's over BiDi
        var ws = try createTestClient();
        defer ws.deinit();
        var path_buf: [64]u8 = undefined;
        try ws.handshake(try std.mem.print(&path_buf, "/session/{s}", .{&session_id}));
        try ws.bidiCommand(try testing.arena_allocator.print(
            \\{{"id":1,"method":"browsingContext.locateNodes","params":{{"context":"{s}","locator":{{"type":"css","value":"#btn"}}}}}}
        , .{handle}));
        try expectWebsocketContains(&ws, "\"sharedId\":\"1\"");

        try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/actions", actions)));
        try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "DELETE", &session_id, "/actions", "")));

        try ws.bidiCommand(try testing.arena_allocator.print(
            \\{{"id":2,"method":"script.evaluate","params":{{"expression":"window.events.join(' ')","awaitPromise":false,"target":{{"context":"{s}"}}}}}}
        , .{handle}));
        try expectWebsocketContains(&ws, "\"value\":\"mousemove@btn mousedown@btn mouseup@btn click@btn keydown:a@btn keyup:a@btn\"");
    }
    {
        const res = try sessionCommand(&c, "POST", &session_id, "/actions", "{\"actions\":[{\"type\":\"key\",\"id\":\"kb\",\"actions\":[{\"type\":\"keyDown\"}]}]}");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 400 Bad Request\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"invalid argument\"") != null);
    }

    // the reload lands on the same document
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/refresh", "{}")));
    try testing.expectEqual("{\"value\":\"" ++ url ++ "\"}", responseBody(try sessionCommand(&c, "GET", &session_id, "/url", "")));
}

test "server: HTTP history commands" {
    const session_id = try createHTTPSession("{\"capabilities\":{}}", false);
    defer deleteHTTPSession(&session_id, true) catch |err| @panic(@errorName(err));

    var c = try createTestClient();
    defer c.deinit();

    // nothing to go back to yet
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/back", "{}")));
    try testing.expectEqual("{\"value\":\"about:blank\"}", responseBody(try sessionCommand(&c, "GET", &session_id, "/url", "")));

    const first = "http://127.0.0.1:9582/src/browser/tests/webdriver/elements.html";
    const second = "http://127.0.0.1:9582/src/browser/tests/webdriver/input.html";
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/url", "{\"url\":\"" ++ first ++ "\"}")));
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/url", "{\"url\":\"" ++ second ++ "\"}")));

    // cross-document: answered once the other document is loaded
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/back", "{}")));
    try testing.expectEqual("{\"value\":\"" ++ first ++ "\"}", responseBody(try sessionCommand(&c, "GET", &session_id, "/url", "")));
    try testing.expectEqual("{\"value\":\"complete\"}", responseBody(try sessionCommand(&c, "POST", &session_id, "/execute/sync", "{\"script\":\"return document.readyState\",\"args\":[]}")));

    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/forward", "{}")));
    try testing.expectEqual("{\"value\":\"" ++ second ++ "\"}", responseBody(try sessionCommand(&c, "GET", &session_id, "/url", "")));

    // nothing to go forward to
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/forward", "{}")));
    try testing.expectEqual("{\"value\":\"" ++ second ++ "\"}", responseBody(try sessionCommand(&c, "GET", &session_id, "/url", "")));

    // same-document: no load to wait for, the document stays
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/execute/sync",
        \\{"script":"window.pops = []; window.onpopstate = function(e) { pops.push(location.hash) }; history.pushState(null, '', '#pushed')","args":[]}
    )));
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/back", "{}")));
    try testing.expectEqual("{\"value\":\"" ++ second ++ "\"}", responseBody(try sessionCommand(&c, "GET", &session_id, "/url", "")));
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/forward", "{}")));
    try testing.expectEqual("{\"value\":\"" ++ second ++ "#pushed\"}", responseBody(try sessionCommand(&c, "GET", &session_id, "/url", "")));
    try testing.expectEqual("{\"value\":\",#pushed\"}", responseBody(try sessionCommand(&c, "POST", &session_id, "/execute/sync", "{\"script\":\"return pops.join()\",\"args\":[]}")));
}

test "server: HTTP element displayed, role and label" {
    const session_id = try createHTTPSession("{\"capabilities\":{}}", false);
    defer deleteHTTPSession(&session_id, true) catch |err| @panic(@errorName(err));

    var c = try createTestClient();
    defer c.deinit();

    const url = "http://127.0.0.1:9582/src/browser/tests/webdriver/displayed.html";
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/url", "{\"url\":\"" ++ url ++ "\"}")));

    const cases = [_]struct { []const u8, []const u8 }{
        .{ "#plain", "true" },
        .{ "#gone_child", "false" },
        .{ "#faded_child", "false" },
        .{ "#hidden", "false" },
        .{ "#hidden_child", "false" },
        .{ "#shown_again", "true" },
        .{ "#secret", "false" },
        // an option or optgroup is displayed when its <select> is
        .{ "#group", "true" },
        .{ "#opt", "true" },
        .{ "#gone_group", "false" },
        .{ "#gone_opt", "false" },
    };
    for (cases) |case| {
        const id = try findElement(&c, &session_id, "css selector", case[0]);
        const expected = try testing.arena_allocator.print("{{\"value\":{s}}}", .{case[1]});
        testing.expectEqual(expected, try elementCommand(&c, &session_id, id, "/displayed")) catch |err| {
            std.debug.print("displayed: {s}\n", .{case[0]});
            return err;
        };
    }

    const named = try findElement(&c, &session_id, "css selector", "#named");
    try testing.expectEqual("{\"value\":\"textbox\"}", try elementCommand(&c, &session_id, named, "/computedrole"));
    try testing.expectEqual("{\"value\":\"Your name\"}", try elementCommand(&c, &session_id, named, "/computedlabel"));

    const save = try findElement(&c, &session_id, "css selector", "#save");
    try testing.expectEqual("{\"value\":\"button\"}", try elementCommand(&c, &session_id, save, "/computedrole"));
    try testing.expectEqual("{\"value\":\"Save draft\"}", try elementCommand(&c, &session_id, save, "/computedlabel"));

    const menu = try findElement(&c, &session_id, "css selector", "#menu");
    try testing.expectEqual("{\"value\":\"navigation\"}", try elementCommand(&c, &session_id, menu, "/computedrole"));
    try testing.expectEqual("{\"value\":\"\"}", try elementCommand(&c, &session_id, menu, "/computedlabel"));

    // an explicit role is a fallback list: the first token wins
    const landmark = try findElement(&c, &session_id, "css selector", "#landmark");
    try testing.expectEqual("{\"value\":\"region\"}", try elementCommand(&c, &session_id, landmark, "/computedrole"));
}

test "server: HTTP shadow roots" {
    const session_id = try createHTTPSession("{\"capabilities\":{}}", false);
    defer deleteHTTPSession(&session_id, true) catch |err| @panic(@errorName(err));

    var c = try createTestClient();
    defer c.deinit();

    const url = "http://127.0.0.1:9582/src/browser/tests/webdriver/shadow.html";
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/url", "{\"url\":\"" ++ url ++ "\"}")));

    const open_host = try findElement(&c, &session_id, "css selector", "#open_host");
    const open_root = try shadowRootReference(elementCommand(&c, &session_id, open_host, "/shadow"));

    // a document search doesn't reach into a shadow tree
    {
        const res = try findElements(&c, &session_id, "css selector", "#in_open");
        try testing.expectEqual(0, (try elementReferences(responseBody(res))).len);
    }

    {
        const res = try shadowFind(&c, &session_id, open_root, "/element", "css selector", ".inner");
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, testing.arena_allocator, res, .{});
        const inner = parsed.object.get("value").?.object.get(http_command.element_key).?.string;
        try testing.expectEqual("{\"value\":\"open text\"}", try elementCommand(&c, &session_id, inner, "/text"));
    }
    {
        const res = try shadowFind(&c, &session_id, open_root, "/elements", "css selector", ".inner");
        try testing.expectEqual(2, (try elementReferences(res)).len);
    }
    {
        const res = try shadowFind(&c, &session_id, open_root, "/elements", "tag name", "span");
        try testing.expectEqual(1, (try elementReferences(res)).len);
    }
    {
        const res = try shadowFind(&c, &session_id, open_root, "/elements", "link text", "shadow link");
        try testing.expectEqual(1, (try elementReferences(res)).len);
    }

    // closed roots too: the spec reads the element's shadow root, not what
    // script's shadowRoot exposes
    {
        const closed_host = try findElement(&c, &session_id, "css selector", "#closed_host");
        const closed_root = try shadowRootReference(elementCommand(&c, &session_id, closed_host, "/shadow"));
        const res = try shadowFind(&c, &session_id, closed_root, "/elements", "css selector", ".inner");
        try testing.expectEqual(1, (try elementReferences(res)).len);
    }

    {
        const plain = try findElement(&c, &session_id, "css selector", "#plain");
        const path = try testing.arena_allocator.print("/element/{s}/shadow", .{plain});
        const res = try sessionCommand(&c, "GET", &session_id, path, "");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 404 Not Found\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"no such shadow root\"") != null);

        // an element reference isn't a shadow root reference
        const find = try sessionCommand(&c, "POST", &session_id, try testing.arena_allocator.print("/shadow/{s}/element", .{plain}), "{\"using\":\"css selector\",\"value\":\"span\"}");
        try testing.expect(std.mem.find(u8, find, "\"error\":\"no such shadow root\"") != null);

        // nor the other way around
        const text = try sessionCommand(&c, "GET", &session_id, try testing.arena_allocator.print("/element/{s}/text", .{open_root}), "");
        try testing.expect(std.mem.find(u8, text, "\"error\":\"no such element\"") != null);
    }

    // through execute, both ways
    {
        const body = try testing.arena_allocator.print(
            \\{{"script":"return arguments[0].querySelector('a').textContent","args":[{{"{s}":"{s}"}}]}}
        , .{ http_command.shadow_key, open_root });
        try testing.expectEqual("{\"value\":\"shadow link\"}", responseBody(try sessionCommand(&c, "POST", &session_id, "/execute/sync", body)));

        const res = responseBody(try sessionCommand(&c, "POST", &session_id, "/execute/sync", "{\"script\":\"return document.getElementById('open_host').shadowRoot\",\"args\":[]}"));
        try testing.expectEqual(open_root, try shadowRootReference(res));
    }

    // send keys focuses an input inside a shadow tree, then types into it;
    // the second call finds it already focused
    {
        const res = try shadowFind(&c, &session_id, open_root, "/element", "css selector", "#shadow_input");
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, testing.arena_allocator, res, .{});
        const input = parsed.object.get("value").?.object.get(http_command.element_key).?.string;
        try testing.expectEqual("{\"value\":null}", responseBody(try elementPost(&c, &session_id, input, "/value", "{\"text\":\"ab\"}")));
        try testing.expectEqual("{\"value\":null}", responseBody(try elementPost(&c, &session_id, input, "/value", "{\"text\":\"c\"}")));
        try testing.expectEqual("{\"value\":\"abc\"}", try elementCommand(&c, &session_id, input, "/property/value"));
    }

    // the host leaving the document detaches its root
    {
        _ = try sessionCommand(&c, "POST", &session_id, "/execute/sync", "{\"script\":\"document.getElementById('open_host').remove()\",\"args\":[]}");
        const res = try sessionCommand(&c, "POST", &session_id, try testing.arena_allocator.print("/shadow/{s}/element", .{open_root}), "{\"using\":\"css selector\",\"value\":\"span\"}");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 404 Not Found\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"detached shadow root\"") != null);
    }
}

test "server: HTTP element commands" {
    const session_id = try createHTTPSession("{\"capabilities\":{}}", false);
    defer deleteHTTPSession(&session_id, true) catch |err| @panic(@errorName(err));

    var c = try createTestClient();
    defer c.deinit();

    const url = "http://127.0.0.1:9582/src/browser/tests/webdriver/elements.html";
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/url", "{\"url\":\"" ++ url ++ "\"}")));

    // a reference nothing ever handed out
    {
        const res = try sessionCommand(&c, "GET", &session_id, "/element/99/text", "");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 404 Not Found\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"no such element\"") != null);
    }

    {
        const res = try findElements(&c, &session_id, "css selector", "[");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 400 Bad Request\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"invalid selector\"") != null);
    }

    const msg = try findElement(&c, &session_id, "css selector", "#msg");
    try testing.expectEqual("{\"value\":\"hello\"}", try elementCommand(&c, &session_id, msg, "/text"));
    try testing.expectEqual("{\"value\":\"p\"}", try elementCommand(&c, &session_id, msg, "/name"));
    try testing.expectEqual("{\"value\":\"msg\"}", try elementCommand(&c, &session_id, msg, "/property/id"));
    try testing.expectEqual("{\"value\":\"P\"}", try elementCommand(&c, &session_id, msg, "/property/tagName"));
    try testing.expectEqual("{\"value\":\"rgb(1, 2, 3)\"}", try elementCommand(&c, &session_id, msg, "/css/color"));
    try testing.expectEqual("{\"value\":null}", try elementCommand(&c, &session_id, msg, "/attribute/nope"));

    // The textarea's default text remains in the element tree after editing.
    {
        const row = try findElement(&c, &session_id, "css selector", "#memo-row");
        const memo = try findElement(&c, &session_id, "css selector", "#memo");
        try testing.expectEqual("{\"value\":\"Memo Lottery Won\"}", try elementCommand(&c, &session_id, row, "/text"));
        try testing.expectEqual("{\"value\":\"Lottery Won\"}", try elementCommand(&c, &session_id, memo, "/text"));
        try testing.expectEqual("{\"value\":\"Lottery Won Twice\"}", try elementCommand(&c, &session_id, memo, "/property/value"));
        try testing.expectEqual("{\"value\":\"\"}", try elementCommand(&c, &session_id, memo, "/property/innerText"));
    }

    // the same node keeps its reference
    try testing.expectEqual(msg, try findElement(&c, &session_id, "css selector", "#msg"));

    const box = try findElement(&c, &session_id, "css selector", "#box");
    try testing.expectEqual("{\"value\":\"1\"}", try elementCommand(&c, &session_id, box, "/attribute/data-x"));
    {
        const body = try elementCommand(&c, &session_id, box, "/rect");
        try testing.expect(std.mem.startsWith(u8, body, "{\"value\":{\"x\":"));
        try testing.expect(std.mem.find(u8, body, "\"width\":40") != null);
        try testing.expect(std.mem.find(u8, body, "\"height\":20") != null);
    }

    // a boolean attribute is "true", never its value
    const check = try findElement(&c, &session_id, "css selector", "#check");
    try testing.expectEqual("{\"value\":\"true\"}", try elementCommand(&c, &session_id, check, "/attribute/checked"));
    try testing.expectEqual("{\"value\":true}", try elementCommand(&c, &session_id, check, "/selected"));
    try testing.expectEqual("{\"value\":true}", try elementCommand(&c, &session_id, check, "/enabled"));
    try testing.expectEqual("{\"value\":false}", try elementCommand(&c, &session_id, msg, "/selected"));

    const off = try findElement(&c, &session_id, "css selector", "#off");
    try testing.expectEqual("{\"value\":false}", try elementCommand(&c, &session_id, off, "/enabled"));

    {
        const selected = try findElement(&c, &session_id, "css selector", "#opt_a");
        try testing.expectEqual("{\"value\":true}", try elementCommand(&c, &session_id, selected, "/selected"));
        const other = try findElement(&c, &session_id, "css selector", "#opt_b");
        try testing.expectEqual("{\"value\":false}", try elementCommand(&c, &session_id, other, "/selected"));
    }

    // the strategies no selector engine covers
    {
        const link = try findElement(&c, &session_id, "link text", "first link");
        try testing.expectEqual("{\"value\":\"first link\"}", try elementCommand(&c, &session_id, link, "/text"));

        const partial = try findElement(&c, &session_id, "partial link text", "second");
        try testing.expectEqual("{\"value\":\"second link\"}", try elementCommand(&c, &session_id, partial, "/text"));

        // tag names match whatever case they're asked in
        const res = try findElements(&c, &session_id, "tag name", "A");
        try testing.expectEqual(2, (try elementReferences(responseBody(res))).len);

        // a tag the Tag enum doesn't know takes the string-compare path
        const custom = try findElement(&c, &session_id, "tag name", "my-widget");
        try testing.expectEqual("{\"value\":\"custom\"}", try elementCommand(&c, &session_id, custom, "/text"));
    }
    {
        const first = try findElement(&c, &session_id, "xpath", "//p[@class='item']");
        try testing.expectEqual("{\"value\":\"hello\"}", try elementCommand(&c, &session_id, first, "/text"));
    }

    // scoped to an element: the two <p> inside #box, not the rest of the page
    {
        const path = try testing.arena_allocator.print("/element/{s}/elements", .{box});
        const res = responseBody(try sessionCommand(&c, "POST", &session_id, path, "{\"using\":\"css selector\",\"value\":\".item\"}"));
        const references = try elementReferences(res);
        try testing.expectEqual(2, references.len);
        try testing.expectEqual(msg, references[0]);
    }
    {
        const path = try testing.arena_allocator.print("/element/{s}/element", .{box});
        const res = responseBody(try sessionCommand(&c, "POST", &session_id, path, "{\"using\":\"tag name\",\"value\":\"p\"}"));
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, testing.arena_allocator, res, .{});
        try testing.expectEqual(msg, parsed.object.get("value").?.object.get(http_command.element_key).?.string);
    }

    // nothing is focused, so the active element is the body
    {
        const body = responseBody(try sessionCommand(&c, "GET", &session_id, "/element/active", ""));
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, testing.arena_allocator, body, .{});
        const active = parsed.object.get("value").?.object.get(http_command.element_key).?.string;
        try testing.expectEqual("{\"value\":\"body\"}", try elementCommand(&c, &session_id, active, "/name"));
    }

    // a reference to a node that's been taken out of the document
    {
        const handle = blk: {
            const body = responseBody(try sessionCommand(&c, "GET", &session_id, "/window", ""));
            break :blk try testing.arena_allocator.dupe(u8, body[10..46]);
        };

        var ws = try createTestClient();
        defer ws.deinit();
        var path_buf: [64]u8 = undefined;
        try ws.handshake(try std.mem.print(&path_buf, "/session/{s}", .{&session_id}));
        try ws.bidiCommand(try testing.arena_allocator.print(
            \\{{"id":1,"method":"script.evaluate","params":{{"expression":"document.getElementById('msg').remove()","awaitPromise":false,"target":{{"context":"{s}"}}}}}}
        , .{handle}));
        try expectWebsocketContains(&ws, "\"type\":\"success\"");

        const path = try testing.arena_allocator.print("/element/{s}/text", .{msg});
        const res = try sessionCommand(&c, "GET", &session_id, path, "");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 404 Not Found\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"stale element reference\"") != null);
    }
}

test "server: HTTP element input" {
    const session_id = try createHTTPSession("{\"capabilities\":{}}", false);
    defer deleteHTTPSession(&session_id, true) catch |err| @panic(@errorName(err));

    var c = try createTestClient();
    defer c.deinit();

    const url = "http://127.0.0.1:9582/src/browser/tests/webdriver/input.html";
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/url", "{\"url\":\"" ++ url ++ "\"}")));

    const take_events = "var e = window.events.join(' '); window.events = []; return e;";

    const btn = try findElement(&c, &session_id, "css selector", "#btn");
    try testing.expectEqual("{\"value\":null}", responseBody(try elementPost(&c, &session_id, btn, "/click", "{}")));
    try testing.expectEqual("{\"value\":\"focus@btn click@btn\"}", try executeSync(&c, &session_id, take_events, "[]"));
    // The pointer arrives before the press: no button is held yet.
    try testing.expectEqual("{\"value\":\"pointerover:-1:0@btn mouseover:0:0@btn\"}", try executeSync(&c, &session_id, "return window.over.join(' ');", "[]"));

    {
        const gone = try findElement(&c, &session_id, "css selector", "#gone");
        const res = try elementPost(&c, &session_id, gone, "/click", "{}");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 400 Bad Request\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"element not interactable\"") != null);
    }

    // clear: focus, the edit's input and change, blur
    const name = try findElement(&c, &session_id, "css selector", "#name");
    try testing.expectEqual("{\"value\":null}", responseBody(try elementPost(&c, &session_id, name, "/clear", "{}")));
    try testing.expectEqual("{\"value\":\"\"}", try elementCommand(&c, &session_id, name, "/property/value"));
    try testing.expectEqual("{\"value\":\"blur@btn focus@name input@name change@name blur@name\"}", try executeSync(&c, &session_id, take_events, "[]"));

    // already empty: nothing happens at all
    try testing.expectEqual("{\"value\":null}", responseBody(try elementPost(&c, &session_id, name, "/clear", "{}")));
    try testing.expectEqual("{\"value\":\"\"}", try executeSync(&c, &session_id, take_events, "[]"));

    for ([_][]const u8{ "#ro", "#check" }) |selector| {
        const element = try findElement(&c, &session_id, "css selector", selector);
        const res = try elementPost(&c, &session_id, element, "/clear", "{}");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 400 Bad Request\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"invalid element state\"") != null);
    }

    // a modifier stays down until it's typed again
    try testing.expectEqual("{\"value\":null}", responseBody(try elementPost(&c, &session_id, name, "/value", "{\"text\":\"\\uE008a\\uE008b\"}")));
    try testing.expectEqual("{\"value\":\"Ab\"}", try elementCommand(&c, &session_id, name, "/property/value"));
    try testing.expectEqual(
        "{\"value\":\"focus@name keydown:S-Shift@name keydown:S-A@name input@name keydown:b@name input@name\"}",
        try executeSync(&c, &session_id, take_events, "[]"),
    );

    // focusing puts the caret at the end
    {
        const area = try findElement(&c, &session_id, "css selector", "#area");
        try testing.expectEqual("{\"value\":null}", responseBody(try elementPost(&c, &session_id, area, "/value", "{\"text\":\"!\"}")));
        try testing.expectEqual("{\"value\":\"text!\"}", try elementCommand(&c, &session_id, area, "/property/value"));
    }

    {
        const plain = try findElement(&c, &session_id, "css selector", "#plain");
        const res = try elementPost(&c, &session_id, plain, "/value", "{\"text\":\"x\"}");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 400 Bad Request\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"element not interactable\"") != null);
    }

    // an option is clicked by selecting it
    {
        _ = try executeSync(&c, &session_id, take_events, "[]");
        const opt_b = try findElement(&c, &session_id, "css selector", "#opt_b");
        try testing.expectEqual("{\"value\":null}", responseBody(try elementPost(&c, &session_id, opt_b, "/click", "{}")));
        try testing.expectEqual("{\"value\":true}", try elementCommand(&c, &session_id, opt_b, "/selected"));
        const opt_a = try findElement(&c, &session_id, "css selector", "#opt_a");
        try testing.expectEqual("{\"value\":false}", try elementCommand(&c, &session_id, opt_a, "/selected"));
        try testing.expectEqual("{\"value\":\"change@area blur@area focus@pick click@opt_b input@pick change@pick\"}", try executeSync(&c, &session_id, take_events, "[]"));
    }

    // a click that navigates is answered once the new page has loaded
    {
        const next = try findElement(&c, &session_id, "css selector", "#next");
        try testing.expectEqual("{\"value\":null}", responseBody(try elementPost(&c, &session_id, next, "/click", "{}")));
        try testing.expectEqual("{\"value\":\"webdriver elements\"}", responseBody(try sessionCommand(&c, "GET", &session_id, "/title", "")));
    }

    // and so is Enter in a form
    {
        try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/url", "{\"url\":\"" ++ url ++ "\"}")));
        const q = try findElement(&c, &session_id, "css selector", "#q");
        try testing.expectEqual("{\"value\":null}", responseBody(try elementPost(&c, &session_id, q, "/value", "{\"text\":\"hi\\n\"}")));
        try testing.expectEqual(
            "{\"value\":\"http://127.0.0.1:9582/src/browser/tests/webdriver/elements.html?q=hi\"}",
            responseBody(try sessionCommand(&c, "GET", &session_id, "/url", "")),
        );
    }
}

fn elementPost(c: *TestClient, session_id: *const [36]u8, id: []const u8, suffix: []const u8, body: []const u8) ![]const u8 {
    const path = try testing.arena_allocator.print("/element/{s}{s}", .{ id, suffix });
    return sessionCommand(c, "POST", session_id, path, body);
}

test "server: HTTP execute script" {
    const session_id = try createHTTPSession("{\"capabilities\":{}}", false);
    defer deleteHTTPSession(&session_id, true) catch |err| @panic(@errorName(err));

    var c = try createTestClient();
    defer c.deinit();

    const url = "http://127.0.0.1:9582/src/browser/tests/webdriver/elements.html";
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/url", "{\"url\":\"" ++ url ++ "\"}")));

    try testing.expectEqual(
        "{\"value\":{\"script\":30000,\"pageLoad\":300000,\"implicit\":0}}",
        responseBody(try sessionCommand(&c, "GET", &session_id, "/timeouts", "")),
    );

    // the script is a function body, so `arguments` is bound and `return` works
    try testing.expectEqual("{\"value\":5}", try executeSync(&c, &session_id, "return arguments[0] + arguments[1];", "[2,3]"));
    try testing.expectEqual("{\"value\":\"hi\"}", try executeSync(&c, &session_id, "return 'hi';", "[]"));
    try testing.expectEqual("{\"value\":true}", try executeSync(&c, &session_id, "return 1 < 2;", "[]"));

    // a whole number isn't 2e0, and what JSON can't hold is null
    try testing.expectEqual("{\"value\":2}", try executeSync(&c, &session_id, "return 2.0;", "[]"));
    try testing.expectEqual("{\"value\":1.5}", try executeSync(&c, &session_id, "return 1.5;", "[]"));
    try testing.expectEqual("{\"value\":null}", try executeSync(&c, &session_id, "return 0/0;", "[]"));

    // undefined, and a body that doesn't return at all
    try testing.expectEqual("{\"value\":null}", try executeSync(&c, &session_id, "return undefined;", "[]"));
    try testing.expectEqual("{\"value\":null}", try executeSync(&c, &session_id, "var x = 1;", "[]"));

    try testing.expectEqual(
        "{\"value\":{\"a\":1,\"b\":[true,null,\"x\"]}}",
        try executeSync(&c, &session_id, "return {a: 1, b: [true, null, 'x']};", "[]"),
    );

    // a function has no own enumerable properties, so it clones to {}
    try testing.expectEqual("{\"value\":{}}", try executeSync(&c, &session_id, "return function() {};", "[]"));

    // toJSON wins over the property walk
    try testing.expectEqual(
        "{\"value\":\"1970-01-01T00:00:00.000Z\"}",
        try executeSync(&c, &session_id, "return new Date(0);", "[]"),
    );

    // an element comes back as a reference, and goes back in as the node
    {
        const body = try executeSync(&c, &session_id, "return document.getElementById('msg');", "[]");
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, testing.arena_allocator, body, .{});
        const reference = parsed.object.get("value").?.object.get(http_command.element_key).?.string;

        // the same node the find endpoints hand out
        try testing.expectEqual(reference, try findElement(&c, &session_id, "css selector", "#msg"));
        try testing.expectEqual("{\"value\":\"hello\"}", try elementCommand(&c, &session_id, reference, "/text"));

        const args = try testing.arena_allocator.print("[{{\"" ++ http_command.element_key ++ "\":\"{s}\"}}]", .{reference});
        try testing.expectEqual("{\"value\":\"msg\"}", try executeSync(&c, &session_id, "return arguments[0].id;", args));
    }

    // a collection is an array of references, a non-element node is a bare {}
    {
        const body = try executeSync(&c, &session_id, "return document.querySelectorAll('.item');", "[]");
        try testing.expectEqual(2, (try elementReferences(body)).len);
        try testing.expectEqual("{\"value\":[{}]}", try executeSync(&c, &session_id, "return [document.getElementById('msg').firstChild];", "[]"));
    }

    // a reference nothing handed out
    {
        const res = try executeRaw(&c, &session_id, "sync", "return 1;", "[{\"" ++ http_command.element_key ++ "\":\"99\"}]");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 404 Not Found\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"no such element\"") != null);
    }

    // a node in another document is stale, connected or not
    {
        const body = try executeSync(&c, &session_id, "return document.getElementById('child').contentDocument.getElementById('inner');", "[]");
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, testing.arena_allocator, body, .{});
        const reference = parsed.object.get("value").?.object.get(http_command.element_key).?.string;

        const path = try testing.arena_allocator.print("/element/{s}/text", .{reference});
        const res = try sessionCommand(&c, "GET", &session_id, path, "");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 404 Not Found\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"stale element reference\"") != null);

        const args = try testing.arena_allocator.print("[{{\"" ++ http_command.element_key ++ "\":\"{s}\"}}]", .{reference});
        const arg_res = try executeRaw(&c, &session_id, "sync", "return 1;", args);
        try testing.expect(std.mem.find(u8, arg_res, "\"error\":\"stale element reference\"") != null);
    }

    // a throw fails the command; it isn't reported inside a successful result
    {
        const res = try executeRaw(&c, &session_id, "sync", "throw new Error('nope');", "[]");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 500 Internal Server Error\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"javascript error\"") != null);
        try testing.expect(std.mem.find(u8, res, "Error: nope") != null);
    }

    {
        const res = try executeRaw(&c, &session_id, "sync", "return (", "[]");
        try testing.expect(std.mem.find(u8, res, "\"error\":\"javascript error\"") != null);
        try testing.expect(std.mem.find(u8, res, "SyntaxError") != null);
    }

    // a cycle is an error, not a collapsed value like a RemoteValue's
    {
        const res = try executeRaw(&c, &session_id, "sync", "var a = {}; a.self = a; return a;", "[]");
        try testing.expect(std.mem.find(u8, res, "\"error\":\"javascript error\"") != null);
        try testing.expect(std.mem.find(u8, res, "circular reference") != null);
    }

    // a returned promise is resolved before we answer
    try testing.expectEqual("{\"value\":7}", try executeSync(&c, &session_id, "return Promise.resolve(7);", "[]"));
    try testing.expectEqual(
        "{\"value\":8}",
        try executeSync(&c, &session_id, "return new Promise(function(r) { setTimeout(function() { r(8); }, 5); });", "[]"),
    );
    {
        const res = try executeRaw(&c, &session_id, "sync", "return Promise.reject(new Error('late'));", "[]");
        try testing.expect(std.mem.find(u8, res, "\"error\":\"javascript error\"") != null);
        try testing.expect(std.mem.find(u8, res, "Error: late") != null);
    }

    // async: the callback is the last argument, and only its first call counts
    try testing.expectEqual("{\"value\":42}", try executeAsync(&c, &session_id, "arguments[0](42);", "[]"));
    try testing.expectEqual(
        "{\"value\":42}",
        try executeAsync(&c, &session_id, "var cb = arguments[arguments.length - 1]; cb(arguments[0] * 2);", "[21]"),
    );
    try testing.expectEqual(
        "{\"value\":\"late\"}",
        try executeAsync(&c, &session_id, "var cb = arguments[0]; setTimeout(function() { cb('late'); cb('again'); }, 5);", "[]"),
    );
    // what an async body returns is ignored
    try testing.expectEqual("{\"value\":null}", try executeAsync(&c, &session_id, "arguments[0](); return 9;", "[]"));

    // only the first call counts; the rest are a no-op on a settled promise
    try testing.expectEqual("{\"value\":1}", try executeAsync(&c, &session_id, "arguments[0](1); arguments[0](2);", "[]"));

    // The body is promise-called, so throwing rejects it and fails the
    // command even though the callback already ran -- and that failure must
    // not be a *second* answer on a connection we already handed back.
    {
        const res = try executeRaw(&c, &session_id, "async", "arguments[0](1); throw new Error('too late');", "[]");
        try testing.expect(std.mem.find(u8, res, "\"error\":\"javascript error\"") != null);
        try testing.expect(std.mem.find(u8, res, "Error: too late") != null);
    }
    try testing.expectEqual("{\"value\":2}", try executeSync(&c, &session_id, "return 2;", "[]"));

    // a throw before the callback still fails the command
    {
        const res = try executeRaw(&c, &session_id, "async", "throw new Error('early');", "[]");
        try testing.expect(std.mem.find(u8, res, "\"error\":\"javascript error\"") != null);
        try testing.expect(std.mem.find(u8, res, "Error: early") != null);
    }

    // a script that never completes is answered by the script timeout
    {
        try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/timeouts", "{\"script\":50}")));
        try testing.expectEqual(
            "{\"value\":{\"script\":50,\"pageLoad\":300000,\"implicit\":0}}",
            responseBody(try sessionCommand(&c, "GET", &session_id, "/timeouts", "")),
        );

        const res = try executeRaw(&c, &session_id, "async", "// never calls back", "[]");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 500 Internal Server Error\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"script timeout\"") != null);

        // a sync script whose promise never settles times out the same way
        const promise = try executeRaw(&c, &session_id, "sync", "return new Promise(function() {});", "[]");
        try testing.expect(std.mem.find(u8, promise, "\"error\":\"script timeout\"") != null);

        // A script that resolves AFTER it timed out: answering is not the
        // promise settling, so the Pending has to outlive its own answer.
        // Freeing it on the timeout leaves V8 holding our callbacks on a
        // live promise and the late resolve lands in freed memory -- which a
        // release build segfaults on, but the debug allocator here does not
        // trap, so this covers the path rather than proving the invariant.
        // selenium/http/demo.js in ../demo is what actually catches it.
        const late = try executeRaw(&c, &session_id, "async", "var cb = arguments[0]; setTimeout(function() { window.__late = true; cb('way late'); }, 150);", "[]");
        try testing.expect(std.mem.find(u8, late, "\"error\":\"script timeout\"") != null);
        // the assertion only means anything if the stale resolve actually ran
        var ran = false;
        for (0..200) |_| {
            if (std.mem.eql(u8, "{\"value\":true}", try executeSync(&c, &session_id, "return window.__late === true;", "[]"))) {
                ran = true;
                break;
            }
            lp.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        try testing.expect(ran);
        try testing.expectEqual("{\"value\":\"alive\"}", try executeSync(&c, &session_id, "return 'alive';", "[]"));
    }

    // null turns the script timeout off
    {
        try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/timeouts", "{\"script\":null}")));
        try testing.expectEqual(
            "{\"value\":{\"script\":null,\"pageLoad\":300000,\"implicit\":0}}",
            responseBody(try sessionCommand(&c, "GET", &session_id, "/timeouts", "")),
        );
        try testing.expectEqual("{\"value\":1}", try executeSync(&c, &session_id, "return 1;", "[]"));
    }

    // Navigating out from under a running script answers it. The Pending
    // stays alive past that answer -- V8 still holds its callback -- until
    // the frame, and with it the context, is destroyed.
    {
        const handle = blk: {
            const body = responseBody(try sessionCommand(&c, "GET", &session_id, "/window", ""));
            break :blk try testing.arena_allocator.dupe(u8, body[10..46]);
        };

        var ws = try createTestClient();
        defer ws.deinit();
        var path_buf: [64]u8 = undefined;
        try ws.handshake(try std.mem.print(&path_buf, "/session/{s}", .{&session_id}));

        // the script never calls back, so its connection parks
        var parked = try createTestClient();
        defer parked.deinit();
        try writeSessionCommand(&parked, "POST", &session_id, "/execute/async", "{\"script\":\"// never calls back\",\"args\":[]}");
        lp.io.sleep(.fromMilliseconds(50), .awake) catch {};

        try ws.bidiCommand(try testing.arena_allocator.print(
            \\{{"id":1,"method":"browsingContext.navigate","params":{{"context":"{s}","url":"about:blank","wait":"complete"}}}}
        , .{handle}));

        const res = try parked.httpRequest("");
        try testing.expect(std.mem.find(u8, res, "\"error\":\"javascript error\"") != null);
        try testing.expect(std.mem.find(u8, res, "document was unloaded") != null);
    }
}

// POST /execute/{sync,async}: the raw response, so a test can assert on an
// error too.
fn executeRaw(c: *TestClient, session_id: *const [36]u8, kind: []const u8, script: []const u8, args: []const u8) ![]const u8 {
    const arena = testing.arena_allocator;
    const quoted = try std.json.Stringify.valueAlloc(arena, script, .{});
    const body = try arena.print("{{\"script\":{s},\"args\":{s}}}", .{ quoted, args });
    const path = try arena.print("/execute/{s}", .{kind});
    return sessionCommand(c, "POST", session_id, path, body);
}

fn executeSync(c: *TestClient, session_id: *const [36]u8, script: []const u8, args: []const u8) ![]const u8 {
    return responseBody(try executeRaw(c, session_id, "sync", script, args));
}

fn executeAsync(c: *TestClient, session_id: *const [36]u8, script: []const u8, args: []const u8) ![]const u8 {
    return responseBody(try executeRaw(c, session_id, "async", script, args));
}

fn findElement(c: *TestClient, session_id: *const [36]u8, using: []const u8, value: []const u8) ![]const u8 {
    const body = try testing.arena_allocator.print("{{\"using\":\"{s}\",\"value\":\"{s}\"}}", .{ using, value });
    const res = responseBody(try sessionCommand(c, "POST", session_id, "/element", body));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, testing.arena_allocator, res, .{});
    const reference = parsed.object.get("value").?.object;
    return reference.get(http_command.element_key).?.string;
}

// The raw response, so a test can assert on an error too.
fn findElements(c: *TestClient, session_id: *const [36]u8, using: []const u8, value: []const u8) ![]const u8 {
    const body = try testing.arena_allocator.print("{{\"using\":\"{s}\",\"value\":\"{s}\"}}", .{ using, value });
    return sessionCommand(c, "POST", session_id, "/elements", body);
}

fn elementReferences(body: []const u8) ![]const []const u8 {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, testing.arena_allocator, body, .{});
    const values = parsed.object.get("value").?.array;
    const references = try testing.arena_allocator.alloc([]const u8, values.items.len);
    for (values.items, references) |value, *reference| {
        reference.* = value.object.get(http_command.element_key).?.string;
    }
    return references;
}

fn shadowFind(c: *TestClient, session_id: *const [36]u8, root: []const u8, suffix: []const u8, using: []const u8, value: []const u8) ![]const u8 {
    const path = try testing.arena_allocator.print("/shadow/{s}{s}", .{ root, suffix });
    const body = try testing.arena_allocator.print("{{\"using\":\"{s}\",\"value\":\"{s}\"}}", .{ using, value });
    return responseBody(try sessionCommand(c, "POST", session_id, path, body));
}

// The id out of a {"value": {"shadow-6066-…": id}} body.
fn shadowRootReference(body: anyerror![]const u8) ![]const u8 {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, testing.arena_allocator, try body, .{});
    return parsed.object.get("value").?.object.get(http_command.shadow_key).?.string;
}

fn elementCommand(c: *TestClient, session_id: *const [36]u8, id: []const u8, suffix: []const u8) ![]const u8 {
    const path = try testing.arena_allocator.print("/element/{s}{s}", .{ id, suffix });
    return responseBody(try sessionCommand(c, "GET", session_id, path, ""));
}

fn responseBody(res: []const u8) []const u8 {
    return res[std.mem.find(u8, res, "\r\n\r\n").? + 4 ..];
}

fn expectWebsocketContains(ws: *TestClient, expected: []const u8) !void {
    const msg = try ws.readWebsocketMessage() orelse return error.NoMessage;
    defer if (msg.cleanup_fragment) ws.reader.cleanup();
    if (std.mem.find(u8, msg.data, expected) == null) {
        std.debug.print("expected {s} in {s}\n", .{ expected, msg.data });
        return error.UnexpectedMessage;
    }
}

test "server: HTTP cookies" {
    const session_id = try createHTTPSession("{\"capabilities\":{}}", false);
    defer deleteHTTPSession(&session_id, true) catch |err| @panic(@errorName(err));

    var c = try createTestClient();
    defer c.deinit();

    {
        const res = try sessionCommand(&c, "POST", &session_id, "/cookie", "{\"cookie\":{\"name\":\"a\",\"value\":\"1\"}}");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 400 Bad Request\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"invalid cookie domain\"") != null);
    }

    const url = "http://127.0.0.1:9582/src/browser/tests/webdriver/elements.html";
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/url", "{\"url\":\"" ++ url ++ "\"}")));

    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/cookie", "{\"cookie\":{\"name\":\"a\",\"value\":\"1\",\"secure\":false}}")));
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/cookie", "{\"cookie\":{\"name\":\"b\",\"value\":\"2\",\"domain\":\"127.0.0.1\",\"httpOnly\":true,\"expiry\":4102444800,\"sameSite\":\"Strict\"}}")));
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/cookie", "{\"cookie\":{\"name\":\"c\",\"value\":\"3\",\"path\":\"/elsewhere\"}}")));
    {
        const res = try sessionCommand(&c, "POST", &session_id, "/cookie", "{\"cookie\":{\"name\":\"d\",\"value\":\"4\",\"domain\":\"example.com\"}}");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 400 Bad Request\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"invalid cookie domain\"") != null);
    }
    {
        const res = try sessionCommand(&c, "POST", &session_id, "/cookie", "{\"cookie\":{\"name\":\"d\",\"value\":\"4\",\"sameSite\":\"None\"}}");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 500 Internal Server Error\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"unable to set cookie\"") != null);
    }

    // c's path doesn't cover the document, so it isn't the document's
    const a_json = "{\"name\":\"a\",\"value\":\"1\",\"path\":\"/\",\"domain\":\"127.0.0.1\",\"secure\":false,\"httpOnly\":false,\"sameSite\":\"Lax\"}";
    const b_json = "{\"name\":\"b\",\"value\":\"2\",\"path\":\"/\",\"domain\":\"127.0.0.1\",\"secure\":false,\"httpOnly\":true,\"expiry\":4102444800,\"sameSite\":\"Strict\"}";
    try testing.expectEqual("{\"value\":[" ++ a_json ++ "," ++ b_json ++ "]}", responseBody(try sessionCommand(&c, "GET", &session_id, "/cookie", "")));
    try testing.expectEqual("{\"value\":" ++ b_json ++ "}", responseBody(try sessionCommand(&c, "GET", &session_id, "/cookie/b", "")));
    for ([_][]const u8{ "/cookie/c", "/cookie/nope" }) |path| {
        const res = try sessionCommand(&c, "GET", &session_id, path, "");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 404 Not Found\r\n"));
        try testing.expect(std.mem.find(u8, res, "\"error\":\"no such cookie\"") != null);
    }

    // the page sees them, bar the HttpOnly one
    try testing.expectEqual("{\"value\":\"a=1\"}", try executeSync(&c, &session_id, "return document.cookie", "[]"));

    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "DELETE", &session_id, "/cookie/a", "")));
    try testing.expectEqual("{\"value\":[" ++ b_json ++ "]}", responseBody(try sessionCommand(&c, "GET", &session_id, "/cookie", "")));
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "DELETE", &session_id, "/cookie", "")));
    try testing.expectEqual("{\"value\":[]}", responseBody(try sessionCommand(&c, "GET", &session_id, "/cookie", "")));
}

test "server: HTTP window rect" {
    const session_id = try createHTTPSession("{\"capabilities\":{}}", false);
    defer deleteHTTPSession(&session_id, true) catch |err| @panic(@errorName(err));

    var c = try createTestClient();
    defer c.deinit();

    try testing.expectEqual("{\"value\":{\"x\":0,\"y\":0,\"width\":1920,\"height\":1080}}", responseBody(try sessionCommand(&c, "GET", &session_id, "/window/rect", "")));

    const url = "http://127.0.0.1:9582/src/browser/tests/webdriver/elements.html";
    try testing.expectEqual("{\"value\":null}", responseBody(try sessionCommand(&c, "POST", &session_id, "/url", "{\"url\":\"" ++ url ++ "\"}")));

    const small = "{\"value\":{\"x\":0,\"y\":0,\"width\":375,\"height\":812}}";
    try testing.expectEqual(small, responseBody(try sessionCommand(&c, "POST", &session_id, "/window/rect", "{\"x\":10,\"y\":10,\"width\":375,\"height\":812}")));
    try testing.expectEqual("{\"value\":\"375x812\"}", try executeSync(&c, &session_id, "return innerWidth + 'x' + innerHeight", "[]"));

    // a partial update keeps the rest
    try testing.expectEqual("{\"value\":{\"x\":0,\"y\":0,\"width\":400,\"height\":812}}", responseBody(try sessionCommand(&c, "POST", &session_id, "/window/rect", "{\"width\":400}")));

    for ([_][]const u8{ "/window/maximize", "/window/minimize", "/window/fullscreen" }) |path| {
        try testing.expectEqual("{\"value\":{\"x\":0,\"y\":0,\"width\":400,\"height\":812}}", responseBody(try sessionCommand(&c, "POST", &session_id, path, "{}")));
    }

    const res = try sessionCommand(&c, "POST", &session_id, "/window/rect", "{\"width\":1.5}");
    try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 400 Bad Request\r\n"));
}

test "server: HTTP command errors" {
    {
        var c = try createTestClient();
        defer c.deinit();
        const res = try sessionCommand(&c, "POST", "00000000-0000-4000-8000-000000000000", "/url", "{}");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 404 Not Found\r\n"));
        try testing.expect(std.mem.endsWith(u8, res, "{\"value\":{\"error\":\"invalid session id\",\"message\":\"no such session\",\"stacktrace\":\"\"}}"));
    }

    const session_id = try createHTTPSession("{\"capabilities\":{}}", false);
    errdefer deleteHTTPSession(&session_id, true) catch {};

    // routing errors are the loop's, in W3C form. A known path with the wrong
    // method is an unknown command like any other.
    {
        var c = try createTestClient();
        defer c.deinit();
        var request_buf: [128]u8 = undefined;
        const res = try c.httpRequest(try std.mem.print(&request_buf, "DELETE /session/{s}/url HTTP/1.1\r\n\r\n", .{&session_id}));
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 404 Not Found\r\n"));
        try testing.expect(std.mem.endsWith(u8, res, "{\"value\":{\"error\":\"unknown command\",\"message\":\"unknown command\",\"stacktrace\":\"\"}}"));
    }
    {
        var c = try createTestClient();
        defer c.deinit();
        const res = try sessionCommand(&c, "POST", &session_id, "/nope", "{}");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 404 Not Found\r\n"));
        try testing.expect(std.mem.endsWith(u8, res, "{\"value\":{\"error\":\"unknown command\",\"message\":\"unknown command\",\"stacktrace\":\"\"}}"));
    }

    // dialogs never block, so no user prompt is ever open
    for ([_][3][]const u8{
        .{ "POST", "/alert/dismiss", "{}" },
        .{ "POST", "/alert/accept", "{}" },
        .{ "GET", "/alert/text", "" },
        .{ "POST", "/alert/text", "{\"text\":\"hi\"}" },
    }) |command| {
        var c = try createTestClient();
        defer c.deinit();
        const res = try sessionCommand(&c, command[0], &session_id, command[1], command[2]);
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 404 Not Found\r\n"));
        try testing.expect(std.mem.endsWith(u8, res, "{\"value\":{\"error\":\"no such alert\",\"message\":\"no user prompt is open\",\"stacktrace\":\"\"}}"));
    }

    // a slow page keeps the navigate parked on the worker
    var slow = try createTestClient();
    defer slow.deinit();
    try writeSessionCommand(&slow, "POST", &session_id, "/url", "{\"url\":\"http://127.0.0.1:9582/src/browser/tests/hi.html?delay_ms=500\"}");
    lp.io.sleep(.fromMilliseconds(50), .awake) catch {};

    // one command at a time
    {
        var c = try createTestClient();
        defer c.deinit();
        const res = try sessionCommand(&c, "POST", &session_id, "/url", "{\"url\":\"about:blank\"}");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 500 Internal Server Error\r\n"));
        try testing.expect(std.mem.endsWith(u8, res, "{\"value\":{\"error\":\"unknown error\",\"message\":\"a command is already in progress\",\"stacktrace\":\"\"}}"));
    }

    // ending the session answers the parked command
    try deleteHTTPSession(&session_id, true);
    const res = try slow.httpRequest("");
    try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 404 Not Found\r\n"));
    try testing.expect(std.mem.endsWith(u8, res, "{\"value\":{\"error\":\"invalid session id\",\"message\":\"session ended\",\"stacktrace\":\"\"}}"));
}

fn sessionCommand(c: *TestClient, method: []const u8, session_id: *const [36]u8, command: []const u8, body: []const u8) ![]const u8 {
    try writeSessionCommand(c, method, session_id, command, body);
    return c.httpRequest("");
}

fn writeSessionCommand(c: *TestClient, method: []const u8, session_id: *const [36]u8, command: []const u8, body: []const u8) !void {
    var head_buf: [128]u8 = undefined;
    try sys_net.writeAll(c.socket, try std.mem.print(&head_buf, "{s} /session/{s}{s} HTTP/1.1\r\nContent-Length: {d}\r\n\r\n", .{ method, session_id, command, body.len }));
    try sys_net.writeAll(c.socket, body);
}

// POST /session; asserts the response and whether it advertised a websocket
fn createHTTPSession(body: []const u8, expect_ws_url: bool) ![36]u8 {
    const session = try postHTTPSession(body);
    const id: []const u8 = &session.id;
    const capabilities = session.capabilities;
    try testing.expectEqual(false, capabilities.get("acceptInsecureCerts").?.bool);
    if (expect_ws_url) {
        const ws_url = capabilities.get("webSocketUrl").?.string;
        const expected = try testing.arena_allocator.print("ws://127.0.0.1:{d}/session/", .{testing.test_cdp_port});
        try testing.expectEqual(expected, ws_url[0 .. ws_url.len - 36]);
        try testing.expectEqual(id, ws_url[ws_url.len - 36 ..]);
    } else {
        try testing.expectEqual(null, capabilities.get("webSocketUrl"));
    }
    return session.id;
}

const PostedSession = struct {
    id: [36]u8,
    capabilities: std.json.ObjectMap,
};

// POST /session; asserts it succeeded. The capabilities live in the test arena.
fn postHTTPSession(body: []const u8) !PostedSession {
    var c = try createTestClient();
    defer c.deinit();

    const res = try c.httpRequest(try testing.arena_allocator.print("POST /session HTTP/1.1\r\n" ++
        "Content-Type: application/json;charset=UTF-8\r\n" ++
        "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body }));
    try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 200 OK\r\n"));

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, testing.arena_allocator, responseBody(res), .{});
    const value = parsed.object.get("value").?.object;
    const id = value.get("sessionId").?.string;
    try testing.expectEqual(36, id.len);

    const capabilities = value.get("capabilities").?.object;
    try testing.expectEqual("Lightpanda", capabilities.get("browserName").?.string);
    return .{ .id = id[0..36].*, .capabilities = capabilities };
}

fn deleteHTTPSession(session_id: *const [36]u8, expect_live: bool) !void {
    var c = try createTestClient();
    defer c.deinit();
    var request_buf: [128]u8 = undefined;
    const res = try c.httpRequest(try std.mem.print(&request_buf, "DELETE /session/{s} HTTP/1.1\r\nContent-Length: 0\r\n\r\n", .{session_id}));
    if (expect_live) {
        try testing.expectEqual("HTTP/1.1 200 OK\r\n" ++
            "Content-Length: 14\r\n" ++
            "Content-Type: application/json; charset=UTF-8\r\n\r\n" ++
            "{\"value\":null}", res);
    } else {
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 404 Not Found\r\n"));
        try testing.expect(std.mem.endsWith(u8, res, "{\"value\":{\"error\":\"invalid session id\",\"message\":\"no such session\",\"stacktrace\":\"\"}}"));
    }
}

test "server: protocol gate" {
    // The test server serves both; --protocol picks which a real server does.
    const protocols = &(try testing.cdpServer()).protocols;
    defer protocols.* = .{ .cdp = true, .webdriver = true };

    protocols.* = .{ .cdp = true };
    try assertHTTPError(404, "Not found", "GET /status HTTP/1.1\r\n\r\n");
    try assertHTTPError(404, "Not found", "POST /session HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}");
    try assertHTTPError(404, "Not found", "DELETE /session/x HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
    try assertHTTPError(404, "Not found", "GET /session HTTP/1.1\r\n" ++
        "Connection: upgrade\r\nUpgrade: websocket\r\nsec-websocket-version:13\r\nsec-websocket-key: k\r\n\r\n");
    {
        var c = try createTestClient();
        defer c.deinit();
        const res = try c.httpRequest("GET /json/version HTTP/1.1\r\n\r\n");
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 200 OK\r\n"));
    }

    protocols.* = .{ .webdriver = true };
    try assertHTTPError(404, "Not found", "GET /json/version HTTP/1.1\r\n\r\n");
    try assertHTTPError(404, "Not found", "GET /json/list HTTP/1.1\r\n\r\n");
    try assertHTTPError(404, "Not found", "GET / HTTP/1.1\r\n" ++
        "Connection: upgrade\r\nUpgrade: websocket\r\nsec-websocket-version:13\r\nsec-websocket-key: k\r\n\r\n");
    {
        var c = try createTestClient();
        defer c.deinit();
        const res = try c.httpRequest("GET /status HTTP/1.1\r\n\r\n");
        try testing.expectEqual("HTTP/1.1 200 OK\r\n" ++
            "Content-Length: 37\r\n" ++
            "Content-Type: application/json; charset=UTF-8\r\n\r\n" ++
            "{\"value\":{\"ready\":true,\"message\":\"\"}}", res);
    }
    {
        // /metrics is protocol-neutral
        var c = try createTestClient();
        defer c.deinit();
        const res = try c.httpRequestAlloc("GET /metrics HTTP/1.1\r\n\r\n");
        defer testing.allocator.free(res);
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 200 OK\r\n"));
    }
}

test "Client: http valid handshake" {
    var c = try createTestClient();
    defer c.deinit();

    // No Origin (i.e. not a browser) and a Host we're reachable at: what
    // every CDP driver sends.
    const request =
        "GET /   HTTP/1.1\r\n" ++
        "Host: 127.0.0.1:9583\r\n" ++
        "Connection: upgrade\r\n" ++
        "Upgrade: websocket\r\n" ++
        "sec-websocket-version:13\r\n" ++
        "sec-websocket-key: this is my key\r\n" ++
        "Custom:  Header-Value\r\n\r\n";

    const res = try c.httpRequest(request);
    try testing.expectEqual("HTTP/1.1 101 Switching Protocols\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: upgrade\r\n" ++
        "Sec-Websocket-Accept: flzHu2DevQ2dSCSVqKSii5e9C2o=\r\n\r\n", res);
}

// A frame larger than WS_READ_BUDGET takes the loop more than one turn to
// assemble; the body isn't JSON, so the worker answers with a protocol error
// once it has the whole thing.
test "Client: websocket message larger than the read budget" {
    const payload_len = WS_READ_BUDGET + WS_READ_BUDGET / 2;
    const frame = try testing.allocator.alloc(u8, 14 + payload_len);
    defer testing.allocator.free(frame);

    frame[0] = 129; // fin | text
    frame[1] = 255; // masked | 127: 8-byte length follows
    std.mem.writeInt(u64, frame[2..10], payload_len, .big);
    @memset(frame[10..14], 0); // mask
    @memset(frame[14..], 'x');

    try assertWebSocketError(1002, frame);
}

test "Client: read invalid websocket message" {
    // 131 = 128 (fin) | 3  where 3 isn't a valid type
    try assertWebSocketError(
        1002,
        &.{ 131, 128, 'm', 'a', 's', 'k' },
    );

    for ([_]u8{ 16, 32, 64 }) |rsv| {
        // none of the reserve flags should be set
        try assertWebSocketError(
            1002,
            &.{ rsv, 128, 'm', 'a', 's', 'k' },
        );

        // as a bitmask
        try assertWebSocketError(
            1002,
            &.{ rsv + 4, 128, 'm', 'a', 's', 'k' },
        );
    }

    // client->server messages must be masked
    try assertWebSocketError(
        1002,
        &.{ 129, 1, 'a' },
    );

    // control types (ping/ping/close) can't be > 125 bytes
    for ([_]u8{ 136, 137, 138 }) |op| {
        try assertWebSocketError(
            1002,
            &.{ op, 254, 1, 1 },
        );
    }

    {
        testing.expectLog(&.{.cdp});
        // length of message is 0, 0, 0, 0, 0, 16, 0, 1 i.e: 1024 * 1024 + 1
        try assertWebSocketError(1009, &.{ 129, 255, 0, 0, 0, 0, 0, 16, 0, 1, 'm', 'a', 's', 'k' });
    }

    // continuation type message must come after a normal message
    // even when not a fin frame
    try assertWebSocketError(
        1002,
        &.{ 0, 129, 'm', 'a', 's', 'k', 'd' },
    );

    // continuation type message must come after a normal message
    // even as a fin frame
    try assertWebSocketError(
        1002,
        &.{ 128, 129, 'm', 'a', 's', 'k', 'd' },
    );

    // text (non-fin) - text (non-fin)
    try assertWebSocketError(
        1002,
        &.{ 1, 129, 'm', 'a', 's', 'k', 'd', 1, 128, 'k', 's', 'a', 'm' },
    );

    // text (non-fin) - text (fin) should always been continuation after non-fin
    try assertWebSocketError(
        1002,
        &.{ 1, 129, 'm', 'a', 's', 'k', 'd', 129, 128, 'k', 's', 'a', 'm' },
    );

    // close must be fin
    try assertWebSocketError(
        1002,
        &.{
            8, 129, 'm', 'a', 's', 'k', 'd',
        },
    );

    // ping must be fin
    try assertWebSocketError(
        1002,
        &.{
            9, 129, 'm', 'a', 's', 'k', 'd',
        },
    );

    // pong must be fin
    try assertWebSocketError(
        1002,
        &.{
            10, 129, 'm', 'a', 's', 'k', 'd',
        },
    );
}

test "Client: ping reply" {
    try assertWebSocketMessage(
        // fin | pong, len
        &.{ 138, 0 },

        // fin | ping, masked | len, 4-byte mask
        &.{ 137, 128, 0, 0, 0, 0 },
    );

    try assertWebSocketMessage(
        // fin | pong, len, payload
        &.{ 138, 5, 100, 96, 97, 109, 104 },

        // fin | ping, masked | len, 4-byte mask, 5 byte payload
        &.{ 137, 133, 0, 5, 7, 10, 100, 101, 102, 103, 104 },
    );
}

test "Client: close message" {
    try assertWebSocketMessage(
        // fin | close, len, close code (normal)
        &.{ 136, 2, 3, 232 },

        // fin | close, masked | len, 4-byte mask
        &.{ 136, 128, 0, 0, 0, 0 },
    );
}

test "server: cdp shared browser" {
    // the server reads sharedbrowser once, at init
    const server = try testing.cdpServer();
    server.shared_browser = true;
    defer server.shared_browser = false;
    const arena = testing.arena_allocator;

    // a browser left over from another test would be the one joined
    try waitForNoWorkers(.cdp);

    var a = try createTestClient();
    defer a.deinit();
    const page = try startPage(&a);
    _ = try cdpCommand(&a, 3, "Runtime.evaluate", "{\"expression\":\"window.shared = 42\"}", page.session_id, null);

    // A second connection joins the browser: it sees the page and attaches
    // its own session to it, as the Hermes vault filler does.
    var b = try createTestClient();
    defer b.deinit();
    try b.handshake("/");
    const targets = try cdpCommand(&b, 1, "Target.getTargets", "{}", null, null);
    const infos = targets.get("targetInfos").?.array.items;
    try testing.expectEqual(1, infos.len);
    try testing.expectString(page.target_id, infos[0].object.get("targetId").?.string);

    var seen_by_b: std.ArrayList([]const u8) = .empty;
    const attach = try arena.print("{{\"targetId\":\"{s}\",\"flatten\":true}}", .{page.target_id});
    const b_session = (try cdpCommand(&b, 2, "Target.attachToTarget", attach, null, &seen_by_b)).get("sessionId").?.string;
    try testing.expect(std.mem.eql(u8, b_session, page.session_id) == false);
    try testing.expectEqual(1, try countEvents(seen_by_b.items, "Target.attachedToTarget", null));

    const read = try cdpCommand(&b, 3, "Runtime.evaluate", "{\"expression\":\"window.shared\",\"returnByValue\":true}", b_session, null);
    try testing.expectEqual(42, read.get("result").?.object.get("value").?.integer);

    // inspector events go to the session's connection
    _ = try cdpCommand(&b, 4, "Runtime.enable", "{}", b_session, &seen_by_b);
    try testing.expect(try countEvents(seen_by_b.items, "Runtime.executionContextCreated", b_session) > 0);

    // the other connection's session isn't reachable, and the browser-level
    // auto-attach stays its own
    try testing.expectError(error.CommandFailed, cdpCommand(&b, 5, "Runtime.evaluate", "{\"expression\":\"1\"}", page.session_id, null));
    const detach = try arena.print("{{\"sessionId\":\"{s}\"}}", .{page.session_id});
    try testing.expectError(error.CommandFailed, cdpCommand(&b, 10, "Target.detachFromTarget", detach, null, null));
    try testing.expectError(error.CommandFailed, cdpCommand(&b, 11, "Target.detachFromTarget", "{}", null, null));
    try testing.expectError(error.CommandFailed, cdpCommand(&b, 6, "Target.setAutoAttach", "{\"autoAttach\":false,\"waitForDebuggerOnStart\":false}", null, null));
    try testing.expectError(error.CommandFailed, cdpCommand(&b, 7, "Target.disposeBrowserContext", "{\"browserContextId\":\"BID-1\"}", null, null));
    // the browser session is anyone's
    const browser_session = (try cdpCommand(&b, 8, "Target.attachToBrowserTarget", "{}", null, null)).get("sessionId").?.string;
    _ = try cdpCommand(&b, 9, "Target.getTargets", "{}", browser_session, null);

    // Page commands need one of its own page sessions: without one they'd
    // land on the owner's session, e.g. requestPaused going to the owner and
    // an interception outliving the guest.
    for ([_][]const u8{ "Fetch.enable", "Page.enable", "Runtime.enable", "Runtime.evaluate", "Input.insertText" }) |method| {
        try testing.expectError(error.CommandFailed, cdpCommand(&b, 12, method, "{}", null, null));
        try testing.expectError(error.CommandFailed, cdpCommand(&b, 13, method, "{}", browser_session, null));
    }

    // pings are answered on the guest's own connection
    try sys_net.writeAll(b.socket, &.{ 137, 128, 0, 0, 0, 0 });
    try testing.expectEqual(.pong, (try b.readWebsocketMessage() orelse return error.NoMessage).type);

    // none of it reached the browser's own connection
    var seen_by_a: std.ArrayList([]const u8) = .empty;
    _ = try cdpCommand(&a, 4, "Runtime.evaluate", "{\"expression\":\"1\"}", page.session_id, &seen_by_a);
    for (seen_by_a.items) |raw| {
        try testing.expect(std.mem.find(u8, raw, b_session) == null);
    }

    // The guest leaves; the browser carries on.
    try sys_net.writeAll(b.socket, &.{ 136, 128, 0, 0, 0, 0 });
    try expectClose(&b);
    _ = try cdpCommand(&a, 5, "Runtime.evaluate", "{\"expression\":\"1\"}", page.session_id, null);

    {
        // a guest sending something that isn't JSON is dropped, not the browser
        var bad = try createTestClient();
        defer bad.deinit();
        try bad.handshake("/");
        try bad.bidiCommand("nope");
        try expectClose(&bad);
        _ = try cdpCommand(&a, 6, "Runtime.evaluate", "{\"expression\":\"1\"}", page.session_id, null);
    }

    {
        // A guest attaches first to a target, so its session is the primary
        // one. When it leaves, the owner's session on the target takes over:
        // its Page.navigate is answered.
        var first = try createTestClient();
        defer first.deinit();
        try first.handshake("/");
        const created = (try cdpCommand(&first, 1, "Target.createTarget", "{\"url\":\"about:blank\"}", null, null)).get("targetId").?.string;
        const attach_created = try arena.print("{{\"targetId\":\"{s}\",\"flatten\":true}}", .{created});
        _ = try cdpCommand(&first, 2, "Target.attachToTarget", attach_created, null, null);
        const owner_session = (try cdpCommand(&a, 7, "Target.attachToTarget", attach_created, null, null)).get("sessionId").?.string;

        try sys_net.writeAll(first.socket, &.{ 136, 128, 0, 0, 0, 0 });
        try expectClose(&first);
        _ = try cdpCommand(&a, 8, "Page.navigate", "{\"url\":\"about:blank\"}", owner_session, null);
    }

    // The browser ends with its own connection, and takes the guests with it.
    var g = try createTestClient();
    defer g.deinit();
    try g.handshake("/");
    _ = try cdpCommand(&g, 1, "Target.getTargets", "{}", null, null);
    try sys_net.writeAll(a.socket, &.{ 136, 128, 0, 0, 0, 0 });
    try expectClose(&a);
    try expectClose(&g);
}

test "server: cdp shared browser joined while it starts" {
    const server = try testing.cdpServer();
    server.shared_browser = true;
    defer server.shared_browser = false;
    try waitForNoWorkers(.cdp);

    // b arrives before a's worker has attached
    var a = try createTestClient();
    defer a.deinit();
    try a.handshake("/");
    var b = try createTestClient();
    defer b.deinit();
    try b.handshake("/");

    const target_id = (try cdpCommand(&a, 1, "Target.createTarget", "{\"url\":\"about:blank\"}", null, null)).get("targetId").?.string;
    const infos = (try cdpCommand(&b, 1, "Target.getTargets", "{}", null, null)).get("targetInfos").?.array.items;
    try testing.expectEqual(1, infos.len);
    try testing.expectString(target_id, infos[0].object.get("targetId").?.string);
}

// Starts a browser on `c` with one page, attached.
fn startPage(c: *TestClient) !struct { target_id: []const u8, session_id: []const u8 } {
    try c.handshake("/");
    const target_id = (try cdpCommand(c, 1, "Target.createTarget", "{\"url\":\"about:blank\"}", null, null)).get("targetId").?.string;
    const attach = try testing.arena_allocator.print("{{\"targetId\":\"{s}\",\"flatten\":true}}", .{target_id});
    const attached = try cdpCommand(c, 2, "Target.attachToTarget", attach, null, null);
    return .{ .target_id = target_id, .session_id = attached.get("sessionId").?.string };
}

// How many of `messages` are `method` events for `session_id` (null: none).
fn countEvents(messages: []const []const u8, method: []const u8, session_id: ?[]const u8) !usize {
    var count: usize = 0;
    for (messages) |raw| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, testing.arena_allocator, raw, .{});
        const m = value.object.get("method") orelse continue;
        if (std.mem.eql(u8, m.string, method) == false) {
            continue;
        }
        const sid: ?[]const u8 = if (value.object.get("sessionId")) |s| s.string else null;
        if (session_id) |expected| {
            count += @intFromBool(sid != null and std.mem.eql(u8, sid.?, expected));
        } else {
            count += @intFromBool(sid == null);
        }
    }
    return count;
}

// Reads up to a message containing `needle` and returns it. The ones before
// it are appended to `seen` when given.
fn readUntil(c: *TestClient, needle: []const u8, seen: ?*std.ArrayList([]const u8)) !std.json.ObjectMap {
    while (true) {
        const msg = try c.readWebsocketMessage() orelse return error.NoMessage;
        const raw = try testing.arena_allocator.dupe(u8, msg.data);
        if (msg.cleanup_fragment) {
            c.reader.cleanup();
        }
        const value = try std.json.parseFromSliceLeaky(std.json.Value, testing.arena_allocator, raw, .{});
        if (std.mem.find(u8, raw, needle) != null) {
            return value.object;
        }
        if (seen) |s| {
            try s.append(testing.arena_allocator, raw);
        }
    }
}

// Reads up to the server closing the connection.
fn expectClose(c: *TestClient) !void {
    while (true) {
        const msg = c.readWebsocketMessage() catch |err| switch (err) {
            error.Closed => return,
            else => return err,
        } orelse return error.NoMessage;
        if (msg.type == .close) {
            return;
        }
        if (msg.cleanup_fragment) {
            c.reader.cleanup();
        }
    }
}

// Sends a CDP command and returns its result. The messages read before the
// response (events) are appended to `seen` when given. Everything lives in
// testing.arena_allocator.
fn cdpCommand(c: *TestClient, id: i64, method: []const u8, params: []const u8, session_id: ?[]const u8, seen: ?*std.ArrayList([]const u8)) !std.json.ObjectMap {
    const arena = testing.arena_allocator;
    const payload = if (session_id) |sid|
        try arena.print("{{\"id\":{d},\"method\":\"{s}\",\"params\":{s},\"sessionId\":\"{s}\"}}", .{ id, method, params, sid })
    else
        try arena.print("{{\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ id, method, params });
    try c.bidiCommand(payload);

    const reply = try readUntil(c, try arena.print("{{\"id\":{d},", .{id}), seen);
    if (reply.get("error") != null) {
        return error.CommandFailed;
    }
    return reply.get("result").?.object;
}

test "server: 404" {
    var c = try createTestClient();
    defer c.deinit();

    const res = try c.httpRequest("GET /unknown HTTP/1.1\r\n\r\n");
    try testing.expectEqual("HTTP/1.1 404 \r\n" ++
        "Connection: Close\r\n" ++
        "Content-Length: 9\r\n\r\n" ++
        "Not found", res);
}

test "server: get /json/version" {
    {
        // twice on the same connection
        var c = try createTestClient();
        defer c.deinit();

        const res1 = try c.httpRequest("GET /json/version HTTP/1.1\r\n\r\n");
        try testing.expect(std.mem.startsWith(u8, res1, "HTTP/1.1 200 OK\r\n"));
        try testing.expect(std.mem.find(u8, res1, "\"Browser\": \"Lightpanda/") != null);
        try testing.expect(std.mem.find(u8, res1, "\"Protocol-Version\": \"1.3\"") != null);
        const ws_url = try testing.arena_allocator.print("\"webSocketDebuggerUrl\": \"ws://127.0.0.1:{d}/\"", .{testing.test_cdp_port});
        try testing.expect(std.mem.find(u8, res1, ws_url) != null);
    }

    {
        // again on a new connection
        var c = try createTestClient();
        defer c.deinit();

        const res1 = try c.httpRequest("GET /json/version HTTP/1.1\r\n\r\n");
        try testing.expect(std.mem.startsWith(u8, res1, "HTTP/1.1 200 OK\r\n"));
        try testing.expect(std.mem.find(u8, res1, "\"Browser\": \"Lightpanda/") != null);
    }
}

test "server: get /json/protocol" {
    var c = try createTestClient();
    defer c.deinit();

    const res = try c.httpRequestAlloc("GET /json/protocol HTTP/1.1\r\n\r\n");
    defer testing.allocator.free(res);

    try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.find(u8, res, "Content-Type: application/json") != null);

    const body_start = std.mem.find(u8, res, "\r\n\r\n").? + 4;
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, res[body_start..], .{});
    defer parsed.deinit();

    const domains = parsed.value.object.get("domains").?.array;
    try testing.expectEqual(23, domains.items.len);

    var found_dom = false;
    var found_lp = false;
    for (domains.items) |domain| {
        const name = domain.object.get("domain").?.string;
        if (std.mem.eql(u8, name, "DOM")) found_dom = true;
        if (std.mem.eql(u8, name, "LP")) found_lp = true;
    }
    try testing.expect(found_dom);
    try testing.expect(found_lp);
}

test "server: get /metrics" {
    var c = try createTestClient();
    defer c.deinit();

    const res = try c.httpRequest("GET /metrics HTTP/1.1\r\n\r\n");
    try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.find(u8, res, "Content-Type: text/plain; version=0.0.4") != null);
    try testing.expect(std.mem.find(u8, res, "build_info{version=") != null);
    try testing.expect(std.mem.find(u8, res, "# TYPE serve_http_requests_total counter") != null);
    try testing.expect(std.mem.find(u8, res, "# TYPE serve_connections_total counter") != null);
}

fn discardBidiMessage(c: *TestClient) !void {
    const msg = try c.readWebsocketMessage() orelse return error.NoMessage;
    if (msg.cleanup_fragment) {
        c.reader.cleanup();
    }
}

fn assertBidiEvent(c: *TestClient, method: []const u8, context: []const u8, url: []const u8) !void {
    const msg = try c.readWebsocketMessage() orelse return error.NoMessage;
    defer if (msg.cleanup_fragment) {
        c.reader.cleanup();
    };

    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, msg.data, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqual("event", obj.get("type").?.string);
    try testing.expectEqual(method, obj.get("method").?.string);

    const p = obj.get("params").?.object;
    try testing.expectEqual(context, p.get("context").?.string);
    try testing.expectEqual(url, p.get("url").?.string);
    try testing.expectEqual(36, p.get("navigation").?.string.len);
}

fn assertBidiMessage(c: *TestClient, expected: anytype) !void {
    const msg = try c.readWebsocketMessage() orelse return error.NoMessage;
    defer if (msg.cleanup_fragment) {
        c.reader.cleanup();
    };

    try testing.expectEqual(.text, msg.type);
    try testing.expectJson(expected, msg.data);
}

fn assertHTTPError(
    comptime expected_status: u16,
    comptime expected_body: []const u8,
    input: []const u8,
) !void {
    var c = try createTestClient();
    defer c.deinit();

    const res = try c.httpRequest(input);
    const expected_response = std.fmt.comptimePrint(
        "HTTP/1.1 {d} \r\nConnection: Close\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ expected_status, expected_body.len, expected_body },
    );

    try testing.expectEqual(expected_response, res);
}

fn assertWebSocketError(close_code: u16, input: []const u8) !void {
    var c = try createTestClient();
    defer c.deinit();

    try c.handshake("/");
    try sys_net.writeAll(c.socket, input);

    const msg = try c.readWebsocketMessage() orelse return error.NoMessage;
    defer if (msg.cleanup_fragment) {
        c.reader.cleanup();
    };

    try testing.expectEqual(.close, msg.type);
    try testing.expectEqual(2, msg.data.len);
    const code = std.mem.readInt(u16, msg.data[0..2], .big);
    try testing.expectEqual(close_code, code);
}

fn assertWebSocketMessage(expected: []const u8, input: []const u8) !void {
    var c = try createTestClient();
    defer c.deinit();

    try c.handshake("/");
    try sys_net.writeAll(c.socket, input);

    const msg = try c.readWebsocketMessage() orelse return error.NoMessage;
    defer if (msg.cleanup_fragment) {
        c.reader.cleanup();
    };

    const actual = c.reader.buf[0 .. msg.data.len + 2];
    try testing.expectEqualSlices(u8, expected, actual);
}

const MockCDP = struct {
    messages: std.ArrayList([]const u8) = .empty,

    allocator: Allocator = testing.allocator,

    fn init(_: Allocator, client: anytype) MockCDP {
        _ = client;
        return .{};
    }

    fn deinit(self: *MockCDP) void {
        const allocator = self.allocator;
        for (self.messages.items) |msg| {
            allocator.free(msg);
        }
        self.messages.deinit(allocator);
    }

    fn handleMessage(self: *MockCDP, message: []const u8) bool {
        const owned = self.allocator.dupe(u8, message) catch unreachable;
        self.messages.append(self.allocator, owned) catch unreachable;
        return true;
    }
};

fn createTestClient() !TestClient {
    if (is_windows) return error.SkipZigTest;

    const address: sys_net.IpAddress = .{ .ip4 = .loopback(testing.test_cdp_port) };
    const socket = try sys_net.connect(&address);

    const timeout = std.mem.toBytes(posix.timeval{
        .sec = 10,
        .usec = 0,
    });
    try posix.setsockopt(socket, posix.SOL.SOCKET, posix.SO.RCVTIMEO, &timeout);
    try posix.setsockopt(socket, posix.SOL.SOCKET, posix.SO.SNDTIMEO, &timeout);
    if (@hasDecl(posix.TCP, "NODELAY")) {
        try posix.setsockopt(socket, posix.IPPROTO.TCP, posix.TCP.NODELAY, &std.mem.toBytes(@as(c_int, 1)));
    }
    return .{
        .socket = socket,
        .reader = .{
            .max_message_size = 1024,
            .allocator = testing.allocator,
            .buf = try testing.allocator.alloc(u8, 1024 * 16),
        },
    };
}

const TestClient = struct {
    socket: posix.socket_t,
    buf: [8192 * 2]u8 = undefined,
    reader: WS.ReaderNoMask,

    fn deinit(self: *TestClient) void {
        sys_net.close(self.socket);
        self.reader.deinit();
    }

    fn httpRequest(self: *TestClient, req: []const u8) ![]const u8 {
        try sys_net.writeAll(self.socket, req);

        var pos: usize = 0;
        var total_length: ?usize = null;
        while (true) {
            const n = try sys_net.read(self.socket, self.buf[pos..]);
            if (n == 0) {
                return if (pos == self.buf.len) error.MessageTooLarge else error.NoMoreData;
            }
            pos += n;
            const response = self.buf[0..pos];
            if (total_length == null) {
                total_length = try responseLength(response) orelse continue;
            }

            if (total_length) |tl| {
                if (pos == tl) {
                    return response;
                }
                if (pos > tl) {
                    return error.DataExceedsContentLength;
                }
            }
        }
    }

    // Reads until the server closes the connection, for responses larger
    // than buf (e.g. /json/protocol).
    fn httpRequestAlloc(self: *TestClient, req: []const u8) ![]const u8 {
        try sys_net.writeAll(self.socket, req);

        var response: std.ArrayList(u8) = .empty;
        defer response.deinit(testing.allocator);
        var total_length: ?usize = null;
        while (true) {
            const n = try sys_net.read(self.socket, &self.buf);
            if (n == 0) {
                return error.NoMoreData;
            }
            try response.appendSlice(testing.allocator, self.buf[0..n]);
            if (total_length == null) {
                total_length = try responseLength(response.items) orelse continue;
            }
            if (response.items.len >= total_length.?) {
                return response.toOwnedSlice(testing.allocator);
            }
        }
    }

    // Header + Content-Length once the header block is complete, else null.
    // The server keeps HTTP/1.1 connections open, so EOF never marks the end
    // of a response.
    fn responseLength(response: []const u8) !?usize {
        const header_end = std.mem.find(u8, response, "\r\n\r\n") orelse return null;
        const header = response[0 .. header_end + 4];

        const cl_header = "Content-Length: ";
        const start = (std.mem.find(u8, header, cl_header) orelse return header.len) + cl_header.len;
        const end = std.mem.findScalarPos(u8, header, start, '\r') orelse {
            return error.InvalidContentLength;
        };
        const cl = std.fmt.parseInt(usize, header[start..end], 10) catch {
            return error.InvalidContentLength;
        };
        return cl + header.len;
    }

    fn upgradeRequest(self: *TestClient, path: []const u8) ![]const u8 {
        var request_buf: [256]u8 = undefined;
        const request = try std.mem.print(&request_buf, "GET {s}   HTTP/1.1\r\n" ++
            "Connection: upgrade\r\n" ++
            "Upgrade: websocket\r\n" ++
            "sec-websocket-version:13\r\n" ++
            "sec-websocket-key: this is my key\r\n" ++
            "Custom:  Header-Value\r\n\r\n", .{path});
        return self.httpRequest(request);
    }

    fn handshake(self: *TestClient, path: []const u8) !void {
        const res = try self.upgradeRequest(path);
        try testing.expectEqual("HTTP/1.1 101 Switching Protocols\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: upgrade\r\n" ++
            "Sec-Websocket-Accept: flzHu2DevQ2dSCSVqKSii5e9C2o=\r\n\r\n", res);
    }

    // client->server frames must be masked; a zero mask leaves the payload
    // bytes unchanged.
    fn bidiCommand(self: *TestClient, payload: []const u8) !void {
        var frame: [1024]u8 = undefined;
        frame[0] = 129; // fin | text
        var header_len: usize = 2;
        if (payload.len <= 125) {
            frame[1] = 128 | @as(u8, @intCast(payload.len));
        } else {
            frame[1] = 128 | 126;
            std.mem.writeInt(u16, frame[2..4], @intCast(payload.len), .big);
            header_len = 4;
        }
        @memset(frame[header_len..][0..4], 0);
        @memcpy(frame[header_len + 4 ..][0..payload.len], payload);
        try sys_net.writeAll(self.socket, frame[0 .. header_len + 4 + payload.len]);
    }

    fn readWebsocketMessage(self: *TestClient) !?WS.Message {
        while (true) {
            // two frames can arrive in one read; drain buffered ones first
            if (try self.reader.next()) |msg| {
                return msg;
            }
            const n = try sys_net.read(self.socket, self.reader.readBuf());
            if (n == 0) {
                return error.Closed;
            }
            self.reader.len += n;
        }
    }
};

// A server of our own, bound to an ephemeral port and never run(): these
// tests drive its handlers by hand to reproduce what one event batch does.
// The real test server is shared and can't be torn down.
const LoopTest = struct {
    server: *Server,
    address: sys_net.IpAddress,

    fn init() !LoopTest {
        const server = try Server.init(testing.test_app, .{ .ip = .{ .ip4 = .loopback(0) } });
        errdefer server.deinit();
        server.protocols = .{ .cdp = true, .webdriver = true };
        // run() does this; runOnce() on its own would never see an accept
        try server.io_engine.monitorListener(server.listener);

        return .{ .server = server, .address = try sys_net.boundAddress(server.listener) };
    }

    fn deinit(self: *LoopTest) void {
        self.server.deinit();
    }

    fn expectResponse(self: *const LoopTest, client: posix.socket_t, prefix: []const u8) !void {
        _ = self;
        var buf: [512]u8 = undefined;
        const n = try sys_net.read(client, &buf);
        try testing.expect(std.mem.startsWith(u8, buf[0..n], prefix));
    }

    // Connects a client and runs the accept the loop would have run,
    // returning the client's end and the Connection the loop now owns.
    fn accept(self: *LoopTest) !struct { posix.socket_t, *Connection } {
        // needs poll, in pollReadable
        if (is_windows) return error.SkipZigTest;

        const client = try sys_net.connect(&self.address);
        errdefer sys_net.close(client);
        // never block the suite on a response that isn't coming
        const timeout = std.mem.toBytes(posix.timeval{ .sec = 5, .usec = 0 });
        try posix.setsockopt(client, posix.SOL.SOCKET, posix.SO.RCVTIMEO, &timeout);

        const before = self.server.http_connections.last;
        try pollReadable(self.server.listener);
        try self.server.accept(lp.datetime.milliTimestamp(.boot));

        const node = self.server.http_connections.last orelse return error.NotAccepted;
        if (node == before) {
            return error.NotAccepted;
        }
        return .{ client, @fieldParentPtr("node", node) };
    }

    // macOS delivers loopback traffic asynchronously: right after connect()
    // or write() returns, the peer's accept queue or read buffer can still be
    // empty. Linux processes it inline, so these tests never waited there.
    fn pollReadable(fd: posix.socket_t) !void {
        if (is_windows) return error.SkipZigTest;

        var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&pfd, 1000) == 0) {
            return error.Timeout;
        }
    }
};

// epoll and kqueue both report in the order things became ready, so making the
// deferred event ready first and the socket readable second puts the batch in
// the order that used to be fatal: the recycle before the event that names it.
test "server: a shutdown in the same batch as a readable connection" {
    var lt = try LoopTest.init();
    defer lt.deinit();

    const client, const conn = try lt.accept();
    defer sys_net.close(client);

    // shutdown first...
    lt.server.shutdown();
    // ...then the request, so it lands behind it in the batch
    try sys_net.writeAll(client, "GET /json/version HTTP/1.1\r\n\r\n");
    try LoopTest.pollReadable(conn.socket);

    // beginShutdown drops every http connection, so running it where it
    // arrived left the rest of the batch pointing at a recycled (or freed)
    // Connection. The request has to be answered first.
    try testing.expectEqual(false, lt.server.runOnce());
    try lt.expectResponse(client, "HTTP/1.1 200 OK\r\n");
    try testing.expect(lt.server.shutdown_begun);
}

test "server: an accept at the connection limit in the same batch as a readable connection" {
    var lt = try LoopTest.init();
    defer lt.deinit();

    const client, const conn = try lt.accept();
    defer sys_net.close(client);

    // one connection, and no room for another: the next accept has to make
    // room by disconnecting an idle connection
    lt.server.max_connections = 1;
    try testing.expectEqual(1, lt.server.liveConnections());

    // the accept first...
    const second = try sys_net.connect(&lt.address);
    defer sys_net.close(second);
    // the listener has to be in the batch too, or runOnce() sees the request
    // alone and saturated() -- the thing under test -- never runs
    try LoopTest.pollReadable(lt.server.listener);
    // ...then the request, so it lands behind it in the batch
    try sys_net.writeAll(client, "GET /json/version HTTP/1.1\r\n\r\n");
    try LoopTest.pollReadable(conn.socket);

    // saturated() picks the idle connection to drop, which is the one the
    // batch is still holding a pointer to. Its request comes first.
    _ = lt.server.runOnce();
    try lt.expectResponse(client, "HTTP/1.1 200 OK\r\n");
}

// Why the ordering matters rather than a flag on the connection: past the
// pool's retain count a release doesn't recycle, it destroys, so a stale
// pointer isn't merely pointing at the wrong client -- it's dangling.
test "server: releasing past the pool's retain destroys the connection" {
    var lt = try LoopTest.init();
    defer lt.deinit();

    const pool = &lt.server.http_connection_pool;
    const retain = pool.retain;

    const clients = try testing.allocator.alloc(posix.socket_t, retain + 1);
    defer testing.allocator.free(clients);
    var doomed: *Connection = undefined;
    for (clients, 0..) |*client, i| {
        client.*, const conn = try lt.accept();
        if (i == clients.len - 1) {
            doomed = conn;
        }
    }
    defer for (clients) |client| sys_net.close(client);
    try testing.expectEqual(retain + 1, pool.live);
    try testing.expectEqual(0, pool.free_count);

    while (lt.server.http_connections.first) |node| {
        http.disconnect(lt.server, @fieldParentPtr("node", node));
    }

    // retain + 1 released but only retain came back, and `doomed` is not among
    // them: it was destroyed, not pooled.
    try testing.expectEqual(0, pool.live);
    try testing.expectEqual(retain, pool.free_count);
    var node = pool.free.first;
    while (node) |n| : (node = n.next) {
        try testing.expect(@as(*Connection, @fieldParentPtr("node", n)) != doomed);
    }
}

test "server: the connection budget is bounded by buffer memory" {
    // whatever NOFILE happens to be, we never sign up for more read buffers
    // than fdBudget's ceiling pays for (kept in step with it by hand). Only
    // the initial size is committed; --cdp-max-http-message-size caps what a
    // request in flight may grow one to, and doesn't enter into the budget.
    const ceiling = 64 * 1024 * 1024;
    const budget = fdBudget(testing.test_app.config);
    try testing.expect(budget * http.INITIAL_BUFFER_SIZE <= ceiling);
    try testing.expect(budget >= 8);
}

test "server: accepted sockets get TCP keepalive" {
    var lt = try LoopTest.init();
    defer lt.deinit();

    const client, const conn = try lt.accept();
    defer sys_net.close(client);

    // Driver.tick leans on this for liveness: without it a peer that goes
    // away without a FIN holds a worker and a connection slot forever.
    var value: c_int = 0;
    var len: posix.socklen_t = @sizeOf(c_int);
    try testing.expectEqual(0, std.c.getsockopt(conn.socket, posix.SOL.SOCKET, posix.SO.KEEPALIVE, &value, &len));
    // BSD reports the option bit (8), Linux reports 1
    try testing.expect(value != 0);

    http.disconnect(lt.server, conn);
}

test "server: --cdp-max-http-message-size is a limit, not an allocation" {
    // the pool is built in Server.init, so this has to move first
    const opts = &testing.test_config.mode.serve;
    const original = opts.cdp_max_http_message_size;
    defer opts.cdp_max_http_message_size = original;
    opts.cdp_max_http_message_size = 512 * 1024;

    var lt = try LoopTest.init();
    defer lt.deinit();

    const client, const conn = try lt.accept();
    defer sys_net.close(client);

    // a connection costs the initial buffer whatever the limit is; only a
    // request that needs the room grows it
    try testing.expectEqual(http.INITIAL_BUFFER_SIZE, conn.buffer.buf.len);
    try testing.expectEqual(512 * 1024, conn.buffer.max);

    http.disconnect(lt.server, conn);
}

test "server: http connections stay ordered by deadline" {
    var lt = try LoopTest.init();
    defer lt.deinit();

    // A connects and completes a request, so it gets the served deadline...
    const client_a, const conn_a = try lt.accept();
    defer sys_net.close(client_a);
    try sys_net.writeAll(client_a, "GET /json/version HTTP/1.1\r\n\r\n");
    try LoopTest.pollReadable(conn_a.socket);
    const readable: IOEvent.ReadWrite = .{ .target = .{ .http = conn_a }, .readable = true, .writable = false, .hangup = false };
    http.processEvent(lt.server, conn_a, readable, lp.datetime.milliTimestamp(.boot));

    // ...and B connects after it, so it sits behind A in the list.
    const client_b, const conn_b = try lt.accept();
    defer sys_net.close(client_b);

    // run() reads the wait timeout off the head and the eviction sweep stops
    // at the first unexpired entry, so a later node may never hold an earlier
    // deadline.
    var node = lt.server.http_connections.first;
    var previous: u64 = 0;
    while (node) |n| : (node = n.next) {
        const conn: *Connection = @fieldParentPtr("node", n);
        try testing.expect(conn.deadline >= previous);
        previous = conn.deadline;
    }

    http.disconnect(lt.server, conn_a);
    http.disconnect(lt.server, conn_b);
}

test "server: unix listener accepts a client and removes owned socket on shutdown" {
    if (is_windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const absolute_dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(absolute_dir);
    const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/cdp.sock", .{absolute_dir}, 0);
    defer testing.allocator.free(path);

    const server = try Server.init(testing.test_app, .{ .unix = path });
    var live = true;
    defer if (live) server.deinit();
    try testing.expectEqual(0, std.c.access(path.ptr, 0));
    try testing.expect(std.mem.indexOf(u8, server.json_version_response, "\"ws+unix://") != null);
    try testing.expectError(error.AddressInUse, Server.init(testing.test_app, .{ .unix = path }));
    try server.io_engine.monitorListener(server.listener);

    const client = try sys_net.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    defer sys_net.close(client);
    var address: posix.sockaddr.un = std.mem.zeroes(posix.sockaddr.un);
    address.family = posix.AF.UNIX;
    @memcpy(address.path[0..path.len], path);
    try testing.expectEqual(0, std.c.connect(client, @ptrCast(&address), @intCast(@offsetOf(posix.sockaddr.un, "path") + path.len + 1)));
    try server.accept(lp.datetime.milliTimestamp(.boot));
    try testing.expect(server.http_connections.first != null);

    // There's no name to rebind on a unix socket, and its clients (curl
    // --unix-socket, for one) send the bare `Host: localhost` that the TCP
    // listener refuses.
    const conn: *Connection = @fieldParentPtr("node", server.http_connections.first.?);
    const timeout = std.mem.toBytes(posix.timeval{ .sec = 5, .usec = 0 });
    try posix.setsockopt(client, posix.SOL.SOCKET, posix.SO.RCVTIMEO, &timeout);
    try sys_net.writeAll(client, "GET /json/version HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try LoopTest.pollReadable(conn.socket);
    _ = server.runOnce();
    var buf: [512]u8 = undefined;
    const n = try posix.read(client, &buf);
    try testing.expect(std.mem.startsWith(u8, buf[0..n], "HTTP/1.1 200 OK\r\n"));

    server.deinit();
    live = false;
    try testing.expect(std.c.access(path.ptr, 0) != 0);
}
