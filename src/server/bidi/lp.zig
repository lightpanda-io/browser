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

// Lightpanda-specific BiDi commands, called as "lp:<module>.<command>".

const std = @import("std");
const lp = @import("lightpanda");

const Node = @import("../../browser/webapi/Node.zig");
const Selector = @import("../../browser/webapi/selector/Selector.zig");
const Robots = @import("../../network/Robots.zig");

const BiDi = @import("BiDi.zig");
const remote_value = @import("remote_value.zig");
const browsing_context = @import("browsing_context.zig");

pub fn processMessage(cmd: *BiDi.Command, action: []const u8) !void {
    const command = std.meta.stringToEnum(enum {
        dump,
        getSemanticTree,
        getNodeDetails,
        getStructuredData,
        handleUserPrompt,
    }, action) orelse return error.UnknownCommand;

    switch (command) {
        .dump => return dump(cmd),
        .getSemanticTree => return getSemanticTree(cmd),
        .getNodeDetails => return getNodeDetails(cmd),
        .getStructuredData => return getStructuredData(cmd),
        .handleUserPrompt => return handleUserPrompt(cmd),
    }
}

// The "lp:network" module.
pub fn processNetworkMessage(cmd: *BiDi.Command, action: []const u8) !void {
    const command = std.meta.stringToEnum(enum {
        getContentSignal,
    }, action) orelse return error.UnknownCommand;

    switch (command) {
        .getContentSignal => return getContentSignal(cmd),
    }
}

// The "lp:session" module.
pub fn processSessionMessage(cmd: *BiDi.Command, action: []const u8) !void {
    const command = std.meta.stringToEnum(enum {
        configure,
    }, action) orelse return error.UnknownCommand;

    switch (command) {
        .configure => return configure(cmd),
    }
}

// The "lp:browser" module.
pub fn processBrowserMessage(cmd: *BiDi.Command, action: []const u8) !void {
    const command = std.meta.stringToEnum(enum {
        configureLoading,
    }, action) orelse return error.UnknownCommand;

    switch (command) {
        .configureLoading => return configureLoading(cmd),
    }
}

// The BiDi version of CDP's LP.dump: the page, or one node of it, as html,
// markdown, png or pdf. png and pdf come back base64.
//
// The root is `node` (a SharedReference), else the first match of
// `selector`, else the document.
fn dump(cmd: *BiDi.Command) !void {
    const p = try cmd.params(struct {
        context: []const u8,
        format: enum { html, markdown, png, pdf },
        strip: lp.dump.Opts.Strip = .{},
        selector: ?[]const u8 = null,
        node: ?NodeRef = null,
        maxBytes: ?u32 = null,
        withFrames: bool = false,
    });
    if (p.withFrames and p.format != .html) {
        return cmd.sendError("invalid argument", "withFrames is only for the html format");
    }
    if (p.maxBytes != null and (p.format == .png or p.format == .pdf)) {
        return cmd.sendError("invalid argument", "maxBytes is only for the html and markdown formats");
    }

    _ = (try browsing_context.requireContext(cmd, p.context)) orelse return;

    const bidi = cmd.bidi;
    const top = bidi.user_context.session.currentFrame() orelse {
        return cmd.sendError("no such frame", "no frame");
    };

    const root = (try resolveRoot(cmd, p.node, p.selector, top)) orelse return;

    // A node in an iframe renders with its own frame: its base URL, styles
    // and layout. A document without a frame (one built by script, or a
    // removed iframe's) is refused.
    const frame = root.ownerFrame(top) orelse {
        return cmd.sendError("no such node", "node is not in a frame");
    };
    defer frame.resetLocalArena();

    const state = try lp.RenderTree.resolve(cmd.arena, root, p.strip, frame);

    // Every format renders while the reply is serialized, so a render error
    // comes out of sendResult.
    var failure: ?anyerror = null;
    const sent = switch (p.format) {
        .html, .markdown => cmd.sendResult(.{ .format = p.format, .content = lp.dump.JsonText{
            .state = state,
            .frame = frame,
            .failure = &failure,
            .max_bytes = p.maxBytes,
            .with_frames = p.withFrames,
            .markdown = p.format == .markdown,
        } }),
        .png => blk: {
            const opts: lp.screenshot.Opts = .fromViewport(bidi.browser.getViewport(), true, .layout);
            const prepared = try lp.screenshot.preparePng(cmd.arena, state, opts, frame);
            break :blk cmd.sendResult(.{ .format = p.format, .content = prepared });
        },
        .pdf => blk: {
            const prepared = try lp.pdf.prepare(cmd.arena, state, .{}, frame);
            break :blk cmd.sendResult(.{ .format = p.format, .content = prepared });
        },
    };
    sent catch |err| {
        // sendResult already marked the command answered, so the dispatcher
        // wouldn't send the error. Nothing went out yet: the message is
        // serialized in full before it's sent.
        const real = failure orelse err;
        lp.log.err(.bidi, "dump failed", .{ .err = real });
        return cmd.sendError("unknown error", @errorName(real));
    };
}

const NodeRef = struct { sharedId: std.json.Value = .null };

