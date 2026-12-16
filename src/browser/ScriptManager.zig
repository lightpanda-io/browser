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

const HttpClient = @import("../network/HttpClient.zig");

const js = @import("js/js.zig");
const URL = @import("URL.zig");
const Frame = @import("Frame.zig");
const ScriptManagerBase = @import("ScriptManagerBase.zig");

const Node = @import("webapi/Node.zig");
const Element = @import("webapi/Element.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;

const ScriptManager = @This();

// Re-exports so Frame / Context callers don't need to import Base directly.
pub const Script = ScriptManagerBase.Script;

base: ScriptManagerBase,
frame: *Frame,

// have we notified the frame that all scripts are loaded (used to fire the
// "load" event).
frame_notified_of_completion: bool,

evaluate_scheduled: bool = false,

// Scripts loaded based on a <link rel=preload as=script href=...> found during
// parsing, keyed by resolved URL.
preloaded_scripts: std.StringHashMapUnmanaged(PreloadedScript),

pub fn init(allocator: Allocator, http_client: *HttpClient, frame: *Frame) ScriptManager {
    var base = ScriptManagerBase.init(allocator, http_client, .{ .frame = frame });
    base.tail_hook = tailHook;
    return .{
        .base = base,
        .frame = frame,
        .preloaded_scripts = .empty,
        .frame_notified_of_completion = false,
    };
}

pub fn deinit(self: *ScriptManager) void {
    self.freePreloads();
    self.base.deinit();
    self.preloaded_scripts.deinit(self.base.allocator);
}

pub fn reset(self: *ScriptManager) void {
    self.freePreloads();
    self.preloaded_scripts.clearRetainingCapacity();
    self.base.reset();
    self.frame_notified_of_completion = false;
    self.evaluate_scheduled = false;
}

// Frees every preloaded Script
fn freePreloads(self: *ScriptManager) void {
    var it = self.preloaded_scripts.valueIterator();
    while (it.next()) |preload_script| {
        preload_script.deinit();
    }
}

// Frame wrapper uses this to fire documentIsLoaded and scriptsCompletedLoading
// once Base has finished processing its ready / defer queues.
fn tailHook(base: *ScriptManagerBase) void {
    const self: *ScriptManager = @fieldParentPtr("base", base);
    const frame = self.frame;

    // When all scripts (normal and deferred) are done loading, the document
    // state changes (this ultimately triggers the DOMContentLoaded event).
    // Page makes this safe to call multiple times.
    frame.documentIsLoaded();

    if (base.async_scripts.first == null and base.ordered_scripts.first == null and base.graph_scripts.first == null and self.frame_notified_of_completion == false) {
        self.frame_notified_of_completion = true;
        frame.scriptsCompletedLoading();
    }
}

const CorsSettings = struct {
    request_mode: HttpClient.Request.RequestMode,
    credentials_mode: HttpClient.Request.CredentialsMode,
};

// Follows the "create a potential-CORS request"
// (https://html.spec.whatwg.org/multipage/urls-and-fetching.html#create-a-potential-cors-request)
// in order to properly set the request_mode and credentials_mode.
fn corsSettings(element: ?*Element, is_module: bool) CorsSettings {
    const mode: enum { no_cors, anonymous, use_credentials } = blk: {
        const co = if (element) |e| e.getAttributeInterned("crossorigin") else null;

        const value = co orelse {
            // Missing-value default: No CORS for classic scripts, Anonymous for modules.
            break :blk if (is_module) .anonymous else .no_cors;
        };

        if (std.ascii.eqlIgnoreCase(value, "use-credentials")) {
            break :blk .use_credentials;
        }

        // Empty-value and invalid-value defaults are both Anonymous.
        break :blk .anonymous;
    };

    return switch (mode) {
        .no_cors => .{ .request_mode = .no_cors, .credentials_mode = .include },
        .anonymous => .{ .request_mode = .cors, .credentials_mode = .same_origin },
        .use_credentials => .{ .request_mode = .cors, .credentials_mode = .include },
    };
}

// Returns true when a fetch was started: the link's load/error event fires
// when the fetch settles. false (duplicate hint) = no event will fire.
// element is null when the hint came from the prescan rather than a <link>.
pub fn preloadScript(self: *ScriptManager, element: ?*Element.Html, url: []const u8) !bool {
    if (self.preloaded_scripts.contains(url)) {
        return false;
    }

    const frame = self.frame;
    const arena = try frame.getArena(.small, "SM.preloadScript");
    errdefer arena.release();

    const owned_url = try arena.dupeSentinel(u8, url, 0);

    const settings = corsSettings(if (element) |e| e.asElement() else null, false);

    const script = try arena.create(Script);
    script.* = .{
        .arena = arena,
        .url = owned_url,
        .node = .{},
        .manager = &self.base,
        .complete = false,
        .source = .{ .remote = .empty },
        .extra = .preload,
        .hint_element = element,
        .mute_request_mode = settings.request_mode,
    };

    try self.preloaded_scripts.putNoClobber(self.base.allocator, owned_url, .{ .state = .{ .loading = script } });
    errdefer _ = self.preloaded_scripts.remove(owned_url);

    if (comptime lp.IS_DEBUG) {
        log.debug(.http, "script queue", .{ .url = owned_url, .ctx = "preload" });
    }

    try frame.makeRequest(.{
        .ctx = script,
        .url = owned_url,
        .method = .GET,
        .origin = frame.origin,
        .resource_type = .script,
        .request_mode = settings.request_mode,
        .credentials_mode = settings.credentials_mode,
        .start_callback = if (log.enabled(.http, .debug)) Script.startCallback else null,
        .header_callback = Script.headerCallback,
        .done_callback = PreloadedScript.doneCallback,
        .error_callback = PreloadedScript.errorCallback,
        .shutdown_callback = PreloadedScript.shutdownCallback,
    });
    return true;
}

fn waitForPreload(self: *ScriptManager, url: [:0]const u8) ?*Script {
    if (self.preloaded_scripts.getPtr(url) == null) {
        return null;
    }

    const was_evaluating = self.base.is_evaluating;
    self.base.is_evaluating = true;
    defer self.base.endEvaluationWindow(was_evaluating);

    var client = self.base.client;
    while (true) {
        const entry = self.preloaded_scripts.getPtr(url) orelse return null;
        switch (entry.state) {
            .loading => {
                _ = client.tickSync(200) catch return null;
                continue;
            },
            .done, .failed => |script| {
                // Preload scripts are single-use. We return it and it becomes
                // the caller's responsibility to free.
                _ = self.preloaded_scripts.remove(url);
                return script;
            },
        }
    }
}

// https://html.spec.whatwg.org/#prepare-the-script-element, the "type string"
fn scriptKind(element: *const Element) ?Script.Extra.FrameExtra.Kind {
    const script_type = element.getAttributeInterned("type") orelse {
        const language = element.getAttributeSafe(comptime .wrap("language")) orelse return .javascript;
        // the type is "text/" + language
        return if (language.len == 0 or javascript_text_types.has(language)) .javascript else null;
    };
    if (script_type.len == 0 or isJavaScriptType(std.mem.trim(u8, script_type, "\t\n\x0c\r "))) {
        return .javascript;
    }
    // Like Chrome, whitespace around these isn't trimmed.
    if (std.ascii.eqlIgnoreCase(script_type, "module")) {
        return .module;
    }
    if (std.ascii.eqlIgnoreCase(script_type, "importmap")) {
        return .importmap;
    }
    // A data block: application/json, application/ld+json, text/template, ...
    return null;
}

// https://mimesniff.spec.whatwg.org/#javascript-mime-type-essence-match
fn isJavaScriptType(mime: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, mime, '/') orelse return false;
    const subtype = mime[slash + 1 ..];
    if (std.ascii.eqlIgnoreCase(mime[0..slash], "text")) {
        return javascript_text_types.has(subtype);
    }
    return std.ascii.eqlIgnoreCase(mime[0..slash], "application") and javascript_application_types.has(subtype);
}

