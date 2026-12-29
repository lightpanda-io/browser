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

// Errno-checked wrappers over libc socket primitives. Zig 0.16 removed these
// from std.posix. This is quicker than moving over to std.Io (especially since
// networking is half-baked).

const std = @import("std");
const builtin = @import("builtin");

const c = std.c;
const posix = std.posix;
const native_os = builtin.target.os.tag;
const is_windows = native_os == .windows;

const win = @import("win.zig");
const ws2_32 = win.ws2_32;
const kernel32 = win.kernel32;
const windows = std.os.windows;

pub const socket_t = posix.socket_t;

/// Flags for the type of `socket` and for `accept`, in place of
/// `posix.SOCK.NONBLOCK` and `posix.SOCK.CLOEXEC`: Windows has neither, so
/// the values there are made up and only these two functions know them.
pub const NONBLOCK: u32 = if (is_windows) 0x2_0000 else posix.SOCK.NONBLOCK;
pub const CLOEXEC: u32 = if (is_windows) 0x1_0000 else posix.SOCK.CLOEXEC;
pub const IpAddress = std.Io.net.IpAddress;

/// To call before anything else here, once per process: Windows hands out no
/// socket until Winsock is started. Nothing to do elsewhere.
pub fn startup() !void {
    if (is_windows) {
        var data: ws2_32.WSADATA = undefined;
        // 2.2, the one every Windows we run on has.
        const rc = ws2_32.WSAStartup(0x0202, &data);
        if (rc != 0) {
            // The error itself; WSAGetLastError can't be used yet.
            return switch (@as(ws2_32.WinsockError, @fromBackingInt(rc))) {
                .WSASYSNOTREADY => error.SystemNotAvailable,
                .WSAVERNOTSUPPORTED => error.VersionNotSupported,
                .WSAEPROCLIM => error.ProcessFdQuotaExceeded,
                else => error.Unexpected,
            };
        }
    }
}

/// Pairs with a `startup` that succeeded.
pub fn cleanup() void {
    if (is_windows) {
        _ = ws2_32.WSACleanup();
    }
}

pub fn family(a: *const IpAddress) u32 {
    return switch (a.*) {
        .ip4 => posix.AF.INET,
        .ip6 => posix.AF.INET6,
    };
}

const Sockaddr = struct {
    storage: posix.sockaddr.storage,
    len: posix.socklen_t,

    pub fn ptr(self: *const Sockaddr) *const posix.sockaddr {
        return @ptrCast(&self.storage);
    }
};

pub fn sockaddrFromAddress(a: *const IpAddress) Sockaddr {
    var out: Sockaddr = .{ .storage = undefined, .len = 0 };
    switch (a.*) {
        .ip4 => |ip4| {
            const sa: *posix.sockaddr.in = @ptrCast(@alignCast(&out.storage));
            sa.* = .{
                .port = std.mem.nativeToBig(u16, ip4.port),
                .addr = @bitCast(ip4.bytes),
            };
            out.len = @sizeOf(posix.sockaddr.in);
        },
        .ip6 => |ip6| {
            const sa: *posix.sockaddr.in6 = @ptrCast(@alignCast(&out.storage));
            sa.* = .{
                .port = std.mem.nativeToBig(u16, ip6.port),
                .addr = ip6.bytes,
                .flowinfo = ip6.flow,
                .scope_id = ip6.interface.index,
            };
            out.len = @sizeOf(posix.sockaddr.in6);
        },
    }
    return out;
}

pub fn addressFromSockaddr(addr: *align(4) const posix.sockaddr) IpAddress {
    switch (addr.family) {
        posix.AF.INET => {
            const sa: *const posix.sockaddr.in = @ptrCast(addr);
            return .{ .ip4 = .{
                .bytes = @bitCast(sa.addr),
                .port = std.mem.bigToNative(u16, sa.port),
            } };
        },
        posix.AF.INET6 => {
            const sa: *const posix.sockaddr.in6 = @ptrCast(addr);
            return .{ .ip6 = .{
                .bytes = sa.addr,
                .port = std.mem.bigToNative(u16, sa.port),
                .flow = sa.flowinfo,
                .interface = .{ .index = sa.scope_id },
            } };
        },
        else => unreachable,
    }
}