// The root a command reads: `node` (a SharedReference), else the first match
// of `selector`, else the document. Null: the error is already sent.
fn resolveRoot(cmd: *BiDi.Command, node: ?NodeRef, selector: ?[]const u8, top: *lp.Frame) !?*Node {
    if (node) |n| {
        return remote_value.nodeFromSharedId(&cmd.bidi.node_registry, n.sharedId) catch {
            try cmd.sendError("no such node", "unknown node");
            return null;
        };
    }
    if (selector) |s| {
        const el = Selector.querySelector(top.document.asNode(), s, top) catch {
            try cmd.sendError("invalid selector", "invalid selector");
            return null;
        };
        if (el) |e| return e.asNode();
        try cmd.sendError("no such element", "no element matches the selector");
        return null;
    }
    return top.document.asNode();
}

// The BiDi version of CDP's LP.getSemanticTree: the page, or one node of it,
// as a tree of roles, names and values. json (the default) or text.
//
// Each node's id is its sharedId: pass `{ sharedId: "<id>" }` back to any
// command that takes a node. The root is picked like dump's.
fn getSemanticTree(cmd: *BiDi.Command) !void {
    const p = try cmd.params(struct {
        context: []const u8,
        format: enum { json, text } = .json,
        prune: bool = true,
        interactiveOnly: bool = false,
        maxDepth: ?u32 = null,
        selector: ?[]const u8 = null,
        node: ?NodeRef = null,
    });

    _ = (try browsing_context.requireContext(cmd, p.context)) orelse return;

    const bidi = cmd.bidi;
    const top = bidi.user_context.session.currentFrame() orelse {
        return cmd.sendError("no such frame", "no frame");
    };
    const root = (try resolveRoot(cmd, p.node, p.selector, top)) orelse return;

    const st = lp.SemanticTree.init(cmd.arena, root, .{ .persisted = &bidi.node_registry }, top, .{
        .prune = p.prune,
        .interactive_only = p.interactiveOnly,
        .max_depth = p.maxDepth orelse std.math.maxInt(u32) - 1,
    }) catch {
        // A document without a frame has no styles or layout to describe.
        return cmd.sendError("no such node", "node is not in a frame");
    };

    switch (p.format) {
        .text => {
            var aw: std.Io.Writer.Allocating = .init(cmd.arena);
            try st.textStringify(&aw.writer);
            return cmd.sendResult(.{ .semanticTree = aw.written() });
        },
        .json => {
            // The tree is walked while the reply is serialized. Nothing went
            // out on failure: the message is serialized in full before it's
            // sent.
            return cmd.sendResult(.{ .semanticTree = st });
        },
    }
}

// The BiDi version of CDP's LP.getNodeDetails: one node's tag, role, name,
// value, a CSS selector that finds it, and more.
//
// The node is `node` (a SharedReference), else the first match of `selector`.
// The reply's backendNodeId is the node's sharedId, as a number.
fn getNodeDetails(cmd: *BiDi.Command) !void {
    const p = try cmd.params(struct {
        context: []const u8,
        selector: ?[]const u8 = null,
        node: ?NodeRef = null,
    });
    if (p.node == null and p.selector == null) {
        return cmd.sendError("invalid argument", "node or selector is required");
    }

    _ = (try browsing_context.requireContext(cmd, p.context)) orelse return;

    const bidi = cmd.bidi;
    const top = bidi.user_context.session.currentFrame() orelse {
        return cmd.sendError("no such frame", "no frame");
    };
    const node = (try resolveRoot(cmd, p.node, p.selector, top)) orelse return;

    const st = lp.SemanticTree.init(cmd.arena, node, .{ .persisted = &bidi.node_registry }, top, .{}) catch {
        // A document without a frame has no styles or layout to describe.
        return cmd.sendError("no such node", "node is not in a frame");
    };
    const details = try st.nodeDetails();
    return cmd.sendResult(.{ .nodeDetails = details });
}

// The BiDi version of CDP's LP.getStructuredData: the top document's JSON-LD,
// OpenGraph, Twitter Card, meta, links and microdata.
fn getStructuredData(cmd: *BiDi.Command) !void {
    const p = try cmd.params(struct {
        context: []const u8,
    });

    _ = (try browsing_context.requireContext(cmd, p.context)) orelse return;

    const top = cmd.bidi.user_context.session.currentFrame() orelse {
        return cmd.sendError("no such frame", "no frame");
    };
    const data = try lp.structured_data.collectStructuredData(top.document.asNode(), cmd.arena, top);
    return cmd.sendResult(.{ .structuredData = data });
}

// The BiDi version of CDP's LP.getContentSignal: the advisory `Content-Signal`
// robots.txt preferences for `url`'s host (https://contentsignals.org).
//
// It reads the robots store, which is shared by every context, so it takes a
// URL rather than a context. `available` is false when no robots.txt was
// fetched for the host. That is always the case unless robots are obeyed
// (--obey-robots), because the robots layer is what fills the store.
fn getContentSignal(cmd: *BiDi.Command) !void {
    const p = try cmd.params(struct {
        url: [:0]const u8,
    });

    const url = lp.URL.resolve(cmd.arena, "", p.url, .{}) catch {
        return cmd.sendError("invalid argument", "invalid url");
    };

    const robots_url = lp.URL.getRobotsUrl(cmd.arena, url) catch {
        // only http and https URLs have an origin, so a robots.txt
        return cmd.sendError("invalid argument", "url has no http or https origin");
    };

    const network = cmd.bidi.browser.http_client.network;
    const signals = try network.robot_store.getContentSignals(cmd.arena, robots_url);
    const empty: []const Robots.ContentSignal = &.{};
    return cmd.sendResult(.{
        .available = signals != null,
        .contentSignals = signals orelse empty,
    });
}

