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

const std = @import("std");
const lp = @import("lightpanda");

const log = lp.log;

const js = @import("../js/js.zig");
const Execution = @import("../js/Execution.zig");
const AbortSignal = @import("AbortSignal.zig");
const DOMException = @import("DOMException.zig");

const Lock = @import("Lock.zig");

// https://developer.mozilla.org/en-US/docs/Web/API/LockManager
// https://w3c.github.io/web-locks/#api-lock-manager
const LockManager = @This();

/// The realm of the window, or the worker, that the manager belongs to. Its
/// requests belong to that realm as well, whichever realm's `request` function
/// made them: it runs their callbacks and settles their promises.
_exec: js.ExecutionHandle,
_locks: std.ArrayList(*LockRequest) = .empty,

pub const Options = struct {
    ifAvailable: bool = false,
    mode: Lock.LockMode = .exclusive,
    signal: ?*AbortSignal = null,
    steal: bool = false,
};

const LockState = enum { pending, held };

// A pending or in-flight lock request
pub const LockRequest = struct {
    manager: *LockManager,
    name: lp.String,
    options: Options,
    state: LockState,
    cb: js.Function.Global,
    resolver: js.PromiseResolver.Global,
    client_id: []const u8,

    granted: bool,
    finished: bool = false,

    fn deinit(self: *LockRequest) void {
        self.cb.release();
        self.resolver.release();
    }

    fn finish(self: *LockRequest) void {
        if (self.finished) return;
        self.finished = true;

        if (self.granted) {
            self.manager.releaseLock(self);
        } else {
            self.deinit();
        }
    }

    fn onFulfilled(self: *LockRequest, value: ?js.Value) void {
        if (self.finished) return;

        const context = self.manager.realm() orelse return;
        var ls: js.Local.Scope = undefined;
        context.localScope(&ls);
        defer ls.deinit();

        const resolver = self.resolver.local(&ls.local);
        self.finish();
        resolver.resolve("Lock callback result", value.?);
    }

    fn onRejected(self: *LockRequest, value: ?js.Value) void {
        if (self.finished) return;

        const context = self.manager.realm() orelse return;
        var ls: js.Local.Scope = undefined;
        context.localScope(&ls);
        defer ls.deinit();

        const resolver = self.resolver.local(&ls.local);
        self.finish();
        resolver.reject("Lock callback result", value.?);
    }

    fn fireCallbackWith(self: *LockRequest, lock: ?Lock) void {
        if (self.finished) return;
        const context = self.manager.realm() orelse return;
        self.granted = lock != null;

        var ls: js.Local.Scope = undefined;
        context.localScope(&ls);
        defer ls.deinit();

        const local = &ls.local;
        const resolver = self.resolver.local(local);

        if (self.granted) {
            if (self.options.signal) |signal| {
                if (signal._aborted) {
                    self.finish();
                    resolver.reject("LockManager.signal.aborted", signal._reason);
                    return;
                }
            }
        }

        var try_catch: js.TryCatch = undefined;
        try_catch.init(local);
        defer try_catch.deinit();

        const callback_fn: js.Function = ls.toLocal(self.cb);

        const result = callback_fn.callRethrow(js.Value, .{lock}) catch |err| {
            if (err == error.ExecutionTerminated) {
                self.finish();
                return;
            }
            self.finish();
            if (try_catch.exceptionValue()) |exception| {
                resolver.reject("Lock callback", exception);
            } else {
                resolver.rejectError("Lock callback", .{ .generic_error = @errorName(err) });
            }
            return;
        };

        if (result.isPromise() == false) {
            self.finish();
            resolver.resolve("Lock callback result", result);
            return;
        }

        const on_fulfilled = local.newCallback(LockRequest.onFulfilled, self);
        const on_rejected = local.newCallback(LockRequest.onRejected, self);
        _ = result.toPromise().thenAndCatch(on_fulfilled, on_rejected) catch {
            self.finish();
        };

        local.runMicrotasks();
    }

    fn fireCallback(self: *LockRequest) void {
        self.fireCallbackWith(Lock{
            ._mode = self.options.mode,
            ._name = self.name,
        });
    }

    fn scheduleFireCallback(self: *LockRequest) void {
        const context = self.manager.realm() orelse return;
        context.scheduler.add(self, runFireCallback, 0, .{
            .name = "weblocks.fireCallback",
            .finalizer = cancelled,
        }) catch |err| {
            log.debug(.dom, "weblocks schedule cb", .{ .err = err });
        };
    }

    fn runFireCallback(ctx: *anyopaque) anyerror!?u32 {
        const self: *LockRequest = @ptrCast(@alignCast(ctx));
        self.fireCallback();
        return null;
    }

    fn scheduleFireCallbackWithNull(self: *LockRequest) void {
        const context = self.manager.realm() orelse return;
        context.scheduler.add(self, runFireCallbackWithNull, 0, .{
            .name = "weblocks.fireCallbackWithNull",
            .finalizer = cancelled,
        }) catch |err| {
            log.debug(.dom, "weblocks schedule cb null", .{ .err = err });
        };
    }

    fn runFireCallbackWithNull(ctx: *anyopaque) anyerror!?u32 {
        const self: *LockRequest = @ptrCast(@alignCast(ctx));
        self.fireCallbackWith(null);
        return null;
    }

    // The task that would have run the callback was dropped with the rest of
    // its scheduler: the manager's realm was closed (its window, or its iframe
    // removed), or is being destroyed. None of its requests can run anymore.
    fn cancelled(ctx: *anyopaque) void {
        const self: *LockRequest = @ptrCast(@alignCast(ctx));
        if (self.finished) return;

        self.manager.dropAll();
        if (self.finished) return;

        // The manager doesn't list one that was to be told the lock isn't
        // available.
        self.finished = true;
        self.deinit();
    }

    pub fn onAbort(self: *LockRequest, reason: AbortSignal.Reason, exec: *const Execution) void {
        if (self.finished or self.granted) return;
        self.finished = true;

        var ls: js.Local.Scope = undefined;
        exec.js.localScope(&ls);
        defer ls.deinit();

        const resolver = self.resolver.local(&ls.local);
        self.manager.releaseLock(self);
        resolver.reject("LockManager.signal.aborted", reason);
    }
};

