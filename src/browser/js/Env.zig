// Copyright (C) 2023-2025  Lightpanda (Selecy SAS)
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

const js = @import("js.zig");
const bridge = @import("bridge.zig");
const Context = @import("Context.zig");
const Anchor = @import("handle.zig").Anchor;
const WasmStreaming = @import("WasmStreaming.zig");
const Isolate = @import("Isolate.zig");
const Platform = @import("Platform.zig");
const Inspector = @import("Inspector.zig");
const Attribution = @import("Attribution.zig");

const App = @import("../../App.zig");
const string = @import("../../string.zig");

const Frame = @import("../Frame.zig");
const Window = @import("../webapi/Window.zig");
const WorkerGlobalScope = @import("../webapi/WorkerGlobalScope.zig");
const SharedWorkerGlobalScope = @import("../webapi/SharedWorkerGlobalScope.zig");
const ServiceWorkerGlobalScope = @import("../webapi/ServiceWorkerGlobalScope.zig");
const DedicatedWorkerGlobalScope = @import("../webapi/DedicatedWorkerGlobalScope.zig");

const v8 = js.v8;
const log = lp.log;

const JsApis = bridge.JsApis;
const Allocator = std.mem.Allocator;

const MAX_CONTEXTS = if (lp.build_config.wpt_extensions) 8192 else 128;

fn initClassIds() void {
    inline for (JsApis, 0..) |JsApi, i| {
        JsApi.Meta.class_id = i;
    }
}

var class_id_once = lp.once(initClassIds);

// The Env maps to a V8 isolate, which represents a isolated sandbox for
// executing JavaScript. The Env is where we'll define our V8 <-> Zig bindings,
// and it's where we'll start ExecutionWorlds, which actually execute JavaScript.
// The `S` parameter is arbitrary state. When we start an ExecutionWorld, an instance
// of S must be given. This instance is available to any Zig binding.
// The `types` parameter is a tuple of Zig structures we want to bind to V8.
const Env = @This();

const CALL_ARENA_RETAIN = 1024 * 16;
const LOCAL_ARENA_RETAIN = 1024 * 16;

app: *App,

allocator: Allocator,

platform: *const Platform,

// the global isolate
isolate: js.Isolate,

contexts: std.ArrayList(*Context),

// just kept around because we need to free it on deinit
isolate_params: *v8.CreateParams,

context_id: usize,

// Maps origin -> shared Origin contains, for v8 values shared across
// same-origin Contexts. There's a mismatch here between our JS model and our
// Browser model. Origins only live as long as the root frame of a session exists.
// It would be wrong/dangerous to re-use an Origin across root frame navigations.

// Global handles that need to be freed on deinit
eternal_function_templates: []v8.Eternal,

// Dynamic slice to avoid circular dependency on JsApis.len at comptime
templates: []*const v8.FunctionTemplate,

// Inspector associated with the Isolate. Exists when CDP is being used.
inspector: ?*Inspector,

// We can store data in a v8::Object's Private data bag. The keys are v8::Private
// which an be created once per isolate.
private_symbols: PrivateSymbols,

// Interned names for `hideServiceWorker` and `hideSecureContextInterfaces`.
disabled_api_names: DisabledApiNames,

microtask_queues_are_running: bool,

// An arena with a lifetime guaranteed to be for exactly 1 invoking of a Zig
// function from JS: every return to JS resets it, whichever context made the
// call. One for the isolate, since "no JS runs between the allocation and its
// last use" is a promise about the isolate's stack, not about one context.
_local_arena: *lp.Arena,
local_arena: Allocator,

// Like local_arena, but survives calls back into JS: only reset when the
// outermost call returns (call_depth == 0).
_call_arena: *lp.Arena,
call_arena: Allocator,

// How many calls between JS and Zig are on the stack, in any context. Because
// calls can be nested (e.g. a function calling a callback), the call_arena can
// only be reset, and a microtask checkpoint can only happen, when this is 0.
call_depth: usize = 0,

// Task ids and the running task's tag (see Attribution.zig).
attribution: Attribution,

// Set from network thread, saying termination should happen. Read from worker
// thread making sure terminate hasn't been canceled.
terminate_requested: std.atomic.Value(bool) = .init(false),

// Boot-clock ms at which the watchdog asked for a stall report; 0 = none.
// Set by the watchdog thread, consumed on the worker by terminateInterrupt so
// the stalled script can be identified before it is killed.
stall_report_requested_at: std.atomic.Value(u64) = .init(0),
// How long the worker had stalled when the watchdog requested the report.
// Published before stall_report_requested_at, so it's visible to whoever
// observes that as non-zero.
stall_report_stalled_ms: std.atomic.Value(u64) = .init(0),

// Set by the near-heap-limit callback, consumed on the worker by
// terminateInterrupt so the script that ran out of heap is identified before
// it is killed.
heap_report_requested: std.atomic.Value(bool) = .init(false),

// Sticky flag set by onNearHeapLimit outside teardown. Unlike
// heap_report_requested, cancelTerminate leaves this set so callers (such as
// MCP) can tell a JS heap-limit termination apart from a watchdog stall and
// avoid resetting an exhausted isolate.
heap_limit_reached: std.atomic.Value(bool) = .init(false),

// Set while a V8 context (or the isolate) is being disposed.
tearing_down: bool = false,

heap_limit_protected: bool = false,

// Message for the next TypeError the bridge builds. Set by local.typeError.
// Think of it as our own little global errno. How cute.
error_message: ?[]const u8 = null,

gc_request_min: ?u64,

pub const InitOpts = struct {
    with_inspector: bool = false,
};

