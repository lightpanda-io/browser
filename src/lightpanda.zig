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

comptime {
    // Strong __clear_cache overriding compiler_rt's broken aarch64 one
    _ = @import("clear_cache.zig");
}

pub const log = @import("log.zig");
pub const mcp = @import("mcp.zig");
pub const App = @import("App.zig");
pub const Cloud = @import("Cloud.zig");
pub const Arena = @import("Arena.zig");
pub const Regex = @import("Regex.zig");
pub const Config = @import("Config.zig");
pub const completion = @import("completion.zig");
pub const cookies = @import("cookies.zig");
pub const datetime = @import("datetime.zig");
pub const core_dump = @import("core_dump.zig");
pub const malloc_tuning = @import("malloc_tuning.zig");
pub const ArenaFactory = @import("ArenaFactory.zig");
pub const build_config = @import("build_config");
pub const String = @import("string.zig").String;
pub const ToolSession = @import("ToolSession.zig");
pub const Notification = @import("Notification.zig");
pub const Server = @import("server/Server.zig");
pub const Base64Writer = @import("Base64Writer.zig");
pub const LimitedWriter = @import("LimitedWriter.zig");
pub const SemanticTree = @import("SemanticTree.zig");
pub const NodeRegistry = @import("NodeRegistry.zig");
pub const crash_handler = @import("crash_handler.zig");
pub const JsonEscapingWriter = @import("JsonEscapingWriter.zig");

// for `zig build test-server`
pub const test_routes = @import("test_routes.zig");
pub const TestWSServer = @import("TestWSServer.zig");
pub const TestHTTPServer = @import("TestHTTPServer.zig");

pub const Network = @import("network/Network.zig");
pub const HttpClient = @import("network/HttpClient.zig");

pub const pdf = @import("browser/pdf.zig");
pub const URL = @import("browser/URL.zig");
pub const dump = @import("browser/dump.zig");
pub const Page = @import("browser/Page.zig");
pub const PageGroup = @import("browser/PageGroup.zig");
pub const Frame = @import("browser/Frame.zig");
pub const forms = @import("browser/forms.zig");
pub const links = @import("browser/links.zig");
pub const tools = @import("browser/tools.zig");
pub const actions = @import("browser/actions.zig");
pub const Browser = @import("browser/Browser.zig");
pub const Session = @import("browser/Session.zig");
pub const PaymentRequest = @import("browser/webapi/payment/PaymentRequest.zig");
pub const markdown = @import("browser/markdown.zig");
pub const screenshot = @import("browser/screenshot.zig");
pub const RenderTree = @import("browser/RenderTree.zig");
pub const interactive = @import("browser/interactive.zig");
pub const structured_data = @import("browser/structured_data.zig");
pub const GlobalScope = @import("browser/global_scope.zig").GlobalScope;

pub const js = @import("browser/js/js.zig");
const Node = @import("browser/webapi/Node.zig");
const Selector = @import("browser/webapi/selector/Selector.zig");

pub const Agent = @import("agent/Agent.zig");
pub const skill = @import("script/skill.zig");
pub const docs = @import("docs.zig");
pub const Recorder = @import("script/Recorder.zig");
pub const Runtime = @import("script/Runtime.zig");
pub const script_file = @import("script/file.zig");
pub const Schema = @import("script/Schema.zig");
pub const Command = @import("script/command.zig").Command;

pub var metrics = @import("Metrics.zig"){};
pub const IS_TEST = @import("builtin").is_test;
pub const IS_DEBUG = @import("builtin").mode == .debug;

/// Process-wide Io instance for blocking syscalls (fs, net, time, futex).
/// Single-threaded-init only disables Io.async/Io.concurrent task spawning;
/// blocking operations work from any thread.
var io_threaded: std.Io.Threaded = .init_single_threaded;
pub const io: std.Io = io_threaded.io();

/// The single-threaded Io instance carries an empty environ; consumers that
/// need the real process environment (env-var lookups, spawned children) use
/// this instead.
pub fn environ() std.process.Environ {
    return .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
}

/// Environ.Map view of `environ` for spawned children that should inherit the
/// process environment (argv[0] PATH resolution always uses the parent
/// environment regardless).
pub fn environMap(allocator: std.mem.Allocator) !std.process.Environ.Map {
    return environ().createMap(allocator);
}

/// Drop-in for the removed std.Thread.WaitGroup (start/finish/wait subset).
pub const WaitGroup = struct {
    state: std.atomic.Value(u32) = .init(0),

    pub fn start(self: *WaitGroup) void {
        _ = self.state.fetchAdd(1, .monotonic);
    }

    pub fn startMany(self: *WaitGroup, n: u32) void {
        _ = self.state.fetchAdd(n, .monotonic);
    }

    pub fn finish(self: *WaitGroup) void {
        if (self.state.fetchSub(1, .acq_rel) == 1) {
            io.futexWake(u32, &self.state.raw, std.math.maxInt(u32));
        }
    }

    pub fn wait(self: *WaitGroup) void {
        while (true) {
            const n = self.state.load(.acquire);
            if (n == 0) {
                return;
            }
            io.futexWaitUncancelable(u32, &self.state.raw, n);
        }
    }
};

/// Drop-in for the removed std.once: `f` runs exactly once; concurrent
/// callers block until the first call completes.
pub fn once(comptime f: fn () void) Once(f) {
    return .{};
}

