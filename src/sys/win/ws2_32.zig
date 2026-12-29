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

//! Implements utilities for ws2_32 (Winsock).
//! _Ziggifies_ here and there but not necessarily.

const std = @import("std");
const windows = std.os.windows;

/// A socket descriptor. Winsock declares it as `UINT_PTR`; it's a `HANDLE`
/// here to be the same type as `std.posix.socket_t`.
pub const SOCKET = windows.HANDLE;
/// Not a socket.
pub const INVALID_SOCKET: SOCKET = windows.INVALID_HANDLE_VALUE;
/// What Winsock functions returning an `INT` return on failure.
pub const SOCKET_ERROR: windows.INT = -1;

/// Winsock declares address lengths as a signed `INT`; they're never negative.
pub const socklen_t = windows.ws2_32.socklen_t;
pub const sockaddr = windows.ws2_32.sockaddr;

/// Reserved; always 0.
pub const GROUP = windows.ws2_32.GROUP;

/// Levels of `setsockopt` and `getsockopt`.
pub const SOL = windows.ws2_32.SOL;
/// Options of the `SOL.SOCKET` level.
pub const SO = windows.ws2_32.SO;

/// What `WSAGetLastError` returns, winerror.h. Winsock has its own codes;
/// they're not `errno` values and `std.os.windows.Win32Error` doesn't name
/// them.
pub const WinsockError = enum(windows.INT) {
    WSA_INVALID_HANDLE = 6,
    WSA_INVALID_PARAMETER = 87,
    WSA_OPERATION_ABORTED = 995,
    WSA_IO_INCOMPLETE = 996,
    WSA_IO_PENDING = 997,
    WSAEINTR = 10004,
    WSAEBADF = 10009,
    WSAEACCES = 10013,
    WSAEFAULT = 10014,
    WSAEINVAL = 10022,
    WSAEMFILE = 10024,
    WSAEWOULDBLOCK = 10035,
    WSAEINPROGRESS = 10036,
    WSAEALREADY = 10037,
    WSAENOTSOCK = 10038,
    WSAEDESTADDRREQ = 10039,
    WSAEMSGSIZE = 10040,
    WSAEPROTOTYPE = 10041,
    WSAENOPROTOOPT = 10042,
    WSAEPROTONOSUPPORT = 10043,
    WSAEOPNOTSUPP = 10045,
    WSAEAFNOSUPPORT = 10047,
    WSAEADDRINUSE = 10048,
    WSAEADDRNOTAVAIL = 10049,
    WSAENETDOWN = 10050,
    WSAENETUNREACH = 10051,
    WSAENETRESET = 10052,
    WSAECONNABORTED = 10053,
    WSAECONNRESET = 10054,
    WSAENOBUFS = 10055,
    WSAEISCONN = 10056,
    WSAENOTCONN = 10057,
    WSAESHUTDOWN = 10058,
    WSAETIMEDOUT = 10060,
    WSAECONNREFUSED = 10061,
    WSAEHOSTUNREACH = 10065,
    WSAEPROCLIM = 10067,
    WSASYSNOTREADY = 10091,
    WSAVERNOTSUPPORTED = 10092,
    WSANOTINITIALISED = 10093,
    WSAEDISCON = 10101,
    _,
};

/// Returns why the last Winsock call of this thread failed. Only meaningful
/// right after a call that reported a failure.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-wsagetlasterror
pub extern "ws2_32" fn WSAGetLastError() callconv(.winapi) WinsockError;

const WSADESCRIPTION_LEN = 256;
const WSASYS_STATUS_LEN = 128;

/// Details of the Winsock implementation, filled by `WSAStartup`. The fields
/// are ordered differently on 32-bit Windows.
pub const WSADATA = if (@sizeOf(usize) == @sizeOf(u64))
    extern struct {
        wVersion: windows.WORD,
        wHighVersion: windows.WORD,
        iMaxSockets: u16,
        iMaxUdpDg: u16,
        lpVendorInfo: ?*u8,
        szDescription: [WSADESCRIPTION_LEN + 1]u8,
        szSystemStatus: [WSASYS_STATUS_LEN + 1]u8,
    }
else
    extern struct {
        wVersion: windows.WORD,
        wHighVersion: windows.WORD,
        szDescription: [WSADESCRIPTION_LEN + 1]u8,
        szSystemStatus: [WSASYS_STATUS_LEN + 1]u8,
        iMaxSockets: u16,
        iMaxUdpDg: u16,
        lpVendorInfo: ?*u8,
    };