pub fn init(app: *App, opts: InitOpts) !Env {
    if (comptime lp.IS_DEBUG) {
        comptime {
            // V8 requirement for any data using SetAlignedPointerInInternalField
            const a = @alignOf(@import("TaggedOpaque.zig"));
            std.debug.assert(a >= 2 and a % 2 == 0);
        }
    }

    // Initialize class IDs once before any V8 work
    class_id_once.call();

    const allocator = app.allocator;
    const snapshot = &app.snapshot;

    var params = try allocator.create(v8.CreateParams);
    errdefer allocator.destroy(params);
    v8.v8__Isolate__CreateParams__CONSTRUCT(params);
    params.snapshot_blob = @ptrCast(&snapshot.startup_data);

    params.array_buffer_allocator = v8.v8__ArrayBuffer__Allocator__NewDefaultAllocator(js.ArrayBuffer.MAX_LENGTH).?;
    errdefer v8.v8__ArrayBuffer__Allocator__DELETE(params.array_buffer_allocator.?);

    params.external_references = snapshot.external_references;

    if (app.config.v8MaxHeapMb()) |mb| {
        v8.v8__ResourceConstraints__ConfigureDefaultsFromHeapSize(
            &params.constraints,
            0,
            @as(usize, mb) * 1024 * 1024,
        );
    }

    var isolate = js.Isolate.init(params);
    errdefer isolate.deinit();
    const isolate_handle = isolate.handle;

    v8.v8__Isolate__SetHostImportModuleDynamicallyCallback(isolate_handle, Context.dynamic_module_callback);
    v8.v8__Isolate__SetPromiseRejectCallback(isolate_handle, promiseRejectCallback);
    // Also set on the snapshot isolate, see Snapshot.create.
    v8.v8__Isolate__SetWasmStreamingCallback(isolate_handle, WasmStreaming.callback);
    v8.v8__Isolate__SetMicrotasksPolicy(isolate_handle, v8.kExplicit);
    v8.v8__Isolate__SetFatalErrorHandler(isolate_handle, fatalCallback);
    v8.v8__Isolate__SetOOMErrorHandler(isolate_handle, oomCallback);

    if (comptime lp.IS_DEBUG) {
        v8.v8__Isolate__SetCaptureStackTraceForUncaughtExceptions(isolate_handle, true, 64);
    }

    isolate.enter();
    errdefer isolate.exit();

    _ = v8.v8__Isolate__AddMessageListener(isolate_handle, messageCallback);
    v8.v8__Isolate__SetHostInitializeImportMetaObjectCallback(isolate_handle, Context.metaObjectCallback);

    // Allocate arrays dynamically to avoid comptime dependency on JsApis.len
    const eternal_function_templates = try allocator.alloc(v8.Eternal, JsApis.len);
    errdefer allocator.free(eternal_function_templates);

    const templates = try allocator.alloc(*const v8.FunctionTemplate, JsApis.len);
    errdefer allocator.free(templates);

    var private_symbols: PrivateSymbols = undefined;
    var disabled_api_names: DisabledApiNames = undefined;
    {
        var temp_scope: js.HandleScope = undefined;
        temp_scope.init(isolate);
        defer temp_scope.deinit();

        inline for (JsApis, 0..) |_, i| {
            const data = v8.v8__Isolate__GetDataFromSnapshotOnce(isolate_handle, snapshot.data_start + i);
            const function_handle: *const v8.FunctionTemplate = @ptrCast(data);
            // Make function template eternal
            v8.v8__Eternal__New(isolate_handle, @ptrCast(function_handle), &eternal_function_templates[i]);

            // Extract the local handle from the global for easy access
            const eternal_ptr = v8.v8__Eternal__Get(&eternal_function_templates[i], isolate_handle);
            templates[i] = @ptrCast(@alignCast(eternal_ptr.?));
        }

        private_symbols = PrivateSymbols.init(isolate_handle);
        disabled_api_names = DisabledApiNames.init(isolate_handle);
    }

    const local_arena = try app.arena_factory.acquire("Env.local_arena");
    errdefer local_arena.release();

    const call_arena = try app.arena_factory.acquire("Env.call_arena");
    errdefer call_arena.release();

    var inspector: ?*js.Inspector = null;
    if (opts.with_inspector) {
        inspector = try Inspector.init(allocator, isolate_handle);
    }

    return .{
        .app = app,
        .context_id = 0,
        .allocator = allocator,
        .contexts = .empty,
        .isolate = isolate,
        .attribution = .{ .isolate = isolate },
        .platform = &app.platform,
        .templates = templates,
        .isolate_params = params,
        .inspector = inspector,
        .private_symbols = private_symbols,
        .disabled_api_names = disabled_api_names,
        .microtask_queues_are_running = false,
        ._local_arena = local_arena,
        .local_arena = local_arena.allocator(),
        ._call_arena = call_arena,
        .call_arena = call_arena.allocator(),
        .gc_request_min = app.config.v8GCRequestMin(),
        .eternal_function_templates = eternal_function_templates,
    };
}

pub fn deinit(self: *Env) void {
    // Prevent callbacks during isolate disposal.
    self.tearing_down = true;
    self.releaseHeapLimit();

    if (comptime lp.IS_DEBUG) {
        std.debug.assert(self.call_depth == 0);
        std.debug.assert(self.contexts.items.len == 0);
    }
    for (self.contexts.items) |ctx| {
        ctx.deinit();
    }
    self.contexts.deinit(self.allocator);

    const app = self.app;
    const allocator = app.allocator;

    if (self.inspector) |i| {
        i.deinit();
    }

    allocator.free(self.templates);
    allocator.free(self.eternal_function_templates);
    self.private_symbols.deinit();
    self._call_arena.release();
    self._local_arena.release();

    // This has to be before it's destroyed, since the handle has to exist to
    // be able to notify the platform about it. Documentation hits at this order:
    // "Notifies the given platform about the Isolate getting deleted soon"
    v8.v8__Platform__NotifyIsolateShutdown(self.platform.handle, self.isolate.handle);
    self.isolate.exit();
    self.isolate.deinit();
    v8.v8__ArrayBuffer__Allocator__DELETE(self.isolate_params.array_buffer_allocator.?);
    allocator.destroy(self.isolate_params);
}

// In debug, free back to the backing allocator so a stale pointer trips the
// SafeAllocator's use-after-free detection; in release, retain a buffer to
// avoid realloc churn.
pub fn resetLocalArena(self: *Env) void {
    _ = self._local_arena._arena.reset(if (comptime lp.IS_DEBUG) .free_all else .{ .retain_with_limit = LOCAL_ARENA_RETAIN });
}

pub fn resetCallArena(self: *Env) void {
    _ = self._call_arena._arena.reset(if (comptime lp.IS_DEBUG) .free_all else .{ .retain_with_limit = CALL_ARENA_RETAIN });
}

const ContextParams = struct {
    identity: *js.Identity,
    identity_arena: Allocator,
    debug_name: []const u8 = "Context",
    // For an isolated world, this is the main world of its `Frame`.
    main_world: ?*Context = null,
};

pub fn createContext(self: *Env, frame: *Frame, params: ContextParams) !*Context {
    return self._createContext(frame, params);
}

pub fn createWorkerContext(self: *Env, worker: *WorkerGlobalScope, params: ContextParams) !*Context {
    return self._createContext(worker, params);
}