fn Once(comptime f: fn () void) type {
    return struct {
        done: bool = false,
        mutex: std.Io.Mutex = .init,

        pub fn call(self: *@This()) void {
            if (@atomicLoad(bool, &self.done, .acquire)) {
                return;
            }
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (!self.done) {
                f();
                @atomicStore(bool, &self.done, true, .release);
            }
        }
    };
}

pub const FetchOpts = struct {
    wait_ms: u32 = 5000,
    wait_until: ?Config.WaitUntil = null,
    wait_script: ?[:0]const u8 = null,
    inject_script: std.ArrayList([]const u8) = .empty,
    wait_selector: ?[:0]const u8 = null,
    dump: dump.Opts,
    dump_mode: ?Config.DumpFormat = null,
    png_mode: screenshot.Mode = .layout,
    /// Dump only the first match instead of the document.
    selector: ?[:0]const u8 = null,
    /// Any page with an HTTP status >= 400 fails the fetch with `error.HttpError`.
    fail_on_http_error: bool = false,
    /// Dump a page's `<link rel="alternate" type="text/markdown">` instead of
    /// converting the page, when that link loads as markdown.
    markdown_alternate: bool = false,
    writer: ?*std.Io.Writer = null,
    json: bool = false,
    cancel_hook: ?Session.CancelHook = null,
};

fn navigateOpts(opts: FetchOpts) Frame.NavigateOpts {
    return .{
        .reason = .address_bar,
        .kind = .{ .push = null },
        .header = if (acceptsMarkdown(opts)) markdown_accept else null,
    };
}

/// A markdown dump asks the server for markdown first, HTML second. A server
/// that honors it sends a text/markdown document, which is dumped as-is. Not
/// when an option needs the page's DOM, which a markdown response has none of.
fn acceptsMarkdown(opts: FetchOpts) bool {
    return opts.dump_mode == .markdown and opts.selector == null and
        opts.wait_selector == null and opts.wait_script == null and
        opts.inject_script.items.len == 0;
}

const markdown_accept = "Accept: text/markdown,text/html;q=0.9,application/xhtml+xml;q=0.9,application/xml;q=0.8,*/*;q=0.7";

/// `.load`, not `.done`: pages with constant background activity never go
/// quiescent, so `.done` just rides the `wait_ms` cap. A lone
/// `wait_selector`/`wait_script` is itself the wait, so no level applies
/// unless given explicitly.
fn resolveWaitUntil(opts: FetchOpts) ?Config.WaitUntil {
    if (opts.wait_until) |wu| return wu;
    if (opts.wait_selector == null and opts.wait_script == null) return .load;
    return null;
}

fn remainingMs(timer: std.Io.Timestamp, budget_ms: u32) u32 {
    return budget_ms -| @as(u32, @intCast(timer.untilNow(io, .boot).toMilliseconds()));
}

