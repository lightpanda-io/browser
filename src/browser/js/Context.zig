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

const HttpClient = @import("../../network/HttpClient.zig");

const Page = @import("../Page.zig");
const Frame = @import("../Frame.zig");
const ImportMap = @import("../ImportMap.zig");
const ScriptManagerBase = @import("../ScriptManagerBase.zig");

const js = @import("js.zig");
const Env = @import("Env.zig");
const Origin = @import("Origin.zig");
const Scheduler = @import("Scheduler.zig");
const Attribution = @import("Attribution.zig");
const Execution = @import("Execution.zig");
const Anchor = @import("handle.zig").Anchor;
const WasmStreaming = @import("WasmStreaming.zig");

const v8 = js.v8;
const log = lp.log;
const Caller = js.Caller;
const Allocator = std.mem.Allocator;
const is_windows = @import("builtin").os.tag == .windows;

// Loosely maps to a Browser Page or Worker.
const Context = @This();

id: usize,
env: *Env,
global: lp.GlobalScope,

// The Page this Context belongs to. For main-world frame contexts, this is
// the Page of the frame. For worker contexts, this is the Page of the
// worker's parent frame — a worker's v8 globals and identity tracking live
// on the same Page as its owning frame (worker dies with its page). The
// Session is always reachable via `page.session`.
page: *Page,

isolate: js.Isolate,

// The PageGroup's
microtask_queue: *v8.MicrotaskQueue,

// The v8::Global<v8::Context>. When necessary, we can create a v8::Local<<v8::Context>>
// from this, and we can free it when the context is done.
handle: v8.Global,

cpu_profiler: ?*v8.CpuProfiler = null,

heap_profiler: ?*v8.HeapProfiler = null,

// references Env.templates
templates: []*const v8.FunctionTemplate,

/// Arena for the lifetime of the `Context`.
arena: *lp.Arena,

/// What the handles to this realm point at (see `@handle.zig`).
/// Outlives the `Context`.
anchor: *Anchor,

// The Env's, shared by every context.
call_arena: Allocator,
local_arena: Allocator,

// When a Caller is active (V8->Zig callback), this points to its Local.
// When null, Zig->V8 calls must create a js.Local.Scope and initialize via
// context.localScope
local: ?*const js.Local = null,

origin: *Origin,

// Identity tracking for this context. For main world contexts, this points to
// Session's Identity. For isolated world contexts (CDP inspector), this points
// to IsolatedWorld's Identity. This ensures same-origin frames share object
// identity while isolated worlds have separate identity tracking.
identity: *js.Identity,

// For wrapper-side allocations that live as long as the identity map (e.g.
// TaggedOpaque, by-value instances): page.arena for frames, else the worker's
// or isolated world's arena.
identity_arena: Allocator,

// Unlike other v8 types, like functions or objects, modules are not shared
// across origins.
global_modules: std.ArrayList(v8.Global) = .empty,

// WebAssembly streaming compilations still waiting on their Response.
wasm_streams: std.ArrayList(*WasmStreaming) = .empty,

// Our module cache: normalized module specifier => module.
module_cache: std.StringHashMapUnmanaged(ModuleEntry) = .empty,

// Modules compiled from an HTTP cache entry without (usable) cached bytes.
pending_code_caches: std.ArrayList(PendingCodeCache) = .empty,

// Module => Path. The key is the module hashcode (module.getIdentityHash)
// and the value is the full path to the module. We need to capture this
// so that when we're asked to resolve a dependent module, and all we're
// given is the specifier, we can form the full path. The full path is
// necessary to lookup/store the dependent module in the module_cache.
module_identifier: std.AutoHashMapUnmanaged(u32, [:0]const u8) = .empty,

// Module-loading plumbing. Frame contexts point at the ScriptManager's
// embedded Base; worker contexts point at WorkerGlobalScope's Base directly.
script_manager: *ScriptManagerBase,

// Our macrotasks
scheduler: Scheduler,

// Promises rejected without a handler since the last microtask checkpoint. A
// handler attached before the checkpoint ends withdraws the promise: it was
// never unhandled. What is left is reported by Env.runMicrotasks.
rejected_promises: std.ArrayList(js.Promise.Global) = .empty,

// Execution context for worker-compatible APIs. This provides a common
// interface that works in both Page and Worker contexts.
execution: Execution,

// borrowed from Env
attribution: *Attribution,

unknown_properties: (if (lp.IS_DEBUG) std.StringHashMapUnmanaged(UnknownPropertyStat) else void) = if (lp.IS_DEBUG) .{} else {},

const PendingCodeCache = struct {
    // module_cache key
    url: []const u8,
    // Owned (env.allocator): a static import's source is freed as soon as
    // it's compiled.
    key: []const u8,
    text: []const u8,

    fn deinit(self: PendingCodeCache, allocator: Allocator) void {
        allocator.free(self.key);
        allocator.free(self.text);
    }
};

const ModuleEntry = struct {
    // Can be null if we're asynchronously loading the module, in
    // which case resolver_promise cannot be null.
    module: ?js.Module.Global = null,

    // The promise of the evaluating module. The resolved value is
    // meaningless to us, but the resolver promise needs to chain
    // to this, since we need to know when it's complete.
    module_promise: ?js.Promise.Global = null,

    // The promise for the resolver which is loading the module.
    // (AKA, the first time we try to load it). This resolver will
    // chain to the module_promise  and, when it's done evaluating
    // will resolve its namespace. Any other attempt to load the
    // module willchain to this.
    resolver_promise: ?js.Promise.Global = null,
};

fn fromC(c_context: *const v8.Context) ?*Context {
    return @ptrCast(@alignCast(v8.v8__Context__GetAlignedPointerFromEmbedderData(c_context, 1)));
}

/// The Context an object was created in, or null if that Context is gone.
pub fn fromObject(handle: *const v8.Object) ?*Context {
    const c_context = v8.v8__Object__GetCreationContext(handle) orelse return null;
    return fromC(c_context);
}

/// Returns the Context and v8::Context for the given isolate.
/// If the current context is from a destroyed Context (e.g., navigated-away iframe),
/// falls back to the incumbent context (the calling context), then the entered one.
/// Returns null if none of them has a valid Context struct.
pub fn fromIsolate(isolate: js.Isolate) ?struct { *Context, *const v8.Context } {
    const v8_context = v8.v8__Isolate__GetCurrentContext(isolate.handle) orelse return null;
    if (fromC(v8_context)) |ctx| {
        return .{ ctx, v8_context };
    }

    // The current context's Context struct has been freed (e.g., iframe navigated away).
    // Fall back to the incumbent context (the calling context).
    const v8_incumbent = v8.v8__Isolate__GetIncumbentContext(isolate.handle) orelse return null;
    if (fromC(v8_incumbent)) |ctx| {
        return .{ ctx, v8_incumbent };
    }

    // The incumbent is the topmost JS frame, which can be a builtin of the
    // freed realm: its Array.prototype.values iterating one of its lists
    // reads our indexed getter. Fall back to the context the running script
    // entered.
    const v8_entered = v8.v8__Isolate__GetEnteredOrMicrotaskContext(isolate.handle) orelse return null;
    const ctx = fromC(v8_entered) orelse return null;
    return .{ ctx, v8_entered };
}