// The BiDi version of CDP's LP.configureCDP: network settings for the whole
// session. A setting left out keeps its value.
//
// CDP's disableSetCacheDisabled has no equivalent, because
// network.setCacheBehavior isn't implemented.
fn configure(cmd: *BiDi.Command) !void {
    const p = try cmd.params(struct {
        obeyRobots: ?bool = null,
        httpVersion: ?lp.Config.HttpVersion = null,
    });

    const client = &cmd.bidi.browser.http_client;
    // First, because it can fail: an error changes nothing.
    if (p.obeyRobots) |value| {
        client.obeyRobots(value) catch |err| switch (err) {
            error.InflightConnection => return cmd.sendError("unsupported operation", "obeyRobots can't change while a request or WebSocket is open"),
        };
    }
    if (p.httpVersion) |value| {
        client.setHttpVersion(value);
    }
    return cmd.sendDone();
}

// The BiDi version of CDP's LP.configureLoading: which sub-resources a user
// context loads. A resource type left out keeps its setting.
//
// The settings live as long as the user context: they outlive its pages, and a
// new user context starts with the startup options.
fn configureLoading(cmd: *BiDi.Command) !void {
    const p = try cmd.params(struct {
        userContext: []const u8 = "default",
        subFrame: ?bool = null,
        worker: ?bool = null,
        externalStylesheets: ?bool = null,
        images: ?bool = null,
        beacon: ?bool = null,
        media: ?bool = null,
    });

    const user_context = &cmd.bidi.user_context;
    if (std.mem.eql(u8, p.userContext, user_context.id()) == false) {
        return cmd.sendError("no such user context", "unknown user context");
    }

    const load_resources = &user_context.session.load_resources;
    if (p.subFrame) |v| load_resources.iframe = v;
    if (p.worker) |v| load_resources.worker = v;
    if (p.externalStylesheets) |v| load_resources.stylesheet = v;
    if (p.images) |v| load_resources.image = v;
    if (p.beacon) |v| load_resources.beacon = v;
    if (p.media) |v| load_resources.media = v;
    return cmd.sendDone();
}

// The BiDi version of CDP's LP.handleJavaScriptDialog.
//
// alert(), confirm() and prompt() never block: they return as soon as they're
// called. So a standard WebDriver BiDi handleUserPrompt always comes too late and
// answers "no such alert".
//
// lp:browsingContext.handleUserPrompt lets a client choose the answer *before* it runs the JS
// that opens the dialog. It takes the same params as
// browsingContext.handleUserPrompt. The answer is saved on the browsing
// context, and the next dialog uses it and clears it (see
// browsing_context.onJavascriptDialogOpening).
//
// Without a saved answer, the dialog is dismissed: confirm returns false,
// prompt returns null.
fn handleUserPrompt(cmd: *BiDi.Command) !void {
    const p = try cmd.params(struct {
        context: []const u8,
        accept: bool = true,
        userText: ?[]const u8 = null,
    });
    const ctx = (try browsing_context.requireContext(cmd, p.context)) orelse return;

    // The dialog may open during a later command, so the text must outlive
    // this command's arena.
    const user_text: ?[]const u8 = if (p.userText) |t|
        try cmd.bidi.session_arena.allocator().dupe(u8, t)
    else
        null;

    ctx.pending_prompt_response = .{
        .accept = p.accept,
        .prompt_text = user_text,
    };
    return cmd.sendDone();
}

const testing = @import("testing.zig");
test "bidi.lp: handleUserPrompt" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const context_id = try ctx.createContext(.{});

    try ctx.processMessage(.{ .id = 1, .method = "lp:browsingContext.handleUserPrompt", .params = .{ .context = "nope" } });
    try ctx.expectSentError("no such frame", null, .{ .id = 1 });
    try ctx.processMessage(.{ .id = 2, .method = "lp:browsingContext.nope", .params = .{ .context = context_id } });
    try ctx.expectSentError("unknown command", null, .{ .id = 2 });

    const Case = struct {
        // null: no saved answer
        accept: ?bool,
        user_text: ?[]const u8 = null,
        expression: []const u8,
        expected: []const u8,
    };
    const cases = [_]Case{
        .{ .accept = null, .expression = "String(confirm('x'))", .expected = "false" },
        .{ .accept = null, .expression = "String(prompt('x', 'def'))", .expected = "null" },
        .{ .accept = true, .expression = "String(confirm('x'))", .expected = "true" },
        // the previous dialog used the answer
        .{ .accept = null, .expression = "String(confirm('x'))", .expected = "false" },
        .{ .accept = false, .expression = "String(confirm('x'))", .expected = "false" },
        .{ .accept = true, .user_text = "hello", .expression = "String(prompt('q', 'def'))", .expected = "hello" },
        .{ .accept = true, .expression = "String(prompt('q', 'def'))", .expected = "def" },
        .{ .accept = true, .expression = "String(prompt('q'))", .expected = "" },
        .{ .accept = false, .user_text = "hello", .expression = "String(prompt('q', 'def'))", .expected = "null" },
        // alert uses the answer too, so it doesn't carry over to the next dialog
        .{ .accept = true, .expression = "alert('a'), String(confirm('x'))", .expected = "false" },
    };

    var id: u64 = 3;
    for (cases) |case| {
        if (case.accept) |accept| {
            try ctx.processMessage(.{
                .id = id,
                .method = "lp:browsingContext.handleUserPrompt",
                .params = .{ .context = context_id, .accept = accept, .userText = case.user_text },
            });
            try ctx.expectSentResult(null, .{ .id = id });
            id += 1;
        }
        try ctx.processMessage(.{
            .id = id,
            .method = "script.evaluate",
            .params = .{ .expression = case.expression, .awaitPromise = false, .target = .{ .context = context_id } },
        });
        try ctx.expectSentResult(.{ .type = "success", .result = .{ .type = "string", .value = case.expected } }, .{ .id = id });
        id += 1;
    }
}