/// Loads each url in `urls` in a fresh session and waits per `opts`.
///
/// A page's navigation, wait or dump failure is recorded for that page and
/// does not stop the others: every page is still written (JSON carries the
/// failure under `error`), then the first failure is returned. Wait failures
/// are `error.Timeout` when the deadline expires while a `wait_selector` or
/// `wait_script` is still unmet (the `wait_until` phase never raises it: when
/// the budget runs out the page is dumped as-is), or `error.Cancelled` if the
/// embedder's opt-in `Session.cancel_hook` returned true.
pub fn fetch(app: *App, browser: *Browser, urls: []const [:0]const u8, opts: FetchOpts) !void {
    const notification = try Notification.init(app.allocator);
    defer notification.deinit();

    var session = try browser.newSession(notification);
    // Session.deinit unregisters from notification; close before notification.deinit runs.
    defer browser.closeSession();

    if (app.config.cookieFile()) |cookie_path| {
        cookies.loadFromFile(session, cookie_path);
    }

    defer {
        if (app.config.cookieJarFile()) |cookie_jar_path| {
            cookies.saveToFile(&session.cookie_jar, cookie_jar_path);
        }
    }

    // Stash scripts user want to inject.
    session.inject_scripts = opts.inject_script.items;
    session.cancel_hook = opts.cancel_hook;

    // One page per url. `PageHandle.frame()` always re-resolves the live frame,
    // so the handles stay valid across navigate / wait. The Runner's wait paths
    // already operate over every live page in the session.
    const results = try session.arena.allocator().alloc(PageResult, urls.len);
    for (urls, results) |url, *result| {
        result.* = .{ .url = url };
        result.page = openPage(session, url, opts) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                result.err = err;
                continue;
            },
        };
    }

    // // Both profilers are debug-only (`@compileError` in the start functions)
    // // and cover results[0], so pass a single url.

    // // Uncomment to get a profile of the JS code. You can open this in
    // // Chrome's profiler. I've seen it generate invalid JSON, but I'm not
    // // sure why. It happens rarely, and I manually fix the file.
    // results[0].frame().?.js.startCpuProfiler();
    // defer {
    //     if (results[0].frame().?.js.stopCpuProfiler()) |profile| {
    //         std.Io.Dir.cwd().writeFile(io, .{
    //             .sub_path = ".lp-cache/cpu_profile.json",
    //             .data = profile,
    //         }) catch |err| {
    //             log.err(.app, "profile write error", .{ .err = err });
    //         };
    //     } else |err| {
    //         log.err(.app, "profile error", .{ .err = err });
    //     }
    // }

    // // Uncomment to get a V8 heap profile. The snapshot opens in Chrome's
    // // Memory tab, which is where the retainer breakdown lives.
    // results[0].frame().?.js.startHeapProfiler();
    // defer {
    //     if (results[0].frame().?.js.stopHeapProfiler()) |profile| {
    //         std.Io.Dir.cwd().writeFile(io, .{
    //             .sub_path = ".lp-cache/allocating.heapprofile",
    //             .data = profile.@"0",
    //         }) catch |err| {
    //             log.err(.app, "allocating write error", .{ .err = err });
    //         };
    //         std.Io.Dir.cwd().writeFile(io, .{
    //             .sub_path = ".lp-cache/snapshot.heapsnapshot",
    //             .data = profile.@"1",
    //         }) catch |err| {
    //             log.err(.app, "heapsnapshot write error", .{ .err = err });
    //         };
    //     } else |err| {
    //         log.err(.app, "profile error", .{ .err = err });
    //     }
    // }

    var runner = session.runner(.{});

    const timer: std.Io.Timestamp = .now(io, .boot);

    if (resolveWaitUntil(opts)) |wu| {
        const wait_arena = try session.getArena("fetch.wait");
        defer wait_arena.release();

        var conditions: std.ArrayList(Session.Runner.WaitCondition) = .empty;
        var condition_results: std.ArrayList(*PageResult) = .empty;
        for (results) |*result| {
            if (result.err != null) continue;
            const frame = result.frame() orelse continue;
            try conditions.append(wait_arena.allocator(), .{ .frame_id = frame._frame_id, .until = wu });
            try condition_results.append(wait_arena.allocator(), result);
        }
        if (conditions.items.len > 0) {
            const wait_result: ?Session.Runner.WaitResult = runner.waitResult(opts.wait_ms, conditions.items) catch |err| switch (err) {
                error.Cancelled => null,
                else => return err,
            };
            if (wait_result) |wr| {
                for (conditions.items, condition_results.items) |cond, result| {
                    switch (cond.status) {
                        .err => |err| return err,
                        .pending => if (wr == .timeout) {
                            result.timeout = true;
                        },
                        .complete => {},
                    }
                }
            }
        }
    }

    if (opts.wait_selector) |selector| {
        for (results) |*result| {
            if (result.err != null) continue;
            const frame = result.frame() orelse {
                result.err = error.FrameClosed;
                continue;
            };
            const remaining = remainingMs(timer, opts.wait_ms);
            _ = runner.waitForSelector(frame._frame_id, selector, remaining) catch |err| {
                if (err == error.Timeout) result.timeout = true;
                result.err = err;
            };
        }
    }

    if (opts.wait_script) |wait_script| {
        for (results) |*result| {
            if (result.err != null) continue;
            const frame = result.frame() orelse {
                result.err = error.FrameClosed;
                continue;
            };
            const remaining = remainingMs(timer, opts.wait_ms);
            runner.waitForScript(frame._frame_id, wait_script, remaining) catch |err| {
                if (err == error.Timeout) result.timeout = true;
                result.err = err;
            };
        }
    }

    var http_error = false;
    for (results) |*result| {
        const frame = result.frame() orelse {
            if (result.err == null) {
                result.err = error.FrameClosed;
            }
            continue;
        };
        if (result.err == null) {
            result.err = frame._last_navigate_error;
        }
        if (acceptsMarkdown(opts) and std.mem.eql(u8, frame.document.getContentType(), "text/markdown")) {
            log.info(.app, "markdown served", .{ .url = frame.url });
        }
        if (result.err == null) {
            if (frame._bot_challenge) |challenge| {
                log.warn(.app, "bot challenge", .{
                    .url = frame.url,
                    .status = frame._http_status,
                    .provider = challenge,
                });
                result.err = error.BotChallenge;
            }
        }
        if (frame._http_status) |status| {
            if (status >= 400) {
                http_error = true;
            }
        }
    }

    // After the errors above are recorded, so a failed page keeps them.
    if (opts.markdown_alternate and !session.isCancelled()) {
        const remaining = remainingMs(timer, opts.wait_ms);
        try followMarkdownAlternates(session, results, remaining);
    }

    try writeResults(app, opts, results);

    var failed = false;
    for (results) |*result| {
        if (result.err) |err| {
            failed = true;
            log.err(.app, "page failed", .{ .url = result.url, .err = err });
            continue;
        }
        if (!opts.fail_on_http_error) {
            continue;
        }
        const frame = result.frame() orelse continue;
        const status = frame._http_status orelse continue;
        if (status >= 400) {
            log.err(.app, "page http error", .{ .url = result.url, .status = status });
        }
    }
    if (failed) {
        return error.PageFailed;
    }
    if (opts.fail_on_http_error and http_error) {
        return error.HttpError;
    }
}

/// Loads each page's markdown alternate in a page of its own (same session, so
/// same cookies, robots and proxy) and swaps it in for the page when it loads
/// as markdown, setting `is_alternate`. Otherwise the page is kept and
/// converted as usual.
fn followMarkdownAlternates(session: *Session, results: []PageResult, timeout_ms: u32) !void {
    const arena = session.arena.allocator();
    const alternates = try arena.alloc(?Session.PageHandle, results.len);
    var conditions: std.ArrayList(Session.Runner.WaitCondition) = .empty;
    for (results, alternates) |*result, *alternate| {
        alternate.* = null;
        if (result.err != null) continue;
        const frame = result.frame() orelse continue;
        const alt = try markdown.openAlternate(arena, session, frame) orelse continue;
        alternate.* = alt;
        try conditions.append(arena, .{ .frame_id = alt.frame_id, .until = .load });
    }
    if (conditions.items.len == 0) return;

    var runner = session.runner(.{});
    const wait_result = runner.waitResult(timeout_ms, conditions.items) catch |err| switch (err) {
        error.Cancelled => .timeout,
        else => return err,
    };

    for (results, alternates) |*result, alternate| {
        const alt = alternate orelse continue;
        if (alt.frame()) |frame| {
            if (markdown.isAlternateLoaded(frame)) {
                log.info(.app, "markdown alternate", .{ .page = result.frame().?.url, .alternate = frame.url });
                result.page.?.close();
                result.page = alt;
                result.is_alternate = true;
                continue;
            }
            if (wait_result == .timeout) {
                log.warn(.app, "markdown alternate skipped", .{ .alternate = frame.url, .reason = "wait budget used up" });
            }
        }
        alt.close();
    }
}