pub fn deinit(self: *Context) void {
    if (comptime lp.IS_DEBUG and lp.IS_TEST == false) {
        var it = self.unknown_properties.iterator();
        while (it.next()) |kv| {
            log.debug(.unknown_prop, "unknown property", .{
                .property = kv.key_ptr.*,
                .occurrences = kv.value_ptr.count,
                .first_stack = kv.value_ptr.first_stack,
            });
        }
    }

    self.anchor.context = null;

    const env = self.env;
    defer self.arena.release();

    // Disposal GCs below can trip the near-heap-limit callback. There's no JS
    // left in this context to stop, so it must not arm a termination.
    const was_tearing_down = env.tearing_down;
    env.tearing_down = true;
    defer env.tearing_down = was_tearing_down;

    // Unlink any IndexedDB gate participants first: the session-scoped engine
    // must never wake a waiter into this scheduler once it's torn down.
    self.page.session.idb.detachContext(self);

    var hs: js.HandleScope = undefined;
    const entered = self.enter(&hs);
    defer entered.exit();

    // this can release objects
    self.scheduler.deinit();

    for (self.rejected_promises.items) |promise| {
        promise.release();
    }
    self.rejected_promises.deinit(env.allocator);

    for (self.global_modules.items) |*global| {
        v8.v8__Global__Reset(global);
    }

    for (self.pending_code_caches.items) |pending| {
        pending.deinit(env.allocator);
    }
    self.pending_code_caches.deinit(env.allocator);

    while (self.wasm_streams.pop()) |stream| {
        stream.abort(null);
    }

    self.page.releaseOrigin(self.origin);

    // Clear the embedder data so that if V8 keeps this context alive
    // (because objects created in it are still referenced), we don't
    // have a dangling pointer to our freed Context struct.
    v8.v8__Context__SetAlignedPointerInEmbedderData(entered.handle, 1, null);

    // Detach the global so that a navigation can attach the reused Window to
    // the frame's next context. This also nulls the v8 context's pointer to the
    // microtask queue. The v8 context can outlive us when another realm holds
    // one of our functions, e.g. as a promise handler. With the pointer null,
    // v8 drops its jobs, those already queued included.
    v8.v8__Context__DetachGlobal(entered.handle);

    v8.v8__Global__Reset(&self.handle);
    env.isolate.notifyContextDisposed();
    // There can be other tasks associated with this context that we need to
    // purge while the context is still alive.
    env.pumpMessageLoop();
}

// setOrigin is called at navigation (opaque -> real origin) and again when a
// script sets document.domain (real origin -> '!'-marked effective domain).
pub fn setOrigin(self: *Context, key: ?[]const u8) !void {
    const env = self.env;
    const isolate = env.isolate;
    const origin = try self.page.getOrCreateOrigin(key);

    self.page.releaseOrigin(self.origin);
    self.origin = origin;

    {
        var ls: js.Local.Scope = undefined;
        self.localScope(&ls);
        defer ls.deinit();

        // Set the V8::Context SecurityToken, which is a big part of what allows
        // one context to access another.
        const token_local = v8.v8__Global__Get(&origin.security_token, isolate.handle);
        v8.v8__Context__SetSecurityToken(ls.local.handle, token_local);

        if (self.global == .frame and self.execution.isSecureContext() == false) {
            const global_obj = v8.v8__Context__Global(ls.local.handle).?;
            // navigator.serviceWorker is [SecureContext]. With the feature
            // disabled, Env.createContext has already removed it.
            if (self.page.session.experimental_features.serviceworker) {
                env.hideServiceWorker(true, ls.local.handle, global_obj);
            }
            env.hideSecureContextInterfaces(ls.local.handle, global_obj);
        }
    }
}

const IdentityResult = struct {
    value_ptr: *v8.Global,
    found_existing: bool,
};

pub fn addIdentity(self: *Context, ptr: usize) !IdentityResult {
    const gop = try self.identity.identity_map.getOrPut(self.identity.allocator, ptr);
    return .{
        .value_ptr = gop.value_ptr,
        .found_existing = gop.found_existing,
    };
}

// Any operation on the context have to be made from a local.
pub fn localScope(self: *Context, ls: *js.Local.Scope) void {
    const isolate = self.isolate;
    js.HandleScope.init(&ls.handle_scope, isolate);

    const local_v8_context: *const v8.Context = @ptrCast(v8.v8__Global__Get(&self.handle, isolate.handle));
    v8.v8__Context__Enter(local_v8_context);

    // TODO: add and init ls.hs  for the handlescope
    ls.local = .{
        .ctx = self,
        .isolate = isolate,
        .handle = local_v8_context,
        .call_arena = self.call_arena,
    };
    ls.page_scope = self.page.logScope();
}

pub fn toLocal(self: *Context, global: anytype) js.Local.ToLocalReturnType(@TypeOf(global)) {
    const l = self.local orelse @panic("toLocal called without active Caller context");
    return l.toLocal(global);
}

// This context's global (proxy) object, bound to an already-active local.
// Lets a caller running in a different context — e.g. a [Replaceable] setter
// invoked on another same-origin window — target this context's global rather
// than its own.
pub fn globalObject(self: *Context, local: *const js.Local) js.Object {
    const local_v8_context: *const v8.Context = @ptrCast(v8.v8__Global__Get(&self.handle, self.isolate.handle));
    return .{
        .local = local,
        .handle = v8.v8__Context__Global(local_v8_context).?,
    };
}

pub fn getIncumbent(self: *Context) ?*Frame {
    const v8_incumbent = v8.v8__Isolate__GetIncumbentContext(self.env.isolate.handle) orelse return null;
    const ctx = fromC(v8_incumbent) orelse return null;
    return switch (ctx.global) {
        .frame => |frame| frame,
        .worker => unreachable,
    };
}

// `cacheable` is about our module map. `script_cache` is the HTTP cache entry
// the source came from, see compileModule.
// `prepared` is the module loadModuleGraph compiled, if it did.
pub fn module(self: *Context, comptime want_result: bool, local: *const js.Local, src: []const u8, url: []const u8, position: js.Local.SourcePosition, cacheable: bool, script_cache: ?HttpClient.ScriptCache, prepared: ?PreparedModule) !(if (want_result) ModuleEntry else void) {
    // Evaluating this module evaluates its static imports, which
    // compileModule queued along with it.
    defer self.flushModuleCodeCaches(local);

    const mod, const owned_url = blk: {
        const arena = self.arena;

        // gop will _always_ initiated if cacheable == true
        var gop: std.StringHashMapUnmanaged(ModuleEntry).GetOrPutResult = undefined;
        if (cacheable) {
            gop = try self.module_cache.getOrPut(arena.allocator(), url);
            if (gop.found_existing) {
                if (gop.value_ptr.module) |cache_mod| {
                    if (gop.value_ptr.module_promise == null) {
                        // This an usual case, but it can happen if a module is
                        // first asynchronously requested and then synchronously
                        // requested as a child of some root import. In that case,
                        // the module may not be instantiated yet (so we have to
                        // do that). It might not be evaluated yet. So we have
                        // to do that too. Evaluation is particularly important
                        // as it sets up our cache entry's module_promise.
                        // It appears that v8 handles potential double-instantiated
                        // and double-evaluated modules safely. The 2nd instantiation
                        // is a no-op, and the second evaluation returns the same
                        // promise.
                        const mod = local.toLocal(cache_mod);
                        if (mod.getStatus() == .kUninstantiated and try mod.instantiate(resolve_module_callback) == false) {
                            return error.ModuleInstantiationError;
                        }
                        return self.evaluateModule(want_result, mod, url, true);
                    }
                    return if (comptime want_result) gop.value_ptr.* else {};
                }
            } else {
                // first time seeing this
                gop.value_ptr.* = .{};
            }
        }

        const owned_url = try arena.dupeSentinel(u8, url, 0);
        if (cacheable and !gop.found_existing) {
            gop.key_ptr.* = owned_url;
        }
        const m = if (prepared) |p| self.usePreparedModule(local, p, src, owned_url, script_cache) else try self.compileModule(local, src, owned_url, position, script_cache);

        if (cacheable) {
            // compileModule is synchronous - nothing can modify the cache during compilation
            lp.assert(gop.value_ptr.module == null, "Context.module has module", .{});
            gop.value_ptr.module = if (prepared) |p| p.module else try m.persist();
        }

        break :blk .{ m, owned_url };
    };

    try self.postCompileModule(mod, owned_url, local);

    if (try mod.instantiate(resolve_module_callback) == false) {
        return error.ModuleInstantiationError;
    }

    return self.evaluateModule(want_result, mod, owned_url, cacheable);
}