const eqlIgnoreCase = std.static_string_map.eqlAsciiIgnoreCase;

const javascript_text_types = std.StaticStringMapWithEql(void, eqlIgnoreCase).initComptime(.{
    .{"ecmascript"},
    .{"javascript"},
    .{"javascript1.0"},
    .{"javascript1.1"},
    .{"javascript1.2"},
    .{"javascript1.3"},
    .{"javascript1.4"},
    .{"javascript1.5"},
    .{"jscript"},
    .{"livescript"},
    .{"x-ecmascript"},
    .{"x-javascript"},
});

const javascript_application_types = std.StaticStringMapWithEql(void, eqlIgnoreCase).initComptime(.{
    .{"ecmascript"},
    .{"javascript"},
    .{"x-ecmascript"},
    .{"x-javascript"},
});

pub fn addFromElement(self: *ScriptManager, comptime from_parser: bool, script_element: *Element.Html.Script, comptime ctx: []const u8) !void {
    if (script_element._executed) {
        // If a script tag gets dynamically created and added to the dom:
        //    document.getElementsByTagName('head')[0].appendChild(script)
        // that script tag will immediately get executed by our scriptAddedCallback.
        // However, if the location where the script tag is inserted happens to be
        // below where processHTMLDoc currently is, then we'll re-run that same script
        // again in processHTMLDoc. This flag is used to let us know if a specific
        // <script> has already been processed.
        return;
    }

    const element = script_element.asElement();
    if (element.getAttributeSafe(comptime .wrap("nomodule")) != null) {
        // these scripts should only be loaded if we don't support modules
        // but since we do support modules, we can just skip them.
        return;
    }

    const kind = scriptKind(element) orelse return;

    const frame = self.frame;
    const base_url = frame.base();

    const src = element.getAttributeInterned("src") orelse {
        return self.addInlineScript(script_element, from_parser, kind);
    };

    // https://html.spec.whatwg.org/#prepare-the-script-element: an empty src
    // fires error without a fetch. Like Chrome, whitespace counts as empty.
    if (std.mem.trim(u8, src, "\t\n\x0c\r ").len == 0) {
        script_element._executed = true;
        return frame.queueElementEvent(script_element.asHtml(), .@"error");
    }

    // The script is remote (even data: and blob: are synthesized via HttpClient)

    // Set once arena ownership is resolved — transferred to `script`, or
    // released early on the adoption path — so the errdefer can't double-free.
    var handover = false;

    const arena = try frame.getArena(.small, "SM.addFromElement");
    errdefer if (handover == false) {
        arena.release();
    };

    const remote_url = try URL.resolve(arena.allocator(), base_url, src, .{ .encoding = frame.charset });
    script_element._executed = true;

    const mode: Script.Extra.FrameExtra.Mode = blk: {
        if (element.getAttributeInterned("async") != null) {
            break :blk .async;
        }

        if (comptime from_parser) {
            // dynamic script ignores defre
            if (kind == .module or element.getAttributeInterned("defer") != null) {
                break :blk .@"defer";
            }
            break :blk .normal;
        }

        // Dynamically-inserted: defer has no effect. Async by default, in
        // insertion order once force-async is cleared.
        break :blk if (script_element._force_async) .async else .ordered;
    };

    if (comptime lp.IS_DEBUG) {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        log.debug(.http, "script queue", .{
            .ctx = ctx,
            .url = remote_url,
            .element = element,
            .stack = ls.local.stackTrace() catch "???",
        });
    }

    const frame_extra: Script.Extra = .{ .frame = .{
        .kind = kind,
        .mode = mode,
        .script_element = script_element,
        .frame = frame,
    } };

    const settings = corsSettings(element, kind == .module);

    if (mode != .normal) {
        var preloaded = self.takePreload(remote_url);
        if (preloaded == null and kind == .module) {
            preloaded = try self.base.takeModuleHint(remote_url);
        }
        if (preloaded) |pre| {
            if (comptime lp.IS_DEBUG) {
                log.debug(.http, "script adopt", .{ .url = remote_url, .ctx = ctx, .state = if (pre.complete) "done" else "loading" });
            }
            pre.extra = frame_extra;

            // The preload/prescan hint doesn't necessarily know this element's
            // final `crossorigin` attribute, so recompute `muted` against the
            // actual consuming <script> now.
            pre.mute_request_mode = settings.request_mode;
            if (pre.complete) {
                pre.muted = settings.request_mode == .no_cors and pre.cors_cross_origin;
            }

            // The adopted Script has its own arena; ours held only the URL
            // resolution, which nothing below needs.
            handover = true;
            arena.release();

            if (pre.complete and mode == .async) {
                // The fetch already finished, so no doneCallback will move it
                // to ready_scripts; queue it there directly.
                self.base.ready_scripts.append(&pre.node);
            } else {
                self.base.scriptList(pre).append(&pre.node);
            }
            if (pre.complete) {
                // ...and no doneCallback will trigger evaluation.
                if (mode == .@"defer") {
                    self.base.evaluate();
                } else {
                    self.evaluateSoon();
                }
            }
            return;
        }
    }

    const script = try arena.create(Script);
    script.* = .{
        .node = .{},
        .arena = arena,
        .manager = &self.base,
        .source = .{ .remote = .empty },
        .complete = false,
        .url = remote_url,
        .extra = frame_extra,
        .mute_request_mode = settings.request_mode,
    };

    if (mode == .normal) {
        // Blocking: fetch synchronously and evaluate before the parser resumes.

        // A consumed preload (waitForPreload below) is owned by us: its script
        // cache is borrowed by `script`, so it must outlive eval.
        var consumed_preload: ?*Script = null;
        defer if (consumed_preload) |p| {
            p.deinit();
        };

        {
            const was_evaluating = self.base.is_evaluating;
            self.base.is_evaluating = true;
            defer self.base.endEvaluationWindow(was_evaluating);

            if (self.waitForPreload(remote_url)) |pre| {
                // There was a preloaded script: take its source (both get
                // deinit'd) and borrow its status and script cache.
                consumed_preload = pre;
                script.source = pre.source;
                pre.source = .{ .remote = .empty };
                script.encoding = pre.encoding;
                script.script_cache = pre.script_cache;
                script.status = pre.status;
                // Recompute against this element's crossorigin attribute
                // rather than trusting pre.muted, since the preload/prescan
                // hint may have assumed different CORS settings.
                script.muted = settings.request_mode == .no_cors and pre.cors_cross_origin;
                script.complete = true;
            } else {
                const transfer = try self.base.client.newRequest(.{
                    .url = remote_url,
                    .method = .GET,
                    .origin = frame.origin,
                    .resource_type = .script,
                    .request_mode = settings.request_mode,
                    .credentials_mode = settings.credentials_mode,
                    .shutdown_callback = HttpClient.noopShutdown, // syncRequest installs its own
                }, &frame._http_owner);
                {
                    errdefer transfer.deinit();
                    try frame.headersForRequest(transfer, .{});
                }

                const response = try transfer.submitSync(.{});

                // Take the body and its arena rather than releasing them:
                // `source` has to outlive this call, up to script.deinit().
                script.source_arena = response.arena;
                script.source = .{ .remote = response.body };
                script.setContentType(response.content_type);
                script.script_cache = response.script_cache;
                script.status = response.status;
                script.cors_cross_origin = response.cross_origin;
                script.muted = settings.request_mode == .no_cors and script.cors_cross_origin;
                script.complete = true;
            }
            handover = true;
        }

        if (script.status < 200 or script.status > 299) {
            log.info(.http, "script load error", .{ .status = script.status });
            script.executeCallback(comptime .wrap("error"));
            script.deinit();
            return;
        }

        return self.evalNow(script);
    }

    // async/defer/ordered: queue the script and fetch in the background;
    // doneCallback routes it through the ready_scripts / defer_scripts /
    // ordered_scripts draining.
    self.base.scriptList(script).append(&script.node);

    const was_evaluating = self.base.is_evaluating;
    self.base.is_evaluating = true;
    defer self.base.endEvaluationWindow(was_evaluating);

    const transfer = blk: {
        errdefer self.base.scriptList(script).remove(&script.node);

        const transfer = try frame.newRequest(.{
            .ctx = script,
            .url = remote_url,
            .method = .GET,
            .origin = frame.origin,
            .resource_type = .script,
            .request_mode = settings.request_mode,
            .credentials_mode = settings.credentials_mode,
            .start_callback = if (log.enabled(.http, .debug)) Script.startCallback else null,
            .header_callback = Script.headerCallback,
            .done_callback = Script.doneCallback,
            .error_callback = Script.errorCallback,
            // Nothing holds the transfer; teardown cleanup runs through
            // the manager's script lists.
            .shutdown_callback = HttpClient.noopShutdown,
        });
        errdefer transfer.deinit();
        try frame.headersForRequest(transfer, .{});
        break :blk transfer;
    };

    // Point of no return: submit() consumes the transfer, and on a synchronous
    // failure fires Script.errorCallback, which removes the node and deinits
    // the script (freeing our arena). Its error is already delivered there
    // (same as Fetch), so there's nothing left for us to unwind.
    handover = true;
    transfer.submit() catch {};
}