fn writeResults(app: *App, opts: FetchOpts, results: []PageResult) !void {
    const writer = opts.writer orelse return;
    defer writer.flush() catch {};

    if (opts.json) {
        // A single url keeps the original bare-object output. Multiple urls are
        // wrapped in an extensible `{"results": [...]}` envelope: a bare
        // top-level array is hard to evolve (consumers index it directly),
        // whereas an object lets us add sibling fields later without breaking
        // anyone reading `results`.
        const wrap = results.len > 1;
        if (wrap) {
            try writer.writeAll("{\"results\":[");
        }
        for (results, 0..) |*result, i| {
            if (i != 0) {
                try writer.writeByte(',');
            }

            const frame = result.frame();
            if ((opts.dump_mode == .png or opts.dump_mode == .pdf) and frame != null) {
                // Binary formats stream themselves into the envelope as
                // base64; nothing is buffered here.
                const arena = try app.arena_factory.acquire("screenshot.dump");
                defer arena.release();

                if (prepareBinary(arena.allocator(), frame.?, opts)) |prepared| {
                    try writeJsonEnvelope(writer, result, opts.dump_mode, prepared);
                } else |err| {
                    if (result.err == null) result.err = err;
                    try writeJsonEnvelope(writer, result, opts.dump_mode, "");
                }
                continue;
            }

            var aw: std.Io.Writer.Allocating = .init(app.allocator);
            defer aw.deinit();

            if (opts.dump_mode) |mode| {
                if (frame) |f| dumpContent(app, mode, opts, f, result.is_alternate, &aw.writer) catch |err| {
                    aw.clearRetainingCapacity();
                    if (result.err == null) result.err = err;
                };
            }
            try writeJsonEnvelope(writer, result, opts.dump_mode, aw.written());
        }
        if (wrap) {
            try writer.writeAll("]}");
        }
        try writer.writeByte('\n');
    } else {
        // main validates that non-JSON dump is only reached with a single url.
        const result = &results[0];
        if (opts.dump_mode) |mode| blk: {
            const frame = result.frame() orelse {
                // Never started: the caller logs the error.
                if (result.page == null) break :blk;
                try writer.writeAll("Frame closed. Please open a bug report including the URL\n");
                break :blk;
            };
            try dumpContent(app, mode, opts, frame, result.is_alternate, writer);
        }
    }
    try writer.flush();
}

fn openPage(session: *Session, url: [:0]const u8, opts: FetchOpts) !Session.PageHandle {
    const page = try session.createPage();
    errdefer page.close();

    const frame = page.frame().?;
    const encoded_url = try URL.resolveNavigation(frame.call_arena, url, .{});
    try frame.navigate(encoded_url, navigateOpts(opts));
    return page;
}

const PageResult = struct {
    url: [:0]const u8,
    // Null when the navigation never started, will have `err`
    page: ?Session.PageHandle = null,
    // The first failure sticks, but the page can still have content to dump.
    err: ?anyerror = null,
    // `page` is the markdown alternate for the `url`
    is_alternate: bool = false,
    // True when a wait timed out for this page.
    timeout: bool = false,

    fn frame(self: *const PageResult) ?*Frame {
        const page = self.page orelse return null;
        return page.frame();
    }
};

// A dump that can only fail before any output starts; it then streams into
// the JSON envelope as base64.
const Binary = union(enum) {
    png: screenshot.Prepared,
    pdf: pdf.Prepared,

    pub fn jsonStringify(self: *const Binary, jws: *std.json.Stringify) std.Io.Writer.Error!void {
        switch (self.*) {
            inline else => |*prepared| try prepared.jsonStringify(jws),
        }
    }
};

fn prepareBinary(arena: std.mem.Allocator, frame: *Frame, opts: FetchOpts) !Binary {
    const state = try RenderTree.resolve(arena, try dumpRoot(frame, opts.selector), opts.dump.strip, frame);
    return switch (opts.dump_mode.?) {
        .png => .{ .png = try screenshot.preparePng(arena, state, pngOpts(frame, opts), frame) },
        .pdf => .{ .pdf = try pdf.prepare(arena, state, .{}, frame) },
        else => unreachable,
    };
}

fn pngOpts(frame: *Frame, opts: FetchOpts) screenshot.Opts {
    return .fromViewport(frame.page.getViewport(), true, opts.png_mode);
}

fn dumpRoot(frame: *Frame, selector: ?[]const u8) !*Node {
    const document = frame.window._document.asNode();
    const sel = selector orelse return document;
    const element = try Selector.querySelector(document, sel, frame);
    return (element orelse return error.SelectorNotFound).asNode();
}