fn _createContext(self: *Env, global: anytype, params: ContextParams) !*Context {
    const T = @TypeOf(global);
    const is_frame = T == *Frame;

    // Before the identity map is given the window: its strong handle would keep
    // the v8 context of a failed page alive.
    if (self.contexts.items.len >= MAX_CONTEXTS) {
        return error.TooManyContexts;
    }
    try self.contexts.ensureUnusedCapacity(self.allocator, 1);

    const context_arena = try self.app.arena_factory.acquire(params.debug_name);
    errdefer context_arena.release();

    const isolate = self.isolate;
    var hs: js.HandleScope = undefined;
    hs.init(isolate);
    defer hs.deinit();

    const microtask_queue = global.page.group.microtask_queue;

    // Reuse the window's existing global proxy across an in-place navigation.
    // The same *Window keeps its identity_map entry so reattaching it to the
    // new context preserves WindowProxy identity
    const reuse_global_object: ?*const v8.Value = blk: {
        if (comptime !is_frame) break :blk null;
        const existing = params.identity.identity_map.getPtr(js.Identity.keyOf(global.window)) orelse break :blk null;
        break :blk @ptrCast(v8.v8__Global__Get(existing, isolate.handle));
    };

    // Restore the context from the snapshot
    // (0 = Page, 1 = DedicatedWorker, 2 = SharedWorker, 3 = ServiceWorker)
    const snapshot_index: u32 = if (comptime is_frame) 0 else switch (global._type) {
        .dedicated => 1,
        .shared => 2,
        .service => 3,
    };
    const v8_context = v8.v8__Context__FromSnapshot__Config(isolate.handle, snapshot_index, &.{
        .global_template = null,
        .global_object = reuse_global_object,
        .microtask_queue = microtask_queue.handle,
    }).?;

    // Create the v8::Context and wrap it in a v8::Global
    var context_global: v8.Global = undefined;
    v8.v8__Global__New(isolate.handle, v8_context, &context_global);
    errdefer v8.v8__Global__Reset(&context_global);

    // Get the global object for the context
    const global_obj = v8.v8__Context__Global(v8_context).?;

    if (global._session.experimental_features.serviceworker == false) {
        self.hideServiceWorker(is_frame, v8_context, global_obj);
    }

    // Store our TAO inside the internal field of the global object. This
    // maps the v8::Object -> Zig instance.
    const TaggedOpaque = @import("TaggedOpaque.zig");
    const tao: TaggedOpaque = if (comptime is_frame) .init(Window, global.window) else switch (global._type) {
        .dedicated => |scope| .init(DedicatedWorkerGlobalScope, scope),
        .shared => |scope| .init(SharedWorkerGlobalScope, scope),
        .service => |scope| .init(ServiceWorkerGlobalScope, scope),
    };
    try tao.store(global_obj, params.identity_arena);

    const context_id = self.context_id;
    self.context_id = context_id + 1;

    const page = global.page;
    const origin = try page.getOrCreateOrigin(null);
    errdefer page.releaseOrigin(origin);

    const context = try context_arena.create(Context);

    // `Anchor` is owned by the `PageGroup` and `Context` holds a pointer to
    // it. An `Anchor` can, and is going to, outlive the `Context`.
    const anchor = try page.arena.create(Anchor);
    anchor.* = .{
        .context = context,
        .page_group = page.group,
        .main = if (params.main_world) |main| main.anchor else anchor,
    };

    context.* = .{
        .env = self,
        .global = if (comptime is_frame) .{ .frame = global } else .{ .worker = global },
        .origin = origin,
        .id = context_id,
        .page = page,
        .isolate = isolate,
        .arena = context_arena,
        .anchor = anchor,
        .handle = context_global,
        .templates = self.templates,
        .call_arena = self.call_arena,
        .local_arena = self.local_arena,
        .microtask_queue = microtask_queue.handle,
        .script_manager = if (comptime is_frame) &global._script_manager.base else &global._script_manager,
        .scheduler = .init(context_arena.allocator(), &self.attribution, &page.settle),
        .identity = params.identity,
        .identity_arena = params.identity_arena,
        .execution = undefined,
        .attribution = &self.attribution,
    };

    context.execution = .{
        .js = context,
        .url = &global.url,
        .charset = &global.charset,
        .page_arena = if (comptime is_frame) global.page_arena else global.arena,
        .page = context.page,
        .session = page.session,
        .call_arena = self.call_arena,
        .local_arena = self.local_arena,
        ._factory = global._factory,
        ._scheduler = &context.scheduler,
    };

    // Register in the identity map. Multiple contexts can be created for the
    // same global (via CDP), so we only register the first one.
    const identity_key = if (comptime is_frame) js.Identity.keyOf(global.window) else switch (global._type) {
        inline else => |scope| js.Identity.keyOf(scope),
    };
    const gop = try params.identity.identity_map.getOrPut(params.identity.allocator, identity_key);
    if (gop.found_existing == false) {
        var global_global: v8.Global = undefined;
        v8.v8__Global__New(isolate.handle, global_obj, &global_global);
        gop.value_ptr.* = global_global;
    }

    // Store a pointer to our context inside the v8 context so that, given
    // a v8 context, we can get our context out
    v8.v8__Context__SetAlignedPointerInEmbedderData(v8_context, 1, @ptrCast(context));

    self.contexts.appendAssumeCapacity(context);

    return context;
}

// When ServiceWorkers are disabled (as they are by default), or the frame isn't
// a secure context, this must be false:
//     'serviceWorker' in navigator
// If you disable ServiceWorkers in FireFox (about:config) this is the behavior
// you get, and it seems to be the safest way to not break sites. BUT, the
// accessor is baked into the snapshot, so every frame context deletes it from
// its own Navigator.prototype (2 Gets + 1 Delete).
// (If this proves to be an issue, we could swap the logic, and dynamically ADD
// it when it is enabled, but that's a lot more code).
pub fn hideServiceWorker(self: *const Env, comptime is_frame: bool, v8_context: *const v8.Context, global_obj: *const v8.Object) void {
    if (comptime is_frame) {
        self.deletePrototypeMember(v8_context, global_obj, "navigator", "service_worker");
    }

    // A worker global scope's members are on its prototype and mirrored onto the
    // global itself. Window's are only on the global.
    if (comptime !is_frame) {
        self.deletePrototypeMember(v8_context, global_obj, "worker_global_scope", "caches");
    }
    self.deleteGlobal(v8_context, global_obj, "caches");
}

// [SecureContext] interfaces that a frame without a potentially trustworthy
// origin must not see. Like serviceWorker, they're baked into the snapshot, so
// they're deleted per context rather than never added.
pub fn hideSecureContextInterfaces(self: *const Env, v8_context: *const v8.Context, global_obj: *const v8.Object) void {
    inline for (.{ "payment_request", "payment_response", "payment_request_update_event", "payment_method_change_event", "clipboard_interface" }) |name| {
        self.deleteGlobal(v8_context, global_obj, name);
    }
    self.deletePrototypeMember(v8_context, global_obj, "navigator", "clipboard");
}

fn deleteGlobal(self: *const Env, v8_context: *const v8.Context, global_obj: *const v8.Object, comptime name: []const u8) void {
    var deleted: v8.MaybeBool = undefined;
    v8.v8__Object__Delete(global_obj, v8_context, @ptrCast(self.disabled_api_names.get(self.isolate.handle, name)), &deleted);
    if (deleted.has_value == false or deleted.value == false) {
        log.warn(.js, "API not hidden", .{ .interface = "global", .member = name });
    }
}

fn deletePrototypeMember(self: *const Env, v8_context: *const v8.Context, global_obj: *const v8.Object, comptime interface: []const u8, comptime member: []const u8) void {
    const isolate = self.isolate.handle;
    const names = &self.disabled_api_names;

    const constructor = v8.v8__Object__Get(global_obj, v8_context, @ptrCast(names.get(isolate, interface))) orelse return;
    const prototype = v8.v8__Object__Get(@ptrCast(constructor), v8_context, @ptrCast(names.get(isolate, "prototype"))) orelse return;

    var deleted: v8.MaybeBool = undefined;
    v8.v8__Object__Delete(@ptrCast(prototype), v8_context, @ptrCast(names.get(isolate, member)), &deleted);
    if (deleted.has_value == false or deleted.value == false) {
        log.warn(.js, "experimental API not hidden", .{ .interface = interface, .member = member });
    }
}

