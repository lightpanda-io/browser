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

const js = @import("../../../js/js.zig");

const PageGroup = @import("../../../PageGroup.zig");
const Event = @import("../../Event.zig");
const EventTarget = @import("../../EventTarget.zig");
const DOMException = @import("../../DOMException.zig");

const Engine = @import("Engine.zig");
const IDBIndex = @import("IDBIndex.zig");
const IDBCursor = @import("IDBCursor.zig");
const IDBOpenDBRequest = @import("IDBOpenDBRequest.zig");
const IDBDatabase = @import("IDBDatabase.zig");
const IDBKeyRange = @import("IDBKeyRange.zig");
const IDBObjectStore = @import("IDBObjectStore.zig");
const IDBTransaction = @import("IDBTransaction.zig");
const IDBVersionChangeEvent = @import("IDBVersionChangeEvent.zig");

const log = lp.log;
const Execution = js.Execution;

const IDBRequest = @This();

pub const Proto = EventTarget;

_proto: *EventTarget,
_type: Type = .generic,
_op: Operation = .none,
_error: ?anyerror = null,
_txn: Txn = .none,
// Same request can show up multiple times in txn._requests, but it should only
// be executed/fired in its last append (to preserve ordering).
_txn_index: usize = 0,
_abort_reason: ?anyerror = null,
_cursor: ?*IDBCursor = null,
_source: Source = .{ .none = null },
_ready_state: ReadyState = .pending,
_result: Result = .{ .none = js.Undefined{} },
// whether or not we own th result value, if we do, we can free it once we know
// it cannot be used
_result_owned: bool = false,
// acquireRef calls not yet released. The result is released early once there
// are no more.
_holders: u32 = 0,
// A strong handle on our JS object while an event is pending. The identity map
// only holds JS objects weakly, so without it a request that JS stopped
// referencing can be collected before its event fires, and the event would
// then target a fresh JS object, losing any expando on the old one (e.g.
// Zone.js stores the real listeners there).
_strong_ref: ?*js.GlobalSlot = null,

const ReadyState = enum {
    pending,
    done,

    pub fn toString(self: ReadyState) []const u8 {
        return @tagName(self);
    }
};

const Result = union(enum) {
    none: ?js.Undefined, // null or undefined (different APIs return different values)
    value: *js.GlobalSlot, // the result of a get/add/put, or a positioned cursor
    database: *IDBDatabase, // the result of an open
};

const Source = union(enum) {
    none: ?js.Undefined,
    store: *IDBObjectStore,
    index: *IDBIndex,
    cursor: *IDBCursor,
};

const Txn = union(enum) {
    // a page-scoped open/deleteDatabase request, outside an upgrade
    none,

    // The transaction this request belongs to — and whose arena it lives on.
    // Set once by IDBTransaction.newRequest, before the request is ever
    // wrapped, and never reassigned: the FC acquire and release must resolve
    // the same target. Wrapper pins forward to it.
    owned: *IDBTransaction,

    // An open request's exposure of the versionchange transaction while the
    // upgrade runs — spec visibility only, not ownership: the request stays
    // page-scoped and pins nothing.
    borrowed: *IDBTransaction,
};

pub const Type = union(enum) {
    generic,
    open: *IDBOpenDBRequest,
};

// An open/deleteDatabase request: page-scoped, exposed as IDBOpenDBRequest.
pub fn initOpen(exec: *Execution) !*IDBRequest {
    const open = try exec._factory.idbOpenRequest(IDBOpenDBRequest{ ._proto = undefined });
    return open._proto;
}

pub fn asEventTarget(self: *IDBRequest) *EventTarget {
    return self._proto;
}

// Called when a JS wrapper is created/collected, and by an event targeting the
// request (Event.holdTarget). A request created through a transaction lives
// on that transaction's arena and forwards its pins there; open/delete
// requests are page-scoped and pin nothing.
pub fn acquireRef(self: *IDBRequest) void {
    self._holders += 1;
    switch (self._txn) {
        .owned => |txn| txn.acquireRef(),
        .none, .borrowed => {},
    }
}

pub fn releaseRef(self: *IDBRequest, group: *PageGroup) void {
    self._holders -= 1;
    if (self._holders == 0 and self._op == .none and self._ready_state == .done) {
        // Nothing can read this request anymore and we're done with it.
        // Eagerly release our value
        self.clearOwnedResult();
    }
    switch (self._txn) {
        .owned => |txn| txn.releaseRef(group),
        .none, .borrowed => {},
    }
}

// Release the result handle if this request owns one.
fn clearOwnedResult(self: *IDBRequest) void {
    if (!self._result_owned) {
        return;
    }

    self._result_owned = false;
    switch (self._result) {
        .value => |global| {
            // It's ok to keep this in txn._globals, reset can be called multiple times
            global.reset();
            self._result = .{ .none = js.Undefined{} };
        },
        .none, .database => {},
    }
}