fn heldConflicts(self: *const LockManager, name: lp.String, mode: Lock.LockMode) bool {
    for (self._locks.items) |li| {
        if (li.state == .held and li.name.eql(name)) switch (mode) {
            .exclusive => return true,
            .shared => if (li.options.mode == .exclusive) {
                return true;
            },
        };
    }

    return false;
}

fn mustQueue(self: *const LockManager, name: lp.String, mode: Lock.LockMode) bool {
    if (self.heldConflicts(name, mode)) {
        return true;
    }

    // If any are pending with the same name, we must queue behind them.
    for (self._locks.items) |lr| {
        if (lr.state == .pending and lr.name.eql(name)) {
            return true;
        }
    }

    return false;
}

const CallbackOrOptions = union(enum) {
    callback: js.Function,
    options: Options,
};

// https://w3c.github.io/web-locks/#dom-lockmanager-request
pub fn request(
    self: *LockManager,
    name: []const u8,
    arg2: CallbackOrOptions,
    cb3: ?js.Function,
    exec: *Execution,
) !js.Promise {
    const local = exec.js.local.?;
    const context = self.realm() orelse {
        return local.rejectPromise(.{ .dom_exception = .{ .err = error.InvalidStateError } });
    };

    const options, const cb = switch (arg2) {
        .callback => |c| .{ Options{}, c },
        .options => |o| blk: {
            const c = cb3 orelse {
                return local.rejectPromise(.{ .type_error = "callback must be a function" });
            };

            break :blk .{ o, c };
        },
    };

    if ((name.len > 0 and name[0] == '-') or
        (options.steal and options.ifAvailable) or
        (options.steal and options.mode != .exclusive) or
        (options.signal != null and (options.steal or options.ifAvailable)))
    {
        return local.rejectPromise(.{ .dom_exception = .{ .err = error.NotSupported } });
    }

    if (options.signal) |signal| {
        if (signal._aborted) {
            const resolver = local.createPromiseResolver();
            resolver.reject("LockManager.signal.aborted", signal._reason);
            return resolver.promise();
        }
    }

    // The promise is the manager's realm's, as the request is. The script
    // making it can be of another realm, one that is gone before it settles.
    const resolver = blk: {
        var ls: js.Local.Scope = undefined;
        context.localScope(&ls);
        defer ls.deinit();
        break :blk try ls.local.createPromiseResolver().persist();
    };
    const promise = resolver.local(local).promise();

    const owned_name = try lp.String.init(exec.page_arena, name, .{});

    const lock_request = try exec.page_arena.create(LockRequest);
    lock_request.* = .{
        .manager = self,
        .name = owned_name,
        .options = options,
        .state = .pending,
        .cb = try cb.persist(),
        .resolver = resolver,
        .client_id = try std.fmt.allocPrint(exec.page_arena, "{d}", .{context.global.frameId()}),
        .granted = false,
    };

    if (options.steal) {
        // All held locks with this name are released with AbortError.
        var i: usize = 0;
        while (i < self._locks.items.len) {
            const lr = self._locks.items[i];
            if (lr.state == .held and lr.name.eql(owned_name)) {
                _ = self._locks.orderedRemove(i);

                // The stealing script can be of another realm than the
                // manager's.
                var ls: js.Local.Scope = undefined;
                context.localScope(&ls);
                defer ls.deinit();

                const lock_resolver = lr.resolver.local(&ls.local);
                const exception = DOMException.fromError(error.AbortError) orelse unreachable;
                if (lock_resolver.local.zigValueToJs(exception, .{})) |js_val| {
                    // Use rejectValue (no microtask drain): the stealing
                    // script may still be on the stack (e.g. steal called
                    // from within the held lock's own callback), and
                    // draining here would run unrelated reactions mid-script.
                    lock_resolver.rejectValue(js_val) catch |err| {
                        log.err(.bug, "steal weblock", .{ .err = err, .persistent = false });
                    };
                } else |err| {
                    log.err(.bug, "steal weblock", .{ .err = err, .persistent = false });
                }

                lr.finished = true;
                lr.deinit();
                continue;
            }
            i += 1;
        }

        lock_request.state = .held;
        try self._locks.append(exec.page_arena, lock_request);
        lock_request.scheduleFireCallback();
        return promise;
    }

    const must_queue_request = self.mustQueue(owned_name, options.mode);

    // ifAvailable and held means we fire the callback with null.
    if (options.ifAvailable and must_queue_request) {
        lock_request.scheduleFireCallbackWithNull();
        return promise;
    }

    if (must_queue_request) {
        try self._locks.append(exec.page_arena, lock_request);
        if (options.signal) |signal| {
            try signal._dependents.append(exec.page_arena, .{ .lock_request = lock_request });
        }
        return promise;
    }

    lock_request.state = .held;
    try self._locks.append(exec.page_arena, lock_request);
    if (options.signal) |signal| {
        try signal._dependents.append(exec.page_arena, .{ .lock_request = lock_request });
    }
    lock_request.scheduleFireCallback();
    return promise;
}