pub fn destroyContext(self: *Env, context: *Context) void {
    for (self.contexts.items, 0..) |ctx, i| {
        if (ctx == context) {
            _ = self.contexts.swapRemove(i);
            break;
        }
    } else {
        if (comptime lp.IS_DEBUG) {
            @panic("Tried to remove unknown context");
        }
    }

    const isolate = self.isolate;
    if (self.inspector) |inspector| {
        var hs: js.HandleScope = undefined;
        hs.init(isolate);
        defer hs.deinit();
        inspector.contextDestroyed(@ptrCast(v8.v8__Global__Get(&context.handle, isolate.handle)));
    }

    context.deinit();
}

pub fn runMicrotasks(self: *Env) void {
    // Checkpoints only happen at en empty JS stack.
    if (self.call_depth > 0) {
        return;
    }

    if (self.microtask_queues_are_running == false) {
        const v8_isolate = self.isolate.handle;

        if (self.terminatePending()) {
            return;
        }

        self.microtask_queues_are_running = true;
        defer self.microtask_queues_are_running = false;

        const task_scope = self.attribution.preserve();
        defer task_scope.exit();

        // Re-read len/items each iteration: a checkpoint can run JS that creates
        // a new context (e.g. an iframe), appending to (and reallocating) the list.
        // The contexts of a PageGroup share a queue: the first one runs the jobs
        // of all of them.
        var i: usize = 0;
        while (i < self.contexts.items.len) : (i += 1) {
            const ctx = self.contexts.items[i];
            // Reporting a rejection runs the page's listeners, which can queue
            // microtasks: checkpoint again, a bounded number of times.
            var rounds: u8 = 0;
            while (true) : (rounds += 1) {
                const page_scope = ctx.page.logScope();
                v8.v8__MicrotaskQueue__PerformCheckpoint(ctx.microtask_queue, v8_isolate);
                const reported = !self.terminatePending() and rounds < max_rejection_rounds and self.reportRejectedPromises(ctx);
                page_scope.exit();

                if (self.terminatePending()) {
                    if (v8.v8__Isolate__IsExecutionTerminating(v8_isolate)) {
                        // No context is entered (checked above), so it's safe to
                        // clear the termination flag.
                        v8.v8__Isolate__CancelTerminateExecution(v8_isolate);
                    }
                    return;
                }
                if (!reported) {
                    break;
                }
            }
        }
    }
}

// Bounds the checkpoints a chain of unhandled rejections can trigger in a row.
// What is left waits for the next checkpoint.
const max_rejection_rounds = 16;

// HTML's "notify about rejected promises", at the end of the microtask
// checkpoint: a promise still rejected without a handler is unhandled. The
// global gets "unhandledrejection" and, unless that is cancelled, the
// rejection is reported as uncaught. Returns whether there was any, in which
// case page code may have run and queued microtasks, and the context is still
// alive.
fn reportRejectedPromises(self: *Env, ctx: *Context) bool {
    if (ctx.rejected_promises.items.len == 0) {
        return false;
    }

    var batch = ctx.rejected_promises;
    ctx.rejected_promises = .empty;
    defer batch.deinit(self.allocator);
    defer for (batch.items) |promise| promise.release();

    for (batch.items) |global| {
        if (self.terminatePending()) {
            break;
        }
        // A listener removed the frame this context belonged to.
        if (std.mem.findScalar(*Context, self.contexts.items, ctx) == null) {
            return false;
        }

        var ls: js.Local.Scope = undefined;
        ctx.localScope(&ls);
        defer ls.deinit();

        const promise = global.local(&ls.local);
        reportRejectedPromise(ctx, promise, promise.result());
    }
    return true;
}

fn reportRejectedPromise(ctx: *Context, promise: js.Promise, reason: js.Value) void {
    // Reporting calls back into Zig (the listeners, the reason's toString). At
    // call_depth 0 that resets the call_arena, which holds the location.
    ctx.env.call_depth += 1;
    defer ctx.env.call_depth -= 1;

    ctx.page.recordJsError(error.JsException);
    ctx.page.status.noteException(reason.toStringSlice() catch "");

    const canceled = switch (ctx.global) {
        .frame => |frame| frame.window.unhandledPromiseRejection(true, promise, reason, frame),
        .worker => |wsg| wsg.unhandledPromiseRejection(true, promise, reason),
    } catch |err| {
        log.debug(.browser, "unhandled rejection handler", .{ .err = err, .target = if (ctx.global == .frame) "window" else "worker" });
        return;
    };
    if (canceled) {
        return;
    }

    const thrown: js.Thrown = .{ .value = reason };
    const location = thrown.errorLocation(ctx.call_arena) catch js.Value.ErrorLocation{};
    log.warn(.page_error, "unhandled rejection", .{
        .reason = reason.toStringSlice() catch "Unknown reason",
        .url = location.url,
        .line = location.line,
        .column = location.column,
    });
    switch (ctx.global) {
        .frame => |frame| Window.notifyExceptionThrown(reason, location, .rejection, frame),
        // As with a worker's reportError, logged only.
        .worker => {},
    }
}

pub fn runMacrotasks(self: *Env) !void {
    if (self.terminatePending()) {
        return;
    }

    // Re-read len/items each iteration: scheduler.run() can create a new context
    // (e.g. an iframe), appending to (and reallocating) the list.
    var i: usize = 0;
    while (i < self.contexts.items.len) : (i += 1) {
        const ctx = self.contexts.items[i];
        if (comptime lp.IS_TEST == false) {
            // I hate this comptime check as much as you do. But we have tests
            // which rely on short execution before shutdown. In real world, it's
            // underterministic whether a timer will or won't run before the
            // frame shutsdown. But for tests, we need to run them to their end.
            if (ctx.scheduler.hasReadyTasks() == false) {
                continue;
            }
        }

        var hs: js.HandleScope = undefined;
        const entered = ctx.enter(&hs);
        defer entered.exit();
        try ctx.scheduler.run();
    }
}

pub fn hasMacrotasks(self: *Env) bool {
    for (self.contexts.items) |ctx| {
        if (ctx.scheduler.blocksCompletion()) {
            return true;
        }
    }
    return false;
}

pub fn msToNextTask(self: *Env) ?u64 {
    var next_task: u64 = std.math.maxInt(u64);
    for (self.contexts.items) |ctx| {
        const candidate = ctx.scheduler.msToNext() orelse continue;
        next_task = @min(candidate, next_task);
    }
    return if (next_task == std.math.maxInt(u64)) null else next_task;
}

pub fn msToNextBlockingTask(self: *Env) ?u64 {
    var next_task: u64 = std.math.maxInt(u64);
    for (self.contexts.items) |ctx| {
        const candidate = ctx.scheduler.msToNextBlocking() orelse continue;
        next_task = @min(candidate, next_task);
    }
    return if (next_task == std.math.maxInt(u64)) null else next_task;
}

pub fn pumpMessageLoop(self: *const Env) void {
    var hs: v8.HandleScope = undefined;
    v8.v8__HandleScope__CONSTRUCT(&hs, self.isolate.handle);
    defer v8.v8__HandleScope__DESTRUCT(&hs);

    const isolate = self.isolate.handle;
    const platform = self.platform.handle;
    while (v8.v8__Platform__PumpMessageLoop(platform, isolate, false)) {}
}

