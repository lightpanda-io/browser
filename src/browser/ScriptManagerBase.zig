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

const HttpClient = @import("../network/HttpClient.zig");

const js = @import("js/js.zig");
const Frame = @import("Frame.zig");
const Mime = @import("Mime.zig");
const ImportMap = @import("ImportMap.zig");
const h5e = @import("parser/html5ever.zig");

const Element = @import("webapi/Element.zig");

const log = lp.log;
const String = lp.String;
const GlobalScope = lp.GlobalScope;
const Allocator = std.mem.Allocator;

const ScriptManagerBase = @This();

owner: GlobalScope,

// used to prevent recursive evaluation
is_evaluating: bool,

// an evaluate() arrived while is_evaluating was set, signal to call evaluate()
// when is_evaluating becomes false (to prevent re-entrancy)
evaluate_pending: bool = false,

// Only once this is true can deferred scripts be run
static_scripts_done: bool,

// List of async scripts. We don't care about the execution order of these, but
// on shutdown/abort, we need to cleanup any pending ones. Used for both
// frame-side .async scripts and .import / .import_async modules.
async_scripts: std.DoublyLinkedList,

// List of deferred scripts. These must be executed in order, but only once
// dom_loaded == true. Workers never populate this list.
defer_scripts: std.DoublyLinkedList,

// Dynamically-inserted scripts with script.async = false. These are executed
// in order
ordered_scripts: std.DoublyLinkedList,

// When an async script is ready, it's queued here.
ready_scripts: std.DoublyLinkedList,

// Async module scripts that are fetched but whose static imports are still
// loading. Run, in any order, as their graphs complete.
graph_scripts: std.DoublyLinkedList,

shutdown: bool = false,

client: *HttpClient,
allocator: Allocator,

// See ScriptManager.zig for the type's documentation.
imported_modules: std.StringHashMapUnmanaged(ImportedModule),

// For workers this stays empty
importmap: ImportMap,

// Called at the end of evaluate() after all Base-owned work has run. Frame
// wrapper uses this to drain defer_scripts and fire documentIsLoaded /
// scriptsCompletedLoading. Null for workers.
tail_hook: ?*const fn (*ScriptManagerBase) void,

pub fn init(allocator: Allocator, http_client: *HttpClient, owner: GlobalScope) ScriptManagerBase {
    return .{
        .owner = owner,
        .async_scripts = .{},
        .defer_scripts = .{},
        .ordered_scripts = .{},
        .ready_scripts = .{},
        .graph_scripts = .{},
        .importmap = .empty,
        .is_evaluating = false,
        .allocator = allocator,
        .imported_modules = .empty,
        .client = http_client,
        .static_scripts_done = false,
        .tail_hook = null,
    };
}

pub fn deinit(self: *ScriptManagerBase) void {
    // necessary to free any arenas scripts may be referencing
    self.reset();

    self.imported_modules.deinit(self.allocator);
}

pub fn reset(self: *ScriptManagerBase) void {
    var it = self.imported_modules.valueIterator();
    while (it.next()) |value_ptr| {
        switch (value_ptr.state) {
            .done => |script| script.deinit(),
            else => {},
        }
    }
    self.imported_modules.clearRetainingCapacity();

    // The importmap's contents were allocated from the owner's arena, which
    // has been reset, so just zero the struct.
    self.importmap = .empty;

    clearList(&self.defer_scripts);
    clearList(&self.ordered_scripts);
    clearList(&self.async_scripts);
    clearList(&self.ready_scripts);
    clearList(&self.graph_scripts);
    self.static_scripts_done = false;
    self.evaluate_pending = false;
}

fn clearList(list: *std.DoublyLinkedList) void {
    while (list.popFirst()) |n| {
        const script: *Script = @fieldParentPtr("node", n);
        script.deinit();
    }
}

fn acquireArena(self: *ScriptManagerBase, size_or_bucket: anytype, debug: []const u8) !*lp.Arena {
    return self.owner.session().getArena(size_or_bucket, debug);
}

pub fn scriptList(self: *ScriptManagerBase, script: *const Script) *std.DoublyLinkedList {
    return switch (script.extra) {
        .import, .import_async => &self.async_scripts,
        .preload => unreachable, // done/error are handled directly, never via scriptList
        .frame => |fe| switch (fe.mode) {
            .normal => unreachable, // not added to a list, executed immediately
            .@"defer" => &self.defer_scripts,
            .ordered => &self.ordered_scripts,
            .async => &self.async_scripts,
        },
    };
}

// Resolve a module specifier to a valid URL.
pub fn resolveSpecifier(self: *ScriptManagerBase, arena: Allocator, base: [:0]const u8, specifier: [:0]const u8) ![:0]const u8 {
    if (try self.importmap.resolve(arena, base, specifier)) |url| {
        return url;
    }
    // The importmap _always_ resolves specifies if they're valid, falling back
    // to the base + specifier itself. So we can only be here on something invalid.
    return error.SpecifierResolutionFailed;
}