/// Initiates use of Winsock by the process; every other function here fails
/// with `WSANOTINITIALISED` before it. `version` is the highest one the
/// caller can use, minor in the high byte: `0x0202` for 2.2.
///
/// Can be called more than once; each success needs a `WSACleanup`.
///
/// Returns 0, or the error itself on failure, as an integer:
/// `WSAGetLastError` can't be used yet.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-wsastartup
pub extern "ws2_32" fn WSAStartup(version: windows.WORD, data: *WSADATA) callconv(.winapi) windows.INT;

/// Ends use of Winsock, once it's called as many times as `WSAStartup`.
///
/// Returns `SOCKET_ERROR` on failure; see `WSAGetLastError`.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-wsacleanup
pub extern "ws2_32" fn WSACleanup() callconv(.winapi) windows.INT;

/// Describes a transport protocol; from `WSAEnumProtocolsW` or
/// `WSADuplicateSocketW`. Left opaque, we only pass null for it.
pub const WSAPROTOCOL_INFOW = opaque {};

// Flags of `WSASocketW`, winsock2.h.

/// The socket supports overlapped I/O. What `socket` always sets.
///
/// Without it, calls on the socket and on those accepted from it run one at a
/// time: while a thread is blocked in one, even `closesocket` waits for it.
pub const WSA_FLAG_OVERLAPPED: windows.DWORD = 0x01;
/// Child processes don't inherit the socket; analogue of `SOCK_CLOEXEC`.
pub const WSA_FLAG_NO_HANDLE_INHERIT: windows.DWORD = 0x80;

/// Creates a socket.
///
/// `af`, `type` and `protocol` take the same `AF`, `SOCK` and `IPPROTO`
/// values as `socket`. `flags` holds `WSA_FLAG_*`.
///
/// Returns `INVALID_SOCKET` on failure; see `WSAGetLastError`.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-wsasocketw
pub extern "ws2_32" fn WSASocketW(
    af: windows.INT,
    @"type": windows.INT,
    protocol: windows.INT,
    protocol_info: ?*WSAPROTOCOL_INFOW,
    g: GROUP,
    flags: windows.DWORD,
) callconv(.winapi) SOCKET;

/// Closes a socket. A socket isn't closed with `CloseHandle` or `NtClose`,
/// which leave what Winsock keeps for it behind.
///
/// Returns `SOCKET_ERROR` on failure; see `WSAGetLastError`.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-closesocket
pub extern "ws2_32" fn closesocket(s: SOCKET) callconv(.winapi) windows.INT;

/// Associates a local address with a socket. `name_len` is the size of what
/// `name` points to.
///
/// Returns `SOCKET_ERROR` on failure; see `WSAGetLastError`. An address
/// that's taken is `WSAEADDRINUSE`, or `WSAEACCES` if its owner has set
/// `SO_EXCLUSIVEADDRUSE` and this socket `SO_REUSEADDR`.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-bind
pub extern "ws2_32" fn bind(s: SOCKET, name: *const sockaddr, name_len: socklen_t) callconv(.winapi) windows.INT;

/// Places a bound socket in a state in which it is listening for incoming
/// connections. `backlog` is how many of them can wait to be accepted.
///
/// Returns `SOCKET_ERROR` on failure; see `WSAGetLastError`.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-listen
pub extern "ws2_32" fn listen(s: SOCKET, backlog: windows.INT) callconv(.winapi) windows.INT;

/// Establishes a connection to the address `name` points to, `name_len`
/// being its size.
///
/// Returns `SOCKET_ERROR` on failure; see `WSAGetLastError`. On a
/// non-blocking socket that's `WSAEWOULDBLOCK` while the connection is being
/// made; the socket turns writable once it is.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-connect
pub extern "ws2_32" fn connect(s: SOCKET, name: *const sockaddr, name_len: socklen_t) callconv(.winapi) windows.INT;

/// Retrieves the local address of a socket. `name_len` holds the size of
/// what `name` points to, then the size of the address written.
///
/// Returns `SOCKET_ERROR` on failure; see `WSAGetLastError`. A socket that
/// isn't bound is `WSAEINVAL`.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-getsockname
pub extern "ws2_32" fn getsockname(s: SOCKET, name: *sockaddr, name_len: *socklen_t) callconv(.winapi) windows.INT;