fn dumpContent(app: *App, mode: Config.DumpFormat, opts: FetchOpts, frame: *Frame, alternate: bool, writer: *std.Io.Writer) !void {
    if (alternate) {
        return markdown.dumpAlternate(frame, opts.dump.max_bytes, writer);
    }
    var arena: std.heap.ArenaAllocator = .init(app.allocator);
    defer arena.deinit();
    const state = try RenderTree.resolve(arena.allocator(), try dumpRoot(frame, opts.selector), opts.dump.strip, frame);
    switch (mode) {
        .html => try dump.render(state, opts.dump, writer, frame),
        .markdown => try markdown.dump(state, .{ .max_bytes = opts.dump.max_bytes, .with_frames = opts.dump.with_frames }, writer, frame),
        .png => {
            _ = try screenshot.png(arena.allocator(), state, pngOpts(frame, opts), writer, frame);
        },
        .pdf => {
            try pdf.print(arena.allocator(), state, .{}, writer, frame);
        },
        .semantic_tree, .semantic_tree_text => {
            var last_id: NodeRegistry.Id = 0;
            const st: SemanticTree = try .init(frame.call_arena, state.root, .{ .ephemeral = &last_id }, frame, .{
                .prune = (mode == .semantic_tree_text),
                .with_frames = opts.dump.with_frames,
            });

            if (mode == .semantic_tree) {
                try std.json.Stringify.value(st, .{}, writer);
            } else {
                try st.textStringify(writer);
            }
        },
        .structured_data => {
            const data = try structured_data.collectStructuredData(state.root, arena.allocator(), frame);
            try std.json.Stringify.value(data, .{}, writer);
        },
        .wpt => try dumpWPT(frame, writer),
    }
}

pub fn checkVersion(allocator: std.mem.Allocator, config: *const Config) !void {
    const stdout = std.Io.File.stdout();
    var buf: [4096]u8 = undefined;
    var writer = stdout.writer(io, &buf);
    try @import("Updater.zig").inform(allocator, config, &writer.interface);
}

// Writes a single page's result object. Framing (the enclosing array and any
// separators / trailing newline) is the caller's responsibility.
fn writeJsonEnvelope(writer: *std.Io.Writer, result: *const PageResult, dump_mode: ?Config.DumpFormat, content: anytype) !void {
    const frame = result.frame();
    const meta: ?Frame.HttpMetadata = if (frame) |f| f.httpMetadata() else null;
    try std.json.Stringify.value(.{
        .url = if (meta) |m| m.url else result.url,
        .http_status = if (meta) |m| m.status orelse 0 else 0,
        .title = if (frame) |f| try f.getTitle() else null,
        .headers = if (meta) |m| m.headers else &.{},
        .dump = if (dump_mode) |mode| @tagName(mode) else "",
        .content = content,
        .@"error" = if (result.err) |err| @errorName(err) else null,
        .terminated = if (frame) |f| f.js.env.terminatePending() else false,
        .timeout = result.timeout,
        .bot_challenge = if (frame) |f| f._bot_challenge else null,
        .page_status = if (frame) |f| &f.page.status else null,
    }, .{}, writer);
}

fn dumpWPT(frame: *Frame, writer: *std.Io.Writer) !void {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    // return the detailed result.
    const dump_script =
        \\ JSON.stringify((() => {
        \\   const statuses = ['Pass', 'Fail', 'Timeout', 'Not Run', 'Optional Feature Unsupported'];
        \\   const parse = (raw) => {
        \\     for (const status of statuses) {
        \\       const idx = raw.indexOf('|' + status);
        \\       if (idx !== -1) {
        \\         const name = raw.slice(0, idx);
        \\         const rest = raw.slice(idx + status.length + 1);
        \\         const message = rest.length > 0 && rest[0] === '|' ? rest.slice(1) : null;
        \\         return { name, status, message };
        \\       }
        \\     }
        \\     return { name: raw, status: 'Unknown', message: null };
        \\   };
        \\   const cases = Object.values(report.cases).map(parse);
        \\   return {
        \\     url: window.location.href,
        \\     status: report.status,
        \\     message: report.message,
        \\     summary: {
        \\       total: cases.length,
        \\       passed: cases.filter(c => c.status === 'Pass').length,
        \\       failed: cases.filter(c => c.status === 'Fail').length,
        \\       timeout: cases.filter(c => c.status === 'Timeout').length,
        \\       notrun: cases.filter(c => c.status === 'Not Run').length,
        \\       unsupported: cases.filter(c => c.status === 'Optional Feature Unsupported').length
        \\     },
        \\     not_passed: cases.filter(c => c.status !== 'Pass')
        \\   };
        \\ })(), null, 2)
    ;
    const value = ls.local.exec(dump_script, "dump_script") catch |err| {
        const caught = try_catch.caughtOrError(frame.call_arena, err);
        return writer.print("Caught error trying to access WPT's report: {f}\n", .{caught});
    };
    try writer.writeAll("== WPT Results==\n");
    try writer.writeAll(try value.toStringSliceWithAlloc(frame.call_arena));
}

pub inline fn assert(ok: bool, comptime ctx: []const u8, args: anytype) void {
    if (!ok) {
        assertionFailure(ctx, args);
    }
}

noinline fn assertionFailure(comptime ctx: []const u8, args: anytype) noreturn {
    @branchHint(.cold);
    if (@inComptime()) {
        @compileError(std.fmt.comptimePrint("assertion failure: " ++ ctx, args));
    }
    @import("crash_handler.zig").crash(ctx, args, @returnAddress());
}