pub fn socket(domain: u32, socket_type: u32, protocol: u32) !socket_t {
    const flag_bits = NONBLOCK | CLOEXEC;

    if (is_windows) {
        // What socket() always sets.
        var flags: windows.DWORD = ws2_32.WSA_FLAG_OVERLAPPED;
        if (socket_type & CLOEXEC != 0) {
            flags |= ws2_32.WSA_FLAG_NO_HANDLE_INHERIT;
        }
        const sock = ws2_32.WSASocketW(@intCast(domain), @intCast(socket_type & ~flag_bits), @intCast(protocol), null, 0, flags);
        if (sock == ws2_32.INVALID_SOCKET) {
            return wsaError(ws2_32.WSAGetLastError());
        }
        errdefer _ = ws2_32.closesocket(sock);
        if (socket_type & NONBLOCK != 0) {
            try setNonBlocking(sock);
        }
        return sock;
    }

    // Darwin's socket() rejects flag bits in the type argument (its
    // SOCK.NONBLOCK/CLOEXEC are Zig-invented shim values); strip them and
    // apply via fcntl instead. Linux/FreeBSD accept them natively.
    const extra: u32 = if (comptime builtin.target.os.tag.isDarwin()) socket_type & flag_bits else 0;
    const rc = c.socket(domain, socket_type & ~extra, protocol);
    if (rc < 0) {
        return errnoError(c.errno(rc));
    }
    errdefer _ = c.close(rc);
    if (extra & posix.SOCK.NONBLOCK != 0) {
        const fl = try fcntl(rc, posix.F.GETFL, 0);
        _ = try fcntl(rc, posix.F.SETFL, fl | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
    }
    if (extra & posix.SOCK.CLOEXEC != 0) {
        _ = try fcntl(rc, posix.F.SETFD, posix.FD_CLOEXEC);
    }
    return rc;
}

pub fn bind(sock: socket_t, addr: *const posix.sockaddr, len: posix.socklen_t) !void {
    if (is_windows) {
        if (ws2_32.bind(sock, addr, len) == ws2_32.SOCKET_ERROR) {
            return wsaError(ws2_32.WSAGetLastError());
        }
        return;
    }

    const rc = c.bind(sock, addr, len);
    if (rc != 0) {
        return errnoError(c.errno(rc));
    }
}

pub fn listen(sock: socket_t, backlog: u31) !void {
    if (is_windows) {
        if (ws2_32.listen(sock, backlog) == ws2_32.SOCKET_ERROR) {
            return wsaError(ws2_32.WSAGetLastError());
        }
        return;
    }

    const rc = c.listen(sock, backlog);
    if (rc != 0) {
        return errnoError(c.errno(rc));
    }
}

/// On Windows there's no way to read the mode back.
pub fn setNonBlocking(sock: socket_t) !void {
    if (is_windows) {
        var nonblocking: windows.ULONG = 1;
        if (ws2_32.ioctlsocket(sock, ws2_32.FIONBIO, &nonblocking) == ws2_32.SOCKET_ERROR) {
            return wsaError(ws2_32.WSAGetLastError());
        }
        return;
    }

    const flags = try fcntl(sock, posix.F.GETFL, 0);
    _ = try fcntl(sock, posix.F.SETFL, flags | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
}

/// `flags` holds `NONBLOCK` and `CLOEXEC`.
pub fn accept(sock: socket_t, addr: ?*posix.sockaddr, addr_size: ?*posix.socklen_t, flags: u32) !socket_t {
    if (is_windows) {
        const accepted = ws2_32.WSAAccept(sock, addr, addr_size, null, 0);
        if (accepted == ws2_32.INVALID_SOCKET) {
            return switch (ws2_32.WSAGetLastError()) {
                // The peer gave up while waiting in the queue.
                .WSAECONNRESET => error.ConnectionAborted,
                else => |e| wsaError(e),
            };
        }
        errdefer _ = ws2_32.closesocket(accepted);

        // It starts in the listener's mode and inheritable, whatever the
        // listener is.
        if (flags & NONBLOCK != 0) {
            try setNonBlocking(accepted);
        }
        if (flags & CLOEXEC != 0) {
            if (kernel32.SetHandleInformation(accepted, kernel32.HANDLE_FLAG_INHERIT, 0) == .FALSE) {
                return error.Unexpected;
            }
        }
        return accepted;
    }

    const have_accept4 = !(builtin.target.os.tag.isDarwin() or native_os == .windows or native_os == .haiku);

    const accepted_sock: socket_t = while (true) {
        const rc = if (have_accept4)
            c.accept4(sock, addr, addr_size, flags)
        else
            c.accept(sock, addr, addr_size);

        if (rc < 0) {
            switch (c.errno(rc)) {
                .INTR => continue,
                else => |e| return errnoError(e),
            }
        }
        break rc;
    };

    if (have_accept4 == false) {
        errdefer _ = c.close(accepted_sock);
        if (flags & posix.SOCK.NONBLOCK != 0) {
            const fl = try fcntl(accepted_sock, posix.F.GETFL, 0);
            _ = try fcntl(accepted_sock, posix.F.SETFL, fl | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
        }
        if (flags & posix.SOCK.CLOEXEC != 0) {
            _ = try fcntl(accepted_sock, posix.F.SETFD, posix.FD_CLOEXEC);
        }
    }
    return accepted_sock;
}

const ShutdownHow = enum { recv, send, both };

pub fn shutdown(sock: socket_t, how: ShutdownHow) !void {
    if (is_windows) {
        const sd_how = switch (how) {
            .recv => ws2_32.SD_RECEIVE,
            .send => ws2_32.SD_SEND,
            .both => ws2_32.SD_BOTH,
        };
        if (ws2_32.shutdown(sock, sd_how) == ws2_32.SOCKET_ERROR) {
            return wsaError(ws2_32.WSAGetLastError());
        }
        return;
    }

    const c_how: c_int = switch (how) {
        .recv => c.SHUT.RD,
        .send => c.SHUT.WR,
        .both => c.SHUT.RDWR,
    };
    const rc = c.shutdown(sock, c_how);
    if (rc != 0) {
        return errnoError(c.errno(rc));
    }
}

fn getsockname(sock: socket_t, addr: *posix.sockaddr, len: *posix.socklen_t) !void {
    if (is_windows) {
        if (ws2_32.getsockname(sock, addr, len) == ws2_32.SOCKET_ERROR) {
            return wsaError(ws2_32.WSAGetLastError());
        }
        return;
    }

    const rc = c.getsockname(sock, addr, len);
    if (rc != 0) {
        return errnoError(c.errno(rc));
    }
}

pub fn boundAddress(sock: socket_t) !IpAddress {
    var bound: posix.sockaddr.storage = undefined;
    var bound_len: posix.socklen_t = @sizeOf(posix.sockaddr.storage);
    try getsockname(sock, @ptrCast(&bound), &bound_len);
    return addressFromSockaddr(@ptrCast(&bound));
}

pub fn connect(addr: *const IpAddress) !socket_t {
    const sock = try socket(family(addr), posix.SOCK.STREAM, posix.IPPROTO.TCP);
    errdefer close(sock);
    const sa = sockaddrFromAddress(addr);
    if (is_windows) {
        if (ws2_32.connect(sock, sa.ptr(), sa.len) == ws2_32.SOCKET_ERROR) {
            return switch (ws2_32.WSAGetLastError()) {
                .WSAECONNREFUSED => error.ConnectionRefused,
                else => |e| wsaError(e),
            };
        }
        return sock;
    }

    const rc = c.connect(sock, sa.ptr(), sa.len);
    if (rc != 0) {
        return errnoError(c.errno(rc));
    }
    return sock;
}

/// Reads what the socket has, up to `buf.len` bytes. 0 is the end of the
/// stream.
pub fn read(sock: socket_t, buf: []u8) !usize {
    if (is_windows) {
        if (buf.len == 0) return 0;

        var bufs = [_]ws2_32.WSABUF{.{
            .len = @intCast(@min(buf.len, std.math.maxInt(windows.ULONG))),
            .buf = buf.ptr,
        }};
        var received: windows.DWORD = 0;
        var flags: windows.DWORD = 0;
        if (ws2_32.WSARecv(sock, &bufs, bufs.len, &received, &flags, null, null) == ws2_32.SOCKET_ERROR) {
            return switch (ws2_32.WSAGetLastError()) {
                .WSAEWOULDBLOCK => error.WouldBlock,
                .WSAECONNRESET, .WSAECONNABORTED => error.ConnectionResetByPeer,
                // Our own shutdown of the receiving side, which read() takes
                // for the end of the stream.
                .WSAESHUTDOWN => 0,
                else => |e| wsaError(e),
            };
        }
        return received;
    }

    return posix.read(sock, buf);
}

pub fn writeAll(sock: socket_t, bytes: []const u8) !void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        pos += try write(sock, bytes[pos..]);
    }
}

/// The same on every OS, so a caller's `switch` is too. Windows never gives
/// `Interrupted`.
pub const WriteError = error{ WouldBlock, Interrupted, BrokenPipe, ConnectionResetByPeer, Unexpected };

pub fn write(sock: socket_t, bytes: []const u8) WriteError!usize {
    if (is_windows) {
        // Not written to; WSABUF is shared with WSARecv.
        var bufs = [_]ws2_32.WSABUF{.{
            .len = @intCast(@min(bytes.len, std.math.maxInt(windows.ULONG))),
            .buf = @constCast(bytes.ptr),
        }};
        var sent: windows.DWORD = 0;
        if (ws2_32.WSASend(sock, &bufs, bufs.len, &sent, 0, null, null) == ws2_32.SOCKET_ERROR) {
            return switch (ws2_32.WSAGetLastError()) {
                .WSAEWOULDBLOCK => error.WouldBlock,
                .WSAESHUTDOWN => error.BrokenPipe,
                .WSAECONNRESET, .WSAECONNABORTED => error.ConnectionResetByPeer,
                else => error.Unexpected,
            };
        }
        return sent;
    }

    const rc = c.write(sock, bytes.ptr, bytes.len);
    if (rc < 0) {
        return switch (c.errno(rc)) {
            .AGAIN => error.WouldBlock,
            .INTR => error.Interrupted,
            .PIPE => error.BrokenPipe,
            .CONNRESET => error.ConnectionResetByPeer,
            else => |e| posix.unexpectedErrno(e),
        };
    }
    return @intCast(rc);
}

pub fn fcntl(fd: posix.fd_t, cmd: i32, arg: usize) !usize {
    const rc = c.fcntl(fd, @as(c_int, cmd), arg);
    if (rc < 0) {
        return errnoError(c.errno(rc));
    }
    return @intCast(rc);
}

/// Sets a socket option; `value` holds it as the bytes the option takes.
pub fn setsockopt(sock: socket_t, level: i32, option: u32, value: []const u8) !void {
    if (is_windows) {
        if (ws2_32.setsockopt(sock, level, @intCast(option), value.ptr, @intCast(value.len)) == ws2_32.SOCKET_ERROR) {
            return switch (ws2_32.WSAGetLastError()) {
                .WSAENOPROTOOPT => error.InvalidProtocolOption,
                else => |e| wsaError(e),
            };
        }
        return;
    }

    return posix.setsockopt(sock, level, option, value);
}

/// On Windows, only for sockets.
pub fn close(fd: posix.fd_t) void {
    if (is_windows) {
        _ = ws2_32.closesocket(fd);
        return;
    }

    switch (c.errno(c.close(fd))) {
        .BADF => unreachable, // Always a race condition.
        .INTR => {}, // This is still a success. See https://github.com/ziglang/zig/issues/2425
        else => {},
    }
}

pub fn epoll_create1(flags: u32) !i32 {
    const rc = c.epoll_create1(flags);
    return switch (c.errno(rc)) {
        .SUCCESS => return @intCast(rc),
        .INVAL => unreachable,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOMEM => error.SystemResources,
        else => error.Unexpected,
    };
}

pub fn eventfd(initval: u32, flags: u32) !i32 {
    const rc = c.eventfd(initval, flags);
    return switch (c.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .INVAL => unreachable, // invalid parameters
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NODEV => error.SystemResources,
        .NOMEM => error.SystemResources,
        else => error.Unexpected,
    };
}

/// Windows only, in place of an eventfd: `WSAPoll` waits on nothing but
/// sockets. This one is a UDP socket connected to itself, so every `write` to
/// it makes it readable, and datagrams from anyone else are discarded.
///
/// `write` never waits. If the receive buffer is full the datagram is dropped,
/// but then the socket is readable already.
pub fn wakeSocket() !socket_t {
    const sock = try socket(posix.AF.INET, posix.SOCK.DGRAM | NONBLOCK | CLOEXEC, posix.IPPROTO.UDP);
    errdefer close(sock);

    const any_port = sockaddrFromAddress(&.{ .ip4 = .loopback(0) });
    try bind(sock, any_port.ptr(), any_port.len);

    const bound = sockaddrFromAddress(&try boundAddress(sock));
    if (ws2_32.connect(sock, bound.ptr(), bound.len) == ws2_32.SOCKET_ERROR) {
        return wsaError(ws2_32.WSAGetLastError());
    }
    return sock;
}

pub fn epoll_ctl(epfd: i32, op: u32, fd: i32, event: ?*c.epoll_event) !void {
    const rc = c.epoll_ctl(epfd, op, fd, event);
    return switch (c.errno(rc)) {
        .SUCCESS => {},
        .BADF => unreachable, // always a race condition if this happens
        .EXIST => error.FileDescriptorAlreadyPresentInSet,
        .INVAL => unreachable,
        .LOOP => error.OperationCausesCircularLoop,
        .NOENT => error.FileDescriptorNotRegistered,
        .NOMEM => error.SystemResources,
        .NOSPC => error.UserResourceLimitReached,
        .PERM => error.FileDescriptorIncompatibleWithEpoll,
        else => error.Unexpected,
    };
}

pub fn epoll_wait(epfd: i32, events: []c.epoll_event, timeout: i32) usize {
    while (true) {
        // TODO get rid of the @intCast
        const rc = c.epoll_wait(epfd, events.ptr, @intCast(events.len), timeout);
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .BADF => unreachable,
            .FAULT => unreachable,
            .INVAL => unreachable,
            else => unreachable,
        }
    }
}

