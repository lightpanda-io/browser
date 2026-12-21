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

//! Implements utilities for kernel32.
//! _Ziggifies_ here and there but not necessarily.

const std = @import("std");
const windows = std.os.windows;

/// A child process created with handle inheritance gets the handle.
pub const HANDLE_FLAG_INHERIT: windows.DWORD = 0x1;
/// `CloseHandle` doesn't close the handle.
pub const HANDLE_FLAG_PROTECT_FROM_CLOSE: windows.DWORD = 0x2;

/// Sets the `HANDLE_FLAG_*` flags of `mask` to what they are in `flags`,
/// leaving the others of the handle as they are.
///
/// Returns `.FALSE` on failure; see `GetLastError`.
///
/// https://learn.microsoft.com/en-us/windows/win32/api/handleapi/nf-handleapi-sethandleinformation
pub extern "kernel32" fn SetHandleInformation(handle: windows.HANDLE, mask: windows.DWORD, flags: windows.DWORD) callconv(.winapi) windows.BOOL;

/// CTRL+C, from the keyboard or `GenerateConsoleCtrlEvent`.
pub const CTRL_C_EVENT: windows.DWORD = 0;
/// CTRL+BREAK, from the keyboard or `GenerateConsoleCtrlEvent`.
pub const CTRL_BREAK_EVENT: windows.DWORD = 1;
/// The console is being closed. The process is terminated once the
/// handler returns, or after a timeout.
pub const CTRL_CLOSE_EVENT: windows.DWORD = 2;
/// The user is logging off. Only services receive this.
pub const CTRL_LOGOFF_EVENT: windows.DWORD = 5;
/// The system is shutting down. Only services receive this.
pub const CTRL_SHUTDOWN_EVENT: windows.DWORD = 6;

/// An application-defined function used with `SetConsoleCtrlHandler`. The
/// system calls it on a new thread of the process for each control signal,
/// with one of the `CTRL_*_EVENT` values.
///
/// Return `.TRUE` if the signal is handled. Returning `.FALSE` passes it to the
/// next handler in the list; the default handler calls `ExitProcess`.
///
/// https://learn.microsoft.com/en-us/windows/console/handlerroutine
pub const HandlerRoutine = *const fn (ctrl_type: windows.DWORD) callconv(.winapi) windows.BOOL;

/// Adds or removes an application-defined HandlerRoutine function from the list
/// of handler functions for the calling process.
///
/// If no handler function is specified, the function sets an inheritable
/// attribute that determines whether the calling process ignores CTRL+C signals.
///
/// Returns `.FALSE` on failure; see `GetLastError`.
///
/// https://learn.microsoft.com/en-us/windows/console/setconsolectrlhandler
pub extern "kernel32" fn SetConsoleCtrlHandler(handler_routine: ?HandlerRoutine, add: windows.BOOL) callconv(.winapi) windows.BOOL;

/// Corners of a rectangle of console cells, both inclusive.
pub const SMALL_RECT = extern struct {
    Left: windows.SHORT,
    Top: windows.SHORT,
    Right: windows.SHORT,
    Bottom: windows.SHORT,
};

/// State of a console screen buffer. `dwSize` is the whole buffer, scrollback
/// included; `srWindow` is the part of it on screen.
pub const CONSOLE_SCREEN_BUFFER_INFO = extern struct {
    dwSize: windows.COORD,
    dwCursorPosition: windows.COORD,
    wAttributes: windows.WORD,
    srWindow: SMALL_RECT,
    dwMaximumWindowSize: windows.COORD,
};

/// Retrieves the state of the screen buffer behind a console output handle.
///
/// Returns `.FALSE` on failure, as for a handle that isn't a console; see
/// `GetLastError`.
///
/// https://learn.microsoft.com/en-us/windows/console/getconsolescreenbufferinfo
pub extern "kernel32" fn GetConsoleScreenBufferInfo(console_output: windows.HANDLE, info: *CONSOLE_SCREEN_BUFFER_INFO) callconv(.winapi) windows.BOOL;