// A <script> with no src. Runs synchronously right now, except an inline
// module during parsing, which waits its turn in defer_scripts.
fn addInlineScript(self: *ScriptManager, script_element: *Element.Html.Script, from_parser: bool, kind: Script.Extra.FrameExtra.Kind) !void {
    const node = script_element.asElement().asNode();
    const first = node.firstChild() orelse {
        // nothing to execute, but script_element._executed is still false, so
        // if new content is added, it can still be executed later.
        return;
    };

    const frame = self.frame;

    const borrowed: ?[]const u8 = blk: {
        // In most cases, we should be able to reference the text node's data
        // directly, avoiding the dupe.
        if (first.nextSibling() != null) {
            // normally text nodes should be normalized/joined, but I'm not
            // sure that's always the case.
            break :blk null;
        }
        const text = first.is(Node.CData.Text) orelse break :blk null;
        const data = &text.asCData()._data;
        break :blk if (data.isInline()) null else data.str();
    };

    const source_len = if (borrowed) |b| b.len else node.childTextContentLen();
    if (source_len == 0) {
        // children, but none of them text: same as no content
        return;
    }

    const arena = try frame.getArena(@sizeOf(Script) + if (borrowed == null) source_len else 0, "SM.addInlineScript");
    errdefer arena.release();

    const source = borrowed orelse blk: {
        const buf = try arena.alloc(u8, source_len);
        var writer: std.Io.Writer = .fixed(buf);
        try node.getChildTextContent(&writer);
        break :blk buf;
    };

    script_element._executed = true;

    const mode: Script.Extra.FrameExtra.Mode = blk: {
        if (kind != .module) {
            // classic inline scripts are always normal (ignore defer and async)
            break :blk .normal;
        }
        // moduels are scheduled like remote scripts
        if (script_element._force_async or script_element.asElement().getAttributeInterned("async") != null) {
            break :blk .async;
        }
        break :blk if (from_parser) .@"defer" else .ordered;
    };
    const script = try arena.create(Script);
    script.* = .{
        .node = .{},
        .arena = arena,
        .manager = &self.base,
        .source = .{ .@"inline" = source },
        .complete = true,
        .status = 200,
        .url = frame.base(),
        .extra = .{ .frame = .{
            .kind = kind,
            .mode = mode,
            .script_element = script_element,
            .frame = frame,
        } },
        .microtask_pre_execute = !from_parser, //parser already ran it
        // The sourceURL opt-out is conservative: strings and ordinary comments
        // containing the marker also keep script-relative positions.
        .text_position = if (from_parser and std.mem.indexOf(u8, source, "sourceURL=") == null) script_element._text_position else .{},
    };

    switch (mode) {
        .normal => self.evalNow(script),
        .async => {
            // Already complete, so no doneCallback will move it there.
            self.base.ready_scripts.append(&script.node);
            self.evaluateSoon();
        },
        .ordered => {
            self.base.ordered_scripts.append(&script.node);
            self.evaluateSoon();
        },
        .@"defer" => {
            if (self.base.static_scripts_done) {
                // parsing is complete, we don't process the deferred batch
                // anymore, so run it now.
                self.evalNow(script);
            } else {
                self.base.defer_scripts.append(&script.node);
            }
        },
    }
}