test "bidi.lp: dump formats, strip and scoping" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const context_id = try ctx.createContext(.{ .url = "cdp/strip.html" });

    // markdown, no strip: chrome and content both present.
    try ctx.processMessage(.{ .id = 1, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "markdown" } });
    var content = try dumpContent(&ctx, 1, "markdown");
    try testing.expect(std.mem.find(u8, content, "Site menu") != null);
    try testing.expect(std.mem.find(u8, content, "Article body") != null);

    // markdown + shell: chrome gone, the article's own header kept.
    try ctx.processMessage(.{ .id = 2, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "markdown", .strip = .{ .shell = true } } });
    content = try dumpContent(&ctx, 2, "markdown");
    try testing.expectEqual("Byline\n\nArticle body\n", content);

    // html + shell, scoped by selector.
    try ctx.processMessage(.{ .id = 3, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "html", .selector = "main", .strip = .{ .shell = true, .js = true } } });
    content = try dumpContent(&ctx, 3, "html");
    try testing.expectEqual("<main><article><header>Byline</header><p>Article body</p></article></main>", content);

    // html, whole document, capped.
    try ctx.processMessage(.{ .id = 4, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "html", .maxBytes = 20 } });
    content = try dumpContent(&ctx, 4, "html");
    try testing.expect(std.mem.startsWith(u8, content, "<!DOCTYPE html>"));
    try testing.expect(content.len < 100);

    // png and pdf come back base64.
    try ctx.processMessage(.{ .id = 5, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "png", .strip = .{ .shell = true } } });
    content = try dumpContent(&ctx, 5, "png");
    try testing.expect(std.mem.startsWith(u8, content, "iVBOR"));

    try ctx.processMessage(.{ .id = 6, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "pdf" } });
    content = try dumpContent(&ctx, 6, "pdf");
    try testing.expect(std.mem.startsWith(u8, content, "JVBER"));

    // scoped by a node reference, same output as the selector.
    try ctx.processMessage(.{
        .id = 7,
        .method = "browsingContext.locateNodes",
        .params = .{ .context = context_id, .locator = .{ .type = "css", .value = "main" } },
    });
    try ctx.expectSentResult(.{ .nodes = .{.{ .type = "node", .sharedId = "1" }} }, .{ .id = 7 });
    try ctx.processMessage(.{ .id = 8, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "html", .node = .{ .sharedId = "1" }, .strip = .{ .shell = true, .js = true } } });
    content = try dumpContent(&ctx, 8, "html");
    try testing.expectEqual("<main><article><header>Byline</header><p>Article body</p></article></main>", content);
}

test "bidi.lp: dump errors" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const context_id = try ctx.createContext(.{ .url = "cdp/strip.html" });

    try ctx.processMessage(.{ .id = 1, .method = "lp:browsingContext.dump", .params = .{ .context = "nope", .format = "html" } });
    try ctx.expectSentError("no such frame", null, .{ .id = 1 });

    // format is required
    try ctx.processMessage(.{ .id = 2, .method = "lp:browsingContext.dump", .params = .{ .context = context_id } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 2 });

    // maxBytes is text only, withFrames html only
    try ctx.processMessage(.{ .id = 3, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "png", .maxBytes = 10 } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 3 });
    try ctx.processMessage(.{ .id = 4, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "markdown", .withFrames = true } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 4 });

    try ctx.processMessage(.{ .id = 5, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "html", .selector = "#nope" } });
    try ctx.expectSentError("no such element", null, .{ .id = 5 });
    try ctx.processMessage(.{ .id = 6, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "html", .selector = "[[" } });
    try ctx.expectSentError("invalid selector", null, .{ .id = 6 });

    try ctx.processMessage(.{ .id = 7, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "html", .node = .{ .sharedId = "999" } } });
    try ctx.expectSentError("no such node", null, .{ .id = 7 });
}

test "bidi.lp: dump withFrames" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const context_id = try ctx.createContext(.{ .url = "dump_frames.html" });

    // Without withFrames, an iframe dumps its own (ignored) children.
    try ctx.processMessage(.{ .id = 1, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "html" } });
    var content = try dumpContent(&ctx, 1, "html");
    try testing.expect(std.mem.find(u8, content, ">ignored</iframe>") != null);
    try testing.expect(std.mem.find(u8, content, "<p>inner</p>") == null);

    // With it, each iframe holds its content document, nested ones too.
    try ctx.processMessage(.{ .id = 2, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "html", .withFrames = true } });
    content = try dumpContent(&ctx, 2, "html");
    try testing.expect(std.mem.find(u8, content, "ignored") == null);
    try testing.expect(std.mem.find(u8, content, "<p>inner</p>") != null);
    try testing.expect(std.mem.find(u8, content, "<b>deep</b>") != null);
}