fn evaluateModule(self: *Context, comptime want_result: bool, mod: js.Module, url: []const u8, cacheable: bool) !(if (want_result) ModuleEntry else void) {
    const evaluated = mod.evaluate() catch |err| {
        if (err == error.InvalidModuleStatus) {
            log.err(.js, "evaluate module status", .{
                .specifier = url,
                .status = @tagName(mod.getStatus()),
                .note = "please report this issue: https://github.com/lightpanda-io/browser/issues",
            });
            return err;
        }
        if (comptime lp.IS_DEBUG) {
            std.debug.assert(mod.getStatus() == .kErrored);
        }

        // Some module-loading errors aren't handled by TryCatch. We need to
        // get the error from the module itself.
        const exception = mod.getException();

        // Like a classic script's, the exception is reported as uncaught.
        // (Module.evaluate marked the rejected evaluation promise handled.)
        if (comptime want_result == false) {
            if (self.env.terminatePending() == false) {
                self.global.reportError(exception) catch |report_err| {
                    log.debug(.js, "report module error", .{ .specifier = url, .err = report_err });
                };
            }
        }

        const message = blk: {
            const e = exception.toString() catch break :blk "???";
            break :blk e.toSlice() catch "???";
        };
        const stack = blk: {
            if (comptime lp.IS_DEBUG == false) {
                // SetCaptureStackTraceForUncaughtExceptions is only set in Debug
                break :blk "";
            }

            const stack_handle = v8.v8__Exception__GetStackTrace(exception.handle) orelse break :blk "";
            var buf = std.Io.Writer.Allocating.init(self.call_arena);
            js.writeStackTrace(self.isolate.handle, stack_handle, &buf.writer) catch break :blk "???";
            break :blk buf.written();
        };

        log.debug(.js, "evaluate module", .{
            .stack = stack,
            .specifier = url,
            .message = message,
        });
        return error.EvaluationError;
    };

    // https://v8.github.io/api/head/classv8_1_1Module.html#a1f1758265a4082595757c3251bb40e0f
    // Must be a promise that gets returned here.
    lp.assert(evaluated.isPromise(), "Context.module non-promise", .{});

    if (!cacheable) {
        switch (comptime want_result) {
            false => return,
            true => unreachable,
        }
    }

    // entry has to have been created atop this function
    const entry = self.module_cache.getPtr(url).?;

    // and the module must have been set after we compiled it
    lp.assert(entry.module != null, "Context.module with module", .{});
    if (entry.module_promise != null) {
        // While loading this script, it's possible that it was dynamically
        // included (either the module dynamically loaded itself (unlikely) or
        // it included a script which dynamically imported it). If it was, then
        // the module_promise would already be setup, and we don't need to do
        // anything
    } else {
        // The *much* more likely case where the module we're trying to load
        // didn't [directly or indirectly] dynamically load itself.
        entry.module_promise = try evaluated.toPromise().persist();
    }
    return if (comptime want_result) entry.* else {};
}

// Compiles a module, consuming the cached bytes of `script_cache` if it has
// any, and queuing fresh ones if it doesn't (or if V8 rejected them).
fn compileModule(self: *Context, local: *const js.Local, src: []const u8, name: []const u8, position: js.Local.SourcePosition, script_cache: ?HttpClient.ScriptCache) !js.Module {
    const compiled = try compileModuleNoQueue(local, src, name, position, script_cache);
    if (compiled.queue_code_cache) {
        self.queueModuleCodeCache(name, script_cache.?, src) catch |err| {
            log.debug(.browser, "queue module script cache", .{ .url = name, .err = err });
        };
    }
    return compiled.module;
}

const CompiledModule = struct {
    module: js.Module,
    // script_cache had no bytes, or V8 rejected them: fresh ones should be
    // queued once the module is linked.
    queue_code_cache: bool,
};

fn compileModuleNoQueue(local: *const js.Local, src: []const u8, name: []const u8, position: js.Local.SourcePosition, script_cache: ?HttpClient.ScriptCache) !CompiledModule {
    const sc = script_cache orelse {
        const result = try compileModuleSource(local, src, name, position, null);
        return .{ .module = result.module, .queue_code_cache = false };
    };

    const result = try compileModuleSource(local, src, name, position, sc.bytes);
    if (sc.bytes != null) {
        log.debug(.browser, "module script cache", .{ .url = name, .rejected = result.cache_rejected });
    }
    return .{ .module = result.module, .queue_code_cache = sc.bytes == null or result.cache_rejected };
}

// A module compiled by discoverImports, ahead of linking.
pub const PreparedModule = struct {
    module: js.Module.Global,
    queue_code_cache: bool,
};

// The code cache of a prepared module is queued here, when it gets linked,
// not when it was compiled: a flush between the two (any other module()
// while the graph fetches) would find it missing from module_cache and drop it.
fn usePreparedModule(self: *Context, local: *const js.Local, prepared: PreparedModule, src: []const u8, url: []const u8, script_cache: ?HttpClient.ScriptCache) js.Module {
    if (prepared.queue_code_cache) {
        self.queueModuleCodeCache(url, script_cache.?, src) catch |err| {
            log.debug(.browser, "queue module script cache", .{ .url = url, .err = err });
        };
    }
    return local.toLocal(prepared.module);
}

// we queue, rather than cache immediately so that the snapshot we take
// has, hopefully, compiled more of the code by having been run.
// (We _could_ cache here, and it would work, but most of win comes from
// waiting after the run).
fn queueModuleCodeCache(self: *Context, url: []const u8, sc: HttpClient.ScriptCache, src: []const u8) !void {
    const allocator = self.env.allocator;

    const key = try allocator.dupe(u8, sc.key);
    errdefer allocator.free(key);

    const text = try allocator.dupe(u8, src);
    errdefer allocator.free(text);

    try self.pending_code_caches.append(allocator, .{ .url = url, .key = key, .text = text });
}

fn flushModuleCodeCaches(self: *Context, local: *const js.Local) void {
    const allocator = self.env.allocator;
    defer self.pending_code_caches.clearRetainingCapacity();

    if (self.env.terminatePending()) {
        for (self.pending_code_caches.items) |pending| {
            pending.deinit(allocator);
        }
        return;
    }

    for (self.pending_code_caches.items) |pending| {
        defer pending.deinit(allocator);

        // null when the module failed after compiling (e.g. postCompileModule)
        const entry = self.module_cache.get(pending.url) orelse continue;
        const global = entry.module orelse continue;

        const code_cache = local.toLocal(global).createCodeCache() catch |err| {
            log.debug(.browser, "create module script cache", .{ .url = pending.url, .err = err });
            continue;
        };
        defer code_cache.deinit();

        // A module script is never muted (always fetched in cors mode).
        self.script_manager.client.cache.putScriptCache(pending.key, pending.text, code_cache.bytes(), false) catch |err| {
            log.warn(.cache, "put module script cache", .{ .url = pending.url, .err = err });
        };
    }
}

const ModuleCompileResult = struct {
    module: js.Module,
    // see Local.CompileResult.cache_rejected
    cache_rejected: bool,
};

fn compileModuleSource(local: *const js.Local, src: []const u8, name: []const u8, position: js.Local.SourcePosition, cached_data: ?[]const u8) !ModuleCompileResult {
    var origin_handle: v8.ScriptOrigin = undefined;
    v8.v8__ScriptOrigin__CONSTRUCT2(
        &origin_handle,
        try local.isolate.initStringHandle(name),
        std.math.lossyCast(c_int, position.line),
        std.math.lossyCast(c_int, position.column),
        false, // resource_is_shared_cross_origin
        -1, // script_id
        null, // source_map_url
        false, // resource_is_opaque
        false, // is_wasm
        true, // is_module
        null, // host_defined_options
    );

    // The Source takes ownership of the CachedData pointer, Source__DESTRUCT
    // deletes it.
    const cached: ?*v8.ScriptCompilerCachedData = if (cached_data) |bytes|
        v8.v8__ScriptCompiler__CachedData__NEW(bytes.ptr, @intCast(bytes.len))
    else
        null;

    var source_handle: v8.ScriptCompilerSource = undefined;
    v8.v8__ScriptCompiler__Source__CONSTRUCT2(
        try local.isolate.initStringHandle(src),
        &origin_handle,
        cached,
        &source_handle,
    );

    defer v8.v8__ScriptCompiler__Source__DESTRUCT(&source_handle);

    const module_handle = v8.v8__ScriptCompiler__CompileModule(
        local.isolate.handle,
        &source_handle,
        if (cached != null) v8.kConsumeCodeCache else v8.kNoCompileOptions,
        v8.kNoCacheNoReason,
    ) orelse {
        return error.JsException;
    };

    return .{
        .module = .{ .local = local, .handle = module_handle },
        .cache_rejected = if (cached) |c| c.*.rejected else false,
    };
}