pub fn setForegroundTaskPostedCallback(self: *const Env, callback: v8.ForegroundTaskPostedCallback, ctx: ?*anyopaque) void {
    v8.v8__Platform__SetForegroundTaskPostedCallback(self.platform.handle, self.isolate.handle, callback, ctx);
}

pub fn hasBackgroundTasks(self: *const Env) bool {
    return v8.v8__Isolate__HasPendingBackgroundTasks(self.isolate.handle);
}

pub fn waitForBackgroundTasks(self: *Env) void {
    var hs: v8.HandleScope = undefined;
    v8.v8__HandleScope__CONSTRUCT(&hs, self.isolate.handle);
    defer v8.v8__HandleScope__DESTRUCT(&hs);

    const isolate = self.isolate.handle;
    const platform = self.platform.handle;
    while (v8.v8__Isolate__HasPendingBackgroundTasks(isolate)) {
        _ = v8.v8__Platform__PumpMessageLoop(platform, isolate, true);
        self.runMicrotasks();
    }
}

pub fn runIdleTasks(self: *const Env) void {
    v8.v8__Platform__RunIdleTasks(self.platform.handle, self.isolate.handle, 1);
}

// V8 doesn't immediately free memory associated with
// a Context, it's managed by the garbage collector. We use the
// `memoryPressureNotification` call on the isolate to encourage v8 to free
// any contexts which have been freed.
// Skips if there's little to reclaim
pub fn memoryPressureNotification(self: *Env, level: Isolate.MemoryPressureLevel) void {
    const request_min = self.gc_request_min orelse return;
    const stats = self.isolate.getHeapStatistics();
    if (stats.used_heap_size + stats.external_memory < request_min) {
        return;
    }
    var handle_scope: js.HandleScope = undefined;
    handle_scope.init(self.isolate);
    defer handle_scope.deinit();
    self.isolate.memoryPressureNotification(level);
}

// The single "must not run JS" predicate. TerminateExecution is only ever
// called from terminateInterrupt, on the isolate's thread, after this flag,
// so it's always at least as true as v8__Isolate__IsExecutionTerminating —
// and it stays true after V8 consumes the terminate on the JSEntry unwind,
// which is what stops a fresh eval from re-entering mid-teardown.
pub fn terminatePending(self: *const Env) bool {
    return self.terminate_requested.load(.acquire);
}

/// We need a stable pointer for `*Env`, so can't be setup in `init`.
pub fn protectHeapLimit(self: *Env) void {
    self.heap_limit_protected = true;
    v8.v8__Isolate__AddNearHeapLimitCallback(self.isolate.handle, nearHeapLimit, self);
    v8.v8__Isolate__AutomaticallyRestoreInitialHeapLimit(self.isolate.handle, 0.5);
}

/// True once `onNearHeapLimit` fired outside teardown.
pub fn heapLimitReached(self: *const Env) bool {
    return self.heap_limit_reached.load(.acquire);
}

// v8 is telling us it's about to run out of memory for this isolate. We'll
// do two things:
// 1 - Terminate the execution (attempting to prevent v8 from OOM'ing the process)
// 2 - Grant more headroom so execution can reach a stack-guard check, where
//     the terminate lands
//
// The terminate must go through requestTerminate (RequestInterrupt), NOT a
// direct TerminateExecution: we're mid-GC, which is an arbitrary point —
// possibly inside a microtask run — and flagging termination there lets the
// run complete with a result while the isolate is terminating, tripping
// V8's DCHECK(maybe_result.is_null()) in MicrotaskQueue::RunMicrotasks. The
// interrupt lands at a stack-guard check, where termination unwinds the way
// V8 expects.
fn nearHeapLimit(data: ?*anyopaque, current_limit: usize, initial_limit: usize) callconv(.c) usize {
    const self: *Env = @ptrCast(@alignCast(data.?));
    return self.onNearHeapLimit(current_limit, initial_limit);
}

fn releaseHeapLimit(self: *Env) void {
    if (self.heap_limit_protected == false) {
        return;
    }
    self.heap_limit_protected = false;
    v8.v8__Isolate__RemoveNearHeapLimitCallback(self.isolate.handle, nearHeapLimit, 0);
}

fn onNearHeapLimit(self: *Env, current_limit: usize, initial_limit: usize) usize {
    lp.metrics.js_heap_limits.incr();
    log.err(.app, "JS heap limit reached", .{
        .initial_limit = initial_limit,
        .current_limit = current_limit,
        .tearing_down = self.tearing_down,
    });

    // Context disposal can trigger this after execution has ended.
    if (self.tearing_down == false) {
        self.heap_limit_reached.store(true, .release);
        self.heap_report_requested.store(true, .release);
        self.requestTerminate();
    }

    // give it 256MB more to, hopefully, shtudown cleanly
    return @max(current_limit, initial_limit + 256 * 1024 * 1024);
}

// Called from the network thread, caused v8 to eventually call terminateInterrupt
pub fn requestTerminate(self: *Env) void {
    self.terminate_requested.store(true, .release);
    v8.v8__Isolate__RequestInterrupt(self.isolate.handle, terminateInterrupt, self);
}

// Called from the watchdog thread. Like requestTerminate, but the worker also
// logs the running script's frame URL and stack before termination.
pub fn requestTerminateForStall(self: *Env, stalled_ms: u64) void {
    self.stall_report_stalled_ms.store(stalled_ms, .monotonic);
    self.stall_report_requested_at.store(@max(lp.datetime.milliTimestamp(.boot), 1), .release);
    self.requestTerminate();
}

// Boot-clock ms at which a stall report was requested but not yet logged by
// the worker, or null. Read by the watchdog thread.
pub fn pendingStallReport(self: *const Env) ?u64 {
    const requested_at = self.stall_report_requested_at.load(.acquire);
    return if (requested_at == 0) null else requested_at;
}

// Runs on the worker thread
fn terminateInterrupt(_: ?*v8.Isolate, data: ?*anyopaque) callconv(.c) void {
    const self: *Env = @ptrCast(@alignCast(data.?));
    if (self.terminate_requested.load(.acquire)) {
        self.logPendingReports();
        v8.v8__Isolate__TerminateExecution(self.isolate.handle);
    }
}

// Runs on the worker thread, while the script being stopped is on the stack.
pub fn logPendingReports(self: *Env) void {
    const requested_at = self.stall_report_requested_at.swap(0, .acq_rel);
    if (requested_at != 0) {
        self.logStall(requested_at);
    }
    if (self.heap_report_requested.swap(false, .acq_rel)) {
        self.logHeapLimit();
    }
}

const SCRIPT_STACK_FRAMES = 12;
const SCRIPT_URL_MAX = 512;

const ScriptReport = struct {
    url: []const u8 = "",
    page_url: []const u8 = "",
    stack: []const u8 = "",
};