const PreloadOpts = struct {
    // true when the preload is a hint (modulepreload link or prescan) and can
    // be taken by anyone.
    hint: bool = false,

    // the <link rel=modulepreload> element to fire load/error on, when the
    // hint came from one.
    hint_element: ?*Element.Html = null,
};
pub fn preloadImport(self: *ScriptManagerBase, url: [:0]const u8, referrer: []const u8, opts: PreloadOpts) !void {
    const gop = try self.imported_modules.getOrPut(self.allocator, url);
    if (gop.found_existing) {
        if (gop.value_ptr.hint) {
            // A <link rel=modulepreload> never calls waitForImport, so the
            // first real import adopts its waiter slot rather than adding one.
            gop.value_ptr.hint = false;
        } else {
            gop.value_ptr.waiters += 1;
        }
        return;
    }
    errdefer _ = self.imported_modules.remove(url);

    const arena = try self.acquireArena(.small, "SM.preloadImport");
    errdefer arena.release();

    const script = try arena.create(Script);
    script.* = .{
        .arena = arena,
        .url = url,
        .node = .{},
        .manager = self,
        .complete = false,
        .source = .{ .remote = .empty },
        .extra = .import,
        .hint_element = opts.hint_element,
        .mute_request_mode = .cors,
    };

    gop.value_ptr.* = .{ .state = .{ .loading = script }, .hint = opts.hint };

    if (comptime lp.IS_DEBUG) {
        var ls: js.Local.Scope = undefined;
        self.owner.getJs().localScope(&ls);
        defer ls.deinit();

        log.debug(.http, "script queue", .{
            .url = url,
            .ctx = "module",
            .referrer = referrer,
            .stack = ls.local.stackTrace() catch "???",
        });
    }

    // This seems wrong since we're not dealing with an async import (unlike
    // getAsyncModule below), but all we're trying to do here is pre-load the
    // script for execution at some point in the future (when waitForImport is
    // called).
    self.async_scripts.append(&script.node);

    const owner = self.owner;
    const transfer = blk: {
        errdefer self.async_scripts.remove(&script.node);
        const transfer = try owner.newRequest(.{
            .ctx = script,
            .url = url,
            .method = .GET,
            .origin = owner.origin(),
            .request_mode = .cors,
            .credentials_mode = .same_origin,
            .resource_type = .script,
            .start_callback = if (log.enabled(.http, .debug)) Script.startCallback else null,
            .header_callback = Script.headerCallback,
            .done_callback = Script.doneCallback,
            .error_callback = Script.errorCallback,
            .shutdown_callback = Script.shutdownCallback,
        });
        errdefer transfer.deinit();
        try owner.headersForRequest(transfer, .{});
        break :blk transfer;
    };
    gop.value_ptr.transfer_id = transfer.id;
    // A synchronous failure is delivered through Script.errorCallback.
    transfer.submit() catch {};
}

// <link rel=modulepreload href=...> (element set) or the prescan finding a
// <script type=module src=...> (element null) — start fetching a module
// before import resolution discovers it. Returns false when no fetch was
// started (the module is already fetched/fetching): no event will fire on
// the link.
pub fn preloadModuleHint(self: *ScriptManagerBase, element: ?*Element.Html, url: [:0]const u8, referrer: []const u8) !bool {
    if (self.imported_modules.contains(url)) {
        return false;
    }
    try self.preloadImport(url, referrer, .{ .hint = true, .hint_element = element });
    return true;
}

// A <script type=module src=...> whose URL was hinted (modulepreload link or
// prescan)
pub fn takeModuleHint(self: *ScriptManagerBase, url: [:0]const u8) !?*Script {
    const entry = self.imported_modules.getEntry(url) orelse return null;
    if (entry.value_ptr.state == .err) {
        // for loading/done, we'll remove the entry (because the script will
        // get consumed). For err, we can keep the failure in the map to
        // prevent a 2nd loader from needlessly trying to load this script
        return try self.failedScript(url, .import);
    }
    if (entry.value_ptr.hint == false) {
        // The script was preloaded, but not because of a hint. It came from v8
        // telling us to preload the module. We cannot take it here because we know
        // v8 is going to come back and wait for it.
        return null;
    }

    const script = switch (entry.value_ptr.state) {
        .loading => |script| blk: {
            self.async_scripts.remove(&script.node);
            break :blk script;
        },
        .done => |script| script,
        .err => unreachable, // handled above
    };
    self.imported_modules.removeByPtr(entry.key_ptr);
    return script;
}

// A dummy script for a module whose fetch already failed, to trigger the
// consumer's failure path (Script.eval fails on status == 0)
fn failedScript(self: *ScriptManagerBase, url: [:0]const u8, extra: Script.Extra) !*Script {
    const arena = try self.acquireArena(.tiny, "SM.failedScript");
    errdefer arena.release();
    const script = try arena.create(Script);
    script.* = .{
        .arena = arena,
        .url = url,
        .status = 0,
        .node = .{},
        .manager = self,
        .complete = true,
        .source = .{ .remote = .empty },
        .extra = extra,
    };
    return script;
}

pub fn waitForImport(self: *ScriptManagerBase, url: [:0]const u8) !ModuleSource {
    const was_evaluating = self.is_evaluating;
    self.is_evaluating = true;
    defer self.endEvaluationWindow(was_evaluating);

    var client = self.client;

    // We're inside V8's module instantiation. Nothing but this module's
    // transfer may be delivered: any other callback can run JS (e.g. a fetch()
    // resolving), and JS that import()s a module of the graph V8 is still
    // linking re-enters instantiation and crashes V8.
    const frame_id = self.owner.frameId();
    const blocked = blk: {
        const entry = self.imported_modules.get(url) orelse break :blk false;
        if (entry.state != .loading) {
            break :blk false;
        }
        try client.blockOn(frame_id, entry.transfer_id);
        break :blk true;
    };
    defer if (blocked) {
        client.releaseBlocking(frame_id);
    };

    while (true) {
        // imported_modules can be mutated by client.tick, so we need to lookup
        // the entry on each iteration.
        const entry = self.imported_modules.getEntry(url) orelse {
            // It shouldn't be possible for v8 to ask for a module that we
            // didn't `preloadImport` above.
            return error.UnknownModule;
        };
        switch (entry.value_ptr.state) {
            .loading => {
                _ = try client.tickSync(200);
                continue;
            },
            .done => |script| {
                var shared = false;
                const buffer = entry.value_ptr.buffer;
                const waiters = entry.value_ptr.waiters;

                if (waiters == 1) {
                    self.imported_modules.removeByPtr(entry.key_ptr);
                } else {
                    shared = true;
                    entry.value_ptr.waiters = waiters - 1;
                }
                return .{
                    .buffer = buffer,
                    .shared = shared,
                    .script = script,
                };
            },
            .err => return error.Failed,
        }
    }
}

pub fn releaseImport(self: *ScriptManagerBase, url: [:0]const u8) void {
    const entry = self.imported_modules.getEntry(url) orelse {
        return;
    };
    if (entry.value_ptr.waiters > 1) {
        entry.value_ptr.waiters -= 1;
        return;
    }
    switch (entry.value_ptr.state) {
        .done => |script| script.deinit(),
        .loading, .err => return,
    }
    self.imported_modules.removeByPtr(entry.key_ptr);
}

// True when getAsyncImport(url) would settle from what this manager already
// holds (a failed fetch, or a finished modulepreload hint) instead of starting
// a request.
pub fn hasSettledImport(self: *const ScriptManagerBase, url: []const u8) bool {
    const entry = self.imported_modules.get(url) orelse return false;
    return switch (entry.state) {
        .err => true,
        .done => entry.hint,
        .loading => false,
    };
}