// One step of root's graph walk (see Script.loadGraph): discovers the imports
// of each module that finished loading. False while one is still loading.
pub fn loadModuleGraph(self: *Context, local: *const js.Local, root: *ScriptManagerBase.Script) !bool {
    const graph = root.graph orelse blk: {
        const graph = try root.arena.create(ScriptManagerBase.ModuleGraph);
        graph.* = .{};
        root.graph = graph;
        if (root.source == .remote and self.isCompiledModule(root.url)) {
            // module() links the cached module; its graph is already linked.
            return true;
        }
        try self.discoverImports(local, root, root.url, root);
        break :blk graph;
    };

    const script_manager = self.script_manager;
    while (graph.cursor < graph.urls.count()) {
        const url = graph.urls.keys()[graph.cursor];
        if (self.isCompiledModule(url)) {
            // Compiled since it was discovered (an import() of it, or another
            // graph's link): its imports were handled there. A fetch of ours
            // still in flight just goes unused.
        } else if (script_manager.imported_modules.get(url)) |entry| {
            switch (entry.state) {
                .loading => return false,
                .done => |dep| try self.discoverImports(local, dep, url, root),
                .err => {},
            }
        } else {
            // An import() took the fetch over (getAsyncImport adopts hints).
            // Fetch it again rather than leave it to a blocking link.
            // Keys were stored via dupeSentinel.
            const url_z: [:0]const u8 = url.ptr[0..url.len :0];
            _ = try script_manager.preloadModuleHint(null, url_z, root.url);
            return false;
        }
        graph.cursor += 1;
    }
    return true;
}

fn isCompiledModule(self: *const Context, url: []const u8) bool {
    const entry = self.module_cache.get(url) orelse return false;
    return entry.module != null;
}

// Adds the static imports of `script` (`root` itself, or a module of its
// graph) to root's graph and starts fetching them. Compiles without linking;
// the compiled module is kept for when V8 links the graph.
fn discoverImports(self: *Context, local: *const js.Local, script: *ScriptManagerBase.Script, url: []const u8, root: *ScriptManagerBase.Script) !void {
    const graph = root.graph.?;
    const mod = if (script.prepared_module) |p| local.toLocal(p.module) else blk: {
        const compiled = try compileModuleNoQueue(local, script.source.content(), url, script.text_position, script.script_cache);
        script.prepared_module = .{
            .module = try compiled.module.persist(),
            .queue_code_cache = compiled.queue_code_cache,
        };
        break :blk compiled.module;
    };
    const referrer = try self.call_arena.dupeSentinel(u8, url, 0);
    const requests = mod.getModuleRequests();
    for (0..requests.len()) |i| {
        const spec = try requests.get(i).specifier(local).toSliceZ();
        const resolved = try self.script_manager.resolveSpecifier(self.call_arena, referrer, spec);
        if (self.isCompiledModule(resolved) or graph.urls.contains(resolved)) {
            continue;
        }
        if (root.source == .remote and std.mem.eql(u8, resolved, root.url)) {
            // A cycle back to the root: module() compiles and caches it
            // before linking, fetching it again would be wasted.
            continue;
        }
        const key = try self.arena.dupeSentinel(u8, resolved, 0);
        try graph.urls.put(root.arena.allocator(), key, {});
        _ = try self.script_manager.preloadModuleHint(null, key, url);
    }
}

// After we compile a module, whether it's a top-level one, or a nested one,
// we always want to track its identity (so that, if this module imports other
// modules, we can resolve the full URL), and preload any dependent modules.
fn postCompileModule(self: *Context, mod: js.Module, url: [:0]const u8, local: *const js.Local) !void {
    try self.module_identifier.putNoClobber(self.arena.allocator(), mod.getIdentityHash(), url);

    // Non-async modules are blocking. We can download them in parallel, but
    // they need to be processed serially. So we want to get the list of
    // dependent modules this module has and start downloading them asap.
    const requests = mod.getModuleRequests();
    const request_len = requests.len();
    const script_manager = self.script_manager;
    for (0..request_len) |i| {
        const specifier = requests.get(i).specifier(local);
        const normalized_specifier = script_manager.resolveSpecifier(
            self.call_arena,
            url,
            try specifier.toSliceZ(),
        ) catch |err| switch (err) {
            error.SpecifierResolutionFailed => {
                _ = self.isolate.throwException(self.isolate.createTypeError("Failed to resolve module specifier"));
                return err;
            },
        };
        const nested_gop = try self.module_cache.getOrPut(self.arena.allocator(), normalized_specifier);
        if (!nested_gop.found_existing) {
            const owned_specifier = try self.arena.dupeSentinel(u8, normalized_specifier, 0);
            nested_gop.key_ptr.* = owned_specifier;
            nested_gop.value_ptr.* = .{};
            try script_manager.preloadImport(owned_specifier, url, .{});
        } else if (nested_gop.value_ptr.module == null) {
            // Entry exists but module failed to compile previously.
            // The imported_modules entry may have been consumed, so
            // re-preload to ensure waitForImport can find it.
            // Key was stored via dupeSentinel so it has a sentinel in memory.
            const key = nested_gop.key_ptr.*;
            const key_z: [:0]const u8 = key.ptr[0..key.len :0];
            try script_manager.preloadImport(key_z, url, .{});
        }
    }
}

fn newFunctionWithData(local: *const js.Local, comptime callback: *const fn (?*const v8.FunctionCallbackInfo) callconv(.c) void, data: *anyopaque) js.Function {
    const external = local.isolate.createExternal(data);
    const handle = v8.v8__Function__New__DEFAULT2(local.handle, callback, @ptrCast(external)).?;
    return .{
        .local = local,
        .handle = handle,
    };
}

// == Callbacks ==

/// V8 calls these two as C++ functions returning a MaybeLocal. Elsewhere that's
/// the same as returning the pointer, but Win64 returns it through a hidden first
/// argument, which the binding's typedefs don't show.
const resolve_module_callback: v8.ResolveModuleCallback =
    if (is_windows) @ptrCast(&resolveModuleCallbackWindows) else resolveModuleCallback;
/// See `resolve_module_callback`.
pub const dynamic_module_callback: v8.HostImportModuleDynamicallyCallback =
    if (is_windows) @ptrCast(&dynamicModuleCallbackWindows) else dynamicModuleCallback;

fn resolveModuleCallbackWindows(
    out: *?*const v8.Module,
    c_context: ?*const v8.Context,
    c_specifier: ?*const v8.String,
    import_attributes: ?*const v8.FixedArray,
    c_referrer: ?*const v8.Module,
) callconv(.c) *?*const v8.Module {
    out.* = resolveModuleCallback(c_context, c_specifier, import_attributes, c_referrer);
    return out;
}

fn dynamicModuleCallbackWindows(
    out: *?*v8.Promise,
    c_context: ?*const v8.Context,
    host_defined_options: ?*const v8.Data,
    resource_name: ?*const v8.Value,
    v8_specifier: ?*const v8.String,
    import_attrs: ?*const v8.FixedArray,
) callconv(.c) *?*v8.Promise {
    out.* = dynamicModuleCallback(c_context, host_defined_options, resource_name, v8_specifier, import_attrs);
    return out;
}

/// Callback from V8, asking us to load a module. The "specifier" is the src of
/// the module to load.
fn resolveModuleCallback(
    c_context: ?*const v8.Context,
    c_specifier: ?*const v8.String,
    import_attributes: ?*const v8.FixedArray,
    c_referrer: ?*const v8.Module,
) callconv(.c) ?*const v8.Module {
    _ = import_attributes;

    const self = fromC(c_context.?).?;
    const local = js.Local{
        .ctx = self,
        .handle = c_context.?,
        .isolate = self.isolate,
        .call_arena = self.call_arena,
    };

    const specifier = js.String.toSliceZ(.{ .local = &local, .handle = c_specifier.? }) catch |err| {
        log.err(.js, "resolve module", .{ .err = err });
        return null;
    };
    const referrer = js.Module{ .local = &local, .handle = c_referrer.? };

    return self._resolveModuleCallback(referrer, specifier, &local) catch |err| {
        if (err == error.SpecifierResolutionFailed) {
            _ = self.isolate.throwException(self.isolate.createTypeError("Failed to resolve module specifier"));
        }
        log.debug(.js, "resolve module", .{
            .err = err,
            .specifier = specifier,
        });
        return null;
    };
}