// Runs on the worker thread, inside a V8 interrupt: reads the current stack
// but never runs JavaScript. Everything returned is either in `stack_buf` or
// owned by the frame, so it's only valid until the caller returns.
fn scriptReport(self: *Env, stack_buf: []u8) ScriptReport {
    const isolate = self.isolate.handle;
    var hs: v8.HandleScope = undefined;
    v8.v8__HandleScope__CONSTRUCT(&hs, isolate);
    defer v8.v8__HandleScope__DESTRUCT(&hs);

    var report: ScriptReport = .{};
    if (Context.fromIsolate(self.isolate)) |entry| {
        const ctx, _ = entry;
        report.url = string.truncateUtf8(ctx.global.url(), SCRIPT_URL_MAX);
        report.page_url = string.truncateUtf8(switch (ctx.global) {
            .frame => |frame| frame.page.frame.url,
            .worker => |worker| worker.page.frame.url,
        }, SCRIPT_URL_MAX);
    }

    var writer: std.Io.Writer = .fixed(stack_buf);
    if (v8.v8__StackTrace__CurrentStackTrace__STATIC(isolate, SCRIPT_STACK_FRAMES)) |stack| {
        // A full buffer truncates the stack; the frames written are kept.
        js.writeStackTrace(isolate, stack, &writer) catch {};
    }
    report.stack = writer.buffered();
    return report;
}

fn logStall(self: *Env, requested_at: u64) void {
    var stack_buf: [1536]u8 = undefined;
    const report = self.scriptReport(&stack_buf);
    log.warn(.watchdog, "watchdog stall script", .{
        .stalled_ms = self.stall_report_stalled_ms.load(.monotonic),
        .url = report.url,
        .page_url = report.page_url,
        // Large when the stall was in native code: the interrupt only lands
        // once control is back in JavaScript.
        .interrupt_delay_ms = lp.datetime.milliTimestamp(.boot) -| requested_at,
        .stack = report.stack,
    });
}

// The stack is whatever runs when the interrupt lands. That's usually the
// allocating script, but not necessarily the one holding the memory, and if
// the limit was hit from native code it's the next script to run.
fn logHeapLimit(self: *Env) void {
    var stack_buf: [1536]u8 = undefined;
    const report = self.scriptReport(&stack_buf);
    log.err(.app, "JS heap limit script", .{
        .url = report.url,
        .page_url = report.page_url,
        .stack = report.stack,
    });
}

/// Clears a pending termination so V8 calls (e.g. those made during cleanup)
/// don't keep tripping over the terminating-state asserts. Safe to call
/// unconditionally; a no-op if termination wasn't pending. Also clears the
/// requestTerminate gate so any still-pending interrupt becomes a no-op.
pub fn cancelTerminate(self: *Env) void {
    self.terminate_requested.store(false, .release);
    self.stall_report_requested_at.store(0, .release);
    self.heap_report_requested.store(false, .release);
    v8.v8__Isolate__CancelTerminateExecution(self.isolate.handle);
}

/// Like `runMicrotasks`, but for the isolate-default queue used by contexts
/// created outside `createContext` (the agent runtime's bare context), which
/// aren't tracked in `contexts`.
pub fn performIsolateMicrotasks(self: *Env) void {
    if (self.terminatePending()) return;
    v8.v8__Isolate__PerformMicrotaskCheckpoint(self.isolate.handle);
}

fn promiseRejectCallback(message_handle: v8.PromiseRejectMessage) callconv(.c) void {
    const promise_event = v8.v8__PromiseRejectMessage__GetEvent(&message_handle);
    if (promise_event != v8.kPromiseRejectWithNoHandler and promise_event != v8.kPromiseHandlerAddedAfterReject) {
        return;
    }

    const v8_isolate = v8.v8__Isolate__GetCurrent().?;
    const isolate = js.Isolate{ .handle = v8_isolate };
    const ctx, const v8_context = Context.fromIsolate(isolate) orelse return;

    const local = js.Local{
        .ctx = ctx,
        .isolate = isolate,
        .handle = v8_context,
        .call_arena = ctx.call_arena,
    };

    // Called synchronously by V8, so we bypass Caller and it's call_depth
    // increment. Do it manually.
    ctx.env.call_depth += 1;
    defer ctx.env.call_depth -= 1;

    const rejection: js.PromiseRejection = .{ .local = &local, .handle = &message_handle };
    const promise = rejection.promise();

    if (promise_event == v8.kPromiseRejectWithNoHandler) {
        // Not unhandled yet: a handler can still come before the end of the
        // microtask checkpoint (see reportRejectedPromises).
        ctx.addRejectedPromise(promise) catch |err| {
            log.debug(.browser, "queue rejected promise", .{ .err = err });
        };
        return;
    }

    // A handler came for a rejection still waiting to be reported: it was
    // never unhandled, and the page hears of neither.
    for (ctx.env.contexts.items) |c| {
        if (c.withdrawRejectedPromise(promise)) {
            return;
        }
    }

    // V8 only gives the reason with the rejection itself: read it off the promise.
    switch (ctx.global) {
        .frame => |frame| {
            _ = frame.window.unhandledPromiseRejection(false, promise, promise.result(), frame) catch |err| {
                log.debug(.browser, "unhandled rejection handler", .{ .err = err, .target = "window" });
            };
        },
        .worker => |wsg| {
            _ = wsg.unhandledPromiseRejection(false, promise, promise.result()) catch |err| {
                log.debug(.browser, "unhandled rejection handler", .{ .err = err, .target = "worker" });
            };
        },
    }
}

// V8 reports an exception that escapes to the top without a TryCatch. We
// *should* have a TryCatch at every Zig-initiated call, so this is almost
// certainly from a queueMicrotask callback. report it.
// If you remove this, V8 will print errors to stdout on its own.
fn messageCallback(message: ?*const v8.Message, data: ?*const v8.Value) callconv(.c) void {
    const v8_isolate = v8.v8__Isolate__GetCurrent().?;
    const isolate = js.Isolate{ .handle = v8_isolate };
    const ctx, const v8_context = Context.fromIsolate(isolate) orelse return;

    const local = js.Local{
        .ctx = ctx,
        .isolate = isolate,
        .handle = v8_context,
        .call_arena = ctx.call_arena,
    };

    // `data` is the exception; `message` was captured where it was thrown.
    const thrown: js.Thrown = .{
        .value = .{ .local = &local, .handle = data orelse return },
        .message = message,
    };
    ctx.global.reportException(thrown) catch |err| {
        log.debug(.js, "report uncaught exception", .{ .err = err });
    };
}

fn fatalCallback(c_location: [*c]const u8, c_message: [*c]const u8) callconv(.c) void {
    const location = std.mem.span(c_location);
    const message = std.mem.span(c_message);
    log.fatal(.app, "V8 fatal callback", .{ .location = location, .message = message });
    @import("../../crash_handler.zig").crash("Fatal V8 Error", .{ .location = location, .message = message }, @returnAddress());
}

fn oomCallback(c_location: [*c]const u8, details: ?*const v8.OOMDetails) callconv(.c) void {
    const location = std.mem.span(c_location);
    const d = details orelse &v8.OOMDetails{};
    const detail: []const u8 = if (d.detail == null) "" else std.mem.span(d.detail);
    log.fatal(.app, "V8 OOM", .{ .location = location, .detail = detail, .is_heap_oom = d.is_heap_oom });
    @import("../../crash_handler.zig").crash("V8 OOM", .{ .location = location, .detail = detail }, @returnAddress());
}