// Not exposed to JS, called internally. Only requests created through a
// transaction (newRequest) carry value results; open/delete requests use
// setDatabaseResult or errors.
pub fn setValue(self: *IDBRequest, value: js.Value) !void {
    const global = try self._txn.owned.persist(value);
    self.clearOwnedResult();
    self._result = .{ .value = global };
    self._result_owned = true;
}

// Not exposed to JS, called internally. The handle is borrowed (a cursor's
// transaction-owned _js), not owned by this request.
pub fn setValueGlobal(self: *IDBRequest, global: *js.GlobalSlot) void {
    self.clearOwnedResult();
    self._result = .{ .value = global };
}

// Not exposed to JS, called internally. Result becomes JS `null` (not undefined).
pub fn setNull(self: *IDBRequest) void {
    self.clearOwnedResult();
    self._result = .{ .none = null };
}

// Not exposed to JS, called internally
pub fn setDatabaseResult(self: *IDBRequest, database: *IDBDatabase) void {
    self._result = .{ .database = database };
}

// Not exposed to JS, called internally
pub fn setError(self: *IDBRequest, err: anyerror) void {
    self._error = err;
}

pub fn failed(self: *const IDBRequest) bool {
    return self._error != null;
}

// Whether the success/error event for the current operation has fired. A
// re-armed cursor request (continue/advance) is pending again even though
// its state is done from the previous iteration; a versionchange request runs
// eagerly (op cleared) but still awaits delivery.
pub fn delivered(self: *const IDBRequest) bool {
    return self._op == .none and self._ready_state == .done;
}

// The transaction aborted before this request's event fired: it now fails with
// AbortError and no result. Delivery happens from the abort task.
pub fn failWithAbort(self: *IDBRequest) void {
    self._op = .none;
    self.clearOwnedResult();
    self._result = .{ .none = js.Undefined{} };
    self._error = error.AbortError;
}

// Keep our JS object alive until the pending success/error event fires.
// No-op if a strong ref is already held.
pub fn strongRef(self: *IDBRequest, exec: *Execution) !void {
    if (self._strong_ref != null) {
        return;
    }
    // Page-tracked, not txn.persist: release() hands the slot back to the
    // page's pool, so a cursor re-armed on every iteration reuses one slot
    // instead of piling them up in txn._globals.
    const js_obj = try exec.js.local.?.zigValueToJs(self, .{});
    self._strong_ref = try js.newTrackedSlot(exec.js, js_obj.handle);
}

// Move the strong ref out; the caller releases it. The fire functions call it
// before dispatching and release it after, so a handler re-arming the request
// (cursor.continue()) can call strongRef again. Also used to undo strongRef when
// queueing the request fails.
pub fn takeRef(self: *IDBRequest) ?*js.GlobalSlot {
    defer self._strong_ref = null;
    return self._strong_ref;
}

pub fn deliver(self: *IDBRequest, exec: *Execution) !void {
    self._ready_state = .done;
    if (self._error != null) {
        return self.fireError(exec);
    }
    if (self._cursor) |cursor| {
        // A cursor request re-fires on every iteration; let the cursor mark itself
        // readable (got value) right before the success handler runs.
        cursor.beforeDeliver();
    }
    return self.fireSuccess(exec);
}

pub fn fireUpgradeNeeded(self: *IDBRequest, exec: *Execution, old_version: u64, new_version: u64) !void {
    self._ready_state = .done;
    const event = try IDBVersionChangeEvent.initTrusted(.wrap("upgradeneeded"), old_version, new_version, exec);
    // Keep the event alive past dispatch: we read _listeners_did_throw below.
    event.asEvent().acquireRef();
    defer _ = event.asEvent().releaseRef(exec.page.group);

    try exec.dispatch(self.asEventTarget(), event.asEvent(), .{ .context = "IDBRequest.upgradeneeded" });

    // A throwing listener aborts the upgrade (after every listener ran).
    if (event.asEvent()._listeners_did_throw) {
        switch (self._txn) {
            .borrowed => |txn| if (!txn.aborted()) {
                txn.abortWith(exec, error.AbortError) catch |err| {
                    log.debug(.storage, "idb upgradeneeded abort", .{ .err = err });
                };
            },
            .owned, .none => {},
        }
    }
}