pub fn kqueue() !i32 {
    const rc = c.kqueue();
    return switch (c.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        else => error.Unexpected,
    };
}

pub fn kevent(kq: i32, changes: []const c.Kevent, events: []c.Kevent, timeout: ?*const c.timespec) !usize {
    while (true) {
        const rc = c.kevent(kq, changes.ptr, @intCast(changes.len), events.ptr, @intCast(events.len), timeout);
        switch (c.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .BADF => unreachable, // always a race condition if this happens
            .FAULT => unreachable,
            .INVAL => unreachable,
            .ACCES => return error.AccessDenied,
            .NOENT => return error.EventNotFound,
            .NOMEM => return error.SystemResources,
            .SRCH => return error.ProcessNotFound,
            else => return error.Unexpected,
        }
    }
}

/// `errnoError` for Windows, giving the same errors for the same causes.
fn wsaError(e: ws2_32.WinsockError) anyerror {
    return switch (e) {
        .WSAEWOULDBLOCK => error.WouldBlock,
        .WSAEACCES => error.AccessDenied,
        .WSAEADDRINUSE => error.AddressInUse,
        .WSAEADDRNOTAVAIL => error.AddressNotAvailable,
        .WSAEINVAL => error.InvalidArgument,
        .WSAEMFILE => error.ProcessFdQuotaExceeded,
        .WSAENOBUFS => error.SystemResources,
        .WSAENOTSOCK => error.NotASocket,
        .WSAENOTCONN => error.SocketNotConnected,
        .WSAECONNABORTED => error.ConnectionAborted,
        else => error.Unexpected,
    };
}

fn errnoError(e: posix.E) anyerror {
    return switch (e) {
        .AGAIN => error.WouldBlock,
        .ACCES => error.AccessDenied,
        .ADDRINUSE => error.AddressInUse,
        .ADDRNOTAVAIL => error.AddressNotAvailable,
        .INVAL => error.InvalidArgument,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => error.SystemResources,
        .NOTSOCK => error.NotASocket,
        .NOTCONN => error.SocketNotConnected,
        .CONNABORTED => error.ConnectionAborted,
        .INTR => error.Interrupted,
        else => posix.unexpectedErrno(e),
    };
}