pub fn getAsyncImport(self: *ScriptManagerBase, url: [:0]const u8, cb: ImportAsync.Callback, cb_data: *anyopaque, referrer: []const u8) !void {
    // A <link rel=modulepreload> hint may already be fetching/fetched this module
    if (self.imported_modules.getEntry(url)) |entry| {
        if (entry.value_ptr.state == .err) {
            const script = try self.failedScript(url, .{ .import_async = .{ .callback = cb, .data = cb_data } });
            self.ready_scripts.append(&script.node);
            self.evaluate();
            return;
        }
        if (entry.value_ptr.hint) {
            switch (entry.value_ptr.state) {
                .loading => |script| {
                    // fetch is in flight, take the script and turn it into
                    // our normal getAsyncImport flow (e.g. what we do at the
                    // end of this file as-if imported_modules didn't have this script)
                    if (comptime lp.IS_DEBUG) {
                        log.debug(.http, "script adopt", .{ .url = url, .ctx = "dynamic module", .state = "loading" });
                    }
                    script.extra = .{ .import_async = .{ .callback = cb, .data = cb_data } };
                    self.imported_modules.removeByPtr(entry.key_ptr);
                    return;
                },
                .done => |script| {
                    // fetch is complete; deliver through the normal
                    // ready_scripts flow. evaluate() runs it now, or — if an
                    // evaluation window is open — evaluate_pending runs it
                    // when that window closes.
                    if (comptime lp.IS_DEBUG) {
                        log.debug(.http, "script adopt", .{ .url = url, .ctx = "dynamic module", .state = "done" });
                    }
                    script.extra = .{ .import_async = .{ .callback = cb, .data = cb_data } };
                    self.imported_modules.removeByPtr(entry.key_ptr);
                    self.ready_scripts.append(&script.node);
                    self.evaluate();
                    return;
                },
                .err => unreachable, // handled above
            }
        }
    }

    const arena = try self.acquireArena(.small, "SM.getAsyncImport");
    errdefer arena.release();

    const script = try arena.create(Script);
    script.* = .{
        .arena = arena,
        .url = url,
        .node = .{},
        .manager = self,
        .complete = false,
        .source = .{ .remote = .empty },
        .extra = .{ .import_async = .{
            .callback = cb,
            .data = cb_data,
        } },
        .mute_request_mode = .cors,
    };

    if (comptime lp.IS_DEBUG) {
        var ls: js.Local.Scope = undefined;
        self.owner.getJs().localScope(&ls);
        defer ls.deinit();

        log.debug(.http, "script queue", .{
            .url = url,
            .ctx = "dynamic module",
            .referrer = referrer,
            .stack = ls.local.stackTrace() catch "???",
        });
    }

    // It's possible, but unlikely, for client.request to immediately finish
    // a request, thus calling our callback. We don't want that to trigger a
    // script evaluation while we're still setting the request up (the script
    // isn't fully linked into our lists yet).
    const was_evaluating = self.is_evaluating;
    self.is_evaluating = true;
    defer self.endEvaluationWindow(was_evaluating);

    const owner = self.owner;
    self.async_scripts.append(&script.node);
    owner.makeRequest(.{
        .ctx = script,
        .url = url,
        .method = .GET,
        .resource_type = .script,
        .origin = owner.origin(),
        .request_mode = .cors,
        .credentials_mode = .same_origin,
        .start_callback = if (log.enabled(.http, .debug)) Script.startCallback else null,
        .header_callback = Script.headerCallback,
        .done_callback = Script.doneCallback,
        .error_callback = Script.errorCallback,
        .shutdown_callback = Script.shutdownCallback,
    }) catch |err| {
        self.async_scripts.remove(&script.node);
        return err;
    };
}

// Called from the Page / Frame to signal it's done parsing the HTML, so
// deferred scripts can start evaluating. Workers never call this.
pub fn staticScriptsDone(self: *ScriptManagerBase) void {
    lp.assert(self.static_scripts_done == false, "ScriptManagerBase.staticScriptsDone", .{});
    self.static_scripts_done = true;

    self.evaluate();
}

// A script-created parser (document.open/write/close) finished. Run any
// deferred scripts it produced. Unlike staticScriptsDone, this can run after
// the initial parse already completed (so it must not re-assert the flag): a
// frame that was loaded (or document.write'd into multiple times) keeps
// static_scripts_done set, and evaluate() only drains defer_scripts when it is.
pub fn scriptCreatedParseDone(self: *ScriptManagerBase) void {
    self.static_scripts_done = true;
    self.evaluate();
}

pub fn evaluate(self: *ScriptManagerBase) void {
    if (self.is_evaluating) {
        // It's possible for a script.eval to cause evaluate to be called again.
        // Signal that this happened so that, once the outer evaluate finishes,
        // we evaluate() again to catch what we're skipping now.
        self.evaluate_pending = true;
        return;
    }

    self.is_evaluating = true;
    defer self.endEvaluationWindow(false);

    while (true) {
        self.evaluate_pending = false;

        while (self.ready_scripts.popFirst()) |n| {
            var script: *Script = @fieldParentPtr("node", n);
            switch (script.extra) {
                .frame => {
                    // Only .async mode reaches ready_scripts (defer and ordered
                    // stay in their lists, normal is sync and never queued).
                    const graph_loaded = script.loadGraph();
                    if (graph_loaded == false) {
                        self.graph_scripts.append(&script.node);
                        continue;
                    }
                    defer script.deinit();
                    script.eval();
                },
                .import_async => |ia| {
                    if (script.status < 200 or script.status > 299) {
                        script.deinit();
                        ia.callback(ia.data, error.FailedToLoad);
                    } else {
                        ia.callback(ia.data, .{
                            .shared = false,
                            .script = script,
                            .buffer = script.source.content(),
                        });
                    }
                },
                .import => unreachable, // .import doesn't go through ready_scripts
                .preload => unreachable, // .preload is buffered in the map, never queued
            }
        }

        self.evaluateGraphScripts();

        // Ordered scripts don't wait for parsing, but they are executed in order
        while (self.ordered_scripts.first) |n| {
            var script: *Script = @fieldParentPtr("node", n);
            if (script.complete == false) {
                break;
            }
            const graph_loaded = script.loadGraph();
            if (graph_loaded == false) {
                break;
            }
            defer {
                _ = self.ordered_scripts.popFirst();
                script.deinit();
            }
            script.eval();
        }

        if (self.static_scripts_done) {
            while (self.defer_scripts.first) |n| {
                var script: *Script = @fieldParentPtr("node", n);
                if (script.complete == false) break;
                const graph_loaded = script.loadGraph();
                if (graph_loaded == false) break;
                defer {
                    _ = self.defer_scripts.popFirst();
                    script.deinit();
                }
                // Only frame scripts populate defer_scripts.
                script.eval();
            }
        }

        // A script.eval above may have pumped the http client (module
        // imports, preloads); anything that completed during the pump had
        // its evaluate() swallowed by the re-entrancy guard, so re-drain
        // here rather than relying on a future doneCallback that may never
        // come.
        if (self.evaluate_pending) {
            continue;
        }

        if (self.static_scripts_done == false) {
            // We can only execute deferred scripts if
            // 1 - all the normal scripts are done
            // 2 - we've finished parsing the HTML and at least queued all the scripts
            // The last one isn't obvious, but it's possible for self.scripts to
            // be empty not because we're done executing all the normal scripts
            // but because we're done executing some (or maybe none), but we're still
            // parsing the HTML.
            return;
        }
        if (self.defer_scripts.first != null) {
            // Head of the defer list is still in flight; its doneCallback
            // re-enters evaluate.
            return;
        }
        break;
    }

    // Frame wrapper uses this to fire documentIsLoaded and
    // scriptsCompletedLoading. Null for workers.
    if (self.tail_hook) |hook| {
        hook(self);
    }
}