// https://w3c.github.io/web-locks/#dom-lockmanager-query
pub fn query(self: *const LockManager, exec: *Execution) !js.Promise {
    if (self.realm() == null) {
        return exec.js.local.?.rejectPromise(.{ .dom_exception = .{ .err = error.InvalidStateError } });
    }

    var held: std.ArrayList(LockInfo) = .empty;
    var pending: std.ArrayList(LockInfo) = .empty;
    for (self._locks.items) |lr| {
        const info = LockInfo{
            .name = lr.name,
            .mode = @tagName(lr.options.mode),
            .clientId = lr.client_id,
        };
        switch (lr.state) {
            .held => try held.append(exec.call_arena, info),
            .pending => try pending.append(exec.call_arena, info),
        }
    }

    const snapshot = LockManagerSnapshot{
        .held = held.items,
        .pending = pending.items,
    };

    return exec.js.local.?.resolvePromise(snapshot);
}

// https://w3c.github.io/web-locks/#lockinfo
const LockInfo = struct {
    name: lp.String,
    mode: []const u8,
    clientId: []const u8,
};

// https://w3c.github.io/web-locks/#lockmanagersnapshot
const LockManagerSnapshot = struct {
    held: []const LockInfo,
    pending: []const LockInfo,
};

fn releaseLock(self: *LockManager, lock_request: *LockRequest) void {
    // Find and remove us from the list of locks.
    for (self._locks.items, 0..) |lr, i| {
        if (lr == lock_request) {
            _ = self._locks.orderedRemove(i);
            break;
        }
    }
    defer lock_request.deinit();

    for (self._locks.items) |lr| {
        if (lr.state != .pending or !lr.name.eql(lock_request.name)) continue;
        if (self.heldConflicts(lr.name, lr.options.mode)) break;

        lr.state = .held;
        lr.scheduleFireCallback();
    }
}

fn dropAll(self: *LockManager) void {
    for (self._locks.items) |lr| {
        lr.finished = true;
        lr.deinit();
    }
    self._locks.clearRetainingCapacity();
}

/// The manager's realm, until it is destroyed or its window is closed.
fn realm(self: *const LockManager) ?*js.Context {
    const context = self._exec.js() orelse return null;
    return switch (context.global) {
        .frame => |frame| if (frame.window._closed) null else context,
        .worker => context,
    };
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(LockManager);

    pub const Meta = struct {
        pub const name = "LockManager";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const request = bridge.function(LockManager.request, .{});
    pub const query = bridge.function(LockManager.query, .{});
};

const testing = @import("../../testing.zig");
test "WebApi: LockManager" {
    try testing.htmlRunner("weblocks.html", .{});
}