test "bidi.lp: dump a node in a child frame" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const context_id = try ctx.createContext(.{ .url = "cdp/interactive_iframe.html" });

    // Its links resolve against the child's URL, not the root's.
    try ctx.processMessage(.{ .id = 1, .method = "script.evaluate", .params = .{ .expression = "document.querySelector('iframe').contentDocument.body", .target = .{ .context = context_id }, .awaitPromise = false } });
    const body_id = try sharedId(&ctx, 1);
    try ctx.processMessage(.{ .id = 2, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "markdown", .node = .{ .sharedId = body_id } } });
    const content = try dumpContent(&ctx, 2, "markdown");
    try testing.expect(std.mem.find(u8, content, "(http://127.0.0.1:9582/src/browser/tests/cdp/iframe/target.html)") != null);

    // A document without a frame has nothing to render it with.
    try ctx.processMessage(.{ .id = 3, .method = "script.evaluate", .params = .{ .expression = "document.implementation.createHTMLDocument('x').body", .target = .{ .context = context_id }, .awaitPromise = false } });
    const frameless_id = try sharedId(&ctx, 3);
    try ctx.processMessage(.{ .id = 4, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "html", .node = .{ .sharedId = frameless_id } } });
    try ctx.expectSentError("no such node", "node is not in a frame", .{ .id = 4 });
}

test "bidi.lp: getSemanticTree" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const context_id = try ctx.createContext(.{ .url = "cdp/semantic_tree_iframe.html" });

    // json by default; the tree stays in the top frame.
    try ctx.processMessage(.{ .id = 1, .method = "lp:browsingContext.getSemanticTree", .params = .{ .context = context_id } });
    const tree = try semanticTree(&ctx, 1);
    try testing.expect(tree.object.get("backendDOMNodeId") != null);
    const json = try std.json.Stringify.valueAlloc(testing.arena, tree, .{});
    try testing.expect(std.mem.find(u8, json, "parent-label") != null);
    try testing.expect(std.mem.find(u8, json, "child-label") == null);

    // A node's id is its sharedId.
    const input_id = findNodeId(tree, "input") orelse return error.InputNotFound;
    try ctx.processMessage(.{ .id = 2, .method = "lp:browsingContext.dump", .params = .{ .context = context_id, .format = "html", .node = .{ .sharedId = input_id } } });
    try testing.expectEqual("<input id=\"field\" list=\"opts\">", try dumpContent(&ctx, 2, "html"));

    // text, unpruned: hidden nodes stay out, but more lines than pruned.
    try ctx.processMessage(.{ .id = 3, .method = "lp:browsingContext.getSemanticTree", .params = .{ .context = context_id, .format = "text", .prune = false } });
    const full = (try semanticTree(&ctx, 3)).string;
    try testing.expect(std.mem.find(u8, full, "parent-label") != null);
    try testing.expect(std.mem.find(u8, full, "parent-probe") == null);

    try ctx.processMessage(.{ .id = 4, .method = "lp:browsingContext.getSemanticTree", .params = .{ .context = context_id, .format = "text", .maxDepth = 1, .prune = false } });
    try testing.expect((try semanticTree(&ctx, 4)).string.len < full.len);

    try ctx.processMessage(.{ .id = 5, .method = "lp:browsingContext.getSemanticTree", .params = .{ .context = context_id, .format = "text", .interactiveOnly = true } });
    const interactive_only = (try semanticTree(&ctx, 5)).string;
    try testing.expect(std.mem.find(u8, interactive_only, "parent-label") != null);
    try testing.expect(interactive_only.len < full.len);

    // Scoped by selector.
    try ctx.processMessage(.{ .id = 6, .method = "lp:browsingContext.getSemanticTree", .params = .{ .context = context_id, .format = "text", .selector = "label" } });
    const scoped = (try semanticTree(&ctx, 6)).string;
    try testing.expect(std.mem.find(u8, scoped, "parent-label") != null);
    try testing.expect(std.mem.find(u8, scoped, "textbox") == null);

    // A node in a child frame is walked with its own frame.
    try ctx.processMessage(.{ .id = 7, .method = "script.evaluate", .params = .{ .expression = "document.querySelector('iframe').contentDocument.documentElement", .target = .{ .context = context_id }, .awaitPromise = false } });
    const child_id = try sharedId(&ctx, 7);
    try ctx.processMessage(.{ .id = 8, .method = "lp:browsingContext.getSemanticTree", .params = .{ .context = context_id, .format = "text", .prune = false, .node = .{ .sharedId = child_id } } });
    const child = (try semanticTree(&ctx, 8)).string;
    try testing.expect(std.mem.find(u8, child, "child-label") != null);
    // The parent's `.probe { display: none }` doesn't reach the child.
    try testing.expect(std.mem.find(u8, child, "child-probe") != null);
    try testing.expect(std.mem.find(u8, child, "parent-") == null);
}

