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

const js = @import("../../../js/js.zig");

const Key = @import("Key.zig");
const Engine = @import("Engine.zig");
const IDBRequest = @import("IDBRequest.zig");
const IDBDatabase = @import("IDBDatabase.zig");
const IDBTransaction = @import("IDBTransaction.zig");

const log = lp.log;
const Execution = js.Execution;

const IDBFactory = @This();

_pad: bool = false,

pub fn open(_: *IDBFactory, name: []const u8, version: ?u64, exec: *Execution) !*IDBRequest {
    if (exec.origin() == null) {
        // unavailable for opaque origins, e.g. about:blank
        return error.SecurityError;
    }

    // A supplied version must be >= 1; open(name, 0) is a TypeError per spec.
    if (version) |v| {
        if (v == 0) return error.TypeError;
    }

    const request = try IDBRequest.initOpen(exec);

    const ctx = try exec._factory.create(OpenContext{
        .request = request,
        .name = try exec.dupeString(name),
        .version = version,
        .exec = exec,
        ._gate_waiter = .{ .ctx = exec.js, .wake = OpenContext.wakeUp, .cancel = OpenContext.cancelParked, .abort = OpenContext.abortUpgrade },
    });

    // Take the strong ref before scheduling: once scheduled, the event fires whatever we return.
    try request.strongRef(exec);
    errdefer if (request.takeRef()) |s| s.release();

    try exec.js.scheduler.add(ctx, OpenContext.run, 0, .{
        .name = "IDBFactory.open",
        .finalizer = OpenContext.cancelled,
    });
    return request;
}

const State = enum {
    scheduled, // The scheduler's finalizer
    parked, // cancelParked
    running, // on the stack, will finalize when done
};