/// Sets a socket option. `level` is one of `SOL` or an `IPPROTO`, and
/// `opt_val` points to `opt_len` bytes holding the value.
///
/// A socket `accept` or `WSAAccept` returns starts with its listener's
/// options.
///
/// Returns `SOCKET_ERROR` on failure; see `WSAGetLastError`.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-setsockopt
pub extern "ws2_32" fn setsockopt(
    s: SOCKET,
    level: windows.INT,
    opt_name: windows.INT,
    opt_val: ?[*]const u8,
    opt_len: socklen_t,
) callconv(.winapi) windows.INT;

/// Retrieves a socket option. `opt_len` holds the size of what `opt_val`
/// points to, then the size of the value written.
///
/// Returns `SOCKET_ERROR` on failure; see `WSAGetLastError`.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-getsockopt
pub extern "ws2_32" fn getsockopt(
    s: SOCKET,
    level: windows.INT,
    opt_name: windows.INT,
    opt_val: [*]u8,
    opt_len: *socklen_t,
) callconv(.winapi) windows.INT;

// What to disable with `shutdown`, winsock2.h.

/// Receives. The same value as `SHUT_RD`.
pub const SD_RECEIVE: windows.INT = 0;
/// Sends. The same value as `SHUT_WR`.
pub const SD_SEND: windows.INT = 1;
/// Both. The same value as `SHUT_RDWR`.
pub const SD_BOTH: windows.INT = 2;

/// Disables sends or receives on a socket; `how` is one of `SD_*`. Doesn't
/// close it.
///
/// Returns `SOCKET_ERROR` on failure; see `WSAGetLastError`.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-shutdown
pub extern "ws2_32" fn shutdown(s: SOCKET, how: windows.INT) callconv(.winapi) windows.INT;

// Commands of `ioctlsocket`, winsock2.h.

/// Sets the socket non-blocking if the argument is nonzero, blocking if 0.
/// A socket `accept` or `WSAAccept` returns starts in its listener's mode.
///
/// There's no command to read the mode back.
pub const FIONBIO: windows.LONG = @bitCast(@as(u32, 0x8004667e));
/// Gets how many bytes can be read from the socket without blocking.
pub const FIONREAD: windows.LONG = 0x4004667f;

/// Controls the I/O mode of a socket. `arg` is the input of `cmd`, the
/// output, or both.
///
/// Returns `SOCKET_ERROR` on failure; see `WSAGetLastError`.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-ioctlsocket
pub extern "ws2_32" fn ioctlsocket(s: SOCKET, cmd: windows.LONG, arg: *windows.ULONG) callconv(.winapi) windows.INT;

/// A buffer of `len` bytes.
pub const WSABUF = extern struct {
    len: windows.ULONG,
    buf: ?[*]u8,
};

/// Quality of service parameters. Left opaque, we don't read them.
pub const QOS = opaque {};

// What `ConditionProc` returns, winsock2.h.

/// Accept the connection.
pub const CF_ACCEPT: windows.INT = 0;
/// Reject the connection.
pub const CF_REJECT: windows.INT = 1;
/// Leave the connection in the queue. `WSAAccept` fails with `WSATRY_AGAIN`.
pub const CF_DEFER: windows.INT = 2;

/// An application-defined function used with `WSAAccept`, called on the
/// accepting thread before the connection is accepted. `caller_id` holds the
/// peer's address, `callee_id` the local one, and `callback_data` is what
/// `WSAAccept` was given.
///
/// Return one of the `CF_*` values.
pub const ConditionProc = *const fn (
    caller_id: ?*WSABUF,
    caller_data: ?*WSABUF,
    sqos: ?*QOS,
    gqos: ?*QOS,
    callee_id: ?*WSABUF,
    callee_data: ?*WSABUF,
    g: ?*GROUP,
    callback_data: windows.DWORD_PTR,
) callconv(.winapi) windows.INT;

/// Accepts a connection on a listening socket; with no `condition`, same as
/// `accept`. The peer's address is written to `addr` if it's given, and
/// `addr_len` must then hold its size.
///
/// There are no flags to pass: the returned socket is in the same blocking
/// mode as `s`, and is inheritable by child processes.
///
/// Returns `INVALID_SOCKET` on failure; see `WSAGetLastError`.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-wsaaccept
pub extern "ws2_32" fn WSAAccept(
    s: SOCKET,
    addr: ?*sockaddr,
    addr_len: ?*socklen_t,
    condition: ?ConditionProc,
    callback_data: windows.DWORD_PTR,
) callconv(.winapi) SOCKET;