test "bidi.lp: getSemanticTree errors" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const context_id = try ctx.createContext(.{ .url = "cdp/semantic_tree_iframe.html" });

    try ctx.processMessage(.{ .id = 1, .method = "lp:browsingContext.getSemanticTree", .params = .{ .context = "nope" } });
    try ctx.expectSentError("no such frame", null, .{ .id = 1 });
    try ctx.processMessage(.{ .id = 2, .method = "lp:browsingContext.getSemanticTree", .params = .{ .context = context_id, .format = "xml" } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 2 });
    try ctx.processMessage(.{ .id = 3, .method = "lp:browsingContext.getSemanticTree", .params = .{ .context = context_id, .node = .{ .sharedId = "999" } } });
    try ctx.expectSentError("no such node", null, .{ .id = 3 });
    try ctx.processMessage(.{ .id = 4, .method = "lp:browsingContext.getSemanticTree", .params = .{ .context = context_id, .selector = "[[" } });
    try ctx.expectSentError("invalid selector", null, .{ .id = 4 });
    try ctx.processMessage(.{ .id = 5, .method = "lp:browsingContext.getSemanticTree", .params = .{ .context = context_id, .selector = "#nope" } });
    try ctx.expectSentError("no such element", null, .{ .id = 5 });

    // A document without a frame has no styles or layout to describe.
    try ctx.processMessage(.{ .id = 6, .method = "script.evaluate", .params = .{ .expression = "document.implementation.createHTMLDocument('x').body", .target = .{ .context = context_id }, .awaitPromise = false } });
    const frameless_id = try sharedId(&ctx, 6);
    try ctx.processMessage(.{ .id = 7, .method = "lp:browsingContext.getSemanticTree", .params = .{ .context = context_id, .node = .{ .sharedId = frameless_id } } });
    try ctx.expectSentError("no such node", "node is not in a frame", .{ .id = 7 });
}

test "bidi.lp: getNodeDetails" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const context_id = try ctx.createContext(.{ .url = "cdp/semantic_tree_iframe.html" });

    // By selector.
    try ctx.processMessage(.{ .id = 1, .method = "lp:browsingContext.getNodeDetails", .params = .{ .context = context_id, .selector = "input" } });
    var details = try nodeDetails(&ctx, 1);
    try testing.expectEqual("input", details.get("tagName").?.string);
    try testing.expectEqual("parent-label", details.get("name").?.string);
    try testing.expectEqual("parent-option", details.get("options").?.array.items[0].object.get("value").?.string);
    try testing.expect(details.get("selector") != null);
    const backend_id = details.get("backendNodeId").?.integer;

    // By the sharedId the semantic tree gives: the same node, the same id.
    try ctx.processMessage(.{ .id = 2, .method = "lp:browsingContext.getSemanticTree", .params = .{ .context = context_id } });
    const input_id = findNodeId(try semanticTree(&ctx, 2), "input") orelse return error.InputNotFound;
    try ctx.processMessage(.{ .id = 3, .method = "lp:browsingContext.getNodeDetails", .params = .{ .context = context_id, .node = .{ .sharedId = input_id } } });
    details = try nodeDetails(&ctx, 3);
    try testing.expectEqual("input", details.get("tagName").?.string);
    try testing.expectEqual(backend_id, details.get("backendNodeId").?.integer);
    try testing.expectEqual(try std.fmt.parseInt(i64, input_id, 10), backend_id);

    // A node in a child frame reads its labels and datalists from its own
    // document: the parent reuses every id.
    try ctx.processMessage(.{ .id = 4, .method = "script.evaluate", .params = .{ .expression = "document.querySelector('iframe').contentDocument.querySelector('input')", .target = .{ .context = context_id }, .awaitPromise = false } });
    const child_id = try sharedId(&ctx, 4);
    try ctx.processMessage(.{ .id = 5, .method = "lp:browsingContext.getNodeDetails", .params = .{ .context = context_id, .node = .{ .sharedId = child_id } } });
    details = try nodeDetails(&ctx, 5);
    try testing.expectEqual("child-label", details.get("name").?.string);
    try testing.expectEqual("child-option", details.get("options").?.array.items[0].object.get("value").?.string);
}

test "bidi.lp: getNodeDetails errors" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const context_id = try ctx.createContext(.{ .url = "cdp/semantic_tree_iframe.html" });

    try ctx.processMessage(.{ .id = 1, .method = "lp:browsingContext.getNodeDetails", .params = .{ .context = "nope", .selector = "input" } });
    try ctx.expectSentError("no such frame", null, .{ .id = 1 });
    try ctx.processMessage(.{ .id = 2, .method = "lp:browsingContext.getNodeDetails", .params = .{ .context = context_id } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 2 });
    try ctx.processMessage(.{ .id = 3, .method = "lp:browsingContext.getNodeDetails", .params = .{ .context = context_id, .node = .{ .sharedId = "999" } } });
    try ctx.expectSentError("no such node", null, .{ .id = 3 });
    try ctx.processMessage(.{ .id = 4, .method = "lp:browsingContext.getNodeDetails", .params = .{ .context = context_id, .selector = "[[" } });
    try ctx.expectSentError("invalid selector", null, .{ .id = 4 });
    try ctx.processMessage(.{ .id = 5, .method = "lp:browsingContext.getNodeDetails", .params = .{ .context = context_id, .selector = "#nope" } });
    try ctx.expectSentError("no such element", null, .{ .id = 5 });

    // A document without a frame has no styles or layout to describe.
    try ctx.processMessage(.{ .id = 6, .method = "script.evaluate", .params = .{ .expression = "document.implementation.createHTMLDocument('x').body", .target = .{ .context = context_id }, .awaitPromise = false } });
    const frameless_id = try sharedId(&ctx, 6);
    try ctx.processMessage(.{ .id = 7, .method = "lp:browsingContext.getNodeDetails", .params = .{ .context = context_id, .node = .{ .sharedId = frameless_id } } });
    try ctx.expectSentError("no such node", "node is not in a frame", .{ .id = 7 });
}

