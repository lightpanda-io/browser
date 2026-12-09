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

const Selector = @import("../../browser/webapi/selector/Selector.zig");

const BiDi = @import("BiDi.zig");
const remote_value = @import("remote_value.zig");
const browsing_context = @import("browsing_context.zig");

pub fn processMessage(cmd: *BiDi.Command, action: []const u8) !void {
    const command = std.meta.stringToEnum(enum {
        dump,
        handleUserPrompt,
    }, action) orelse return error.UnknownCommand;

    switch (command) {
        .dump => return dump(cmd),
        .handleUserPrompt => return handleUserPrompt(cmd),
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
        node: ?struct { sharedId: std.json.Value = .null } = null,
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

    const root = blk: {
        if (p.node) |node| {
            break :blk remote_value.nodeFromSharedId(&bidi.node_registry, node.sharedId) catch {
                return cmd.sendError("no such node", "unknown node");
            };
        }
        if (p.selector) |selector| {
            const el = Selector.querySelector(top.document.asNode(), selector, top) catch {
                return cmd.sendError("invalid selector", "invalid selector");
            };
            break :blk (el orelse return cmd.sendError("no such element", "no element matches the selector")).asNode();
        }
        break :blk top.document.asNode();
    };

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