pub fn newMicrotaskQueue(self: *const Env) js.MicrotaskQueue {
    return .{
        .handle = v8.v8__MicrotaskQueue__New(self.isolate.handle, v8.kExplicit).?,
    };
}

const DisabledApiNames = struct {
    navigator: v8.Eternal,
    worker_global_scope: v8.Eternal,
    prototype: v8.Eternal,
    service_worker: v8.Eternal,
    caches: v8.Eternal,
    payment_request: v8.Eternal,
    payment_response: v8.Eternal,
    payment_request_update_event: v8.Eternal,
    payment_method_change_event: v8.Eternal,
    clipboard: v8.Eternal,
    clipboard_interface: v8.Eternal,

    fn init(isolate: *v8.Isolate) DisabledApiNames {
        var self: DisabledApiNames = undefined;
        intern(isolate, &self.navigator, "Navigator");
        intern(isolate, &self.worker_global_scope, "WorkerGlobalScope");
        intern(isolate, &self.prototype, "prototype");
        intern(isolate, &self.service_worker, "serviceWorker");
        intern(isolate, &self.caches, "caches");
        intern(isolate, &self.payment_request, "PaymentRequest");
        intern(isolate, &self.payment_response, "PaymentResponse");
        intern(isolate, &self.payment_request_update_event, "PaymentRequestUpdateEvent");
        intern(isolate, &self.payment_method_change_event, "PaymentMethodChangeEvent");
        intern(isolate, &self.clipboard, "clipboard");
        intern(isolate, &self.clipboard_interface, "Clipboard");
        return self;
    }

    fn intern(isolate: *v8.Isolate, out: *v8.Eternal, comptime name: [:0]const u8) void {
        const str = v8.v8__String__NewFromUtf8(isolate, name.ptr, v8.kNormal, name.len);
        v8.v8__Eternal__New(isolate, @ptrCast(str), out);
    }

    fn get(self: *const DisabledApiNames, isolate: *v8.Isolate, comptime field: []const u8) *const v8.String {
        const eternal = &@field(self, field);
        return @ptrCast(@alignCast(v8.v8__Eternal__Get(@constCast(eternal), isolate).?));
    }
};

const PrivateSymbols = struct {
    const Private = @import("Private.zig");

    // Each is created under its field name.
    child_nodes: Private,
    children: Private,
    crypto_key_algorithm: Private,
    crypto_key_usages: Private,
    css_rules: Private,
    document_all: Private,
    document_anchors: Private,
    document_applets: Private,
    // document.embeds and document.plugins: the same object.
    document_embeds: Private,
    document_forms: Private,
    document_images: Private,
    document_links: Private,
    document_scripts: Private,
    // Set on a WebGL object (WebGLBuffer, …) once bound, and once deleted
    webgl_bound: Private,
    webgl_deleted: Private,

    fn init(isolate: *v8.Isolate) PrivateSymbols {
        var self: PrivateSymbols = undefined;
        inline for (@typeInfo(PrivateSymbols).@"struct".field_names) |name| {
            @field(self, name) = Private.init(isolate, name);
        }
        return self;
    }

    fn deinit(self: *PrivateSymbols) void {
        inline for (@typeInfo(PrivateSymbols).@"struct".field_names) |name| {
            @field(self, name).deinit();
        }
    }
};

const testing = @import("../../testing.zig");

test "Env: a heap limit reached during teardown does not arm a termination" {
    testing.expectLog(&.{.app});

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const env = frame.js.env;
    const limit: usize = 64 * 1024 * 1024;

    env.tearing_down = true;
    defer env.tearing_down = false;

    const granted = env.onNearHeapLimit(limit, limit);
    try testing.expectEqual(false, env.terminatePending());
    try testing.expectEqual(false, env.heapLimitReached());
    try testing.expect(granted > limit);
}

test "Env: heapLimitReached stays set across cancelTerminate" {
    testing.expectLog(&.{.app});

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const env = frame.js.env;
    const limit: usize = 64 * 1024 * 1024;
    defer {
        env.heap_limit_reached.store(false, .release);
        env.cancelTerminate();
    }

    _ = env.onNearHeapLimit(limit, limit);
    try testing.expectEqual(true, env.terminatePending());
    try testing.expectEqual(true, env.heapLimitReached());

    env.cancelTerminate();
    try testing.expectEqual(false, env.terminatePending());
    try testing.expectEqual(true, env.heapLimitReached());
}

test "Env: script report names the running frame and script stack" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    const State = struct {
        env: *Env,
        url: [64]u8 = undefined,
        url_len: usize = 0,
        page_url_matches: bool = false,
        stack: [1536]u8 = undefined,
        stack_len: usize = 0,

        fn capture(self: *@This()) void {
            var buf: [1536]u8 = undefined;
            const report = self.env.scriptReport(&buf);
            self.url_len = @min(report.url.len, self.url.len);
            @memcpy(self.url[0..self.url_len], report.url[0..self.url_len]);
            self.page_url_matches = std.mem.eql(u8, report.url, report.page_url);
            self.stack_len = report.stack.len;
            @memcpy(self.stack[0..self.stack_len], report.stack);
        }
    };
    var state = State{ .env = frame.js.env };

    const driver = try local.exec(
        \\(function(capture) {
        \\  function stallOuter() { stallInner(); }
        \\  function stallInner() { capture(); }
        \\  stallOuter();
        \\})
    , "https://example.com/stall.js");
    const driver_fn = js.Function{ .local = local, .handle = @ptrCast(driver.handle) };
    try driver_fn.call(void, .{local.newCallback(State.capture, &state)});

    try testing.expectEqual(frame.url, state.url[0..state.url_len]);
    try testing.expectEqual(true, state.page_url_matches);
    const stack = state.stack[0..state.stack_len];
    const inner = std.mem.find(u8, stack, "stallInner (https://example.com/stall.js:3:") orelse return error.MissingInnerFrame;
    const outer = std.mem.find(u8, stack, "stallOuter (https://example.com/stall.js:2:") orelse return error.MissingOuterFrame;
    try testing.expect(inner < outer);
}

test "Env: watchdog termination logs the stalled script once" {
    testing.expectLog(&.{.watchdog});

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    const env = frame.js.env;
    defer env.cancelTerminate();

    const State = struct {
        env: *Env,
        fn stall(self: *@This()) void {
            // Two in-flight interrupts must still produce one report.
            self.env.requestTerminateForStall(31_000);
            self.env.requestTerminateForStall(32_000);
        }
    };
    var state = State{ .env = env };

    const driver = try local.exec("(function(stall) { stall(); for(;;){} })", null);
    const driver_fn = js.Function{ .local = local, .handle = @ptrCast(driver.handle) };
    var caught: js.TryCatch.Caught = .{};
    try testing.expectError(error.ExecutionTerminated, driver_fn.tryCall(void, .{local.newCallback(State.stall, &state)}, &caught));
    try testing.expectEqual(0, env.stall_report_requested_at.load(.acquire));
}