// Runs the async module scripts whose graph completed. Restarts from the head
// after each one: its eval can change the list.
fn evaluateGraphScripts(self: *ScriptManagerBase) void {
    blk: while (true) {
        var it = self.graph_scripts.first;
        while (it) |n| : (it = n.next) {
            const script: *Script = @fieldParentPtr("node", n);
            const graph_loaded = script.loadGraph();
            if (graph_loaded == false) {
                continue;
            }
            self.graph_scripts.remove(n);
            defer script.deinit();
            script.eval();
            continue :blk;
        }
        return;
    }
}

pub fn endEvaluationWindow(self: *ScriptManagerBase, was_evaluating: bool) void {
    self.is_evaluating = was_evaluating;
    if (was_evaluating == false and self.evaluate_pending) {
        // we have something to evaluate
        self.evaluate();
    }
}

// The static imports of a module script, fetched before it is linked so the
// event loop keeps running while they load (V8 linking can only block).
pub const ModuleGraph = struct {
    // modules of the graph that weren't in module_cache when discovered
    urls: std.StringArrayHashMapUnmanaged(void) = .empty,
    // urls before this one are fetched and their own imports discovered
    cursor: usize = 0,
};

pub const Script = struct {
    complete: bool,
    status: u16 = 0,
    source: Source,
    url: []const u8,
    arena: *lp.Arena,

    // Where `script_cache` lives, when it isn't `arena`. The double-arena lets
    // us use a .small arena for the Script itself, and then a properly sized
    // one for the cache bytes, when we know their size. This avoids
    // eager-usage of our limited .large arena pool.
    source_arena: ?*lp.Arena = null,

    // A module script's graph, from its first loadGraph.
    graph: ?*ModuleGraph = null,

    // Compiled while discovering a graph, linked later.
    prepared_module: ?js.Context.PreparedModule = null,

    // The encoding a remote script's Content-Type charset names.
    encoding: ?h5e.EncodingInfo = null,

    // Set when the body is an http cache entry.
    script_cache: ?HttpClient.ScriptCache = null,

    extra: Extra,
    node: std.DoublyLinkedList.Node,
    manager: *ScriptManagerBase,

    // Set when this fetch was started by a <link rel=preload as=script> or
    // <link rel=modulepreload> hint: the link element to fire load/error on
    // once the fetch settles. Lives outside `extra` so adoption (e.g.
    // getAsyncImport replacing .import with .import_async) can't lose it.
    hint_element: ?*Element.Html = null,

    // The script is attributed to the request that fetched it. Null for inline
    // scripts
    request_task: ?js.Attribution.Tag = null,

    // for debugging a rare production issue
    header_callback_called: bool = false,

    // We have to run microtasks before we evaluate a script, but for a
    // <script> tag, the parser already ran it. So we can safely skip it
    // in that case. Miro-optimization, but it also helps to document the
    // pieces.
    microtask_pre_execute: bool = true,

    // Where a parser-inserted inline script is in its document.
    text_position: js.Local.SourcePosition = .{},

    // https://html.spec.whatwg.org/multipage/webappapis.html#muted-errors
    // Set for classic scripts fetched cross-origin in "no-cors" mode: their
    // response is opaque, so uncaught exceptions are reported to window.onerror
    // as "Script error." with no location/stack/error object.
    muted: bool = false,

    // The request_mode to use when (re)computing `muted`. A preload/prescan
    // hint doesn't necessarily know the crossorigin attribute of the <script>
    // that will eventually consume it, so adoption updates this to the
    // consuming element's actual corsSettings() before `muted` is derived
    // from it (at header time, or immediately if the fetch already completed).
    mute_request_mode: HttpClient.Request.RequestMode = .no_cors,

    // Whether the response was actually cross-origin, independent of
    // mute_request_mode. Combined with it to (re)derive `muted`.
    cors_cross_origin: bool = false,

    pub const Source = union(enum) {
        @"inline": []const u8,
        // Taken from the transfer (Transfer.takeBody), freed in deinit.
        remote: HttpClient.Body,

        pub fn content(self: *const Source) []const u8 {
            return switch (self.*) {
                .remote => |*body| body.items(),
                .@"inline" => |c| c,
            };
        }
    };

    // The mode-specific extension. Only `.frame` carries frame-only state
    // (script_element, kind, *Frame); workers and dynamic JS imports use
    // `.import` / `.import_async` and never reach the .frame arm.
    pub const Extra = union(enum) {
        // Static module import — V8 resolution via imported_modules. Also
        // <link rel=modulepreload> hints (see Script.hint_element).
        import,
        // Dynamic JS import() — resolved via ready_scripts callback.
        import_async: ImportAsync,
        // <link rel=preload as=script href=...>
        preload,
        // <script> tag in a frame.
        frame: FrameExtra,

        pub const FrameExtra = struct {
            kind: Kind,
            mode: Mode,
            frame: *Frame,
            script_element: *Element.Html.Script,

            pub const Kind = enum {
                module,
                javascript,
                importmap,
            };

            pub const Mode = enum {
                // sync <script src="..."> — blocks parsing, evaluated
                // immediately at the end of addFromElement via syncRequest.
                normal,
                // <script defer> / <script type=module> — queued in
                // defer_scripts, drained in document order.
                @"defer",
                // dynamic script with script.async = false. Drained in
                // insertion order, but doesn't wait for parsing.
                ordered,
                // <script async> / dynamically-inserted scripts — queued in
                // async_scripts; once HTTP completes, doneCallback moves to
                // ready_scripts and evaluate drains them.
                async,
            };
        };
    };

    pub fn deinit(self: *Script) void {
        if (self.source == .remote) {
            self.source.remote.deinit();
        }
        if (self.source_arena) |source_arena| {
            source_arena.release();
        }
        self.arena.release();
    }

    // For what lives as long as the source (script cache, decoded text).
    // Acquired on first use, sized for that first use.
    fn sourceAllocator(self: *Script, size_hint: usize) !Allocator {
        if (self.source_arena == null) {
            self.source_arena = try self.manager.acquireArena(size_hint, "SM.source");
        }
        return self.source_arena.?.allocator();
    }

    pub fn setContentType(self: *Script, content_type: ?[]const u8) void {
        const mime = Mime.parse(content_type orelse return) catch return;
        self.encoding = .forLabel(mime.explicitCharset());
    }

    /// A classic script's text. Remote bytes are decoded with the
    /// Content-Type charset, else the element's charset attribute, else the
    /// document's encoding; a BOM overrides all three.
    /// https://html.spec.whatwg.org/#fetch-a-classic-script
    fn classicText(self: *Script, fe: Extra.FrameExtra) ![]const u8 {
        if (self.source != .remote) {
            return self.source.content();
        }
        const bytes = self.source.content();
        const encoding = self.encoding orelse
            h5e.EncodingInfo.forLabel(fe.script_element.asElement().getAttributeSafe(comptime .wrap("charset"))) orelse
            h5e.EncodingInfo.forLabel(fe.frame.charset) orelse
            h5e.EncodingInfo.utf8();
        // V8 reads UTF-8 itself, replacing malformed sequences as decoding
        // would, so only a UTF-16 BOM needs the decoder.
        if (encoding.isUtf8() and !std.mem.startsWith(u8, bytes, "\xFE\xFF") and !std.mem.startsWith(u8, bytes, "\xFF\xFE")) {
            return bytes;
        }
        return h5e.decodeToUtf8(try self.sourceAllocator(bytes.len), encoding.handle.?, bytes);
    }

    pub fn startCallback(transfer: *HttpClient.Transfer) !void {
        log.debug(.http, "script fetch start", .{ .req = transfer });
    }

    pub fn headerCallback(transfer: *HttpClient.Transfer) !HttpClient.Transfer.HeaderResult {
        const self: *Script = @ptrCast(@alignCast(transfer.req.ctx));

        self.request_task = transfer._task;
        self.status = transfer.responseStatus().?;
        self.manager.owner.pageStatus().noteResponse(.script, transfer);
        if (transfer.responseStatus() != 200) {
            log.info(.http, "script header", .{
                .req = transfer,
                .status = transfer.responseStatus(),
                .content_type = transfer.contentType(),
            });

            return .abort;
        }

        if (comptime lp.IS_DEBUG) {
            log.debug(.http, "script header", .{
                .req = transfer,
                .status = transfer.responseStatus(),
                .content_type = transfer.contentType(),
            });
        }

        self.setContentType(transfer.contentType());

        // https://html.spec.whatwg.org/multipage/webappapis.html#muted-errors
        // mutedErrors is true if response was CORS-cross-origin, i.e. fetched
        // in no-cors mode and actually cross-origin. Based on the response
        // (which redirects can't reset), not the request URL, matching how
        // Fetch.zig decides a response is opaque. mute_request_mode (rather
        // than transfer.req.request_mode) is used because adoption of a
        // preload/prescan hint by the actual consuming <script> can update
        // it after the request was issued.
        self.cors_cross_origin = transfer._cors_cross_origin;
        self.muted = self.mute_request_mode == .no_cors and self.cors_cross_origin;

        lp.assert(self.source.remote.items().len == 0, "ScriptManagerBase.Header buffer", .{ .len = self.source.remote.items().len });

        if (transfer.script_cache) |sc| {
            // A redirect re-runs this callback; it reuses the arena.
            const allocator = try self.sourceAllocator(sc.key.len + if (sc.bytes) |b| b.len else 0);
            self.script_cache = .{
                .key = try allocator.dupe(u8, sc.key),
                .bytes = if (sc.bytes) |b| try allocator.dupe(u8, b) else null,
                .muted = sc.muted,
            };
        }
        return .proceed;
    }

    pub fn doneCallback(transfer: *HttpClient.Transfer) !void {
        const self: *Script = @ptrCast(@alignCast(transfer.req.ctx));
        self.source.remote = transfer.takeBody();
        self.complete = true;
        if (comptime lp.IS_DEBUG) {
            log.debug(.http, "script fetch complete", .{ .req = self.url });
        }

        const manager = self.manager;
        switch (self.extra) {
            .frame => |fe| switch (fe.mode) {
                .async => {
                    manager.async_scripts.remove(&self.node);
                    manager.ready_scripts.append(&self.node);
                },
                .@"defer" => {}, // stays in defer_scripts; drained in order
                .ordered => {}, // stays in ordered_scripts; drained in order
                .normal => unreachable, // syncRequest path doesn't go through callbacks
            },
            .import_async => {
                manager.async_scripts.remove(&self.node);
                manager.ready_scripts.append(&self.node);
            },
            .import => {
                manager.async_scripts.remove(&self.node);
                const entry = manager.imported_modules.getPtr(self.url).?;
                entry.state = .{ .done = self };
                entry.buffer = self.source.content();
            },
            .preload => unreachable, // preloads use ScriptManager.PreloadedScript.doneCallback
        }
        self.queueHintEvent(.load);
        manager.evaluate();
    }

    pub fn errorCallback(ctx: *anyopaque, err: anyerror) void {
        const self: *Script = @ptrCast(@alignCast(ctx));
        if (self.status == 0) {
            self.manager.owner.pageStatus().noteError(.script, err);
        }
        if (self.status == 404) {
            log.info(.http, "script 404", .{
                .req = self.url,
                .extra = std.meta.activeTag(self.extra),
            });
        } else {
            log.debug(.http, "script fetch error", .{
                .err = err,
                .req = self.url,
                .extra = std.meta.activeTag(self.extra),
                .status = self.status,
            });
        }

        if (self.extra == .frame and self.extra.frame.mode == .normal) {
            // This is blocked in a loop at the end of addFromElement, setting
            // it to complete with a status of 0 will signal the error.
            self.status = 0;
            self.complete = true;
            return;
        }

        const manager = self.manager;
        manager.scriptList(self).remove(&self.node);
        if (manager.shutdown) {
            self.deinit();
            return;
        }

        switch (self.extra) {
            .import_async => |ia| ia.callback(ia.data, err),
            .import => {
                const entry = manager.imported_modules.getPtr(self.url).?;
                entry.state = .err;
            },
            .frame => self.executeCallback(comptime .wrap("error")),
            .preload => unreachable, // preloads use ScriptManager.PreloadedScript.errorCallback
        }
        self.queueHintEvent(.@"error");
        self.deinit();
        manager.evaluate();
    }

    // Owner-driven teardown (Frame / WorkerGlobalScope) killed this module
    // fetch via Transfer.kill, which fires shutdown_callback — NOT
    // error_callback (error_callback runs JS via manager.evaluate(), unsafe
    // mid-teardown). Registered only on `.import` requests (preloadImport).
    // Move the imported_modules entry off `.loading` to `.err` so a
    // synchronous waitForImport returns error.Failed instead of spinning
    // forever. We must not run JS or touch lists here; the orphaned Script is
    // reaped by manager.reset()'s clearList over async_scripts.
    pub fn shutdownCallback(ctx: *anyopaque) void {
        const self: *Script = @ptrCast(@alignCast(ctx));
        const entry = self.manager.imported_modules.getPtr(self.url) orelse return;
        switch (entry.state) {
            .loading => entry.state = .err,
            .done, .err => {},
        }
    }

    // Frame-only (defer, ordered and async scripts). Fetches and compiles,
    // one step per call, the static imports of a module script, so they load
    // on the event loop rather than in V8's blocking link. True once they all
    // have, or when the walk fails: eval's linking then reports the error.
    fn loadGraph(self: *Script) bool {
        const fe = self.extra.frame;
        if (fe.kind != .module or fe.frame.isGoingAway()) {
            return true;
        }
        if (self.source == .remote and (self.status < 200 or self.status > 299)) {
            return true;
        }

        const ctx = fe.frame.main_js;
        var scope: js.Local.Scope = undefined;
        ctx.localScope(&scope);
        defer scope.deinit();

        var try_catch: js.TryCatch = undefined;
        try_catch.init(&scope.local);
        defer try_catch.deinit();

        return ctx.loadModuleGraph(&scope.local, self) catch true;
    }

    // A second consumer of a shared import compiles its own module, as each
    // compiled module is linked (and registered in module_identifier) once.
    pub fn takePreparedModule(self: *Script) ?js.Context.PreparedModule {
        defer self.prepared_module = null;
        return self.prepared_module;
    }

    pub fn eval(self: *Script) void {
        const fe = self.extra.frame;
        const frame = fe.frame;

        if (frame.isGoingAway()) {
            // don't evaluate scripts for a dying frame.
            return;
        }

        if (self.source == .remote and (self.status < 200 or self.status > 299)) {
            // An adopted preload / module hint that had already failed.
            self.executeCallback(comptime .wrap("error"));
            return;
        }

        const document = frame.document;
        const previous_script = document._current_script;
        const previous_is_module = document._current_script_is_module;
        document._current_script = fe.script_element;
        document._current_script_is_module = fe.kind == .module;
        const external = self.source == .remote or fe.kind == .module;
        if (external) document._ignore_destructive_writes_counter += 1;
        const previous_blocking = document._current_script_parser_blocking;
        document._current_script_parser_blocking = fe.mode == .normal;
        defer {
            document._current_script = previous_script;
            document._current_script_is_module = previous_is_module;
            if (external) document._ignore_destructive_writes_counter -= 1;
            document._current_script_parser_blocking = previous_blocking;
        }

        // inline scripts aren't cached. remote ones are.
        const cacheable = self.source == .remote;

        const url = self.url;

        log.info(.browser, "executing script", .{
            .src = url,
            .kind = fe.kind,
        });

        // A script runs in the main world, even when an isolated world
        // inserted it (e.g. Playwright's setContent uses document.write).
        var ls: js.Local.Scope = undefined;
        frame.main_js.localScope(&ls);
        defer ls.deinit();

        const local = &ls.local;

        const attribution = frame.js.attribution;
        const task = attribution.begin(.script, .{ .label = url, .parent = self.request_task orelse attribution.current() });
        const task_scope = attribution.enter(task);
        defer task_scope.exit();

        // Per spec, trigger any microtasks BEFORE execution in case the parser
        // (e.g. via event callbacks) queued anything. Only at a microtask
        // checkpoint though (empty JS stack): a script executing because a
        // running script inserted it must not drain the queue mid-task -
        // e.g. its own insertion record must survive for takeRecords().
        if (frame.js.call_depth == 0 and self.microtask_pre_execute) {
            local.runMicrotasks();
        }

        // Handle importmap special case here: the content is a JSON containing imports.
        // Multiple <script type="importmap"> elements merge with first-wins semantics.
        if (fe.kind == .importmap) {
            self.manager.importmap.merge(frame.page_arena, frame.base(), self.source.content()) catch |err| {
                log.debug(.browser, "parse importmap script", .{
                    .err = err,
                    .src = url,
                    .kind = fe.kind,
                });
                self.executeCallback(comptime .wrap("error"));
                return;
            };
            self.executeCallback(comptime .wrap("load"));
            return;
        }

        var try_catch: js.TryCatch = undefined;
        try_catch.init(local);
        defer try_catch.deinit();

        // Custom-element reactions: the script body is a JS-execution
        // boundary. Open a scope so any reactions it queues (or that were
        // queued by the parser since the previous boundary) drain at the
        // end of the script, before the parser resumes.
        const ce_checkpoint = frame._ce_reactions.push();
        defer frame._ce_reactions.popAndInvoke(ce_checkpoint, frame);

        const success = blk: {
            switch (fe.kind) {
                .javascript => {
                    const text = self.classicText(fe) catch break :blk false;
                    self.runClassic(local, text) catch break :blk false;
                },
                .module => {
                    // We don't care about waiting for the evaluation here.
                    frame.main_js.module(false, local, self.source.content(), url, self.text_position, cacheable, self.script_cache, self.takePreparedModule()) catch break :blk false;
                },
                .importmap => unreachable, // handled before the try/catch.
            }
            break :blk true;
        };

        if (comptime lp.IS_DEBUG) {
            log.debug(.browser, "executed script", .{ .src = url, .success = success });
        }

        if (!success and frame.js.env.terminatePending()) {
            return;
        }

        defer if (frame.js.call_depth == 0) {
            local.runMacrotasks();
        };

        if (success) {
            self.executeCallback(comptime .wrap("load"));
            return;
        }

        lp.metrics.script_errors.incr();

        if (try_catch.thrown()) |thrown| {
            frame.window.reportException(thrown, frame) catch |err| {
                log.debug(.js, "eval script report error", .{ .url = url, .err = err });
            };
        }

        if (log.enabled(.js, .debug)) {
            log.debug(.js, "eval script", .{
                .url = url,
                .caught = try_catch.caughtOrError(frame.local_arena, error.Unknown),
            });
        }

        // a classic script that throws is still "loaded". For a module, we can't
        // currently tell the difference between loaded, but errors, and failed
        // to load, so we stick with just error.
        self.executeCallback(switch (fe.kind) {
            .javascript => comptime .wrap("load"),
            else => comptime .wrap("error"),
        });
    }

    fn runClassic(self: *Script, local: *const js.Local, text: []const u8) !void {
        const sc = self.script_cache orelse {
            // wasn't in the cache and isn't cacheable
            const result = try local.compile(text, self.url, .{ .position = self.text_position, .muted = self.muted });
            _ = try result.script.run();
            return;
        };

        if (text.ptr != self.source.content().ptr) {
            // Cacheable from a pure HTTP point of view, but classicText()
            // decoded the content (it wasn't UTF-8). You might think: the
            // cached body will go through the same classicText() next time, so
            // wouldn't bytes we generate now still apply? In most cases, yes.
            // But when the response doesn't name its charset (BOM or
            // Content-Type), classicText() falls back to <script charset="...">
            // and then the document's encoding. If either differs next time,
            // the text changes without the cache entry being invalidated.
            // That's unlikely, but treating the script as uncacheable avoids
            // the complexity for a rare edge case.
            const result = try local.compile(text, self.url, .{ .muted = self.muted });
            _ = try result.script.run();
            return;
        }

        // V8 keeps the muted flag baked into the bytes rather than
        // self.muted, so bytes compiled with a different muted (e.g. a
        // no-cors load, then a crossorigin one) are compiled past and
        // replaced, as if V8 had rejected them.
        const bytes_match = sc.bytes != null and sc.muted == self.muted;
        const result = try local.compile(text, self.url, .{ .cached_data = if (bytes_match) sc.bytes else null, .muted = self.muted });
        _ = try result.script.run();

        if (bytes_match) {
            log.debug(.browser, "script cache", .{ .url = self.url, .rejected = result.cache_rejected });
            if (result.cache_rejected == false) {
                // We already have cached bytes and v8 didn't rectect them.
                // Nothing else to do
                return;
            }
        }

        // Created after the run so it includes the functions compiled lazily
        // while running.
        // Only needed until it's stored. Not manager.allocator: a worker's
        // is an arena.
        const allocator = self.manager.client.allocator;
        const bytes = result.script.getUnboundScript().createCodeCache(allocator) catch |err| {
            log.debug(.browser, "create script cache", .{ .url = self.url, .err = err });
            return;
        };
        defer allocator.free(bytes);
        self.manager.client.cache.putScriptCache(sc.key, text, bytes, self.muted) catch |err| {
            log.warn(.cache, "put script cache", .{ .url = self.url, .err = err });
        };
    }

    // Frame-only: fires load/error on the <script> element itself,
    // synchronously. Hint <link> events go through queueHintEvent instead.
    pub fn executeCallback(self: *const Script, typ: String) void {
        if (self.source != .remote) {
            // an inline script fires nothing
            return;
        }

        const fe = self.extra.frame;
        const frame = fe.frame;
        const Event = @import("webapi/Event.zig");
        const event = Event.initTrusted(typ, .{}, frame.page) catch |err| {
            log.debug(.js, "script internal callback", .{
                .url = self.url,
                .type = typ,
                .err = err,
            });
            return;
        };
        frame._event_manager.dispatch(fe.script_element.asNode().asEventTarget(), event) catch |err| {
            log.debug(.js, "script callback", .{
                .url = self.url,
                .type = typ,
                .err = err,
            });
        };
    }

    // Fire the hint <link>'s load/error event, queued on the scheduler rather
    // than dispatched inline: done/error callbacks run inside HTTP pumps
    // (possibly mid sync-wait, or inside V8's module-resolve callback for
    // imports), where dispatching user JS would be a novel re-entrancy point.
    // Browsers queue these as tasks anyway. The queued entry holds only the
    // element, so it stays valid even if the script is adopted/freed first.
    pub fn queueHintEvent(self: *const Script, kind: Frame.QueuedEvent.Kind) void {
        const element = self.hint_element orelse return;
        // hints only originate from a <link> in a frame, never from a worker
        const frame = self.manager.owner.frame;
        frame.queueElementEvent(element, kind) catch |err| {
            log.debug(.js, "script hint event", .{ .url = self.url, .kind = kind, .err = err });
        };
    }
};