// An async or in-order script that is already fetched when its element is
// prepared still runs from a task, like one fetched later, so the markup and
// script after its element go first.
// https://html.spec.whatwg.org/multipage/scripting.html#prepare-the-script-element
fn evaluateSoon(self: *ScriptManager) void {
    if (self.evaluate_scheduled) {
        return;
    }
    self.frame.main_js.scheduler.add(self, struct {
        fn run(ctx: *anyopaque) !?u32 {
            const sm: *ScriptManager = @ptrCast(@alignCast(ctx));
            sm.evaluate_scheduled = false;
            sm.base.evaluate();
            return null;
        }
    }.run, 0, .{ .name = "ScriptManager.evaluate" }) catch {
        return self.base.evaluate();
    };
    self.evaluate_scheduled = true;
}

fn evalNow(self: *ScriptManager, script: *Script) void {
    // could have already been evaluating if this is dynamically added
    const was_evaluating = self.base.is_evaluating;
    self.base.is_evaluating = true;
    defer {
        script.deinit();
        self.base.endEvaluationWindow(was_evaluating);
    }

    script.eval();
}

pub fn staticScriptsDone(self: *ScriptManager) void {
    self.base.staticScriptsDone();
}

// Removes and returns the preload entry for `url` in whatever state it's in.
fn takePreload(self: *ScriptManager, url: [:0]const u8) ?*Script {
    const kv = self.preloaded_scripts.fetchRemove(url) orelse return null;
    return switch (kv.value.state) {
        inline else => |script| script,
    };
}