test "Env: heap limit termination logs the running script once" {
    // Two "JS heap limit reached" lines, then one "JS heap limit script".
    testing.expectLog(&.{ .app, .app, .app });

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    const env = frame.js.env;
    defer env.cancelTerminate();

    const State = struct {
        env: *Env,
        fn exhaust(self: *@This()) void {
            // V8 can call back again before the interrupt lands.
            _ = self.env.onNearHeapLimit(1024, 1024);
            _ = self.env.onNearHeapLimit(2048, 1024);
        }
    };
    var state = State{ .env = env };

    const driver = try local.exec("(function(exhaust) { exhaust(); for(;;){} })", null);
    const driver_fn = js.Function{ .local = local, .handle = @ptrCast(driver.handle) };
    var caught: js.TryCatch.Caught = .{};
    try testing.expectError(error.ExecutionTerminated, driver_fn.tryCall(void, .{local.newCallback(State.exhaust, &state)}, &caught));
    try testing.expectEqual(false, env.heap_report_requested.load(.acquire));
}

test "Env: a pending termination refuses native calls" {
    // "JS heap limit reached", then the refusal logs "JS heap limit script".
    testing.expectLog(&.{ .app, .app });

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    const env = frame.js.env;

    const State = struct {
        env: *Env,
        fn exhaust(self: *@This()) void {
            _ = self.env.onNearHeapLimit(1024, 1024);
        }
    };
    var state = State{ .env = env };

    // No loop and no JS call after exhaust(): nothing reaches a V8 stack
    // check, so only the setter can stop the script.
    const driver = try local.exec("(function(exhaust) { exhaust(); document.title = 'ran'; })", null);
    const driver_fn = js.Function{ .local = local, .handle = @ptrCast(driver.handle) };
    var caught: js.TryCatch.Caught = .{};
    if (driver_fn.tryCall(void, .{local.newCallback(State.exhaust, &state)}, &caught)) {
        return error.NativeCallNotRefused;
    } else |_| {}
    try testing.expectEqual(false, env.heap_report_requested.load(.acquire));

    env.cancelTerminate();
    try testing.expectEqual(false, std.mem.eql(u8, "ran", try (try local.exec("document.title", null)).toStringSlice()));
}

test "Env: canceling a termination drops its pending stall report" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const env = frame.js.env;
    env.requestTerminateForStall(31_000);
    try testing.expect(env.pendingStallReport() != null);
    env.cancelTerminate();
    try testing.expectEqual(null, env.pendingStallReport());
    try testing.expectEqual(0, env.stall_report_requested_at.load(.acquire));

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    try testing.expectEqual(3, try (try ls.local.exec("1 + 2", null)).toI32());
}

test "Env: Worker context " {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    // Navigate the frame first to avoid CORS blocking request for the worker.
    try frame.navigate("http://localhost:9582/", .{});
    try testing.waitForFrame();

    const worker = try @import("../webapi/Worker.zig").init("http://localhost:9582/src/browser/tests/testing.js", null, frame);

    var ls: js.Local.Scope = undefined;
    worker._worker_scope.?._proto.js.localScope(&ls);
    defer ls.deinit();

    try testing.expectEqual(true, (try ls.local.exec("typeof Node === 'undefined'", null)).isTrue());
    try testing.expectEqual(true, (try ls.local.exec("typeof WorkerGlobalScope !== 'undefined'", null)).isTrue());

    // A dedicated worker's global is a DedicatedWorkerGlobalScope, which inherits
    // from WorkerGlobalScope. Both instanceof checks must hold (real sites, e.g.
    // Shopify's Web Pixel sandbox, use `self instanceof DedicatedWorkerGlobalScope`
    // to tell a worker apart from an iframe).
    try testing.expectEqual(true, (try ls.local.exec("typeof DedicatedWorkerGlobalScope !== 'undefined'", null)).isTrue());
    try testing.expectEqual(true, (try ls.local.exec("self instanceof DedicatedWorkerGlobalScope", null)).isTrue());
    try testing.expectEqual(true, (try ls.local.exec("self instanceof WorkerGlobalScope", null)).isTrue());
    try testing.expectEqual(true, (try ls.local.exec("self.constructor.name === 'DedicatedWorkerGlobalScope'", null)).isTrue());
    try testing.expectEqual(true, (try ls.local.exec("self === globalThis", null)).isTrue());

    // postMessage/close/onmessage live on DedicatedWorkerGlobalScope.prototype
    // (per spec), not on WorkerGlobalScope.prototype.
    try testing.expectEqual(true, (try ls.local.exec("DedicatedWorkerGlobalScope.prototype.hasOwnProperty('postMessage')", null)).isTrue());
    try testing.expectEqual(true, (try ls.local.exec("!WorkerGlobalScope.prototype.hasOwnProperty('postMessage')", null)).isTrue());

    // AnimationFrameProvider mixin is exposed on the dedicated worker global.
    try testing.expectEqual(true, (try ls.local.exec("typeof self.requestAnimationFrame === 'function'", null)).isTrue());
    try testing.expectEqual(true, (try ls.local.exec("typeof self.cancelAnimationFrame === 'function'", null)).isTrue());
}

test "Env: Frame context" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    // Frame already has a context created, use it directly
    const ctx = frame.js;

    var ls: js.Local.Scope = undefined;
    ctx.localScope(&ls);
    defer ls.deinit();

    try testing.expectEqual(true, (try ls.local.exec("typeof Node !== 'undefined'", null)).isTrue());
    try testing.expectEqual(true, (try ls.local.exec("typeof WorkerGlobalScope === 'undefined'", null)).isTrue());
    try testing.expectEqual(true, (try ls.local.exec("typeof DedicatedWorkerGlobalScope === 'undefined'", null)).isTrue());
}

test "Env: a page that hits the context limit leaves nothing behind" {
    const session = testing.test_session;
    const frame = try testing.createFrame();
    defer session.closeAllPages();

    const env = frame.js.env;
    const identity = &frame.page_group.identity;
    const documents = &session.browser.documents;

    const context_count = env.contexts.items.len;
    try env.contexts.appendNTimes(env.allocator, frame.js, MAX_CONTEXTS - context_count);
    defer env.contexts.shrinkRetainingCapacity(context_count);

    collectGarbage(env);
    const native_contexts = env.isolate.getHeapStatistics().number_of_native_contexts;
    var live_documents = documents.items.items.len - documents.free.items.len;
    const identities = identity.identity_map.count();

    // Several, as an earlier test's context can still be collected below.
    for (0..5) |_| {
        // In a PageGroup of its own, then in one that stays.
        try testing.expectError(error.TooManyContexts, session.createPage());
        try testing.expectEqual(live_documents, documents.items.items.len - documents.free.items.len);
        try testing.expectError(error.TooManyContexts, session.openPopup(frame, .{
            .url = "about:blank",
            .name = "",
            .opener = frame.window,
            .initiator_origin = null,
        }));
        live_documents += 1; // the group's, until it goes
    }
    try testing.expectEqual(identities, identity.identity_map.count());

    collectGarbage(env);
    try testing.expect(env.isolate.getHeapStatistics().number_of_native_contexts <= native_contexts);
}

// Env.memoryPressureNotification skips a small heap.
fn collectGarbage(env: *Env) void {
    var hs: js.HandleScope = undefined;
    hs.init(env.isolate);
    defer hs.deinit();
    env.isolate.memoryPressureNotification(.critical);
}