pub fn fireSuccess(self: *IDBRequest, exec: *Execution) !void {
    const strong_ref = self.takeRef();
    defer if (strong_ref) |s| s.release();

    self._ready_state = .done;

    if (!exec.hasDirectListeners(self.asEventTarget(), "success")) {
        return;
    }

    const event = try Event.initTrusted(comptime .wrap("success"), null, exec.page);
    event.acquireRef();
    defer event.releaseRef(exec.page.group);

    try exec.dispatch(self.asEventTarget(), event, .{ .context = "IDBRequest.success" });

    if (event._listeners_did_throw) blk: {
        // if the event threw, we must abort
        const txn = switch (self._txn) {
            .owned => |t| t,
            .none, .borrowed => break :blk,
        };

        if (!txn._settled and !txn._committing) {
            txn.abortWith(exec, error.AbortError) catch |err| {
                log.debug(.storage, "idb success-event abort", .{ .err = err });
            };
        }
    }
}

fn fireError(self: *IDBRequest, exec: *Execution) !void {
    const strong_ref = self.takeRef();
    defer if (strong_ref) |s| s.release();

    // Requests created inside a transaction own an abortable transaction; open/
    // delete requests (and the borrowed upgrade-transaction view) do not.
    const txn: ?*IDBTransaction = switch (self._txn) {
        .owned => |t| t,
        .none, .borrowed => null,
    };

    const event = try Event.initTrusted(comptime .wrap("error"), .{ .bubbles = true, .cancelable = true }, exec.page);
    event.acquireRef();
    defer event.releaseRef(exec.page.group);

    const et = self.asEventTarget();
    event._target = et;
    event._dispatch_target = et;
    event.holdTarget(et, exec.page.group);

    try exec.dispatch(et, event, .{ .context = "IDBRequest.error", .inject_target = false });
    if (txn) |tx| {
        if (!event._stop_propagation) {
            try exec.dispatch(tx.asEventTarget(), event, .{ .context = "IDBTransaction.error", .inject_target = false });
        }
        if (!event._stop_propagation) {
            const db = tx._db;
            try exec.dispatch(db.asEventTarget(), event, .{ .context = "IDBDatabase.error", .inject_target = false });
        }

        // Don't re-abort a transaction that's already finishing — the AbortError
        // events an abort itself delivers come back through here.
        if (!tx._settled and !tx._committing) {
            const reason: ?anyerror = if (event._listeners_did_throw)
                error.AbortError
            else if (!event._prevent_default)
                self._error
            else
                null;
            if (reason != null) {
                // catch (rather than propagate): the abort's own event dispatch
                // can re-enter here, so keeping the error set out of deliver's
                // recursion is both simpler and avoids an unresolvable inferred set.
                tx.abortWith(exec, reason) catch |err| {
                    log.debug(.storage, "idb error-event abort", .{ .err = err });
                };
            }
        }
    }
}

fn getReadyState(self: *const IDBRequest) ReadyState {
    return self._ready_state;
}

// What the `result` accessor hands the bridge: the stored handle resolved to a
// local value.
const JsResult = union(enum) {
    value: js.Value,
    none: ?js.Undefined,
    database: *IDBDatabase,
};

fn getResult(self: *const IDBRequest, exec: *Execution) !JsResult {
    if (self._ready_state == .pending) {
        return error.InvalidStateError;
    }
    return switch (self._result) {
        .none => |n| .{ .none = n },
        .value => |global| .{ .value = global.local(exec.js.local.?) },
        .database => |db| .{ .database = db },
    };
}

// The bridge converts the active union variant (the store/index/cursor, or JS
// null for an open/delete request).
fn getSource(self: *const IDBRequest) Source {
    return self._source;
}

fn getTransaction(self: *const IDBRequest) ?*IDBTransaction {
    return switch (self._txn) {
        .none => null,
        .owned, .borrowed => |txn| txn,
    };
}

// Return this as a DOMException directly. If we return an error, the bridge
// *will* convert it to a DOMException, but it'll throw it, not return it.
fn getError(self: *const IDBRequest) !?DOMException {
    if (self._ready_state == .pending) {
        return error.InvalidStateError;
    }
    const err = self._error orelse return null;
    const mapped: anyerror = switch (err) {
        // sqlite's generic constraint failure is IDB's ConstraintError.
        error.Constraint => error.ConstraintError,
        else => err,
    };
    return DOMException.fromError(mapped) orelse DOMException.init(null, "UnknownError");
}