const PreloadedScript = struct {
    state: State,

    const State = union(enum) {
        loading: *Script,
        done: *Script,
        failed: *Script,
    };

    pub fn deinit(self: PreloadedScript) void {
        switch (self.state) {
            inline else => |script| script.deinit(),
        }
    }

    fn doneCallback(transfer: *HttpClient.Transfer) !void {
        const script: *Script = @ptrCast(@alignCast(transfer.req.ctx));
        if (script.extra != .preload) {
            // Adopted by a real <script> element (addFromElement) while the
            // fetch was in flight; complete it as a normal frame script.
            return Script.doneCallback(transfer);
        }
        script.source.remote = transfer.takeBody();
        script.complete = true;
        if (comptime lp.IS_DEBUG) {
            log.debug(.http, "script fetch complete", .{ .req = script.url });
        }

        const self: *ScriptManager = @fieldParentPtr("base", script.manager);
        self.preloaded_scripts.getPtr(script.url).?.state = .{ .done = script };
        script.queueHintEvent(.load);
    }

    fn errorCallback(ctx: *anyopaque, err: anyerror) void {
        const script: *Script = @ptrCast(@alignCast(ctx));
        if (script.extra != .preload) {
            // Adopted mid-flight; fail it as a normal frame script (list
            // unlink, error event on the element and the hint link).
            return Script.errorCallback(ctx, err);
        }
        if (script.status == 404) {
            log.info(.http, "script 404", .{ .req = script.url, .extra = "preload" });
        } else {
            log.debug(.http, "script fetch error", .{ .err = err, .req = script.url, .extra = "preload", .status = script.status });
        }

        script.status = 0; // status == 0 is correctly treated as an error throughout
        script.complete = true;

        const self: *ScriptManager = @fieldParentPtr("base", script.manager);
        self.preloaded_scripts.getPtr(script.url).?.state = .{ .failed = script };
        script.queueHintEvent(.@"error");
    }

    // Owner-driven teardown killed this preload fetch via Transfer.kill, which
    // fires shutdown_callback — not error_callback. Drop the entry (so a
    // synchronous waitForPreload's getPtr returns null and it falls back to a
    // normal fetch) and free the Script. No JS / hint events here, unlike
    // errorCallback, since the owner is being torn down.
    fn shutdownCallback(ctx: *anyopaque) void {
        const script: *Script = @ptrCast(@alignCast(ctx));
        if (script.extra != .preload) {
            // Adopted: the Script lives in the manager's script lists and is
            // reaped by reset(), same as any async script (noopShutdown).
            return;
        }
        const self: *ScriptManager = @fieldParentPtr("base", script.manager);
        _ = self.preloaded_scripts.remove(script.url);
        script.deinit();
    }
};

