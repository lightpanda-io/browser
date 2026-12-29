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

//! Implements utilities for Windows Native API.
//! _Ziggifies_ here and there but not necessarily.

const std = @import("std");
const windows = std.os.windows;
const ntdll = windows.ntdll;

/// Returns stdin HANDLE.
pub fn stdin() windows.HANDLE {
    return windows.peb().ProcessParameters.hStdInput;
}

/// Returns stdout HANDLE.
pub fn stdout() windows.HANDLE {
    return windows.peb().ProcessParameters.hStdOutput;
}

/// Returns stderr HANDLE.
pub fn stderr() windows.HANDLE {
    return windows.peb().ProcessParameters.hStdError;
}

// Mode flags of a console input handle, consoleapi.h. The same bits mean
// something else on a screen buffer handle, see the output flags below.

/// Ctrl+C is a control event instead of a byte.
pub const ENABLE_PROCESSED_INPUT: windows.DWORD = 0x0001;
/// Reads return whole lines.
pub const ENABLE_LINE_INPUT: windows.DWORD = 0x0002;
/// Only valid along with `ENABLE_LINE_INPUT`.
pub const ENABLE_ECHO_INPUT: windows.DWORD = 0x0004;
pub const ENABLE_WINDOW_INPUT: windows.DWORD = 0x0008;
pub const ENABLE_MOUSE_INPUT: windows.DWORD = 0x0010;
pub const ENABLE_INSERT_MODE: windows.DWORD = 0x0020;
pub const ENABLE_QUICK_EDIT_MODE: windows.DWORD = 0x0040;
pub const ENABLE_EXTENDED_FLAGS: windows.DWORD = 0x0080;
pub const ENABLE_AUTO_POSITION: windows.DWORD = 0x0100;
/// Keys arrive as escape sequences.
pub const ENABLE_VIRTUAL_TERMINAL_INPUT: windows.DWORD = 0x0200;

// Mode flags of a console screen buffer handle, consoleapi.h.

pub const ENABLE_PROCESSED_OUTPUT: windows.DWORD = 0x0001;
pub const ENABLE_WRAP_AT_EOL_OUTPUT: windows.DWORD = 0x0002;
/// Escape sequences are interpreted.
pub const ENABLE_VIRTUAL_TERMINAL_PROCESSING: windows.DWORD = 0x0004;
pub const DISABLE_NEWLINE_AUTO_RETURN: windows.DWORD = 0x0008;
pub const ENABLE_LVB_GRID_WORLDWIDE: windows.DWORD = 0x0010;

pub const ConsoleModeError = error{NotConsole};

/// What `GetConsoleMode` of kernel32 does anyway. Zig std also does the same,
/// but its covered only in `std.Io`.
///
/// Blocks until the console answers, as `tcgetattr` does.
pub fn getConsoleMode(handle: windows.HANDLE) ConsoleModeError!windows.DWORD {
    var get_mode = windows.CONSOLE.USER_IO.GET_MODE;
    const request = get_mode.request(.{ .handle = handle, .flags = .{ .nonblocking = false } }, 0, .{}, 0, .{});
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    while (true) switch (ntdll.NtDeviceIoControlFile(
        // The console connection; `handle` travels in the request.
        windows.peb().ProcessParameters.ConsoleHandle,
        null, // Event.
        null, // APC callback; only for non-blocking operations.
        null, // APC userdata; ditto.
        &iosb,
        windows.IOCTL.CONDRV.ISSUE_USER_IO,
        &request,
        @sizeOf(@TypeOf(request)),
        null, // The reply lands in `get_mode.Data`.
        0,
    )) {
        .SUCCESS => break,
        .PENDING => unreachable, // Can't get this; not a non-blocking handle.
        .CANCELLED => continue, // Analogue of EINTR.
        else => return error.NotConsole,
    };

    return get_mode.Data;
}

pub const SetConsoleModeError = ConsoleModeError || error{InvalidMode};

/// What the console answers to a mode it refuses: `ERROR_INVALID_PARAMETER`
/// wrapped as an NTSTATUS, not `STATUS_INVALID_PARAMETER`.
const win32_invalid_parameter: windows.NTSTATUS = @fromBackingInt(@intCast(0xC0070057));