const OpenContext = struct {
    request: *IDBRequest,
    name: []const u8,
    version: ?u64,
    exec: *Execution,
    // Our node in the engine's connection gate wait-list. See Engine.acquireGate.
    _gate_waiter: Engine.GateWaiter,
    _state: State = .scheduled,

    // If an callback queued more requests, we need to process those requests
    // on the next tick, and thus need to hold onto the transaction (which pins
    // that transaction (_rc++) so that it does't get cleaned up from under us).
    _upgrade: ?*IDBTransaction = null,

    fn cancelled(ctx: *anyopaque) void {
        // What if we're gated? Well, A scheduled task is only canceled on
        // teardown, which would have already called Engine.detach(js_ctx).
        const self: *OpenContext = @ptrCast(@alignCast(ctx));
        if (self._upgrade) |txn| {
            if (txn._begun) {
                txn._engine.rollback();
                txn._begun = false;
            }
            txn._settled = true;
            self._upgrade = null;
            self.request._txn = .none;
            txn._db._txn = null;
            _ = txn._engine.releaseGate(&self._gate_waiter);
            txn.releaseRef(self.exec.page.group);
        }
        self.exec._factory.destroy(self);
    }

    // Engine.detach cancel: our context is going away. Only a parked context
    // owns its destruction here; otherwise a task finalizer or `run` does.
    fn cancelParked(waiter: *Engine.GateWaiter) void {
        const self: *OpenContext = @fieldParentPtr("_gate_waiter", waiter);
        if (self._upgrade) |txn| {
            if (txn._begun) {
                txn._engine.rollback();
                txn._begun = false;
            }
            txn._settled = true;
            return;
        }
        if (self._state == .parked) {
            self.exec._factory.destroy(self);
        }
    }

    // Engine.deleteAllDatabases: drainUpgrade then fails the open request.
    fn abortUpgrade(waiter: *Engine.GateWaiter) void {
        const self: *OpenContext = @fieldParentPtr("_gate_waiter", waiter);
        if (self._upgrade) |txn| {
            txn.abortForDelete();
        }
    }

    fn run(ctx: *anyopaque) !?u32 {
        const self: *OpenContext = @ptrCast(@alignCast(ctx));
        self._state = .running;

        if (self._upgrade != null) {
            return self.drainUpgrade();
        }

        const engine = self.resolveEngine() catch |err| {
            self.exec._factory.destroy(self);
            self.request.setError(err);
            self.request.deliver(self.exec) catch {};
            return null;
        };

        // An open that upgrades runs a versionchange transaction on the shared
        // connection, so it must serialize with other transactions/opens. Park
        // on the gate if it's held; wakeUp re-runs us when it's handed over.
        if (!engine.acquireGate(&self._gate_waiter)) {
            self._state = .parked;
            return null; // not destroyed
        }

        const start_resets = self.exec.js.scheduler.resets;
        const upgrading = self.runOpen(engine, start_resets) catch |err| blk: {
            if (self.exec.js.scheduler.resets != start_resets or self.exec.page.destroying) {
                break :blk false;
            }
            log.warn(.storage, "idb open", .{ .err = err, .name = self.name, .sqlite = engine.lastError() });
            self.request.setError(err);
            self.request.deliver(self.exec) catch {};
            break :blk false;
        };
        if (upgrading) {
            self._state = .scheduled;
            return 1; // the versionchange drain continues next turn; keep the gate
        }

        _ = engine.releaseGate(&self._gate_waiter);
        self.exec._factory.destroy(self);
        return null;
    }

    // One turn of the versionchange drain: deliver a batch of request events;
    // handlers may enqueue more. Once the transaction settles — the queue
    // stayed empty (committed, `complete` fired) or a handler aborted —
    // deliver the open request's outcome and clean up.
    fn drainUpgrade(self: *OpenContext) !?u32 {
        const txn = self._upgrade.?;
        const start_resets = self.exec.js.scheduler.resets;
        const more = txn.settleStep(self.exec) or txn.abortDeliveryPending();
        if (self.exec.js.scheduler.resets != start_resets or self.exec.page.destroying) {
            cancelled(self);
            return null;
        }
        if (more) {
            // either settle succeeded, and we have more batches to deliver, or
            // abortDeliveryPending succeeded and we have an abort event.
            self._state = .scheduled;
            return 1;
        }

        self._upgrade = null;
        const engine = txn._engine;
        defer self.exec._factory.destroy(self);
        defer _ = engine.releaseGate(&self._gate_waiter);
        try self.finishUpgrade(txn);
        return null;
    }

    // The versionchange transaction settled (committed or aborted): sever the
    // upgrade wiring, drop our pin (may free the transaction), and deliver the
    // open request's outcome.
    fn finishUpgrade(self: *OpenContext, txn: *IDBTransaction) !void {
        const exec = self.exec;
        const db = txn._db;
        // Our pin is often the last one, so releasing it frees `txn` (its
        // arena goes back to the pool). Read everything we need first.
        const failed = txn.aborted() or db._closed;
        self.request._txn = .none;
        db._txn = null;
        txn.releaseRef(exec.page.group);

        if (failed) {
            self.request._result = .{ .none = js.Undefined{} };
            self.request.setError(error.AbortError);
            return self.request.deliver(exec);
        }
        return self.request.fireSuccess(exec);
    }

    // Scheduler wake-up: the connection gate was handed to us, so re-run.
    fn wakeUp(waiter: *Engine.GateWaiter) void {
        const self: *OpenContext = @fieldParentPtr("_gate_waiter", waiter);
        self._state = .scheduled;
        self.exec.js.scheduler.add(self, run, 0, .{
            .name = "IDBFactory.open",
            .finalizer = cancelled,
        }) catch |err| {
            // We were handed the gate; if we can't reschedule, hand it off so the
            // waiters behind us aren't stranded.
            log.debug(.storage, "idb resume open", .{ .err = err });
            if (self.resolveEngine()) |engine| _ = engine.releaseGate(&self._gate_waiter) else |_| {}
            self.exec._factory.destroy(self);
        };
    }

    fn resolveEngine(self: *OpenContext) !*Engine {
        // origin being null was already guarded against, so this should be
        // unreachable, but this is safer.
        const origin = self.exec.origin() orelse return error.SecurityError;
        return self.exec.session.idb.engineForOrigin(origin);
    }

    // Returns true when an upgrade drain is now pending: the versionchange
    // transaction has queued requests, the gate stays held and drainUpgrade
    // takes over on the next turns.
    fn runOpen(self: *OpenContext, engine: *Engine, start_resets: u32) !bool {
        const exec = self.exec;
        const existing = try engine.databaseVersion(self.name);

        // No explicit version means "open at the current version" (or 1 for a
        // brand-new database).
        const requested: i64 = if (self.version) |v| @intCast(v) else existing orelse 1;

        if (existing) |current| {
            if (requested < current) {
                self.request.setError(error.VersionError);
                self.request.deliver(exec) catch {};
                return false;
            }

            if (requested == current) {
                const database_id = (try engine.databaseId(self.name)).?;
                const db = try IDBDatabase.init(exec, engine, database_id, self.name, current);
                self.request.setDatabaseResult(db);
                try self.request.fireSuccess(exec);
                return false;
            }
        }

        // New database or an upgrade to a higher version. Run a versionchange
        // transaction so user JS can evolve the schema during `upgradeneeded`;
        // it's exposed as `request.transaction` and committed once its request
        // queue stays empty.
        try engine.begin();

        var txn_owns_begin = false;
        errdefer if (!txn_owns_begin) {
            engine.rollback();
        };

        const database_id = try engine.upsertDatabase(self.name, requested);
        const db = try IDBDatabase.init(exec, engine, database_id, self.name, requested);
        self.request.setDatabaseResult(db);

        const txn = try IDBTransaction.initVersionChange(db, exec);
        txn_owns_begin = true;
        errdefer if (txn._begun) {
            engine.rollback();
            txn._begun = false;
        };
        txn._old_version = existing orelse 0;
        txn.acquireRef();

        // Expose `_upgrade` BEFORE firing `upgradeneeded` so if user JS tears
        // down this browsing context (e.g. removing its hosting <iframe>)
        // during the handler, `Engine.detach` -> `cancelParked` rolls back
        // SQLite cleanly before releasing the connection gate to other frames.
        self._upgrade = txn;
        {
            // The wiring below outlives this call on the drain path; on an
            // error it must be severed here, with our pin.
            errdefer {
                self._upgrade = null;
                self.request._txn = .none;
                db._txn = null;
                txn.releaseRef(exec.page.group);
            }
            self.request._txn = .{ .borrowed = txn };
            db._txn = txn;
            const old_version: u64 = @intCast(existing orelse 0);
            try self.request.fireUpgradeNeeded(exec, old_version, @intCast(requested));
        }

        if (exec.js.scheduler.resets != start_resets or exec.page.destroying) {
            if (txn._begun) {
                engine.rollback();
                txn._begun = false;
            }
            txn._settled = true;
            self._upgrade = null;
            self.request._txn = .none;
            db._txn = null;
            txn.releaseRef(exec.page.group);
            return false;
        }

        if (!txn.aborted() and txn._queue.items.len == 0) {
            // Nothing queued, settle synchronously
            txn.settle(exec);
        }

        if (exec.js.scheduler.resets != start_resets or exec.page.destroying) {
            if (txn._begun) {
                engine.rollback();
                txn._begun = false;
            }
            txn._settled = true;
            self._upgrade = null;
            self.request._txn = .none;
            db._txn = null;
            txn.releaseRef(exec.page.group);
            return false;
        }

        if (txn.aborted() or txn._queue.items.len > 0) {
            // The handler left requests pending (e.g. a keep-alive loop).
            // Deliver their events one batch per scheduler turn — never
            // synchronously — so timer tasks can interleave and observe the
            // transaction as inactive. The drain owns the sqlite txn's fate now.
            return true;
        }

        self._upgrade = null;
        try self.finishUpgrade(txn);
        return false;
    }
};