const testing = @import("../testing.zig");
const Cache = @import("../network/cache/Cache.zig");
const SqliteCache = @import("../network/cache/SqliteCache.zig");
const Inbox = @import("../Inbox.zig");

test "ScriptManager: PreloadedScript.shutdownCallback drops a .loading preload" {
    const page = try testing.pageTest("mcp_nav.html", .{});
    defer page.close();

    const frame = page.frame().?;
    const sm = &frame._script_manager;
    const url: [:0]const u8 = "http://127.0.0.1:9582/killed-preload.js";

    // Build a `.loading` preload entry directly (mirroring preloadScript) so the
    // test doesn't depend on the network. shutdownCallback frees the Script.
    const arena = try frame.getArena(.large, "test.shutdown");
    const script = try arena.create(Script);
    script.* = .{
        .arena = arena,
        .url = url,
        .node = .{},
        .manager = &sm.base,
        .complete = false,
        .source = .{ .remote = .empty },
        .extra = .preload,
        .hint_element = null,
    };
    try sm.preloaded_scripts.put(sm.base.allocator, url, .{ .state = .{ .loading = script } });

    // Transfer.kill fires this on owner teardown. The entry must be dropped so a
    // synchronous waitForPreload's getPtr returns null and it falls back.
    PreloadedScript.shutdownCallback(script);

    try testing.expect(sm.preloaded_scripts.getPtr(url) == null);
}

test "ScriptManager: waitForPreload stops when teardown is pending" {
    const page = try testing.pageTest("mcp_nav.html", .{});
    defer page.close();

    const frame = page.frame().?;
    const sm = &frame._script_manager;
    const client = sm.base.client;
    const url: [:0]const u8 = "http://127.0.0.1:9582/pending-preload.js";

    const arena = try frame.getArena(.large, "test.pending_teardown");
    const script = try arena.create(Script);
    script.* = .{
        .arena = arena,
        .url = url,
        .node = .{},
        .manager = &sm.base,
        .complete = false,
        .source = .{ .remote = .empty },
        .extra = .preload,
        .hint_element = null,
    };
    try sm.preloaded_scripts.put(sm.base.allocator, url, .{ .state = .{ .loading = script } });
    defer sm.takePreload(url).?.deinit();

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
        .input = .{ .method = "Target.closeTarget" },
        .link = &link,
    } });

    try testing.expect(sm.waitForPreload(url) == null);
}

// Production crash (release overflow on unrelated pooled objects): a
// synchronous submit() failure fires Script.errorCallback, which deinits the
// script and releases its arena, and then returns the error, so addFromElement's
// errdefer released the same arena again — a pooled-arena double release.
test "ScriptManager: async script whose submit fails synchronously releases its arena once" {
    const page = try testing.pageTest("mcp_nav.html", .{});
    defer page.close();

    const frame = page.frame().?;
    const client = frame._script_manager.base.client;
    client.test_fail_submit = error.TestSubmitFailure;
    defer client.test_fail_submit = null;

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    // A dynamically inserted external script is async, the mode whose
    // errorCallback tears the script down itself. On the unfixed code the
    // second release trips ArenaPool.release's double-release assert from
    // inside this eval — that assert is the test's real check.
    try ls.local.eval(
        \\const s = document.createElement('script');
        \\s.src = 'http://127.0.0.1:9582/fails-at-submit.js';
        \\document.head.appendChild(s);
    , null);
}