pub fn dynamicModuleCallback(
    c_context: ?*const v8.Context,
    host_defined_options: ?*const v8.Data,
    resource_name: ?*const v8.Value,
    v8_specifier: ?*const v8.String,
    import_attrs: ?*const v8.FixedArray,
) callconv(.c) ?*v8.Promise {
    _ = host_defined_options;
    _ = import_attrs;

    // If the calling realm gone, reject.
    const self = fromC(c_context.?) orelse return rejectInactiveImport(c_context.?);

    // prevent running a microtask checkpoint mid-script: import() is called
    // from running JS, and every reject below would otherwise drain the queue
    self.env.call_depth += 1;
    defer self.env.call_depth -= 1;

    const local = js.Local{
        .ctx = self,
        .handle = c_context.?,
        .call_arena = self.call_arena,
        .isolate = self.isolate,
    };

    const resource = blk: {
        const resource_value = js.Value{ .handle = resource_name.?, .local = &local };
        if (resource_value.isNullOrUndefined()) {
            // will only be null / undefined in extreme cases (e.g. WPT tests)
            // where you're
            break :blk self.global.base();
        }

        break :blk js.String.toSliceZ(.{ .local = &local, .handle = resource_name.? }) catch |err| {
            log.err(.app, "OOM", .{ .err = err, .src = "dynamicModuleCallback1" });
            return @constCast(local.rejectPromise(.{ .generic_error = "Out of memory" }).handle);
        };
    };

    const specifier = js.String.toSliceZ(.{ .local = &local, .handle = v8_specifier.? }) catch |err| {
        log.err(.app, "OOM", .{ .err = err, .src = "dynamicModuleCallback2" });
        return @constCast(local.rejectPromise(.{ .generic_error = "Out of memory" }).handle);
    };

    const normalized_specifier = self.script_manager.resolveSpecifier(
        self.arena.allocator(), // might need to survive until the module is loaded
        resource,
        specifier,
    ) catch |err| switch (err) {
        error.SpecifierResolutionFailed => {
            return @constCast(local.rejectPromise(.{ .type_error = "Failed to resolve module specifier" }).handle);
        },
    };

    const promise = self._dynamicModuleCallback(normalized_specifier, resource, &local) catch |err| blk: {
        log.debug(.js, "dynamic module callback", .{
            .err = err,
        });
        break :blk local.rejectPromise(.{ .generic_error = "Out of memory" });
    };
    return @constCast(promise.handle);
}

fn rejectInactiveImport(c_context: *const v8.Context) ?*v8.Promise {
    const isolate = js.Isolate{ .handle = v8.v8__Isolate__GetCurrent().? };
    // On failure, V8 has an exception pending, which import() throws.
    const resolver = v8.v8__Promise__Resolver__New(c_context) orelse return null;
    const err = isolate.createError("Cannot import module from an inactive browsing context.");
    var out: v8.MaybeBool = undefined;
    v8.v8__Promise__Resolver__Reject(resolver, c_context, err, &out);
    return @constCast(v8.v8__Promise__Resolver__GetPromise(resolver));
}

pub fn metaObjectCallback(c_context: ?*v8.Context, c_module: ?*v8.Module, c_meta: ?*v8.Value) callconv(.c) void {
    const self = fromC(c_context.?) orelse return;
    var local = js.Local{
        .ctx = self,
        .handle = c_context.?,
        .isolate = self.isolate,
        .call_arena = self.call_arena,
    };

    const m = js.Module{ .local = &local, .handle = c_module.? };
    const meta = js.Object{ .local = &local, .handle = @ptrCast(c_meta.?) };

    const url = self.module_identifier.get(m.getIdentityHash()) orelse {
        // Shouldn't be possible.
        log.err(.js, "import meta", .{ .err = error.UnknownModuleReferrer });
        return;
    };

    const js_value = local.zigValueToJs(url, .{}) catch {
        log.err(.js, "import meta", .{ .err = error.FailedToConvertUrl });
        return;
    };
    const res = meta.defineOwnProperty("url", js_value, 0) orelse false;
    if (!res) {
        log.err(.js, "import meta", .{ .err = error.FailedToSet });
    }

    // import.meta.resolve(specifier) resolves against this module's URL,
    // applying the document's importmap. The base is bound per-module so the
    // function keeps working even when detached from `import.meta`. Another
    // realm can hold the function after this context is gone (e.g. once this
    // frame navigates away), so it mustn't point into our arena.
    // https://developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Operators/import.meta/resolve
    const resolve_fn = v8.v8__Function__New__DEFAULT2(local.handle, importMetaResolveCallback, js_value.handle) orelse {
        log.err(.js, "import meta", .{ .err = error.FailedToCreateFunction });
        return;
    };
    const resolve_value = js.Value{ .local = &local, .handle = @ptrCast(resolve_fn) };
    const resolve_res = meta.defineOwnProperty("resolve", resolve_value, 0) orelse false;
    if (!resolve_res) {
        log.err(.js, "import meta", .{ .err = error.FailedToSet });
    }
}

// Implements import.meta.resolve(specifier): resolves the specifier against the
// module's base URL (applying the document's importmap) and returns the
// absolute URL.
fn importMetaResolveCallback(callback_handle: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    var c: Caller = undefined;
    if (!c.initFromHandle(callback_handle)) {
        return;
    }
    defer c.deinit();

    const l = &c.local;
    const isolate = l.isolate;
    const info = Caller.FunctionCallbackInfo{ .handle = callback_handle.? };

    if (info.length() == 0) {
        _ = isolate.throwException(isolate.createTypeError("import.meta.resolve requires a specifier"));
        return;
    }

    const specifier = info.getArg(0, l).toStringSliceZ() catch {
        _ = isolate.throwException(isolate.createTypeError("invalid specifier"));
        return;
    };

    const data = v8.v8__FunctionCallbackInfo__Data(callback_handle) orelse return;
    const base = (js.String{ .local = l, .handle = @ptrCast(data) }).toSliceZ() catch {
        _ = isolate.throwException(isolate.createTypeError("failed to resolve module specifier"));
        return;
    };

    const realm: ?*Context = if (v8.v8__Isolate__GetCurrentContext(isolate.handle)) |current| fromC(current) else null;
    const importmap: *const ImportMap = if (realm) |ctx| &ctx.script_manager.importmap else &ImportMap.empty;

    const resolved = (importmap.resolve(l.ctx.local_arena, base, specifier) catch null) orelse {
        _ = isolate.throwException(isolate.createTypeError("failed to resolve module specifier"));
        return;
    };

    const result = l.zigValueToJs(resolved, .{}) catch {
        _ = isolate.throwException(isolate.createTypeError("failed to resolve module specifier"));
        return;
    };
    info.getReturnValue().set(result);
}

fn _resolveModuleCallback(self: *Context, referrer: js.Module, specifier: [:0]const u8, local: *const js.Local) !?*const v8.Module {
    const referrer_path = self.module_identifier.get(referrer.getIdentityHash()) orelse {
        // Shouldn't be possible.
        return error.UnknownModuleReferrer;
    };

    const normalized_specifier = try self.script_manager.resolveSpecifier(
        self.arena.allocator(),
        referrer_path,
        specifier,
    );

    if (self.module_cache.getPtr(normalized_specifier).?.module) |m| {
        // This import registered a waiter via preloadImport when it was discovered
        // but the compiled module is already cached so we don't have to call
        // waitForImport. Release our waiter so we no longer hold on waiter on
        // the resource.
        self.script_manager.releaseImport(normalized_specifier);
        return local.toLocal(m).handle;
    }

    var source = self.script_manager.waitForImport(normalized_specifier) catch |err| switch (err) {
        error.UnknownModule => blk: {
            // Module is in cache but was consumed from imported_modules
            // (e.g., by a previous failed resolution). Re-preload and retry.
            try self.script_manager.preloadImport(normalized_specifier, referrer_path, .{});
            break :blk try self.script_manager.waitForImport(normalized_specifier);
        },
        else => return err,
    };
    defer source.deinit();

    var try_catch: js.TryCatch = undefined;
    try_catch.init(local);
    defer try_catch.deinit();

    const prepared = source.script.takePreparedModule();
    const mod = if (prepared) |p| self.usePreparedModule(local, p, source.src(), normalized_specifier, source.script.script_cache) else try self.compileModule(local, source.src(), normalized_specifier, .{}, source.script.script_cache);
    try self.postCompileModule(mod, normalized_specifier, local);
    // waitForImport can cause module_cache to be mutated (via HttpClient.tick),
    // so we need to refetch this incase the hashmap changed
    const entry = self.module_cache.getPtr(normalized_specifier).?;
    entry.module = if (prepared) |p| p.module else try mod.persist();
    // Note: We don't instantiate/evaluate here - V8 will handle instantiation
    // as part of the parent module's dependency chain. If there's a resolver
    // waiting, it will be handled when the module is eventually evaluated
    // (either as a top-level module or when accessed via dynamic import)
    return mod.handle;
}