pub fn deleteDatabase(_: *IDBFactory, name: []const u8, exec: *Execution) !*IDBRequest {
    if (exec.origin() == null) {
        // unavailable for opaque origins, e.g. about:blank
        return error.SecurityError;
    }

    const request = try IDBRequest.initOpen(exec);

    const ctx = try exec._factory.create(DeleteContext{
        .request = request,
        .name = try exec.dupeString(name),
        .exec = exec,
        ._gate_waiter = .{ .ctx = exec.js, .wake = DeleteContext.wakeUp, .cancel = DeleteContext.cancelParked },
    });

    // See open.
    try request.strongRef(exec);
    errdefer if (request.takeRef()) |s| s.release();

    try exec.js.scheduler.add(ctx, DeleteContext.run, 0, .{
        .name = "IDBFactory.deleteDatabase",
        .finalizer = DeleteContext.cancelled,
    });
    return request;
}

const DeleteContext = struct {
    request: *IDBRequest,
    name: []const u8,
    exec: *Execution,
    _gate_waiter: Engine.GateWaiter,
    // See OpenContext._state.
    _state: State = .scheduled,

    fn cancelled(ctx: *anyopaque) void {
        // What if we're gated? Well, A scheduled task is only canceled on
        // teardown, which would have already called Engine.detach(js_ctx).
        const self: *DeleteContext = @ptrCast(@alignCast(ctx));
        self.exec._factory.destroy(self);
    }

    // See OpenContext.cancelParked.
    fn cancelParked(waiter: *Engine.GateWaiter) void {
        const self: *DeleteContext = @fieldParentPtr("_gate_waiter", waiter);
        if (self._state == .parked) {
            self.exec._factory.destroy(self);
        }
    }

    fn run(ctx: *anyopaque) !?u32 {
        const self: *DeleteContext = @ptrCast(@alignCast(ctx));
        self._state = .running;

        const engine = self.resolveEngine() catch |err| {
            self.exec._factory.destroy(self);
            self.request.setError(err);
            self.request.deliver(self.exec) catch {};
            return null;
        };

        if (!engine.acquireGate(&self._gate_waiter)) {
            self._state = .parked;
            return null; // not destroyed
        }
        defer self.exec._factory.destroy(self);
        defer _ = engine.releaseGate(&self._gate_waiter);

        self.runDelete(engine) catch |err| {
            log.warn(.storage, "idb deleteDatabase", .{ .err = err, .name = self.name, .sqlite = engine.lastError() });
            self.request.setError(err);
            self.request.deliver(self.exec) catch {};
        };
        return null;
    }

    // Scheduler wake-up: the connection gate was handed to us, so re-run.
    fn wakeUp(waiter: *Engine.GateWaiter) void {
        const self: *DeleteContext = @fieldParentPtr("_gate_waiter", waiter);
        self._state = .scheduled;
        self.exec.js.scheduler.add(self, run, 0, .{
            .name = "IDBFactory.deleteDatabase",
            .finalizer = cancelled,
        }) catch |err| {
            // We were handed the gate; if we can't reschedule, hand it off so the
            // waiters behind us aren't stranded.
            log.debug(.storage, "idb resume delete", .{ .err = err });
            if (self.resolveEngine()) |engine| _ = engine.releaseGate(&self._gate_waiter) else |_| {}
            self.exec._factory.destroy(self);
        };
    }

    fn resolveEngine(self: *DeleteContext) !*Engine {
        const origin = self.exec.origin() orelse return error.SecurityError;
        return self.exec.session.idb.engineForOrigin(origin);
    }

    fn runDelete(self: *DeleteContext, engine: *Engine) !void {
        try engine.deleteDatabase(self.name);
        return self.request.fireSuccess(self.exec);
    }
};

fn databases(_: *IDBFactory, exec: *Execution) !js.Promise {
    const local = exec.js.local.?;
    // unavailable for opaque origins, e.g. about:blank
    const origin = exec.origin() orelse return error.SecurityError;
    const engine = try exec.session.idb.engineForOrigin(origin);
    return local.resolvePromise(try engine.databases(exec.call_arena));
}

pub fn cmp(_: *IDBFactory, first: js.Value, second: js.Value, exec: *Execution) !i32 {
    const a = try Key.encodeValue(exec.call_arena, first);
    const b = try Key.encodeValue(exec.call_arena, second);
    return switch (std.mem.order(u8, a, b)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(IDBFactory);

    pub const Meta = struct {
        pub const name = "IDBFactory";
        pub var class_id: bridge.ClassId = undefined;
        pub const empty_with_no_proto = true;
    };

    pub const open = bridge.function(IDBFactory.open, .{});
    pub const deleteDatabase = bridge.function(IDBFactory.deleteDatabase, .{});
    pub const databases = bridge.function(IDBFactory.databases, .{});
    pub const cmp = bridge.function(IDBFactory.cmp, .{});
};
