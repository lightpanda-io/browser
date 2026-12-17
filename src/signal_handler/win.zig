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

//! This structure processes operating system signals (SIGINT, SIGTERM)
//! and runs callbacks to clean up the system gracefully.
//!
//! Windows version is implemented through `SetConsoleCtrlHandler` API.

const std = @import("std");
const windows = std.os.windows;
const win = @import("../sys/win.zig");
const kernel32 = win.kernel32;
const lp = @import("lightpanda");

const log = lp.log;
const Allocator = std.mem.Allocator;

const SignalHandler = @This();

/// How many termination signals (SIGINT or SIGTERM) the process has received
/// so far.
attempts: u32 = 0,
mutex: std.Io.Mutex = .init,
/// Userdata passed to `handler_function`.
handler_ctx: ?*anyopaque = null,
/// Handler function, set once for a process. Lazily-initialized via `set`.
handler_function: ?*const fn () void = null,
/// Set by long-running interactive modes (e.g. the agent REPL) to opt out
/// of the second-tap hard-exit. Ctrl-C then behaves like Python's REPL:
/// listeners fire, the process never dies from signals — `/quit` exits.
no_hard_exit: bool = false,

var instance: ?*SignalHandler = null;

/// Windows doesn't have POSIX signals. We have console control handlers instead.
pub fn install(arena: Allocator) !void {
    // `instance` must not be initialized when `install` called.
    lp.assert(instance == null, "double signal handler install", .{});

    // Prepare `signal_handler`. Do this first so even that arrives before
    // creation of this won't point to uninitialized area.
    const signal_handler = try arena.create(SignalHandler);
    errdefer arena.destroy(signal_handler);
    signal_handler.* = .{};
    // Set global signal handler instance.
    instance = signal_handler;
    errdefer instance = null;

    // We can't pass userdata to this... `SignalHandler` is a process-wide singleton
    // though, so Windows version uses a global to retrieve a context back.
    // See `instance`.
    const rc = kernel32.SetConsoleCtrlHandler(ctrlHandler, .TRUE);
    if (rc == .FALSE) {
        return switch (windows.GetLastError()) {
            .INVALID_PARAMETER => unreachable, // The handler is not registered yet.
            .NOT_ENOUGH_MEMORY => error.OutOfMemory,
            .ACCESS_DENIED, .INVALID_HANDLE => error.ConsoleSubsystemNotInitialized, // Windows only.
            else => error.Unexpected,
        };
    }
}

/// https://learn.microsoft.com/en-us/windows/console/handlerroutine
///
/// The system spawns a new thread in the process and calls this handler.
fn ctrlHandler(ctrl_type: windows.DWORD) callconv(.winapi) windows.BOOL {
    const self = instance.?;
    switch (ctrl_type) {
        kernel32.CTRL_C_EVENT, // SIGINT
        kernel32.CTRL_BREAK_EVENT, // SIGTERM / SIGQUIT
        kernel32.CTRL_CLOSE_EVENT, // SIGHUP / SIGTERM
        => {
            // TODO: Windows terminates the process as soon as we return from
            // `CTRL_CLOSE_EVENT`, so its shutdown is requested but cut short.
            // Keeping this thread from returning would let main finish.
            self.onTerminate();
            return .TRUE;
        },
        kernel32.CTRL_LOGOFF_EVENT => unreachable, // Can be received only by services.
        kernel32.CTRL_SHUTDOWN_EVENT => unreachable, // Can be received only by services.
        else => unreachable, // Unknown control signal.
    }
}

fn onTerminate(self: *SignalHandler) void {
    self.mutex.lockUncancelable(lp.io);
    defer self.mutex.unlock(lp.io);

    if (self.attempts > 1 and !self.no_hard_exit) {
        std.process.exit(1);
    }
    // `no_hard_exit` is never turned back off, so the counter has nothing
    // left to escalate to. Hold it at 1: it still tells `set` that a signal
    // already arrived, and can't overflow however many arrive.
    if (self.no_hard_exit) self.attempts = 1 else self.attempts += 1;

    log.info(.app, "Received termination signal...", .{});
    if (self.handler_function) |handler| {
        handler();
    }
}

/// Sets a signal handler function with its userdata.
pub fn set(comptime handler_function: anytype, handler_ctx: anytype) void {
    // `handler_function` must return void.
    lp.assert(@typeInfo(@TypeOf(handler_function)).@"fn".return_type.? == void, "handler must return void", .{});

    const self = instance.?;

    self.mutex.lockUncancelable(lp.io);
    defer self.mutex.unlock(lp.io);

    // No handler must be set before.
    lp.assert(self.handler_function == null, "handler must be set once", .{});
    // Set ctx.
    self.handler_ctx = handler_ctx;
    // Wrap the handler function.
    const wrapped = struct {
        fn wrap() void {
            const _self = instance.?;
            const T = @TypeOf(handler_ctx);
            @call(.auto, handler_function, .{@as(T, @ptrCast(@alignCast(_self.handler_ctx)))});
        }
    }.wrap;
    self.handler_function = wrapped;

    // If a termination signal arrived before this listener was registered,
    // the `ctrlHandler` had nothing to call. Fire the new listener now
    // so the shutdown isn't lost — otherwise main proceeds into the network
    // run loop and the process becomes an orphan that ignores the signal.
    if (self.attempts > 0) {
        wrapped();
    }
}

pub fn setNoHardExit() void {
    const self = instance.?;

    // The handler thread reads this under the same lock.
    self.mutex.lockUncancelable(lp.io);
    defer self.mutex.unlock(lp.io);

    self.no_hard_exit = true;
}

/// `ctrlHandler` cannot handle this; hence we're spawning this as a thread
/// and delay until a certain time milliseconds passed.
fn deadlineThread(ms: u32) void {
    const self = instance.?;
    // Negative means relative, in 100ns units.
    const interval: windows.LARGE_INTEGER = -@as(i64, ms) * 10_000;
    _ = windows.ntdll.NtDelayExecution(.FALSE, &interval);

    self.mutex.lockUncancelable(lp.io);
    defer self.mutex.unlock(lp.io);

    log.info(.app, "Deadline reached", .{});
    if (self.handler_function) |handler| {
        handler();
    }
}

/// Runs the handler after `ms` milliseconds. Used to enforce `--terminate-ms`.
pub fn deadline(ms: u32) !void {
    const thread = try std.Thread.spawn(.{}, deadlineThread, .{ms});
    thread.detach();
}