const ImportAsync = struct {
    data: *anyopaque,
    callback: ImportAsync.Callback,

    const Callback = *const fn (ptr: *anyopaque, result: anyerror!ModuleSource) void;
};

pub const ModuleSource = struct {
    shared: bool,
    script: *Script,
    // Owned by `script`.
    buffer: []const u8,

    pub fn deinit(self: *ModuleSource) void {
        if (self.shared == false) {
            self.script.deinit();
        }
    }

    pub fn src(self: *const ModuleSource) []const u8 {
        return self.buffer;
    }
};

const ImportedModule = struct {
    waiters: u16 = 1,
    // Created by a <link rel=modulepreload> hint and not yet claimed by a real
    // import. While set, the single waiter slot belongs to the hint, which
    // will never collect it (see preloadModuleHint). A dynamic import may
    // adopt a hint entry outright (see getAsyncImport).
    hint: bool = false,
    // The transfer fetching the module, which waitForImport lets through the
    // HttpClient's gate.
    transfer_id: u32 = 0,
    state: State,
    // Owned by the .done script.
    buffer: []const u8 = "",

    pub const State = union(enum) {
        err,
        loading: *Script,
        done: *Script,
    };
};

const testing = @import("../testing.zig");
const Inbox = @import("../Inbox.zig");