test "ScriptManager: preload whose submit fails synchronously releases its arena once" {
    const page = try testing.pageTest("mcp_nav.html", .{});
    defer page.close();

    const frame = page.frame().?;
    const sm = &frame._script_manager;
    const client = sm.base.client;
    client.test_fail_submit = error.TestSubmitFailure;
    defer client.test_fail_submit = null;

    const url = "http://127.0.0.1:9582/fails-at-submit.js";
    // A fetch was started (and failed), so the hint's error event fires.
    try testing.expectEqual(true, try sm.preloadScript(null, url));
    // The failed entry stays for a <script> to consume; reset() frees it.
    try testing.expect(sm.preloaded_scripts.getPtr(url).?.state == .failed);
}

// A failed preload used to be dropped, so the <script> consuming it fetched
// again: a blocked script logged "blocked url" and counted in
// adblock_verdicts twice. Unblocking before the <script>s and import() run
// makes a refetch observable: it would succeed and run the script.
test "ScriptManager: a failed preload is consumed, not refetched" {
    const client = &testing.test_session.browser.http_client;
    try client.setBlockedUrls(&.{ "*/preload_failed.js", "*/preload_failed_module.js" });
    defer client.setBlockedUrls(&.{}) catch unreachable;

    const page = try testing.pageTest("fixtures/preload_failed.html", .{});
    defer page.close();
    try client.setBlockedUrls(&.{});

    {
        const frame = page.frame().?;
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        try ls.local.eval(
            \\const classic = document.createElement('script');
            \\classic.src = 'preload_failed.js';
            \\classic.onerror = () => window.classic_error = true;
            \\document.head.appendChild(classic);
            \\const module = document.createElement('script');
            \\module.type = 'module';
            \\module.src = 'preload_failed_module.js';
            \\module.onerror = () => window.module_error = true;
            \\document.head.appendChild(module);
            \\const dynamic = document.createElement('script');
            \\dynamic.textContent = "import('./preload_failed_module.js').catch(() => window.import_error = true);";
            \\document.head.appendChild(dynamic);
        , null);
    }

    var runner = testing.test_session.runner(.{});
    try runner.waitForScript(page.frame_id,
        \\window.classic_hint_error && window.module_hint_error &&
        \\window.classic_error && window.module_error && window.import_error &&
        \\!window.failed_classic_ran && !window.failed_module_ran
    , 2000);
}

// https://html.spec.whatwg.org/multipage/webappapis.html#muted-errors
// A classic script fetched cross-origin without a `crossorigin` attribute
// is fetched in no-cors mode: its response is opaque, so an uncaught
// exception must be reported to window.onerror as "Script error." with no
// location, stack, or error object.
test "ScriptManager: a cross-origin classic script's exceptions are muted" {
    testing.silenceLog(&.{.page_error});

    const page = try testing.pageTest("mcp_nav.html", .{});
    defer page.close();

    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    try ls.local.eval(
        \\window.caught = null;
        \\window.addEventListener('error', (e) => {
        \\  window.caught = { message: e.message, filename: e.filename, lineno: e.lineno, colno: e.colno, error: e.error };
        \\});
        \\const s = document.createElement('script');
        \\s.src = 'http://localhost:9582/src/browser/tests/throws.js';
        \\document.head.appendChild(s);
    , null);

    var runner = testing.test_session.runner(.{});
    try runner.waitForScript(page.frame_id, "window.caught !== null", 2000);

    const caught = try ls.local.exec("JSON.stringify({ ...window.caught, error: window.caught.error == null })", null);
    try testing.expectEqual(
        "{\"message\":\"Script error.\",\"filename\":\"\",\"lineno\":0,\"colno\":0,\"error\":true}",
        try caught.toStringSlice(),
    );
}

test "ScriptManager: a same-origin classic script's exceptions are not muted" {
    testing.silenceLog(&.{.page_error});

    const page = try testing.pageTest("mcp_nav.html", .{});
    defer page.close();

    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    try ls.local.eval(
        \\window.caught = null;
        \\window.addEventListener('error', (e) => {
        \\  window.caught = { message: e.message, filename: e.filename, error: e.error };
        \\});
        \\const s = document.createElement('script');
        \\s.src = 'http://127.0.0.1:9582/src/browser/tests/throws.js';
        \\document.head.appendChild(s);
    , null);

    var runner = testing.test_session.runner(.{});
    try runner.waitForScript(page.frame_id, "window.caught !== null", 2000);

    const caught = try ls.local.exec("JSON.stringify({ ...window.caught, error: window.caught.error == null })", null);
    try testing.expectEqual(
        "{\"message\":\"Error: boom\",\"filename\":\"http://127.0.0.1:9582/src/browser/tests/throws.js\",\"error\":false}",
        try caught.toStringSlice(),
    );
}