// A database operation, captured when a request method is called and run later.
const Operation = union(enum) {
    none,
    store_get: StoreQuery,
    store_get_key: StoreQuery,
    store_get_all: StoreGetAll,
    store_count: StoreQuery,
    store_delete: StoreQuery,
    store_clear: *IDBObjectStore,
    store_write: StoreWrite,
    index_get: IndexQuery,
    index_get_key: IndexQuery,
    index_get_all: IndexGetAll,
    index_count: IndexQuery,
    cursor_iterate: CursorIterate,
    cursor_update: CursorUpdate,
    cursor_delete: CursorDelete,

    const StoreQuery = struct { store: *IDBObjectStore, bounds: Engine.Bounds };
    const StoreGetAll = struct { store: *IDBObjectStore, args: IDBKeyRange.GetAllArgs, mode: IDBObjectStore.GetAllMode };
    const StoreWrite = struct { store: *IDBObjectStore, kind: IDBObjectStore.WriteKind, value: usize, key: IDBObjectStore.PreparedKey };
    const IndexQuery = struct { index: *IDBIndex, bounds: Engine.Bounds };
    const IndexGetAll = struct { index: *IDBIndex, args: IDBKeyRange.GetAllArgs, mode: IDBObjectStore.GetAllMode };
    const CursorIterate = struct { cursor: *IDBCursor, seek: IDBCursor.Seek, offset: u32 };
    const CursorUpdate = struct { cursor: *IDBCursor, key: []const u8, value: usize };
    const CursorDelete = struct { cursor: *IDBCursor, key: []const u8 };

    fn source(op: Operation) Source {
        return switch (op) {
            .none => .{ .none = null },
            .store_get, .store_get_key, .store_count, .store_delete => |o| .{ .store = o.store },
            .store_get_all => |o| .{ .store = o.store },
            .store_clear => |store| .{ .store = store },
            .store_write => |o| .{ .store = o.store },
            .index_get, .index_get_key, .index_count => |o| .{ .index = o.index },
            .index_get_all => |o| .{ .index = o.index },
            .cursor_iterate => |o| switch (o.cursor._source) {
                .store => |s| .{ .store = s },
                .index => |x| .{ .index = x },
            },
            .cursor_update => |o| .{ .cursor = o.cursor },
            .cursor_delete => |o| .{ .cursor = o.cursor },
        };
    }
};

// Commit this request's operation: record it and queue the request on its
// transaction's drain.
pub fn submit(self: *IDBRequest, op: Operation, exec: *Execution) !*IDBRequest {
    self._op = op;
    self._source = op.source();
    const txn = self._txn.owned;
    // Take the strong ref before queueing: once queued, the event fires whatever we return.
    try self.strongRef(exec);
    txn.enqueue(self) catch |err| {
        if (self.takeRef()) |s| s.release();
        return err;
    };

    if (txn.getMode() == .versionchange) {
        // for "upgradeneeded" we run them immediately (and still queue them, but
        // their .op == .noop at that point). This is necessary to keep this
        // operation consistent / ordered with other "upgradeneeded" changes that
        // happen synchronously (e.g. createIndex). And we queue it so that,
        // while the re-execute will be noop, the events will still fire.
        try self.execute(exec);
    }
    return self;
}

pub fn execute(self: *IDBRequest, exec: *Execution) !void {
    const op = self._op;
    if (op == .none) {
        return;
    }

    self._op = .none;
    switch (self._txn) {
        .owned => |txn| try txn.beginRequest(),
        .none, .borrowed => {},
    }
    defer switch (self._txn) {
        .owned => |txn| txn.endRequest(),
        .none, .borrowed => {},
    };
    switch (op) {
        .none => unreachable,
        .store_get => |o| try o.store.runGet(self, o.bounds, exec),
        .store_get_key => |o| try o.store.runGetKey(self, o.bounds, exec),
        .store_get_all => |o| try o.store.runGetAll(self, o.args, o.mode, exec),
        .store_count => |o| try o.store.runCount(self, o.bounds, exec),
        .store_delete => |o| try o.store.runDelete(self, o.bounds, exec),
        .store_clear => |store| try store.runClear(self, exec),
        .store_write => |o| try o.store.runWrite(self, o.kind, o.value, o.key, exec),
        .index_get => |o| try o.index.runGet(self, o.bounds, exec),
        .index_get_key => |o| try o.index.runGetKey(self, o.bounds, exec),
        .index_get_all => |o| try o.index.runGetAll(self, o.args, o.mode, exec),
        .index_count => |o| try o.index.runCount(self, o.bounds, exec),
        .cursor_iterate => |o| try o.cursor.runIterate(o.seek, o.offset),
        .cursor_update => |o| try o.cursor.runUpdate(self, o.key, o.value, exec),
        .cursor_delete => |o| try o.cursor.runDelete(self, o.key),
    }
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(IDBRequest);

    pub const Meta = struct {
        pub const name = "IDBRequest";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const readyState = bridge.accessor(IDBRequest.getReadyState, null, .{});
    pub const result = bridge.accessor(IDBRequest.getResult, null, .{});
    pub const source = bridge.accessor(IDBRequest.getSource, null, .{});
    pub const transaction = bridge.accessor(IDBRequest.getTransaction, null, .{});
    pub const @"error" = bridge.accessor(IDBRequest.getError, null, .{});
    pub const onsuccess = EventTarget.handlerAccessor(IDBRequest, "success");
    pub const onerror = EventTarget.handlerAccessor(IDBRequest, "error");
};
