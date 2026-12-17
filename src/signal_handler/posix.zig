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
//! POSIX version blocks the signals process-wide and receives them on a
//! dedicated thread through `sigwait`.
//!
//! The structure does not clear the memory allocated in the arena,
//! clear the entire arena when exiting the program.

const std = @import("std");
const posix = std.posix;
const lp = @import("lightpanda");

const log = lp.log;
const Allocator = std.mem.Allocator;

const SignalHandler = @This();

/// The signals the handler thread waits for. See `install`.
sigset: posix.sigset_t,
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
/// Turned on through `setNoHardExit`; it stays on for the rest of the process.
no_hard_exit: bool = false,

var instance: ?*SignalHandler = null;

/// Must be called before any other thread is spawned: only threads created
/// afterwards inherit the signal mask set here.
pub fn install(arena: Allocator) !void {
    // `instance` must not be initialized when `install` called.
    lp.assert(instance == null, "double signal handler install", .{});

    const signal_handler = try arena.create(SignalHandler);
    errdefer arena.destroy(signal_handler);

    // Block these signals for the current thread and all created from it, so
    // that only the handler thread ever receives them. SIGALRM is included so
    // `deadline` can wake the handler thread.
    var sigset = posix.sigemptyset();
    posix.sigaddset(&sigset, posix.SIG.INT);
    posix.sigaddset(&sigset, posix.SIG.TERM);
    posix.sigaddset(&sigset, posix.SIG.QUIT);
    posix.sigaddset(&sigset, posix.SIG.ALRM);
    posix.sigprocmask(posix.SIG.BLOCK, &sigset, null);

    signal_handler.* = .{ .sigset = sigset };
    // Set global signal handler instance.
    instance = signal_handler;
    errdefer instance = null;

    const thread = try std.Thread.spawn(.{}, sighandle, .{signal_handler});
    thread.detach();
}

/// Body of the handler thread: waits for the blocked signals, forever.
fn sighandle(self: *SignalHandler) noreturn {
    while (true) {
        var sig: c_int = 0;

        const rc = std.c.sigwait(&self.sigset, &sig);
        if (rc != 0) {
            log.err(.app, "Unable to process signal {}", .{rc});
            std.process.exit(1);
        }

        switch (@as(posix.SIG, @fromBackingInt(@intCast(sig)))) {
            .INT, .TERM => self.onTerminate(),
            .ALRM => self.onDeadline(),
            // SIGQUIT is blocked and deliberately dropped.
            else => {},
        }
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

/// Deadline tripped (e.g. --terminate-ms). Runs the same handler, but doesn't
/// bump `attempts` — a subsequent ctrl-c should still get the normal
/// first-attempt graceful path before hard-exiting.
fn onDeadline(self: *SignalHandler) void {
    self.mutex.lockUncancelable(lp.io);
    defer self.mutex.unlock(lp.io);

    log.info(.app, "Deadline reached", .{});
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
    // the handler thread had nothing to call. Fire the new listener now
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

const itimerval = extern struct {
    interval: std.c.timeval,
    value: std.c.timeval,
};
const ITIMER_REAL: c_int = 0;
extern "c" fn setitimer(which: c_int, new_value: *const itimerval, old_value: ?*itimerval) c_int;

/// Runs the handler after `ms` milliseconds. Used to enforce `--terminate-ms`.
///
/// Schedules a SIGALRM, which wakes the handler thread.
pub fn deadline(ms: u32) !void {
    const it: itimerval = .{
        .interval = .{ .sec = 0, .usec = 0 },
        .value = .{
            .sec = @intCast(ms / std.time.ms_per_s),
            .usec = @intCast((ms % std.time.ms_per_s) * std.time.us_per_ms),
        },
    };
    if (setitimer(ITIMER_REAL, &it, null) != 0) {
        return error.SetItimerFailed;
    }
}