test "ScriptManagerBase: shutdownCallback fails a .loading module" {
    const page = try testing.pageTest("mcp_nav.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const sm = &frame._script_manager.base;
    const url: [:0]const u8 = "http://127.0.0.1:9582/killed-module.js";

    // Build a `.loading` import entry directly (mirroring preloadImport) so the
    // test doesn't depend on the network. The orphaned Script is reaped by
    // reset()'s clearList over async_scripts.
    const arena = try sm.acquireArena(.large, "test.shutdown");
    const script = try arena.create(Script);
    script.* = .{
        .arena = arena,
        .url = url,
        .node = .{},
        .manager = sm,
        .complete = false,
        .source = .{ .remote = .empty },
        .extra = .import,
        .hint_element = null,
    };
    try sm.imported_modules.put(sm.allocator, url, .{ .state = .{ .loading = script } });
    sm.async_scripts.append(&script.node);

    // Transfer.kill fires this on owner teardown. It must move the entry off
    // `.loading` so a synchronous waitForImport returns instead of hanging.
    Script.shutdownCallback(script);

    try testing.expect(sm.imported_modules.getPtr(url).?.state == .err);
    try testing.expectError(error.Failed, sm.waitForImport(url));
}

test "ScriptManagerBase: import whose submit fails synchronously releases its arena once" {
    const page = try testing.pageTest("mcp_nav.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const sm = &frame._script_manager.base;
    const client = sm.client;
    client.test_fail_submit = error.TestSubmitFailure;
    defer client.test_fail_submit = null;

    const url: [:0]const u8 = "http://127.0.0.1:9582/fails-at-submit.js";
    try sm.preloadImport(url, frame.url, .{});

    // The failure is delivered through the entry, same as an async one.
    try testing.expect(sm.async_scripts.first == null);
    try testing.expect(sm.imported_modules.getPtr(url).?.state == .err);
    try testing.expectError(error.Failed, sm.waitForImport(url));
}

test "ScriptManagerBase: dynamic import whose submit fails synchronously rejects once" {
    const page = try testing.pageTest("mcp_nav.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const sm = &frame._script_manager.base;
    const client = sm.client;
    client.test_fail_submit = error.TestSubmitFailure;
    defer client.test_fail_submit = null;

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    try ls.local.eval(
        \\globalThis.__dyn = 'pending';
        \\import('http://127.0.0.1:9582/fails-at-submit.js').then(
        \\  () => { globalThis.__dyn = 'resolved'; },
        \\  (e) => { globalThis.__dyn = String(e); },
        \\);
    , frame.url); // the resource name is the import's base url
    ls.local.runMicrotasks();

    try testing.expect(sm.async_scripts.first == null);
    try testing.expectEqual(true, (try ls.local.exec("globalThis.__dyn === 'TypeError: Failed to fetch dynamically imported module: http://127.0.0.1:9582/fails-at-submit.js'", null)).toBool());
}

test "ScriptManagerBase: waitForImport stops when teardown is pending" {
    const page = try testing.pageTest("mcp_nav.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const sm = &frame._script_manager.base;
    const client = sm.client;
    const url: [:0]const u8 = "http://127.0.0.1:9582/pending-module.js";

    const arena = try sm.acquireArena(.large, "test.pending_teardown");
    const script = try arena.create(Script);
    script.* = .{
        .arena = arena,
        .url = url,
        .node = .{},
        .manager = sm,
        .complete = false,
        .source = .{ .remote = .empty },
        .extra = .import,
        .hint_element = null,
    };
    try sm.imported_modules.put(sm.allocator, url, .{ .state = .{ .loading = script } });
    sm.async_scripts.append(&script.node);

    var inbox: Inbox = .{};
    defer inbox.deinit();
    client.test_inbox = &inbox;
    defer client.test_inbox = null;

    const message_arena = try client.arena_pool.acquire(.tiny, "test teardown message");
    // the teardown check reads only whether it's a guest's
    var link: std.meta.Child(@FieldType(Inbox.Message.Cdp, "link")) = undefined;
    link.guest = false;
    inbox.push(message_arena, .{ .cdp = .{
        .raw = try message_arena.dupe(u8, "{}"),
        .input = .{ .method = "Target.disposeBrowserContext" },
        .link = &link,
    } });

    try testing.expectError(error.SyncWaitInterrupted, sm.waitForImport(url));
}

test "ScriptManagerBase: evaluate drops a ready async module when termination is pending" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const sm = &frame._script_manager.base;
    const element = try frame.document.createElement("script", null, frame);

    // A fetched <script type=module async> sitting in ready_scripts:
    // doneCallback moved it there and this tick's drain is about to evaluate
    // it. Classic scripts are already refused by js.Script.run; modules go
    // through Module.evaluate, which has no gate of its own.
    const arena = try sm.acquireArena(.small, "test.terminated_async");
    const script = try arena.create(Script);
    script.* = .{
        .arena = arena,
        .url = "http://127.0.0.1:9582/late-async.js",
        .node = .{},
        .manager = sm,
        .complete = true,
        .status = 200,
        .source = .{ .@"inline" = "globalThis.__late_async_ran = true" },
        .extra = .{ .frame = .{
            .kind = .module,
            .mode = .async,
            .frame = frame,
            .script_element = element.as(Element.Html.Script),
        } },
    };
    sm.ready_scripts.append(&script.node);

    // The sticky terminate is set but V8's own state was consumed by the
    // JSEntry unwind of whatever the terminate landed in.
    const env = frame.js.env;
    env.terminate_requested.store(true, .release);

    sm.evaluate();
    env.cancelTerminate();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    try testing.expectEqual(false, (try ls.local.exec("globalThis.__late_async_ran === true", null)).toBool());
}