test "bidi.lp: getStructuredData" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const context_id = try ctx.createContext(.{ .url = "structured_data.html" });

    try ctx.processMessage(.{ .id = 1, .method = "lp:browsingContext.getStructuredData", .params = .{ .context = context_id } });
    try ctx.expectSentResult(.{ .structuredData = .{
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
        .links = .{ .canonical = "http://127.0.0.1:9582/products/blue-kettle" },
    } }, .{ .id = 1 });

    try ctx.processMessage(.{ .id = 2, .method = "lp:browsingContext.getStructuredData", .params = .{ .context = "nope" } });
    try ctx.expectSentError("no such frame", null, .{ .id = 2 });
}

test "bidi.lp: getContentSignal" {
    var ctx = try testing.context();
    defer ctx.deinit();
    try ctx.startSession();

    // No robots.txt was fetched for the host: reported absent, not an error.
    try ctx.processMessage(.{ .id = 1, .method = "lp:network.getContentSignal", .params = .{ .url = "http://127.0.0.1:9582/src/browser/tests/structured_data.html" } });
    try ctx.expectSentResult(.{ .available = false, .contentSignals = &.{} }, .{ .id = 1 });

    // No http or https origin, so no robots.txt.
    try ctx.processMessage(.{ .id = 2, .method = "lp:network.getContentSignal", .params = .{ .url = "about:blank" } });
    try ctx.expectSentError("invalid argument", "url has no http or https origin", .{ .id = 2 });

    try ctx.processMessage(.{ .id = 3, .method = "lp:network.getContentSignal", .params = .{} });
    try ctx.expectSentError("invalid argument", null, .{ .id = 3 });
    try ctx.processMessage(.{ .id = 4, .method = "lp:network.nope", .params = .{} });
    try ctx.expectSentError("unknown command", null, .{ .id = 4 });
}