// https://html.spec.whatwg.org/multipage/webappapis.html#muted-errors
// The raw-HTML prescan preloads a <script src=...> before the parser has
// seen its attributes, so a cross-origin script's preload fetch always runs
// in no-cors mode (muted=true). When the actual <script crossorigin=...>
// element is parsed and adopts that preload, `muted` must be recomputed
// against this element's real CORS settings, not copied from the preload's
// no-cors guess.
test "ScriptManager: adopting a preload recomputes muted for the consuming element's CORS mode" {
    testing.silenceLog(&.{.page_error});

    const page = try testing.pageTest("fixtures/preload_cors_mismatch.html", .{});
    defer page.close();

    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var runner = testing.test_session.runner(.{});
    try runner.waitForScript(page.frame_id, "window.caught !== null", 2000);

    const caught = try ls.local.exec("JSON.stringify({ ...window.caught, error: window.caught.error == null })", null);
    try testing.expectEqual(
        "{\"message\":\"Error: boom\",\"filename\":\"http://localhost:9582/src/browser/tests/throws.js\",\"error\":false}",
        try caught.toStringSlice(),
    );
}

// V8 keeps the muted flag baked into a code cache rather than the one the
// consuming compile asks for, so the cached bytes carry the `muted` they were
// compiled with and a load whose `muted` differs must compile past them.
// Loading the same cached cross-origin script without, with, then without
// `crossorigin` must mute, unmute, then mute again.
test "ScriptManager: a cached cross-origin script's code cache doesn't carry muted across CORS modes" {
    testing.silenceLog(&.{.page_error});

    const client = &testing.test_session.browser.http_client;
    var cache: Cache = .{ .kind = .{ .sqlite = try SqliteCache.init(testing.allocator, .memory, 0, false) } };
    defer cache.deinit();
    const previous = client.cache;
    client.cache = &cache;
    defer client.cache = previous;

    const page = try testing.pageTest("mcp_nav.html", .{});
    defer page.close();

    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    try ls.local.eval(
        \\window.caught = null;
        \\window.addEventListener('error', (e) => {
        \\  window.caught = { message: e.message, error: e.error == null };
        \\});
        \\window.load = (crossorigin) => {
        \\  window.caught = null;
        \\  const s = document.createElement('script');
        \\  if (crossorigin) s.crossOrigin = 'anonymous';
        \\  s.src = 'http://localhost:9582/src/browser/tests/throws_cacheable.js';
        \\  document.head.appendChild(s);
        \\};
    , null);

    const muted = "{\"message\":\"Script error.\",\"error\":true}";
    const unmuted = "{\"message\":\"Error: boom\",\"error\":false}";
    const steps = [_]struct { load: [:0]const u8, expected: []const u8 }{
        // Fetched and compiled muted; stores muted bytes.
        .{ .load = "load(false)", .expected = muted },
        // A cache hit with muted bytes: must not consume them.
        .{ .load = "load(true)", .expected = unmuted },
        // Now unmuted bytes are cached: must not consume them either.
        .{ .load = "load(false)", .expected = muted },
    };

    var runner = testing.test_session.runner(.{});
    for (steps) |step| {
        try ls.local.eval(step.load, null);
        try runner.waitForScript(page.frame_id, "window.caught !== null", 2000);
        const caught = try ls.local.exec("JSON.stringify(window.caught)", null);
        try testing.expectEqual(step.expected, try caught.toStringSlice());
    }

    // The last load replaced the bytes again: stored muted.
    const hit = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "http://localhost:9582/src/browser/tests/throws_cacheable.js",
        .timestamp = @intCast(std.Io.Timestamp.now(testing.io, .boot).toSeconds()),
        .request_headers = &.{},
    });
    try testing.expect(hit.hit.script_cache != null);
    try testing.expectEqual(true, hit.hit.script_cache_muted);
}

// Muting follows the script that threw, not the thrown value: a value with
// no stack of its own (here an Error-like object, thrown from a timer) is
// still muted.
test "ScriptManager: a cross-origin classic script's Error-like exceptions are muted" {
    testing.silenceLog(&.{.page_error});

    const page = try testing.pageTest("mcp_nav.html", .{});
    defer page.close();

    const frame = page.frame().?;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    try ls.local.eval(
        \\window.caught = null;
        \\window.addEventListener('error', (e) => {
        \\  window.caught = { message: e.message, filename: e.filename, lineno: e.lineno, colno: e.colno, error: e.error };
        \\});
        \\const s = document.createElement('script');
        \\s.src = 'http://localhost:9582/src/browser/tests/throws_error_like.js';
        \\document.head.appendChild(s);
    , null);

    var runner = testing.test_session.runner(.{});
    try runner.waitForScript(page.frame_id, "window.caught !== null", 2000);

    const caught = try ls.local.exec("JSON.stringify({ ...window.caught, error: window.caught.error == null })", null);
    try testing.expectEqual(
        "{\"message\":\"Script error.\",\"filename\":\"\",\"lineno\":0,\"colno\":0,\"error\":true}",
        try caught.toStringSlice(),
    );
}