// Written into every RC at construction (rc_canary) and overwritten with
// rc_poison on the final release. We only get crash reports (not logs) from
// prod, so reading _canary in the "release overflow" assert tells us which kind
// of bug it is:
//   - rc_canary ("RCNT"): the struct still looks live -> a real refcount
//     accounting bug, OR the memory was reused by a freshly-built RC (which
//     re-stamps the canary, so this case can't be fully ruled out).
//   - rc_poison ("DEADC0DE"): a stale finalizer fired again on an object we
//     already released, before its memory was reused -> UAF.
//   - anything else: the memory was freed and reused by non-RC data -> UAF.
const rc_canary: u32 = 0x52434E54;
const rc_poison: u32 = 0xDEADC0DE;

// Reference counting helper. The count is a u32: a u8 silently wrapped at 256
// concurrent refs (e.g. hundreds of live iterators on one URLSearchParams),
// causing a premature deinit and a poisoned "release overflow" crash.
pub const RC = struct {
    _refs: std.atomic.Value(u32) = .init(0),
    _canary: u32 = rc_canary,

    pub fn init(refs: u32) RC {
        return .{ ._refs = .init(refs) };
    }

    pub fn acquire(self: *RC) void {
        _ = self._refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *RC, value: anytype, group: *PageGroup) void {
        const prev = self._refs.fetchSub(1, .acq_rel);
        assert(prev > 0, "release overflow", .{
            .type = @typeName(@TypeOf(value)),
            .canary = self._canary, // rc_canary=live/accounting, rc_poison=double-release, else=reuse
            .refs = prev,
            .ptr = @intFromPtr(value),
        });
        if (prev == 1) {
            // Mark dead before deinit frees this memory, so a stale
            // weak-callback re-fire reads rc_poison instead of a
            // misleadingly-intact canary.
            self._canary = rc_poison;
            value.deinit(group);
        }
    }

    pub fn format(self: RC, writer: *std.Io.Writer) !void {
        return writer.print("{d}", .{self._refs.load(.monotonic)});
    }
};

const testing = @import("testing.zig");
test "writeJsonEnvelope: null frame" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try writeJsonEnvelope(&aw.writer, &.{ .url = "http://lightpanda.io/" }, null, "");
    try testing.expectJson(.{
        .url = "http://lightpanda.io/",
        .http_status = 0,
        .dump = "",
        .content = "",
        .timeout = false,
    }, aw.written());
    try testing.expect(std.mem.find(u8, aw.written(), "\"error\":null") != null);
    try testing.expect(std.mem.find(u8, aw.written(), "\"page_status\":null") != null);
    try testing.expect(std.mem.find(u8, aw.written(), "\"title\":null") != null);
}

test "writeJsonEnvelope: title" {
    var page = try testing.pageTest("structured_data.html", .{});
    defer page.close();

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try writeJsonEnvelope(&aw.writer, &.{ .url = "", .page = page }, .markdown, "");
    try testing.expectJson(.{ .title = "Blue Kettle", .dump = "markdown" }, aw.written());
}

test "writeJsonEnvelope: page status" {
    testing.expectLog(&.{ .page_error, .page_error });
    var page = try testing.pageTest("page_js_error.html", .{});
    defer page.close();

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try writeJsonEnvelope(&aw.writer, &.{ .url = "", .page = page }, null, "");
    try testing.expectJson(.{
        .http_status = 200,
        .terminated = false,
        .timeout = false,
        .page_status = .{
            .js_errors = 2,
            .unsupported = .{ .webgl = 0, .canvas2d = 0 },
            .skipped = .{ .iframe = 0, .worker = 0, .image = 0, .stylesheet = 0 },
            .missing_globals = &[_][]const u8{},
        },
    }, aw.written());
    try testing.expect(std.mem.find(u8, aw.written(), "\"bot_challenge\":null") != null);
}

test "writeJsonEnvelope: page error" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try writeJsonEnvelope(&aw.writer, &.{ .url = "", .err = error.Timeout }, .markdown, "");
    try testing.expectJson(.{
        .dump = "markdown",
        .content = "",
        .@"error" = "Timeout",
    }, aw.written());
}

test "writeJsonEnvelope: null frame with dump mode and content" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try writeJsonEnvelope(&aw.writer, &.{ .url = "" }, .html, "<html><body>hello</body></html>");
    try testing.expectJson(.{
        .dump = "html",
        .content = "<html><body>hello</body></html>",
    }, aw.written());
}

test "writeJsonEnvelope: timeout" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try writeJsonEnvelope(&aw.writer, &.{ .url = "http://lightpanda.io/", .timeout = true }, null, "");
    try testing.expectJson(.{
        .url = "http://lightpanda.io/",
        .timeout = true,
        .terminated = false,
    }, aw.written());
    try testing.expect(std.mem.find(u8, aw.written(), "\"error\":null") != null);

    aw.clearRetainingCapacity();
    try writeJsonEnvelope(&aw.writer, &.{ .url = "http://lightpanda.io/", .timeout = false }, null, "");
    try testing.expectJson(.{
        .url = "http://lightpanda.io/",
        .timeout = false,
        .terminated = false,
    }, aw.written());
    try testing.expect(std.mem.find(u8, aw.written(), "\"error\":null") != null);
}