/// State of an overlapped operation. Left opaque, we only pass null for it.
pub const OVERLAPPED = opaque {};

/// Receives data from a connected socket into `buffers`, filling them in
/// order. `flags` holds `MSG_*` flags going in and coming out.
///
/// With no `overlapped`, it's `recv`: `bytes_received` must be given, and
/// getting 0 bytes means the peer is done sending.
///
/// Returns `SOCKET_ERROR` on failure; see `WSAGetLastError`. On a
/// non-blocking socket with nothing to read that's `WSAEWOULDBLOCK`.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-wsarecv
pub extern "ws2_32" fn WSARecv(
    s: SOCKET,
    buffers: [*]WSABUF,
    buffer_count: windows.DWORD,
    bytes_received: ?*windows.DWORD,
    flags: *windows.DWORD,
    overlapped: ?*OVERLAPPED,
    completion_routine: ?*anyopaque,
) callconv(.winapi) windows.INT;

/// Sends the data of `buffers`, in order, on a connected socket. The buffers
/// aren't written to; `@constCast` what goes in `WSABUF.buf`.
///
/// With no `overlapped`, it's `send`: `bytes_sent` must be given, and can
/// come back less than what `buffers` hold.
///
/// Returns `SOCKET_ERROR` on failure; see `WSAGetLastError`. On a
/// non-blocking socket whose send buffer is full that's `WSAEWOULDBLOCK`.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-wsasend
pub extern "ws2_32" fn WSASend(
    s: SOCKET,
    buffers: [*]WSABUF,
    buffer_count: windows.DWORD,
    bytes_sent: ?*windows.DWORD,
    flags: windows.DWORD,
    overlapped: ?*OVERLAPPED,
    completion_routine: ?*anyopaque,
) callconv(.winapi) windows.INT;

/// Normal data can be read without blocking. On a listening socket, a
/// connection can be accepted.
pub const POLLRDNORM: windows.SHORT = 0x0100;
/// Priority band (out-of-band) data can be read without blocking.
pub const POLLRDBAND: windows.SHORT = 0x0200;
pub const POLLIN: windows.SHORT = POLLRDNORM | POLLRDBAND;
/// Not supported by Winsock; requesting it fails with `WSAEINVAL`.
pub const POLLPRI: windows.SHORT = 0x0400;
/// Normal data can be written without blocking. Also reported when a
/// non-blocking connect completes.
pub const POLLWRNORM: windows.SHORT = 0x0010;
pub const POLLOUT: windows.SHORT = POLLWRNORM;
/// Not supported by Winsock; requesting it fails with `WSAEINVAL`.
pub const POLLWRBAND: windows.SHORT = 0x0020;

// These are only reported in `revents`; requesting them in `events` fails
// with `WSAEINVAL`.

/// An error has occurred.
pub const POLLERR: windows.SHORT = 0x0001;
/// A stream-oriented connection was either disconnected or aborted.
pub const POLLHUP: windows.SHORT = 0x0002;
/// `fd` is not a socket.
pub const POLLNVAL: windows.SHORT = 0x0004;

/// A socket for `WSAPoll` to query, along with what to query it for.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/ns-winsock2-wsapollfd
pub const WSAPOLLFD = extern struct {
    /// The socket to query. An `INVALID_SOCKET` entry is not queried: its
    /// `revents` becomes `POLLNVAL` and `WSAPoll` doesn't count it.
    fd: SOCKET,
    /// The `POLL*` flags to query for.
    events: windows.SHORT,
    /// The `POLL*` flags that hold for `fd`, set by `WSAPoll`.
    revents: windows.SHORT,
};

/// Determines the status of one or more sockets.
///
/// `timeout` is in milliseconds; negative waits indefinitely and 0 returns
/// immediately.
///
/// Returns how many entries of `fd_array` have a nonzero `revents`, 0 if the
/// timeout expired first, or `SOCKET_ERROR` on failure; see `WSAGetLastError`
/// (what `GetLastError` returns too).
///
/// https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-wsapoll
pub extern "ws2_32" fn WSAPoll(fd_array: [*]WSAPOLLFD, fds: windows.ULONG, timeout: windows.INT) callconv(.winapi) windows.INT;