// Will get passed to ScriptManager and then passed back to us when
// the src of the module is loaded
const DynamicModuleResolveState = struct {
    // The module that we're resolving (we'll actually resolve its
    // namespace)
    module: ?js.Module.Global,
    context_id: usize,
    context: *Context,
    specifier: [:0]const u8,
    resolver: js.PromiseResolver.Global,
};

fn _dynamicModuleCallback(self: *Context, specifier: [:0]const u8, referrer: []const u8, local: *const js.Local) !js.Promise {
    const resolver = local.createPromiseResolver();
    if (self.hasSettledDynamicImport(specifier) == false) {
        try self.startDynamicImport(specifier, referrer, resolver, local);
        return resolver.promise();
    }

    // The module is already fetched (or evaluated, or failed): settling now
    // would resolve import() within the current task's microtasks, ahead of
    // a setTimeout(fn, 0) queued before it. Browsers deliver a module map
    // hit in a later task (Chromium: ModuleMap::Entry::AddClient), so queue
    // the rest of the import behind what's already scheduled.
    const queued = try self.arena.create(QueuedDynamicImport);
    queued.* = .{
        .context = self,
        .specifier = specifier,
        .referrer = try self.arena.dupe(u8, referrer),
        .resolver = try resolver.persist(),
    };
    try self.scheduler.add(queued, QueuedDynamicImport.run, 0, .{
        .name = "dynamic import",
        .finalizer = QueuedDynamicImport.dropped,
    });
    return resolver.promise();
}

fn hasSettledDynamicImport(self: *Context, specifier: [:0]const u8) bool {
    if (self.module_cache.get(specifier)) |entry| {
        if (entry.module != null or entry.resolver_promise != null) {
            return true;
        }
    }
    return self.script_manager.hasSettledImport(specifier);
}

const QueuedDynamicImport = struct {
    context: *Context,
    specifier: [:0]const u8,
    referrer: []const u8,
    resolver: js.PromiseResolver.Global,

    // The scheduler was reset before the task ran (e.g. the frame navigated
    // away). The promise stays pending, as in a browser.
    fn dropped(ctx: *anyopaque) void {
        const self: *QueuedDynamicImport = @ptrCast(@alignCast(ctx));
        self.resolver.release();
    }

    fn run(ctx: *anyopaque) !?u32 {
        const self: *QueuedDynamicImport = @ptrCast(@alignCast(ctx));
        defer self.resolver.release();
        const context = self.context;

        var ls: js.Local.Scope = undefined;
        context.localScope(&ls);
        defer ls.deinit();

        const local = &ls.local;
        const resolver = local.toLocal(self.resolver);
        context.startDynamicImport(self.specifier, self.referrer, resolver, local) catch |err| {
            _ = resolver.reject("queued dynamic import", @errorName(err));
        };
        return null;
    }
};

// Settles `resolver` with the namespace of `specifier`, now or once its
// source has loaded.
fn startDynamicImport(self: *Context, specifier: [:0]const u8, referrer: []const u8, resolver: js.PromiseResolver, local: *const js.Local) !void {
    const gop = try self.module_cache.getOrPut(self.arena.allocator(), specifier);
    if (gop.found_existing) {
        if (gop.value_ptr.resolver_promise) |rp| {
            resolver.resolve("dynamic module in progress", local.toLocal(rp));
            return;
        }
    }

    const state = try self.arena.create(DynamicModuleResolveState);

    state.* = .{
        .module = null,
        .context = self,
        .specifier = specifier,
        .context_id = self.id,
        .resolver = try resolver.persist(),
    };

    const promise = resolver.promise();

    if (!gop.found_existing or gop.value_ptr.module == null) {
        // Either this is a completely new module, or it's an entry that was
        // created (e.g., in postCompileModule) but not yet loaded
        // this module hasn't been seen before. This is the most
        // complicated path.

        // First, we'll setup a bare entry into our cache. This will
        // prevent anyone one else from trying to asynchronously load
        // it. Instead, they can just return our promise.
        gop.value_ptr.* = ModuleEntry{
            .module = null,
            .module_promise = null,
            .resolver_promise = try promise.persist(),
        };

        // Next, we need to actually load it.
        self.script_manager.getAsyncImport(specifier, dynamicModuleSourceCallback, state, referrer) catch |err| {
            _ = resolver.reject("dynamic module get async", @errorName(err));
        };

        // For now, we're done. but this will be continued in
        // `dynamicModuleSourceCallback`, once the source for the module is loaded.
        return;
    }

    // we might update the map, so we might need to re-fetch this.
    var entry = gop.value_ptr;

    // So we have a module, but no async resolver. This can only
    // happen if the module was first synchronously loaded (Does that
    // ever even happen?!) You'd think we can just return the module
    // but no, we need to resolve the module namespace, and the
    // module could still be loading!
    // We need to do part of what the first case is going to do in
    // `dynamicModuleSourceCallback`, but we can skip some steps
    // since the module is already loaded,
    lp.assert(gop.value_ptr.module != null, "Context._dynamicModuleCallback has module", .{});

    // If the module hasn't been evaluated yet (it was only instantiated
    // as a static import dependency), we need to evaluate it now.
    if (entry.module_promise == null) {
        const mod = local.toLocal(gop.value_ptr.module.?);
        const status = mod.getStatus();
        if (status == .kEvaluated or status == .kEvaluating) {
            // Module was already evaluated (shouldn't normally happen, but handle it).
            // Create a pre-resolved promise with the module namespace.
            const module_resolver = local.createPromiseResolver();
            module_resolver.resolve("resolve module", mod.getModuleNamespace());
            _ = try module_resolver.persist();
            entry.module_promise = try module_resolver.promise().persist();
        } else {
            // the module was loaded, but not evaluated, we _have_ to evaluate it now
            if (status == .kUninstantiated) {
                if (try mod.instantiate(resolve_module_callback) == false) {
                    _ = resolver.reject("module instantiation", "Module instantiation failed");
                    return;
                }
            }

            const evaluated = mod.evaluate() catch |err| {
                if (err == error.InvalidModuleStatus) {
                    log.err(.js, "dynamic module status", .{
                        .specifier = specifier,
                        .status = @tagName(mod.getStatus()),
                        .note = "please report this issue: https://github.com/lightpanda-io/browser/issues",
                    });
                    _ = resolver.reject("module evaluation", "Module evaluation failed");
                    return;
                }
                if (comptime lp.IS_DEBUG) {
                    std.debug.assert(mod.getStatus() == .kErrored);
                }
                // e.g. it threw when a module script imported it statically
                resolver.reject("module evaluation", mod.getException());
                return;
            };
            lp.assert(evaluated.isPromise(), "Context._dynamicModuleCallback non-promise", .{});
            // mod.evaluate can invalidate or gop
            entry = self.module_cache.getPtr(specifier).?;
            entry.module_promise = try evaluated.toPromise().persist();
        }
    }

    // like before, we want to set this up so that if anything else
    // tries to load this module, it can just return our promise
    // since we're going to be doing all the work.
    entry.resolver_promise = try promise.persist();

    // But we can skip directly to `resolveDynamicModule` which is
    // what the above callback will eventually do.
    self.resolveDynamicModule(state, entry.*, local);
}