test "bidi.lp: configure" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "lp:session.configure", .params = .{ .httpVersion = "1.1" } });
    try ctx.expectSentError("invalid session id", null, .{ .id = 1 });

    try ctx.startSession();
    const client = &ctx.bidi().browser.http_client;
    const obey_robots = client.obey_robots;
    try testing.expectEqual(.auto, client.http_version);

    try ctx.processMessage(.{ .id = 2, .method = "lp:session.configure", .params = .{ .httpVersion = "1.1" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try testing.expectEqual(.@"1.1", client.http_version);
    try testing.expectEqual(obey_robots, client.obey_robots);

    // Unsupported versions are rejected, not silently ignored.
    try ctx.processMessage(.{ .id = 3, .method = "lp:session.configure", .params = .{ .httpVersion = "3" } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 3 });
    try testing.expectEqual(.@"1.1", client.http_version);

    try ctx.processMessage(.{ .id = 4, .method = "lp:session.configure", .params = .{ .obeyRobots = !obey_robots } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try testing.expectEqual(!obey_robots, client.obey_robots);

    // A setting left out keeps its value.
    try ctx.processMessage(.{ .id = 5, .method = "lp:session.configure", .params = struct {}{} });
    try ctx.expectSentResult(null, .{ .id = 5 });
    try testing.expectEqual(.@"1.1", client.http_version);
    try testing.expectEqual(!obey_robots, client.obey_robots);

    // obeyRobots can't change during a request, and then nothing changes.
    {
        client.http_active += 1;
        defer client.http_active -= 1;
        try ctx.processMessage(.{ .id = 6, .method = "lp:session.configure", .params = .{ .obeyRobots = obey_robots, .httpVersion = "auto" } });
        try ctx.expectSentError("unsupported operation", null, .{ .id = 6 });
        try testing.expectEqual(.@"1.1", client.http_version);
        try testing.expectEqual(!obey_robots, client.obey_robots);
    }

    try ctx.processMessage(.{ .id = 7, .method = "lp:session.configure", .params = .{ .obeyRobots = obey_robots, .httpVersion = "auto" } });
    try ctx.expectSentResult(null, .{ .id = 7 });
    try testing.expectEqual(.auto, client.http_version);
    try testing.expectEqual(obey_robots, client.obey_robots);

    try ctx.processMessage(.{ .id = 8, .method = "lp:session.nope", .params = struct {}{} });
    try ctx.expectSentError("unknown command", null, .{ .id = 8 });
}

test "bidi.lp: configureLoading" {
    var ctx = try testing.context();
    defer ctx.deinit();
    try ctx.startSession();

    const bidi = ctx.bidi();
    const startup = bidi.user_context.session.load_resources;

    // Each param changes its own resource type only. No page is needed.
    var id: usize = 1;
    inline for (.{
        .{ "subFrame", "iframe" },
        .{ "worker", "worker" },
        .{ "externalStylesheets", "stylesheet" },
        .{ "images", "image" },
        .{ "beacon", "beacon" },
        .{ "media", "media" },
    }) |names| {
        const param, const field = names;
        var expected = startup;
        for ([_]bool{ !@field(startup, field), @field(startup, field) }) |value| {
            @field(expected, field) = value;
            try ctx.processMessage(try testing.arena.print(
                \\{{"id":{d},"method":"lp:browser.configureLoading","params":{{"{s}":{}}}}}
            , .{ id, param, value }));
            try ctx.expectSentResult(null, .{ .id = id });
            try testing.expectEqual(expected, bidi.user_context.session.load_resources);
            id += 1;
        }
    }

    var changed = startup;
    changed.iframe = !startup.iframe;
    changed.image = !startup.image;
    try ctx.processMessage(.{ .id = 20, .method = "lp:browser.configureLoading", .params = .{ .userContext = "default", .subFrame = changed.iframe, .images = changed.image } });
    try ctx.expectSentResult(null, .{ .id = 20 });
    try testing.expectEqual(changed, bidi.user_context.session.load_resources);

    // None of these changes anything.
    try ctx.processMessage(.{ .id = 21, .method = "lp:browser.configureLoading", .params = struct {}{} });
    try ctx.expectSentResult(null, .{ .id = 21 });
    try ctx.processMessage(.{ .id = 22, .method = "lp:browser.configureLoading", .params = .{ .userContext = "nope", .subFrame = startup.iframe } });
    try ctx.expectSentError("no such user context", null, .{ .id = 22 });
    try ctx.processMessage(.{ .id = 23, .method = "lp:browser.configureLoading", .params = .{ .subFrame = startup.iframe, .images = "yes" } });
    try ctx.expectSentError("invalid argument", null, .{ .id = 23 });
    try ctx.processMessage(.{ .id = 24, .method = "lp:browser.nope", .params = struct {}{} });
    try ctx.expectSentError("unknown command", null, .{ .id = 24 });
    try testing.expectEqual(changed, bidi.user_context.session.load_resources);

    // The settings outlive the page.
    for (0..2) |i| {
        try ctx.processMessage(.{ .id = 30 + i, .method = "browsingContext.create", .params = .{ .type = "tab" } });
        const context_id = try testing.arena.dupe(u8, &(bidi.browsing_context orelse return error.NoBrowsingContext).id);
        try testing.expectEqual(changed, bidi.user_context.session.load_resources);
        try ctx.processMessage(.{ .id = 40 + i, .method = "browsingContext.close", .params = .{ .context = context_id } });
        try testing.expectEqual(null, bidi.browsing_context);
    }

    // A new user context starts with the startup options, and replaces the
    // default one.
    try ctx.processMessage(.{ .id = 50, .method = "browser.createUserContext", .params = struct {}{} });
    try testing.expectEqual(startup, bidi.user_context.session.load_resources);
    try ctx.processMessage(.{ .id = 51, .method = "lp:browser.configureLoading", .params = .{ .subFrame = changed.iframe } });
    try ctx.expectSentError("no such user context", null, .{ .id = 51 });
    try testing.expectEqual(startup, bidi.user_context.session.load_resources);
    try ctx.processMessage(.{ .id = 52, .method = "lp:browser.configureLoading", .params = .{ .userContext = bidi.user_context.id(), .subFrame = changed.iframe, .images = changed.image } });
    try ctx.expectSentResult(null, .{ .id = 52 });
    try testing.expectEqual(changed, bidi.user_context.session.load_resources);
}

fn nodeDetails(ctx: *testing.TestContext, id: i64) !std.json.ObjectMap {
    try ctx.expectSent(.{ .type = "success", .id = id });
    for (ctx.received.items) |msg| {
        const got = msg.object.get("id") orelse continue;
        if (got != .integer or got.integer != id) continue;
        return msg.object.get("result").?.object.get("nodeDetails").?.object;
    }
    return error.MessageNotFound;
}

fn semanticTree(ctx: *testing.TestContext, id: i64) !std.json.Value {
    try ctx.expectSent(.{ .type = "success", .id = id });
    for (ctx.received.items) |msg| {
        const got = msg.object.get("id") orelse continue;
        if (got != .integer or got.integer != id) continue;
        return msg.object.get("result").?.object.get("semanticTree").?;
    }
    return error.MessageNotFound;
}

// The nodeId of the first node named `name`, depth first.
fn findNodeId(node: std.json.Value, name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, node.object.get("nodeName").?.string, name)) {
        return node.object.get("nodeId").?.string;
    }
    const children = node.object.get("children") orelse return null;
    for (children.array.items) |child| {
        if (findNodeId(child, name)) |id| return id;
    }
    return null;
}

// The sharedId of the node script.evaluate `id` returned.
fn sharedId(ctx: *testing.TestContext, id: i64) ![]const u8 {
    try ctx.expectSent(.{ .type = "success", .id = id, .result = .{ .type = "success", .result = .{ .type = "node" } } });
    for (ctx.received.items) |msg| {
        const got = msg.object.get("id") orelse continue;
        if (got != .integer or got.integer != id) continue;
        return msg.object.get("result").?.object.get("result").?.object.get("sharedId").?.string;
    }
    return error.MessageNotFound;
}

fn dumpContent(ctx: *testing.TestContext, id: i64, format: []const u8) ![]const u8 {
    // matching first reads every pending message into ctx.received
    try ctx.expectSent(.{ .type = "success", .id = id, .result = .{ .format = format } });
    for (ctx.received.items) |msg| {
        const got = msg.object.get("id") orelse continue;
        if (got != .integer or got.integer != id) continue;
        return msg.object.get("result").?.object.get("content").?.string;
    }
    return error.MessageNotFound;
}