test "dumpContent: structured_data" {
    var page = try testing.pageTest("structured_data.html", .{});
    defer page.close();

    var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    try dumpContent(testing.test_app, .structured_data, .{ .dump = .{} }, page.frame().?, false, &aw.writer);
    try testing.expectJson(.{
        .jsonLd = &.{"{\"@type\":\"Product\",\"name\":\"Blue Kettle\"}"},
        .microdata = &.{.{
            .type = &.{"https://schema.org/Product"},
            .properties = .{
                .name = &.{"Blue Kettle"},
                .image = &.{"http://127.0.0.1:9582/img/kettle.jpg"},
                .price = &.{"25"},
            },
        }},
        .openGraph = .{ .type = "product" },
        .meta = .{ .language = "en", .title = "Blue Kettle" },
        .links = .{ .canonical = "http://127.0.0.1:9582/products/blue-kettle" },
    }, aw.written());

    aw.clearRetainingCapacity();
    try dumpContent(testing.test_app, .structured_data, .{ .dump = .{}, .selector = "svg" }, page.frame().?, false, &aw.writer);
    const scoped = try std.json.parseFromSliceLeaky(std.json.Value, testing.arena_allocator, aw.written(), .{});
    try testing.expect(scoped.object.get("meta").?.object.contains("title") == false);
}

test "fetch: resolveWaitUntil" {
    try testing.expectEqual(.load, resolveWaitUntil(.{ .dump = .{} }));
    try testing.expectEqual(.done, resolveWaitUntil(.{ .dump = .{}, .wait_until = .done }));
    try testing.expectEqual(null, resolveWaitUntil(.{ .dump = .{}, .wait_selector = "#main" }));
    try testing.expectEqual(null, resolveWaitUntil(.{ .dump = .{}, .wait_script = "true" }));
    try testing.expectEqual(
        .networkidle,
        resolveWaitUntil(.{ .dump = .{}, .wait_until = .networkidle, .wait_selector = "#main" }),
    );
}

test "fetch: followMarkdownAlternates swaps in a page's markdown alternate" {
    const session = testing.test_session;
    defer session.closeAllPages();

    var results = [_]PageResult{
        .{ .url = "", .page = try testing.pageTest("markdown_alternate.html", .{ .wait_until_done = true }) },
        .{ .url = "", .page = try testing.pageTest("markdown_alternate_html.html", .{ .wait_until_done = true }) },
        .{ .url = "", .page = try testing.pageTest("markdown_flex.html", .{ .wait_until_done = true }) },
        .{ .url = "", .page = try testing.pageTest("markdown_alternate_plain.html", .{ .wait_until_done = true }) },
    };
    try followMarkdownAlternates(session, &results, 2000);

    const base = "http://127.0.0.1:9582/src/browser/tests/";
    try testing.expectString(base ++ "markdown_source.md", results[0].frame().?.url);
    try testing.expectString(base ++ "markdown_alternate_html.html", results[1].frame().?.url);
    try testing.expectString(base ++ "markdown_flex.html", results[2].frame().?.url);
    // Many servers send .md files as text/plain; the link already says it's markdown.
    try testing.expectString(base ++ "markdown_source.txt", results[3].frame().?.url);
    for (results, [_]bool{ true, false, false, true }) |result, expected| {
        try testing.expectEqual(expected, result.is_alternate);
    }
    try testing.expectEqual(4, session.pages.items.len);

    // A followed text/plain alternate is written as-is, not fenced.
    var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    try dumpContent(testing.test_app, .markdown, .{ .dump = .{} }, results[3].frame().?, true, &aw.writer);
    try testing.expectString(@embedFile("browser/tests/markdown_source.txt"), aw.written());
}

test "fetch: a markdown dump asks the server for markdown" {
    const session = testing.test_session;
    defer session.closeAllPages();

    const url = "http://127.0.0.1:9582/markdown-negotiated";
    const asked = try session.createPage();
    try asked.navigate(url, navigateOpts(.{ .dump = .{}, .dump_mode = .markdown }));
    // A markdown response has no DOM for the selector to match.
    const not_asked = try session.createPage();
    try not_asked.navigate(url, navigateOpts(.{ .dump = .{}, .dump_mode = .markdown, .selector = "h1" }));
    var runner = session.runner(.{});
    try runner.waitForAll(2000, .{ .until = .load });

    var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    try dumpContent(testing.test_app, .markdown, .{ .dump = .{} }, asked.frame().?, false, &aw.writer);
    try testing.expectString("# Negotiated\n\nSent as *markdown*.\n", aw.written());

    aw.clearRetainingCapacity();
    try dumpContent(testing.test_app, .markdown, .{ .dump = .{} }, not_asked.frame().?, false, &aw.writer);
    try testing.expectString("\n# Negotiated\n\nSent as HTML.\n", aw.written());

    // Injected scripts run against the DOM too.
    var scripts: std.ArrayList([]const u8) = .empty;
    try scripts.append(testing.arena_allocator, "1");
    try testing.expect(!acceptsMarkdown(.{ .dump = .{}, .dump_mode = .markdown, .inject_script = scripts }));
}

test "fetch: followMarkdownAlternates keeps a page that failed" {
    const session = testing.test_session;
    defer session.closeAllPages();

    var results = [_]PageResult{
        .{ .url = "", .page = try testing.pageTest("markdown_alternate.html", .{ .wait_until_done = true }) },
        .{ .url = "", .page = try testing.pageTest("markdown_alternate.html", .{ .wait_until_done = true }) },
    };
    // A 404 page with a markdown link: its alternate's 200 would hide the 404
    // from --fail-on-http-error.
    results[0].frame().?._http_status = 404;
    results[1].frame().?._bot_challenge = .cloudflare;
    try followMarkdownAlternates(session, &results, 2000);

    const page_url = "http://127.0.0.1:9582/src/browser/tests/markdown_alternate.html";
    try testing.expectString(page_url, results[0].frame().?.url);
    try testing.expectString(page_url, results[1].frame().?.url);
    try testing.expectEqual(false, results[0].is_alternate);
    try testing.expectEqual(false, results[1].is_alternate);
    try testing.expectEqual(2, session.pages.items.len);
}