fn dynamicModuleSourceCallback(ctx: *anyopaque, module_source_: anyerror!ScriptManagerBase.ModuleSource) void {
    const state: *DynamicModuleResolveState = @ptrCast(@alignCast(ctx));
    var self = state.context;

    if (self.env.terminatePending()) {
        // we can't do anything with this, the best we can doit drop it from
        // the cache entry, so that if the terminate is canceled AND there's
        // another request, it'll fetch it again
        if (self.module_cache.getPtr(state.specifier)) |entry| {
            if (entry.resolver_promise) |rp| {
                rp.release();
                entry.resolver_promise = null;
            }
        }
        var module_source = module_source_ catch return;
        module_source.deinit();
        return;
    }

    var ls: js.Local.Scope = undefined;
    self.localScope(&ls);
    defer ls.deinit();

    const local = &ls.local;

    var ms = module_source_ catch {
        const msg = std.fmt.allocPrint(self.local_arena, "Failed to fetch dynamically imported module: {s}", .{state.specifier}) catch "Failed to fetch dynamically imported module";
        local.toLocal(state.resolver).rejectError("dynamic module source", .{ .type_error = msg });
        return;
    };

    const module_entry = blk: {
        defer ms.deinit();

        var try_catch: js.TryCatch = undefined;
        try_catch.init(local);
        defer try_catch.deinit();

        break :blk self.module(true, local, ms.src(), state.specifier, .{}, true, ms.script.script_cache, ms.script.takePreparedModule()) catch |err| {
            const caught = try_catch.caughtOrError(self.local_arena, err);
            log.debug(.js, "module compilation failed", .{
                .caught = caught,
                .specifier = state.specifier,
            });
            // Reject with what the module threw.
            const thrown: ?js.Value = thrown: {
                if (self.env.terminatePending()) {
                    break :thrown null;
                }
                if (try_catch.exceptionValue()) |exception| {
                    // Either parse or link error.
                    break :thrown exception;
                }
                if (err == error.EvaluationError) {
                    // Evaluating doesn't throw! V8 keeps what the module (or
                    // one of its dependencies) threw on the module.
                    const mod = self.module_cache.get(state.specifier).?.module.?;
                    break :thrown local.toLocal(mod).getException();
                }
                break :thrown null;
            };
            const resolver = local.toLocal(state.resolver);
            if (thrown) |exception| {
                resolver.reject("dynamic module failure", exception);
            } else {
                resolver.reject("dynamic compilation failure", caught.exception orelse "");
            }
            return;
        };
    };

    self.resolveDynamicModule(state, module_entry, local);
}

fn resolveDynamicModule(self: *Context, state: *DynamicModuleResolveState, module_entry: ModuleEntry, local: *const js.Local) void {
    defer local.runMicrotasks();

    // we can only be here if the module has been evaluated and if
    // we have a resolve loading this asynchronously.
    lp.assert(module_entry.module_promise != null, "Context.resolveDynamicModule has module_promise", .{});
    lp.assert(module_entry.resolver_promise != null, "Context.resolveDynamicModule has resolver_promise", .{});
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(self.module_cache.contains(state.specifier));
    }
    state.module = module_entry.module.?;

    // We've gotten the source for the module and are evaluating it.
    // You might think we're done, but the module evaluation is
    // itself asynchronous. We need to chain to the module's own
    // promise. When the module is evaluated, it resolves to the
    // last value of the module. But, for module loading, we need to
    // resolve to the module's namespace.

    const then_callback = newFunctionWithData(local, struct {
        pub fn callback(callback_handle: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
            var c: Caller = undefined;
            if (!c.initFromHandle(callback_handle)) {
                return;
            }
            defer c.deinit();

            const info = Caller.FunctionCallbackInfo{ .handle = callback_handle.? };
            const s: *DynamicModuleResolveState = @ptrCast(@alignCast(info.getData() orelse return));

            if (s.context_id != c.local.ctx.id) {
                // The microtask is tied to the isolate, not the context
                // it can be resolved while another context is active
                // (Which seems crazy to me). If that happens, then
                // another frame was loaded and we MUST ignore this
                // (most of the fields in state are not valid)
                return;
            }
            const l = c.local;
            defer l.runMicrotasks();
            const namespace = l.toLocal(s.module.?).getModuleNamespace();
            _ = l.toLocal(s.resolver).resolve("resolve namespace", namespace);
        }
    }.callback, @ptrCast(state));

    const catch_callback = newFunctionWithData(local, struct {
        pub fn callback(callback_handle: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
            var c: Caller = undefined;
            if (!c.initFromHandle(callback_handle)) return;
            defer c.deinit();

            const info = Caller.FunctionCallbackInfo{ .handle = callback_handle.? };
            const s: *DynamicModuleResolveState = @ptrCast(@alignCast(info.getData() orelse return));

            const l = &c.local;
            if (s.context_id != l.ctx.id) {
                return;
            }

            defer l.runMicrotasks();
            // the rejection reason, e.g. what the module's top-level await threw
            _ = l.toLocal(s.resolver).reject("catch callback", info.getArg(0, l));
        }
    }.callback, @ptrCast(state));

    _ = local.toLocal(module_entry.module_promise.?).thenAndCatch(then_callback, catch_callback) catch |err| {
        log.err(.js, "module evaluation is promise", .{
            .err = err,
            .specifier = state.specifier,
        });
        _ = local.toLocal(state.resolver).reject("module promise", "Failed to evaluate promise");
    };
}

const testing = @import("../../testing.zig");
test "Context: terminated async module completion does not re-enter V8" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    const resolver = local.createPromiseResolver();
    const promise = resolver.promise();
    const resolver_global = try resolver.persist();
    defer resolver_global.deinit();

    var state = DynamicModuleResolveState{
        .module = null,
        .context_id = frame.js.id,
        .context = frame.js,
        .specifier = "https://example.com/late-module.js",
        .resolver = resolver_global,
    };

    // As _dynamicModuleCallback leaves it while the fetch is in flight.
    try frame.js.module_cache.put(frame.js.arena.allocator(), state.specifier, .{
        .module = null,
        .module_promise = null,
        .resolver_promise = try promise.persist(),
    });

    const env = frame.js.env;
    env.terminate_requested.store(true, .release);
    defer env.cancelTerminate();

    dynamicModuleSourceCallback(&state, error.Abort);

    try testing.expectEqual(js.Promise.State.pending, promise.state());
    // The abandoned promise is no longer handed to later imports.
    try testing.expectEqual(null, frame.js.module_cache.get(state.specifier).?.resolver_promise);
}

test "Context: jobs queued by a destroyed context are dropped" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const env = frame.js.env;
    env.runMicrotasks();

    var identity: js.Identity = .{ .allocator = testing.allocator };
    defer identity.deinit();
    const doomed = try env.createContext(frame, .{
        .identity = &identity,
        .identity_arena = frame.page_arena,
        .main_world = frame.main_js,
    });

    const Counter = struct {
        var dead: usize = 0;
        var live: usize = 0;
        fn runDead(_: *Context) void {
            dead += 1;
        }
        fn runLive(_: *Context) void {
            live += 1;
        }
    };
    Counter.dead = 0;
    Counter.live = 0;

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    try ls.local.eval("globalThis.log = []", null);

    doomed.enqueueMicrotask(Counter.runDead);
    {
        var doomed_ls: js.Local.Scope = undefined;
        doomed.localScope(&doomed_ls);
        defer doomed_ls.deinit();
        const log_array = try ls.local.exec("log", null);
        const queue = try doomed_ls.local.exec("(log) => { Promise.resolve().then(() => log.push('dead')); }", null);
        const function: js.Function = .{ .local = &doomed_ls.local, .handle = @ptrCast(queue.handle) };
        try function.call(void, .{log_array});
    }
    // The queue is shared, and stays.
    frame.js.enqueueMicrotask(Counter.runLive);
    try ls.local.eval("Promise.resolve().then(() => log.push('live'))", null);

    env.destroyContext(doomed);
    env.runMicrotasks();

    try testing.expectEqual(0, Counter.dead);
    try testing.expectEqual(1, Counter.live);
    try testing.expectEqualSlices(u8, "live", try (try ls.local.exec("log.join()", null)).toStringSlice());
}

test "Context: a queued dynamic import dropped with its scheduler stays pending" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    // A module an earlier import() is still fetching: another import() of it
    // settles from a task, not from the call.
    const specifier = "https://example.com/in-flight-module.js";
    const in_flight = local.createPromiseResolver();
    try frame.js.module_cache.put(frame.js.arena.allocator(), specifier, .{
        .module = null,
        .module_promise = null,
        .resolver_promise = try in_flight.promise().persist(),
    });

    const value = try local.exec("import('" ++ specifier ++ "')", "https://example.com/page.html");
    try testing.expectEqual(true, value.isPromise());
    const promise = value.toPromise();
    try testing.expectEqual(true, frame.js.scheduler.hasReadyTasks());

    // The frame navigated away before the task ran.
    frame.js.scheduler.reset();
    try frame.js.scheduler.run();
    try testing.expectEqual(js.Promise.State.pending, promise.state());
}