/// What `SetConsoleMode` of kernel32 does anyway. `mode` holds input flags
/// for an input handle and output flags for a screen buffer handle.
///
/// Blocks until the console answers, as `tcsetattr` does.
///
/// On `error.InvalidMode` the console may have applied `mode` anyway; set a
/// known good one to undo it.
pub fn setConsoleMode(handle: windows.HANDLE, mode: windows.DWORD) SetConsoleModeError!void {
    var set_mode = windows.CONSOLE.USER_IO.SET_MODE(mode);
    const request = set_mode.request(.{ .handle = handle, .flags = .{ .nonblocking = false } }, 0, .{}, 0, .{});
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    while (true) switch (ntdll.NtDeviceIoControlFile(
        // The console connection; `handle` travels in the request.
        windows.peb().ProcessParameters.ConsoleHandle,
        null, // Event.
        null, // APC callback; only for non-blocking operations.
        null, // APC userdata; ditto.
        &iosb,
        windows.IOCTL.CONDRV.ISSUE_USER_IO,
        &request,
        @sizeOf(@TypeOf(request)),
        null, // Nothing comes back.
        0,
    )) {
        .SUCCESS => return,
        .PENDING => unreachable, // Can't get this; not a non-blocking handle.
        .CANCELLED => continue, // Analogue of EINTR.
        .INVALID_PARAMETER, win32_invalid_parameter => return error.InvalidMode,
        else => return error.NotConsole,
    };
}

pub fn isTty(handle: windows.HANDLE) bool {
    _ = getConsoleMode(handle) catch return false;
    return true;
}

/// Writes bytes to a given handle in synchronous fashion.
pub fn writeAllSync(handle: windows.HANDLE, bytes: []const u8) error{WriteFailed}!void {
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var offset: usize = 0;
    while (offset < bytes.len) {
        const slice = bytes[offset..];
        const rc = ntdll.NtWriteFile(
            handle,
            null, // Event.
            null, // APC callback.
            null, // APC userdata.
            &iosb,
            slice.ptr,
            @intCast(@min(slice.len, std.math.maxInt(windows.ULONG))),
            null, // Byte offset; the handle's current position.
            null, // Key.
        );
        switch (rc) {
            .SUCCESS => {},
            .PENDING => unreachable, // We expect a blocking handle.
            else => return error.WriteFailed,
        }

        offset += iosb.Information;
    }
}

/// Reads from a given handle in synchronous fashion, once. Returns the
/// number of bytes read, which is 0 only for an empty `buffer`.
pub fn readSync(handle: windows.HANDLE, buffer: []u8) error{ ReadFailed, WouldBlock, EndOfStream }!usize {
    if (buffer.len == 0) return 0;

    var iosb: windows.IO_STATUS_BLOCK = undefined;
    const rc = ntdll.NtReadFile(
        handle,
        null, // Event.
        null, // APC callback.
        null, // APC userdata.
        &iosb,
        buffer.ptr,
        @intCast(@min(buffer.len, std.math.maxInt(windows.ULONG))),
        null, // Byte offset; the handle's current position.
        null, // Key.
    );
    switch (rc) {
        .SUCCESS => {},
        .PENDING => return error.WouldBlock,
        // A file's end, and a pipe whose writer is gone.
        .END_OF_FILE, .PIPE_BROKEN => return error.EndOfStream,
        else => return error.ReadFailed,
    }

    // A console's end of input (Ctrl+Z) is a read of no bytes.
    if (iosb.Information == 0) return error.EndOfStream;
    return iosb.Information;
}

/// Resets the connection of a socket, which still has to be closed. Reads and
/// writes on it fail from then on, those already waiting in another thread
/// included; Winsock's `shutdown` leaves these waiting for the peer.
///
/// Winsock has no call for it besides closing with a zero `SO_LINGER`.
///
/// Best effort: a socket that isn't connected is left as it is.
pub fn abortConnection(socket: windows.HANDLE) void {
    const info: windows.AFD.PARTIAL_DISCONNECT_INFO = .{
        .DisconnectMode = .{ .SEND = true, .RECEIVE = true, .ABORTIVE = true },
        .Timeout = -1, // None.
    };
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    switch (ntdll.NtDeviceIoControlFile(
        socket,
        null, // Event.
        null, // APC callback.
        null, // APC userdata.
        &iosb,
        windows.IOCTL.AFD.PARTIAL_DISCONNECT,
        &info,
        @sizeOf(@TypeOf(info)),
        null, // Nothing comes back.
        0,
    )) {
        .PENDING => unreachable, // It starts the reset without waiting for it.
        else => {},
    }
}

/// What `timeBeginPeriod` of winmm does anyway. Both resolutions are in units
/// of 100ns.
extern "ntdll" fn NtSetTimerResolution(
    desired: windows.ULONG,
    set: windows.BOOLEAN,
    current: *windows.ULONG,
) callconv(.winapi) windows.NTSTATUS;

/// Has the timer tick every 1ms for as long as the process lives.
///
/// Sleeps and timed waits only end on a tick, and those are 15.6ms apart by
/// default. That's too coarse for page timers, and for SQLite, which waits for
/// a locked database by sleeping 1ms, 2ms, 5ms...
///
/// Best effort: on failure the default tick stays.
pub fn raiseTimerResolution() void {
    var current: windows.ULONG = undefined;
    _ = NtSetTimerResolution(10_000, .TRUE, &current);
}