test "fetch: a page that fails to open isn't left in the session" {
    const session = testing.test_session;
    defer session.closeAllPages();

    try testing.expectError(error.TypeError, openPage(session, "127.0.0.1:99999", .{ .dump = .{} }));
    try testing.expectError(error.BlobNotFound, openPage(session, "blob:nope", .{ .dump = .{} }));
    try testing.expectEqual(0, session.pages.items.len);
}

test "fetch: writeResults with a page that failed to open" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    var results = [_]PageResult{.{ .url = "127.0.0.1:99999", .err = error.TypeError }};
    try writeResults(testing.test_app, .{ .dump = .{}, .dump_mode = .html, .json = true, .writer = &aw.writer }, &results);
    try testing.expectJson(.{ .url = "127.0.0.1:99999", .@"error" = "TypeError", .content = "" }, aw.written());

    aw.clearRetainingCapacity();
    try writeResults(testing.test_app, .{ .dump = .{}, .dump_mode = .html, .writer = &aw.writer }, &results);
    try testing.expectString("", aw.written());
}

test "fetch: wait_ms timeout sets timeout flag in json" {
    var browser: Browser = undefined;
    try browser.init(testing.test_app, .{});
    defer browser.deinit();

    const urls = [_][:0]const u8{"http://127.0.0.1:9582/goto_timeout/page?delay_ms=500"};

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try fetch(testing.test_app, &browser, &urls, .{
        .dump = .{},
        .dump_mode = .html,
        .json = true,
        .wait_ms = 50,
        .writer = &aw.writer,
    });
    try testing.expectJson(.{
        .timeout = true,
        .terminated = false,
    }, aw.written());
    try testing.expect(std.mem.find(u8, aw.written(), "\"error\":null") != null);

    aw.clearRetainingCapacity();
    try fetch(testing.test_app, &browser, &urls, .{
        .dump = .{},
        .dump_mode = .html,
        .json = true,
        .wait_ms = 2000,
        .writer = &aw.writer,
    });
    try testing.expectJson(.{
        .timeout = false,
        .terminated = false,
    }, aw.written());
    try testing.expect(std.mem.find(u8, aw.written(), "\"error\":null") != null);
}

test "fetch: wait_ms timeout sets timeout flag only on pending urls" {
    var browser: Browser = undefined;
    try browser.init(testing.test_app, .{});
    defer browser.deinit();

    const urls = [_][:0]const u8{
        "http://127.0.0.1:9582/goto_timeout/page?delay_ms=0",
        "http://127.0.0.1:9582/goto_timeout/page?delay_ms=500",
    };

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try fetch(testing.test_app, &browser, &urls, .{
        .dump = .{},
        .dump_mode = .html,
        .json = true,
        .wait_ms = 100,
        .writer = &aw.writer,
    });
    try testing.expectJson(.{
        .results = .{
            .{ .timeout = false, .terminated = false },
            .{ .timeout = true, .terminated = false },
        },
    }, aw.written());
}

test "fetch: wait_selector and wait_script timeout sets timeout flag in json" {
    var browser: Browser = undefined;
    try browser.init(testing.test_app, .{});
    defer browser.deinit();

    const urls = [_][:0]const u8{"http://127.0.0.1:9582/goto_timeout/page?delay_ms=0"};

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try testing.expectError(error.PageFailed, fetch(testing.test_app, &browser, &urls, .{
        .dump = .{},
        .dump_mode = .html,
        .json = true,
        .wait_ms = 200,
        .wait_selector = "#never-exists",
        .writer = &aw.writer,
    }));
    try testing.expectJson(.{
        .timeout = true,
        .@"error" = "Timeout",
        .terminated = false,
    }, aw.written());

    aw.clearRetainingCapacity();
    try testing.expectError(error.PageFailed, fetch(testing.test_app, &browser, &urls, .{
        .dump = .{},
        .dump_mode = .html,
        .json = true,
        .wait_ms = 200,
        .wait_script = "false",
        .writer = &aw.writer,
    }));
    try testing.expectJson(.{
        .timeout = true,
        .@"error" = "Timeout",
        .terminated = false,
    }, aw.written());
}

test "fetch: cancelled wait does not set timeout flag in json" {
    const CancelCtx = struct {
        fn isCancelled(_: *anyopaque) bool {
            return true;
        }
    };

    var browser: Browser = undefined;
    try browser.init(testing.test_app, .{});
    defer browser.deinit();

    const urls = [_][:0]const u8{"http://127.0.0.1:9582/goto_timeout/page?delay_ms=500"};

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    var dummy: u8 = 0;
    try fetch(testing.test_app, &browser, &urls, .{
        .dump = .{},
        .dump_mode = .html,
        .json = true,
        .wait_ms = 50,
        .writer = &aw.writer,
        .cancel_hook = .{ .context = &dummy, .check = CancelCtx.isCancelled },
    });
    try testing.expectJson(.{
        .timeout = false,
        .terminated = false,
    }, aw.written());
    try testing.expect(std.mem.find(u8, aw.written(), "\"error\":null") != null);
}

test {
    std.testing.refAllDecls(@This());
}