// Used to make temporarily enter and exit a context, updating and restoring
// frame.js:
//    var hs: js.HandleScope = undefined;
//    const entered = ctx.enter(&hs);
//    defer entered.exit();
pub fn enter(self: *Context, hs: *js.HandleScope) Entered {
    const isolate = self.isolate;
    js.HandleScope.init(hs, isolate);

    const original = self.global.getJs();
    self.global.setJs(self);

    const handle: *const v8.Context = @ptrCast(v8.v8__Global__Get(&self.handle, isolate.handle));
    v8.v8__Context__Enter(handle);
    return .{
        .original = original,
        .handle = handle,
        .handle_scope = hs,
        .global = self.global,
        .page_scope = self.page.logScope(),
    };
}

const Entered = struct {
    // the context we should restore on the frame/worker
    original: *Context,

    // the handle of the entered context
    handle: *const v8.Context,

    handle_scope: *js.HandleScope,

    global: lp.GlobalScope,

    page_scope: log.PageScope,

    pub fn exit(self: Entered) void {
        self.page_scope.exit();
        self.global.setJs(self.original);
        v8.v8__Context__Exit(self.handle);
        self.handle_scope.deinit();
    }
};

pub fn queueMutationDelivery(self: *Context) !void {
    self.enqueueMicrotask(struct {
        fn run(ctx: *Context) void {
            switch (ctx.global) {
                .frame => |frame| Frame.observers.deliverMutations(frame),
                .worker => unreachable,
            }
        }
    }.run);
}

pub fn queueIntersectionDelivery(self: *Context) !void {
    self.enqueueMicrotask(struct {
        fn run(ctx: *Context) void {
            switch (ctx.global) {
                .frame => |frame| Frame.observers.deliverIntersections(frame),
                .worker => unreachable,
            }
        }
    }.run);
}

pub fn queueNavigateSuccess(self: *Context) !void {
    self.enqueueMicrotask(struct {
        fn run(ctx: *Context) void {
            switch (ctx.global) {
                .frame => |frame| frame._session.navigationFor(frame).finishSameDocument(frame),
                .worker => unreachable,
            }
        }
    }.run);
}

pub fn queueCustomElementBackupDrain(self: *Context) !void {
    self.enqueueMicrotask(struct {
        fn run(ctx: *Context) void {
            switch (ctx.global) {
                .frame => |frame| frame._ce_reactions.drainBackup(frame),
                .worker => unreachable,
            }
        }
    }.run);
}

// Helper for executing a Microtask on this Context. In V8, microtasks aren't
// associated to a Context - they are just functions to execute in an Isolate.
// But for these Context microtasks, we want to (a) make sure the context is
// still alive and (b) that it's entered.
fn enqueueMicrotask(self: *Context, callback: anytype) void {
    // The anchor outlives the queue, the context might not.
    v8.v8__MicrotaskQueue__EnqueueMicrotask(self.microtask_queue, self.isolate.handle, struct {
        fn run(data: ?*anyopaque) callconv(.c) void {
            const anchor: *const Anchor = @ptrCast(@alignCast(data.?));
            const ctx = anchor.context orelse return;
            var hs: js.HandleScope = undefined;
            const entered = ctx.enter(&hs);
            defer entered.exit();
            callback(ctx);
        }
    }.run, self.anchor);
}

// A promise rejected with no handler. It is reported at the end of the
// microtask checkpoint if it still has none.
pub fn addRejectedPromise(self: *Context, promise: js.Promise) !void {
    const global = try promise.persist();
    errdefer global.release();
    try self.rejected_promises.append(self.env.allocator, global);
}

// A handler was attached to `promise`. False when it wasn't waiting to be
// reported (it was already reported, or rejected in another context).
pub fn withdrawRejectedPromise(self: *Context, promise: js.Promise) bool {
    for (self.rejected_promises.items, 0..) |rejected, i| {
        if (rejected.isEqual(promise)) {
            rejected.release();
            _ = self.rejected_promises.orderedRemove(i);
            return true;
        }
    }
    return false;
}

// There's an assumption here: the js.Function will be alive when microtasks are
// run. If we're Env.runMicrotasks in all the places that we're supposed to, then
// this should be safe (I think). In whatever HandleScope a microtask is enqueued,
// PerformCheckpoint should be run. So the v8::Local<v8::Function> should remain
// valid. If we have problems with this, a simple solution is to provide a Zig
// wrapper for these callbacks which references a js.Function, on callback
// it executes the function and then releases the global.
pub fn queueMicrotaskFunc(self: *Context, cb: js.Function) void {
    v8.v8__MicrotaskQueue__EnqueueMicrotaskFunc(self.microtask_queue, self.isolate.handle, cb.handle);
}

// == Profiler ==
fn startCpuProfiler(self: *Context) !void {
    if (comptime !lp.IS_DEBUG) {
        // Still testing this out, don't have it properly exposed, so add this
        // guard for the time being to prevent any accidental/weird prod issues.
        @compileError("CPU Profiling is only available in debug builds");
    }

    var ls: js.Local.Scope = undefined;
    self.localScope(&ls);
    defer ls.deinit();

    std.debug.assert(self.cpu_profiler == null);
    v8.v8__CpuProfiler__UseDetailedSourcePositionsForProfiling(self.isolate.handle);

    const cpu_profiler = v8.v8__CpuProfiler__Get(self.isolate.handle).?;
    const title = try self.isolate.initStringHandle("v8_cpu_profile");
    v8.v8__CpuProfiler__StartProfiling(cpu_profiler, title);
    self.cpu_profiler = cpu_profiler;
}

fn stopCpuProfiler(self: *Context) ![]const u8 {
    var ls: js.Local.Scope = undefined;
    self.localScope(&ls);
    defer ls.deinit();

    const title = try self.isolate.initStringHandle("v8_cpu_profile");
    const handle = v8.v8__CpuProfiler__StopProfiling(self.cpu_profiler.?, title) orelse return error.NoProfiles;
    const string_handle = v8.v8__CpuProfile__Serialize(handle, self.isolate.handle) orelse return error.NoProfile;
    return (js.String{ .local = &ls.local, .handle = string_handle }).toSlice();
}

fn startHeapProfiler(self: *Context) void {
    if (comptime !lp.IS_DEBUG) {
        @compileError("Heap Profiling is only available in debug builds");
    }

    var ls: js.Local.Scope = undefined;
    self.localScope(&ls);
    defer ls.deinit();

    std.debug.assert(self.heap_profiler == null);
    const heap_profiler = v8.v8__HeapProfiler__Get(self.isolate.handle).?;

    // Sample every 32KB, stack depth 32
    v8.v8__HeapProfiler__StartSamplingHeapProfiler(heap_profiler, 32 * 1024, 32);
    v8.v8__HeapProfiler__StartTrackingHeapObjects(heap_profiler, true);

    self.heap_profiler = heap_profiler;
}

fn stopHeapProfiler(self: *Context) !struct { []const u8, []const u8 } {
    var ls: js.Local.Scope = undefined;
    self.localScope(&ls);
    defer ls.deinit();

    const allocating = blk: {
        const profile = v8.v8__HeapProfiler__GetAllocationProfile(self.heap_profiler.?);
        const string_handle = v8.v8__AllocationProfile__Serialize(profile, self.isolate.handle);
        v8.v8__HeapProfiler__StopSamplingHeapProfiler(self.heap_profiler.?);
        v8.v8__AllocationProfile__Delete(profile);
        break :blk try (js.String{ .local = &ls.local, .handle = string_handle.? }).toSlice();
    };

    const snapshot = blk: {
        const snapshot = v8.v8__HeapProfiler__TakeHeapSnapshot(self.heap_profiler.?, null) orelse return error.NoProfiles;
        const string_handle = v8.v8__HeapSnapshot__Serialize(snapshot, self.isolate.handle);
        v8.v8__HeapProfiler__StopTrackingHeapObjects(self.heap_profiler.?);
        v8.v8__HeapSnapshot__Delete(snapshot);
        break :blk try (js.String{ .local = &ls.local, .handle = string_handle.? }).toSlice();
    };

    return .{ allocating, snapshot };
}

const UnknownPropertyStat = struct {
    count: usize,
    first_stack: []const u8,
};

// see Local.typeError
pub fn typeError(self: *const Context, message: []const u8) error{TypeError} {
    self.env.error_message = message;
    return error.TypeError;
}
