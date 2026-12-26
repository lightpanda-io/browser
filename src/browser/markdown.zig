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

const URL = @import("URL.zig");
const Frame = @import("Frame.zig");
const Session = @import("Session.zig");
const Selector = @import("webapi/selector/Selector.zig");
const RenderTree = @import("RenderTree.zig");
const StyleManager = @import("StyleManager.zig");

const Node = @import("webapi/Node.zig");
const Document = @import("webapi/Document.zig");
const Element = @import("webapi/Element.zig");
const Slot = @import("webapi/element/html/Slot.zig");

const LimitedWriter = @import("../LimitedWriter.zig");
const isAllWhitespace = @import("../string.zig").isAllWhitespace;
const repeat = @import("../string.zig").repeat;

pub const Opts = struct {
    max_bytes: ?u32 = null,
    with_frames: bool = false,
};

const max_frame_depth: u8 = 16;

const truncation_marker = LimitedWriter.truncation_marker;

const Error = error{ WriteFailed, OutOfMemory };

const State = struct {
    const ListType = enum { ordered, unordered };
    const ListState = struct {
        type: ListType,
        index: usize,
    };

    list_depth: usize = 0,
    list_stack: [32]ListState = undefined,
    pre_node: ?*Node = null,
    in_code: bool = false,
    // Nesting depth: a table inside a cell has no markdown form, so
    // only the outermost one writes rows.
    table_depth: usize = 0,
    table_row_index: usize = 0,
    table_col_count: usize = 0,
    // A block ended inside a table cell: what follows in the cell needs a
    // space, but a cell ending there doesn't.
    cell_gap: bool = false,
    last_char_was_newline: bool = true,
    after_list_marker: bool = false,
    after_heading_marker: bool = false,
    in_heading: bool = false,

    fn inTable(self: *const State) bool {
        return self.table_depth > 0;
    }

    fn inNestedTable(self: *const State) bool {
        return self.table_depth > 1;
    }
};

fn shouldAddSpacing(tag: Element.Tag) bool {
    return switch (tag) {
        .p, .h1, .h2, .h3, .h4, .h5, .h6, .blockquote, .pre, .table, .hr => true,
        else => false,
    };
}

fn getAnchorLabel(el: *Element) ?[]const u8 {
    return el.getAttributeInterned("aria-label") orelse el.getAttributeInterned("title");
}

// When a container's only text lives in inline `aria-hidden="true"` children
// (which RenderTree cuts to drop decorative icons), recover its accessible
// name from `aria-labelledby` or `aria-label` so real content like prices
// isn't lost.
fn ariaHiddenLabelFallback(el: *Element, frame: *Frame) Error!?[]const u8 {
    const labelledby = el.getAttributeSafe(.wrap("aria-labelledby"));
    const aria_label = el.getAttributeInterned("aria-label");
    if (labelledby == null and aria_label == null) return null;

    if (RenderTree.hasVisibleContent(el, frame)) return null;
    if (!RenderTree.hasAriaHiddenText(el, frame)) return null;

    if (labelledby) |ids| {
        var aw: std.Io.Writer.Allocating = .init(frame.local_arena);
        var it = std.mem.tokenizeAny(u8, ids, &std.ascii.whitespace);
        var piece: std.Io.Writer.Allocating = .init(frame.local_arena);
        while (it.next()) |id| {
            const target = Frame.getElementByIdFromNode(el.asNode(), id) orelse continue;
            piece.clearRetainingCapacity();
            target.getInnerText(&piece.writer, frame) catch |err| switch (err) {
                error.NotHtmlElement => continue,
                error.WriteFailed => return error.WriteFailed,
            };
            const trimmed = std.mem.trim(u8, piece.written(), &std.ascii.whitespace);
            if (trimmed.len == 0) continue;
            if (aw.written().len > 0) try aw.writer.writeByte(' ');
            try aw.writer.writeAll(trimmed);
        }
        if (aw.written().len > 0) return aw.written();
    }

    if (aria_label) |raw| {
        const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (trimmed.len > 0) return trimmed;
    }
    return null;
}

/// The fence info string for a `<pre>`: the `language-*` (or `lang-*`) class
/// on the `<pre>` itself or on a `<code>` that is its first element child.
fn codeLanguage(pre: *Element) ?[]const u8 {
    if (classLanguage(pre)) |lang| return lang;
    const child = pre.firstElementChild() orelse return null;
    if (child.getTag() != .code) return null;
    return classLanguage(child);
}

fn classLanguage(el: *Element) ?[]const u8 {
    const class = el.getClassName() orelse return null;
    var it = std.mem.tokenizeAny(u8, class, &std.ascii.whitespace);
    while (it.next()) |token| {
        for ([_][]const u8{ "language-", "lang-" }) |prefix| {
            if (!std.mem.startsWith(u8, token, prefix)) continue;
            const lang = token[prefix.len..];
            // A backtick would end the fence's info string early.
            if (lang.len > 0 and std.mem.findScalar(u8, lang, '`') == null) return lang;
        }
    }
    return null;
}

/// CommonMark allows at most nine digits in a list marker.
const max_list_start = 999_999_999;

/// The number of an `<ol>`'s first item: its `start` attribute, or 1.
fn listStart(ol: *Element) usize {
    const start = ol.getAttributeSafe(comptime .wrap("start")) orelse return 1;
    const value = std.fmt.parseInt(u32, std.mem.trim(u8, start, &std.ascii.whitespace), 10) catch return 1;
    return @min(value, max_list_start);
}

/// The index of the `.` or `)` that ends an ordered list marker
fn orderedListMarker(word: []const u8) ?usize {
    if (word.len < 2 or word.len > 10) {
        return null;
    }
    const last = word.len - 1;
    if (word[last] != '.' and word[last] != ')') {
        return null;
    }
    for (word[0..last]) |c| {
        if (std.ascii.isDigit(c) == false) {
            return null;
        }
    }
    return last;
}

/// Whether text starting right after a `&` could read as an entity or
/// numeric character reference (`&amp;`, `&#38;`):
fn isEntity(text: []const u8, at_end: bool) bool {
    if (text.len == 0) {
        return at_end;
    }
    for (text, 0..) |c, i| {
        if (c == ';') {
            return i > 0;
        }
        if (std.ascii.isAlphanumeric(c) == false and c != '#') {
            return false;
        }
    }
    return false;
}

/// Whether every byte of text is `c`.
fn allOf(text: []const u8, c: u8) bool {
    for (text) |b| {
        if (b != c) {
            return false;
        }
    }
    return true;
}

fn isAsciiAlnum(c: ?u8) bool {
    const b = c orelse return false;
    return std.ascii.isAlphanumeric(b);
}

fn longestBacktickRun(text: []const u8) usize {
    var longest: usize = 0;
    var run: usize = 0;
    for (text) |c| {
        run = if (c == '`') run + 1 else 0;
        longest = @max(longest, run);
    }
    return longest;
}

/// Passes a blockquote's content on as it is written, with the `> ` marker on
/// every line. Newlines wait for the next text, so the ones at either end of
/// the quote are dropped.
const QuoteWriter = struct {
    parent: *std.Io.Writer,
    newlines: usize = 0,
    at_line_start: bool = true,
    has_text: bool = false,
    writer: std.Io.Writer,

    const vtable = std.Io.Writer.VTable{ .drain = drain };

    fn init(parent: *std.Io.Writer) QuoteWriter {
        return .{ .parent = parent, .writer = .{ .vtable = &vtable, .buffer = &.{} } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *QuoteWriter = @alignCast(@fieldParentPtr("writer", w));
        var total: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.consume(bytes);
            total += bytes.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            try self.consume(pattern);
            total += pattern.len;
        }
        return total;
    }

    fn consume(self: *QuoteWriter, bytes: []const u8) std.Io.Writer.Error!void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        var first = true;
        while (lines.next()) |line| : (first = false) {
            if (!first and self.has_text) self.newlines += 1;
            if (line.len == 0) continue;
            if (self.newlines > 0) {
                try self.parent.writeByte('\n');
                for (1..self.newlines) |_| try self.parent.writeAll(">\n");
                self.newlines = 0;
                self.at_line_start = true;
            }
            if (self.at_line_start) try self.parent.writeAll("> ");
            try self.parent.writeAll(line);
            self.at_line_start = false;
            self.has_text = true;
        }
    }

    fn finish(self: *QuoteWriter) std.Io.Writer.Error!void {
        try self.parent.writeAll(if (self.has_text) "\n" else ">\n");
    }
};

// Iterative else large trees will stackoverflow
const Context = struct {
    state: State,
    writer: *std.Io.Writer,
    frame: *Frame,
    tree: RenderTree,
    stack: std.ArrayList(Open) = .empty,
    // Parsed once: a page can hold tens of thousands of links.
    base: ?URL.Base,
    with_frames: bool,
    frame_depth: u8,

    // Content still to render, followed by what closes the element.
    const Open = struct {
        iter: RenderTree.Slotted,
        epilogue: Epilogue,
    };

    // what follows after the children
    const Epilogue = union(enum) {
        none,
        // Ends the line outside a table without element-specific markers.
        block,
        element: Element.Tag,
        block_anchor: struct { href: []const u8, label: ?[]const u8 },
        inline_anchor: struct { href: []const u8, standalone: bool },
        inline_code: struct { ticks: usize, href: ?[]const u8 },
        blockquote: *QuoteWriter,
    };

    fn init(writer: *std.Io.Writer, state: RenderTree.State, frame: *Frame, with_frames: bool, frame_depth: u8) Context {
        return .{
            .state = .{},
            .writer = writer,
            .frame = frame,
            .tree = .{ .frame = frame, .state = state },
            .base = .init(frame.base(), frame.charset),
            .with_frames = with_frames,
            .frame_depth = frame_depth,
        };
    }

    fn deinit(self: *Context) void {
        self.stack.deinit(self.frame.local_arena);
        if (self.base) |base| base.deinit();
    }

    /// A table row has to stay on one line, so a space stands in for a
    /// line break.
    fn separate(self: *Context) !void {
        self.state.cell_gap = false;
        if (!self.state.last_char_was_newline) {
            try self.writer.writeByte(' ');
            self.state.last_char_was_newline = true;
        }
    }

    // Any space fills a gap left by a block that ended in a table cell.
    fn writeSpace(self: *Context) !void {
        self.state.cell_gap = false;
        try self.writer.writeByte(' ');
    }

    // Flex and grid items are separate boxes. Normally, a space keeps a row of
    // them on one line. However, in a code block each item gets its own line,
    // (just like innerText does).
    fn separateItem(self: *Context) !void {
        if (self.state.pre_node != null) {
            return self.ensureNewline();
        }
        return self.writeSpace();
    }

    fn ensureNewline(self: *Context) !void {
        if (!self.state.last_char_was_newline) {
            try self.writer.writeByte('\n');
            self.state.last_char_was_newline = true;
        }
    }

    fn resolveHref(self: *Context, raw: []const u8) []const u8 {
        const frame = self.frame;
        const base = self.base orelse {
            return URL.resolve(frame.local_arena, frame.base(), raw, .{ .encoding = frame.charset }) catch raw;
        };
        return base.resolve(frame.local_arena, raw) catch raw;
    }

    fn writeLinkTarget(self: *Context, href: []const u8) !void {
        try self.writer.writeAll("](");
        try self.writer.writeAll(href);
        try self.writer.writeByte(')');
    }

    fn render(self: *Context, node: *Node) Error!void {
        switch (node._type) {
            .document, .document_fragment => try self.open(.init(self.tree.children(node, false)), .none),
            else => {
                if (self.tree.classify(node, .{})) |child| {
                    try self.renderChild(child);
                }
            },
        }

        while (self.stack.items.len > 0) {
            // renderChild can grow the stack, so we can't re-use top on continue
            const top = &self.stack.items[self.stack.items.len - 1];
            if (top.iter.next()) |child| {
                try self.renderChild(child);
                continue;
            }
            try self.close(self.stack.pop().?.epilogue);
        }
    }

    fn open(self: *Context, iter: RenderTree.Slotted, epilogue: Epilogue) Error!void {
        return self.stack.append(self.frame.local_arena, .{ .iter = iter, .epilogue = epilogue });
    }

    fn openContent(self: *Context, el: *Element, boxed: bool, epilogue: Epilogue) Error!void {
        return self.open(.init(self.tree.content(el, boxed)), epilogue);
    }

    fn renderChild(self: *Context, child: RenderTree.Child) Error!void {
        switch (child.what) {
            .element => |display| {
                const el = child.node.subtype(Node.Element);
                if (!child.hidden and child.separated and !el.getTag().isBlock() and !self.state.last_char_was_newline) {
                    try self.separateItem();
                }
                try self.renderElement(el, display, child.hidden);
            },
            .text => |text| {
                if (child.hidden) return;
                if (child.separated and !self.state.last_char_was_newline) {
                    try self.separateItem();
                }
                try self.renderText(text);
            },
        }
    }

    // write the element's opening markers and push its contents
    fn renderElement(self: *Context, el: *Element, display: StyleManager.Display, hidden: bool) Error!void {
        const tag = el.getTag();
        const boxed = display == .flex or display == .grid;

        const has_visible = !hidden or switch (tag) {
            .hr => false,
            .tr => self.state.inTable() and RenderTree.hasVisibleContent(el, self.frame),
            else => shouldAddSpacing(tag) and RenderTree.hasVisibleContent(el, self.frame),
        };

        // Ensure block elements start on a new line
        if (tag.isBlock() and !self.state.inTable()) {
            try self.ensureNewline();
            if (shouldAddSpacing(tag) and has_visible) {
                try self.writer.writeByte('\n');
            }
        } else if (tag == .tr and !self.state.inNestedTable()) {
            if (has_visible) {
                try self.ensureNewline();
            }
        } else if (tag.isBlock() or tag == .li or tag == .dt or tag == .dd or
            (self.state.inNestedTable() and (tag == .tr or tag == .td or tag == .th)))
        {
            if (self.state.inTable()) {
                if (!hidden) try self.separate();
            } else {
                try self.ensureNewline();
            }
        } else if (self.state.cell_gap and !hidden) switch (tag) {
            // Inline markup that writes its own opening marker.
            .a, .b, .strong, .i, .em, .s, .del, .code, .img, .input => try self.separate(),
            else => {},
        };

        // Skip hidden containers with no visible descendants (and void <hr>)
        // so we don't walk their subtree a second time.
        if (hidden and !has_visible and (shouldAddSpacing(tag) or tag == .tr)) return;

        // Markdown syntax is literal inside a code span or fence, and omitted
        // on hidden inline elements (including <a>, matching links.zig /
        // hit-testing), while still descending for visible children.
        if (hidden or self.state.pre_node != null or self.state.in_code) {
            switch (tag) {
                .a, .b, .strong, .i, .em, .s, .del, .code => return self.openContent(el, boxed, .none),
                .img => {
                    if (hidden) return;
                    const alt = el.getAttributeInterned("alt") orelse return;
                    try self.writer.writeAll(alt);
                    self.state.last_char_was_newline = false;
                    return;
                },
                else => {},
            }
        }

        switch (tag) {
            .h1, .h2, .h3, .h4, .h5, .h6 => {
                if (hidden) return self.openContent(el, boxed, .block);
                const level: usize = switch (tag) {
                    .h1 => 1,
                    .h2 => 2,
                    .h3 => 3,
                    .h4 => 4,
                    .h5 => 5,
                    else => 6,
                };
                try self.writer.splatByteAll('#', level);
                try self.writer.writeByte(' ');
                self.state.in_heading = true;
                self.state.after_heading_marker = true;
            },
            .ul => {
                if (self.state.list_depth < self.state.list_stack.len) {
                    self.state.list_stack[self.state.list_depth] = .{ .type = .unordered, .index = 0 };
                    self.state.list_depth += 1;
                }
            },
            .ol => {
                if (self.state.list_depth < self.state.list_stack.len) {
                    self.state.list_stack[self.state.list_depth] = .{ .type = .ordered, .index = listStart(el) };
                    self.state.list_depth += 1;
                }
            },
            .li => {
                if (hidden) {
                    if (self.state.list_depth > 0 and self.state.list_stack[self.state.list_depth - 1].type == .ordered) {
                        self.state.list_stack[self.state.list_depth - 1].index += 1;
                    }
                    return self.openContent(el, boxed, .block);
                }
                const indent = if (self.state.list_depth > 0) self.state.list_depth - 1 else 0;
                for (0..indent) |_| try self.writer.writeAll("  ");

                if (self.state.list_depth > 0 and self.state.list_stack[self.state.list_depth - 1].type == .ordered) {
                    const current_list = &self.state.list_stack[self.state.list_depth - 1];
                    try self.writer.print("{d}. ", .{current_list.index});
                    current_list.index += 1;
                } else {
                    try self.writer.writeAll("- ");
                }
                self.state.last_char_was_newline = false;
                self.state.after_list_marker = true;
            },
            .table => {
                self.state.table_depth += 1;
                if (!self.state.inNestedTable()) {
                    self.state.table_row_index = 0;
                    self.state.table_col_count = 0;
                }
            },
            .tr => {
                // A nested table's rows and cells stay inline in the outer cell.
                if (self.state.inNestedTable()) return self.openContent(el, boxed, .none);
                self.state.table_col_count = 0;
                try self.writer.writeByte('|');
            },
            .td, .th => {
                if (self.state.inNestedTable() or (hidden and !self.state.inTable())) {
                    return self.openContent(el, boxed, .none);
                }
                // The padding stands in for a line start, so the cell's
                // first item doesn't add a second space.
                self.state.last_char_was_newline = true;
                self.state.cell_gap = false;
                try self.writer.writeByte(' ');
            },
            .blockquote => if (!hidden) {
                // A table row has to stay on one line.
                if (self.state.inTable()) {
                    try self.writer.writeAll("> ");
                    self.state.last_char_was_newline = false;
                } else {
                    const quote = try self.frame.local_arena.create(QuoteWriter);
                    quote.* = .init(self.writer);
                    self.writer = &quote.writer;
                    self.state.last_char_was_newline = true;
                    return self.openContent(el, boxed, .{ .blockquote = quote });
                }
            },
            .pre => {
                try self.writer.writeAll("```");
                if (codeLanguage(el)) |lang| try self.writer.writeAll(lang);
                try self.writer.writeByte('\n');
                self.state.pre_node = el.asNode();
                self.state.last_char_was_newline = true;
            },
            .code => {
                // An empty span would read as a literal pair of backticks.
                const text = try RenderTree.codeText(self.frame.call_arena, el.asNode(), self.frame);
                if (isAllWhitespace(text)) {
                    return self.openContent(el, boxed, .none);
                }
                // A code span can't hold a link, so a link holding the whole
                // span is written around it instead.
                const href = if (RenderTree.soleHref(el.asNode(), self.frame)) |raw| self.resolveHref(raw) else null;
                if (href != null) try self.writer.writeByte('[');
                // Backslash escapes are literal inside a code span, so its
                // text is written as-is. The fence has to be longer than any
                // run of backticks in the text, and is padded with a space
                // (stripped by the reader) so a leading or trailing backtick
                // doesn't merge with it.
                const ticks = longestBacktickRun(text) + 1;
                try self.writer.splatByteAll('`', ticks);
                if (ticks > 1) try self.writer.writeByte(' ');
                self.state.in_code = true;
                self.state.last_char_was_newline = false;
                return self.openContent(el, boxed, .{ .inline_code = .{ .ticks = ticks, .href = href } });
            },
            .b, .strong => {
                try self.writer.writeAll("**");
                self.state.last_char_was_newline = false;
            },
            .i, .em => {
                try self.writer.writeAll("*");
                self.state.last_char_was_newline = false;
            },
            .s, .del => {
                try self.writer.writeAll("~~");
                self.state.last_char_was_newline = false;
            },
            .hr => {
                try self.writer.writeAll("---\n");
                self.state.last_char_was_newline = true;
                return;
            },
            .br => {
                if (hidden and self.state.last_char_was_newline) return;
                if (self.state.inTable()) {
                    try self.writeSpace();
                } else {
                    try self.writer.writeByte('\n');
                    self.state.last_char_was_newline = true;
                    self.state.after_heading_marker = false;
                }
                return;
            },
            .img => {
                try self.writer.writeAll("![");
                if (el.getAttributeInterned("alt")) |alt| {
                    // The text sits directly between `[` and `]`.
                    try self.escape(alt, .{ .at_start = true, .at_end = true });
                }
                try self.writer.writeAll("](");
                if (el.getAttributeInterned("src")) |src| {
                    try self.writer.writeAll(self.resolveHref(src));
                }
                try self.writer.writeAll(")");
                self.state.last_char_was_newline = false;
                return;
            },
            .a => {
                const frame = self.frame;
                // Without href, <a> is a placeholder, not a hyperlink.
                const href_raw = el.getAttributeInterned("href") orelse {
                    if (!RenderTree.isStandaloneAnchor(el, frame)) {
                        return self.openContent(el, boxed, .none);
                    }
                    try self.ensureNewline();
                    return self.openContent(el, boxed, .block);
                };

                const info = RenderTree.analyzeContent(el, frame);
                const label = getAnchorLabel(el);
                const href = self.resolveHref(href_raw);

                if (info.has_block) {
                    return self.openContent(el, boxed, .{ .block_anchor = .{
                        .href = href,
                        .label = label,
                    } });
                }

                const standalone = RenderTree.isStandaloneAnchor(el, frame);
                if (standalone) {
                    if (!self.state.last_char_was_newline) try self.writer.writeByte('\n');
                }
                try self.writer.writeByte('[');

                const epilogue: Epilogue = .{ .inline_anchor = .{ .href = href, .standalone = standalone } };
                if (info.has_visible) {
                    return self.openContent(el, boxed, epilogue);
                }
                try self.writer.writeAll(label orelse "");
                return self.close(epilogue);
            },
            .input => {
                if (hidden) return;
                const input = el.is(Element.Html.Input) orelse return;
                if (input._input_type == .checkbox) {
                    const checked = el.getAttributeInterned("checked") != null;
                    try self.writer.writeAll(if (checked) "[x] " else "[ ] ");
                    self.state.last_char_was_newline = false;
                }
                return;
            },
            .slot => return self.open(self.tree.slotted(el.as(Slot)), .none),
            .iframe => {
                // visibility: hidden on the iframe hides its whole document, whatever that sets.
                if (hidden) return;
                if (self.with_frames and self.frame_depth < max_frame_depth) {
                    if (el.is(Element.Html.IFrame)) |iframe| {
                        if (iframe.getContentDocument()) |doc| {
                            if (doc.asNode().ownerFrame(self.frame)) |child_frame| {
                                const in_table = self.state.inTable();
                                if (in_table) try self.separate() else try self.ensureNewline();
                                const child_state = try RenderTree.resolve(
                                    self.frame.call_arena,
                                    doc.asNode(),
                                    self.tree.state.strip,
                                    child_frame,
                                );
                                var child_ctx: Context = .init(self.writer, child_state, child_frame, true, self.frame_depth + 1);
                                defer child_ctx.deinit();
                                // A cell holds the frame as it holds any block: on the row's line.
                                if (in_table) child_ctx.state = self.state;
                                try child_ctx.render(child_state.root);
                                if (in_table) {
                                    self.state.last_char_was_newline = child_ctx.state.last_char_was_newline;
                                    self.state.cell_gap = !self.state.last_char_was_newline;
                                } else {
                                    try child_ctx.ensureNewline();
                                    self.state.last_char_was_newline = true;
                                }
                            }
                        }
                    }
                }
                return;
            },
            else => {
                if (!hidden) {
                    if (try ariaHiddenLabelFallback(el, self.frame)) |fallback| {
                        try self.renderText(fallback);
                        return self.close(.{ .element = tag });
                    }
                }
            },
        }

        return self.openContent(el, boxed, .{ .element = tag });
    }

    // Finish the element after renderElement has written the children
    fn close(self: *Context, epilogue: Epilogue) Error!void {
        const tag = switch (epilogue) {
            .none => return,
            .block => {
                if (!self.state.inTable()) try self.ensureNewline();
                return;
            },
            .element => |t| t,
            .block_anchor => |anchor| {
                try self.ensureNewline();
                try self.writer.writeByte('[');
                try self.writer.writeAll(anchor.label orelse anchor.href);
                try self.writeLinkTarget(anchor.href);
                try self.writer.writeByte('\n');
                return;
            },
            .inline_anchor => |anchor| {
                try self.writeLinkTarget(anchor.href);
                if (anchor.standalone) {
                    try self.writer.writeByte('\n');
                    self.state.last_char_was_newline = true;
                } else {
                    self.state.last_char_was_newline = false;
                }
                return;
            },
            .inline_code => |code| {
                if (code.ticks > 1) try self.writer.writeByte(' ');
                try self.writer.splatByteAll('`', code.ticks);
                if (code.href) |href| try self.writeLinkTarget(href);
                self.state.in_code = false;
                self.state.last_char_was_newline = false;
                return;
            },
            .blockquote => |quote| {
                try quote.finish();
                self.writer = quote.parent;
                self.state.last_char_was_newline = true;
                return;
            },
        };

        switch (tag) {
            .h1, .h2, .h3, .h4, .h5, .h6 => {
                // A heading without text never cleared it.
                self.state.in_heading = false;
                self.state.after_heading_marker = false;
            },
            .pre => {
                try self.ensureNewline();
                try self.writer.writeAll("```\n");
                self.state.pre_node = null;
            },
            .b, .strong => {
                try self.writer.writeAll("**");
                self.state.last_char_was_newline = false;
            },
            .i, .em => {
                try self.writer.writeAll("*");
                self.state.last_char_was_newline = false;
            },
            .s, .del => {
                try self.writer.writeAll("~~");
                self.state.last_char_was_newline = false;
            },
            .ul, .ol => {
                if (self.state.list_depth > 0) self.state.list_depth -= 1;
            },
            .table => {
                self.state.table_depth -= 1;
            },
            .tr => {
                try self.writer.writeByte('\n');
                if (self.state.table_row_index == 0) {
                    try self.writer.writeByte('|');
                    for (0..self.state.table_col_count) |_| {
                        try self.writer.writeAll("---|");
                    }
                    try self.writer.writeByte('\n');
                }
                self.state.table_row_index += 1;
                self.state.last_char_was_newline = true;
            },
            .td, .th => {
                try self.writer.writeAll(" |");
                self.state.cell_gap = false;
                self.state.table_col_count += 1;
                self.state.last_char_was_newline = false;
            },
            .dt, .dd => {
                if (!self.state.inTable()) try self.ensureNewline();
            },
            else => {},
        }

        if (tag.isBlock()) {
            if (self.state.inTable()) {
                self.state.cell_gap = !self.state.last_char_was_newline;
            } else {
                try self.ensureNewline();
            }
        }
    }

    fn renderText(self: *Context, text: []const u8) !void {
        if (text.len == 0) return;

        if (self.state.pre_node) |_| {
            try self.writer.writeAll(text);
            self.state.last_char_was_newline = text[text.len - 1] == '\n';
            return;
        }

        // Check for pure whitespace
        if (isAllWhitespace(text)) {
            if (!self.state.last_char_was_newline and !self.state.cell_gap) {
                try self.writer.writeByte(' ');
            }
            return;
        }
        if (self.state.cell_gap) try self.separate();

        // A table cell or a heading holds only inline content.
        const line_start = !self.state.inTable() and !self.state.after_heading_marker and
            (self.state.last_char_was_newline or self.state.after_list_marker);
        // Whether the text runs straight on from what was written before it.
        const leading = !self.state.last_char_was_newline and !std.ascii.isWhitespace(text[0]);
        const trailing_space = std.ascii.isWhitespace(text[text.len - 1]);

        // Collapse whitespace
        var it = std.mem.tokenizeAny(u8, text, " \t\n\r");
        var first = true;
        while (it.next()) |word| {
            if (!first or (!self.state.last_char_was_newline and std.ascii.isWhitespace(text[0]))) {
                try self.writer.writeByte(' ');
            }

            if (self.state.in_code) {
                try self.writeCode(word);
            } else {
                try self.escape(word, .{
                    .line_start = first and line_start,
                    .at_start = first and leading,
                    .at_end = !trailing_space and it.peek() == null,
                });
            }
            self.state.last_char_was_newline = false;
            self.state.after_list_marker = false;
            self.state.after_heading_marker = false;
            first = false;
        }

        // Handle trailing whitespace from the original text
        if (!first and !self.state.last_char_was_newline and std.ascii.isWhitespace(text[text.len - 1])) {
            try self.writer.writeByte(' ');
        }
    }

    // A GFM table splits a row into cells before it parses code spans, so
    // a `|` inside a code span in a table still has to be escaped.
    fn writeCode(self: *Context, text: []const u8) !void {
        if (!self.state.inTable()) return self.writer.writeAll(text);
        var start: usize = 0;
        for (text, 0..) |c, i| {
            if (c != '|') continue;
            if (i > start) try self.writer.writeAll(text[start..i]);
            try self.writer.writeAll("\\|");
            start = i + 1;
        }
        if (start < text.len) try self.writer.writeAll(text[start..]);
    }

    const EscapeOpts = struct {
        // The text starts a line or block, where `-`, `#`, `>`, `1.`, etc
        line_start: bool = false,
        // The text runs on directly from whatever was written before it
        at_start: bool = false,
        // The text is followed directly by whatever is written next
        at_end: bool = false,
    };

    // Escapes a character only where a CommonMark/GFM reader could take it
    // as syntax. A word's edges are whitespace, unless at_start or at_end.
    //
    // `!` is never escaped: it only matters before a `[`, which the text's
    // own `[` never is, being escaped. A link written right after a text
    // ending in `!` reads as an image; knowing one follows would mean
    // holding the `!` back across every write.
    fn escape(self: *Context, text: []const u8, opts: EscapeOpts) !void {
        if (text.len == 0) {
            return;
        }
        const list_marker = if (opts.line_start) orderedListMarker(text) else null;
        // A GFM table needs a delimiter row (`|---|`, `:--|`, `---`), made
        // only of these and starting with one of them.
        const delimiter_like = for (text) |c| {
            if (c != '|' and c != '-' and c != ':') {
                break false;
            }
        } else true;
        // A run of `*`, `_` or `~` with whitespace on both sides can neither
        // open nor close emphasis or strikethrough.
        const lone_run = !opts.line_start and !opts.at_start and !opts.at_end and allOf(text, text[0]);

        var start: usize = 0;
        for (text, 0..) |c, i| {
            const prev: ?u8 = if (i > 0) text[i - 1] else null;
            const next: ?u8 = if (i + 1 < text.len) text[i + 1] else null;
            const line_start = i == 0 and opts.line_start;
            const needed = switch (c) {
                '`', '[', ']' => true,
                '*', '~' => !lone_run,
                // Inside a word an underscore can't open or close emphasis.
                '_' => !lone_run and !(isAsciiAlnum(prev) and isAsciiAlnum(next)),
                // Before punctuation it would escape that, at the end it
                // could escape the markup written next.
                '\\' => if (next) |n| std.ascii.isPunctuation(n) else opts.at_end,
                // Raw HTML or an autolink.
                '<' => if (next) |n| std.ascii.isAlphabetic(n) or n == '/' or n == '!' or n == '?' else opts.at_end,
                '&' => isEntity(text[i + 1 ..], opts.at_end),
                '|' => self.state.inTable() or (line_start and delimiter_like),
                // List item, thematic break, setext underline, table.
                '-', ':' => line_start and delimiter_like,
                '+', '=' => line_start and allOf(text, c),
                // A heading's opening, or its closing sequence, which takes
                // any word of `#`s ending the heading.
                '#' => allOf(text, '#') and ((line_start and text.len <= 6) or self.state.in_heading),
                '>' => line_start,
                '.', ')' => list_marker == i,
                else => false,
            };
            if (needed == false) {
                continue;
            }
            if (i > start) {
                try self.writer.writeAll(text[start..i]);
            }
            try self.writer.writeByte('\\');
            try self.writer.writeByte(c);
            start = i + 1;
        }
        if (start < text.len) {
            try self.writer.writeAll(text[start..]);
        }
    }
};

/// A text/markdown response is loaded as a text document, its body a single
/// `<pre>`. Converting that would fence the whole file, so the document's
/// text, which is the markdown the server sent, is written as-is.
fn markdownSource(node: *Node) ?*Node {
    const doc = node.is(Document) orelse return null;
    if (!std.mem.eql(u8, doc.getContentType(), "text/markdown")) return null;
    const root = doc.getDocumentElement() orelse return null;
    return root.asNode();
}

fn writeSource(source: *Node, max_bytes: ?u32, writer: *std.Io.Writer) !void {
    var lw = LimitedWriter.init(writer, max_bytes);
    source.getTextContent(&lw.writer) catch |err| {
        if (!lw.truncated) return err;
        try writer.writeAll(truncation_marker);
    };
}

/// The http(s) URL of the page's `<link rel="alternate" type="text/markdown">`:
/// the author's own markdown version of the page.
pub fn alternateUrl(arena: std.mem.Allocator, frame: *Frame) !?[:0]const u8 {
    const selector = "link[rel~=alternate i][type=\"text/markdown\" i][href]";
    const link = try Selector.querySelector(frame.document.asNode(), selector, frame) orelse return null;
    const href = link.getAttributeInterned("href") orelse return null;
    const url = URL.resolve(arena, frame.base(), href, .{ .encoding = frame.charset }) catch |err| switch (err) {
        error.TypeError => return null,
        else => return err,
    };
    if (!URL.isRemoteScheme(url)) return null;
    return url;
}

/// Starts loading the page's markdown alternate in a new page of the same
/// session. Null when the page has no alternate, or failed itself: the
/// alternate of a 404 or a bot challenge page would hide the failure behind
/// its own 200.
pub fn openAlternate(arena: std.mem.Allocator, session: *Session, frame: *Frame) !?Session.PageHandle {
    if (frame._last_navigate_error != null or frame._bot_challenge != null) return null;
    if (frame._http_status) |status| {
        if (status >= 400) return null;
    }
    const url = try alternateUrl(arena, frame) orelse return null;
    const page = try session.createPage();
    page.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } }) catch {
        page.close();
        return null;
    };
    return page;
}

/// Whether a loaded alternate can stand in for the page: a 2xx text/markdown
/// or text/plain response. The link already says the file is markdown, and
/// many servers send `.md` files as text/plain.
pub fn isAlternateLoaded(frame: *Frame) bool {
    if (frame._last_navigate_error != null) return false;
    const status = frame._http_status orelse return false;
    if (status < 200 or status >= 300) return false;
    const content_type = frame.document.getContentType();
    return std.mem.eql(u8, content_type, "text/markdown") or std.mem.eql(u8, content_type, "text/plain");
}

/// Writes an alternate that passed `isAlternateLoaded` as-is.
pub fn dumpAlternate(frame: *Frame, max_bytes: ?u32, writer: *std.Io.Writer) !void {
    const root = frame.document.getDocumentElement() orelse return;
    return writeSource(root.asNode(), max_bytes, writer);
}

pub fn dump(state: RenderTree.State, opts: Opts, writer: *std.Io.Writer, frame: *Frame) !void {
    const node = state.root;
    if (markdownSource(node)) |source| {
        return writeSource(source, opts.max_bytes, writer);
    }
    if (opts.max_bytes) |limit| {
        var lw = LimitedWriter.init(writer, limit);
        var ctx: Context = .init(&lw.writer, state, frame, opts.with_frames, 0);
        defer ctx.deinit();
        ctx.render(node) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.WriteFailed => {
                if (!lw.truncated) return err;
                try writer.writeAll(truncation_marker);
                return;
            },
        };
        if (!ctx.state.last_char_was_newline) {
            try writer.writeByte('\n');
        }
        return;
    }

    var ctx: Context = .init(writer, state, frame, opts.with_frames, 0);
    defer ctx.deinit();
    try ctx.render(node);
    if (!ctx.state.last_char_was_newline) {
        try writer.writeByte('\n');
    }
}

const testing = @import("../testing.zig");

fn testMarkdownHTML(html: []const u8, expected: []const u8) !void {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    frame.url = "http://localhost/";

    const doc = frame.window._document;

    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), html);

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try dump(.{ .root = div.asNode() }, .{}, &aw.writer, frame);

    try testing.expectString(expected, aw.written());
}

test "browser.markdown: basic" {
    try testMarkdownHTML("Hello world", "Hello world\n");
}

test "browser.markdown: XHTML CDATA" {
    var page = try testing.pageTest("frames/support/xhtml_page.xhtml", .{});
    defer page.close();
    const frame = page.frame().?;
    var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    try dump(.{ .root = frame.document.asNode() }, .{}, &aw.writer, frame);
    try testing.expect(std.mem.find(u8, aw.written(), "Visible CDATA") != null);
}

test "browser.markdown: content-visibility: hidden skips the contents" {
    try testMarkdownHTML(
        \\<p>before</p><div style="content-visibility: hidden">skipped<p>skipped too</p></div>
        \\<section hidden="until-found"><p>collapsed</p></section><p>after</p>
    , "\nbefore\n\nafter\n");
}

test "browser.markdown: whitespace" {
    try testMarkdownHTML("<span>A</span> <span>B</span>", "A B\n");
}

test "browser.markdown: escaping" {
    const cases = [_]struct { []const u8, []const u8 }{
        // Never syntax.
        .{ "<p>Human copy-and-paste (Top) {x} C# a+b a=b a>b 1. 2) wow! a|b</p>", "\nHuman copy-and-paste (Top) {x} C# a+b a=b a>b 1. 2) wow! a|b\n" },
        // Always syntax.
        .{ "<p>a*b `c` [d] ~e~</p>", "\na\\*b \\`c\\` \\[d\\] \\~e\\~\n" },
        // A lone run between spaces can't open or close emphasis.
        .{ "<p>2 * 3 ** 4 _ ~ 5</p>", "\n2 * 3 ** 4 _ ~ 5\n" },
        .{ "<p><b>x</b>* y *<i>z</i></p>", "\n**x**\\* y \\**z*\n" },
        .{ "<p>* a</p><p>___</p>", "\n\\* a\n\n\\_\\_\\_\n" },
        // Line start: heading, list, thematic break, setext, blockquote.
        .{ "<p># Not a header</p>", "\n\\# Not a header\n" },
        .{ "<p>- a</p><p>+ b</p><p>---</p><p>===</p><p>> q</p>", "\n\\- a\n\n\\+ b\n\n\\---\n\n\\===\n\n\\> q\n" },
        .{ "<p>#hashtag</p><p>-5 degrees</p><p>+1 for that</p><p>=x</p><p>####### seven</p>", "\n#hashtag\n\n-5 degrees\n\n+1 for that\n\n=x\n\n####### seven\n" },
        // Heading text is inline, but a trailing word of `#`s would close it.
        .{ "<h2>- dash</h2><h2>foo #</h2><h2>C#</h2>", "\n## - dash\n\n## foo \\#\n\n## C#\n" },
        .{ "<h2>a<br>- b</h2><h2><div>Title</div><div>1. sub</div></h2>", "\n## a\n\\- b\n\n## Title\n1\\. sub\n" },
        .{ "<h1><img alt=\"Logo\" src=\"/l.png\"></h1><p>- a</p><h2></h2><p>1. b</p>", "\n# ![Logo](http://localhost/l.png)\n\n\\- a\n\n## \n1\\. b\n" },
        .{ "<p>2026. A year</p><p>1) one</p><p>1.5 x</p>", "\n2026\\. A year\n\n1\\) one\n\n1.5 x\n" },
        .{ "<p>a<br>- b</p>", "\na\n\\- b\n" },
        .{ "<ul><li>- a</li><li># b</li><li>1. c</li></ul>", "- \\- a\n- \\# b\n- 1\\. c\n" },
        .{ "<p><b>- a</b></p>", "\n**- a**\n" },
        .{ "<table><tr><td>- a</td><td>b|c</td></tr></table>", "\n| - a | b\\|c |\n|---|---|\n" },
        // Underscore: only where it could open or close emphasis.
        .{ "<p>snake_case _a_ b_ 1_2</p>", "\nsnake_case \\_a\\_ b\\_ 1_2\n" },
        // Backslash: before punctuation, or before markup written next.
        .{ "<p>C:\\Users a\\*b c\\<b>d</b></p>", "\nC:\\Users a\\\\\\*b c\\\\**d**\n" },
        // `!` is never escaped, so one right before a link makes it an image.
        .{ "<p>Hello world!</p><p><b>Warning!</b> read this</p>", "\nHello world!\n\n**Warning!** read this\n" },
        .{ "<p>See this!<a href=\"/x\">y</a></p>", "\nSee this![y](http://localhost/x)\n" },
        // HTML and entities.
        .{ "<p>&lt;div&gt; a &lt; b &amp;amp; AT&amp;T &amp;#38; &amp;x y</p>", "\n\\<div> a < b \\&amp; AT&T \\&#38; &x y\n" },
        .{ "<p><span>&lt;</span>div&gt; <span>&amp;</span>amp;</p>", "\n\\<div> \\&amp;\n" },
        .{ "<p>Q&amp;A <b>AT&amp;T</b> <a href=\"/x\">R&amp;D</a></p>", "\nQ&A **AT&T** [R&D](http://localhost/x)\n" },
        // GFM delimiter row.
        .{ "<p>a | b<br>|---|---|<br>:-- | --<br>---|---<br>| x<br>:-)</p>", "\na | b\n\\|---|---|\n\\:-- | --\n\\---|---\n\\| x\n:-)\n" },
        // Image alt: its `]` follows directly.
        .{ "<img alt=\"a] b\\\" src=\"/i\"><img alt=\"wow!\" src=\"/i\">", "![a\\] b\\\\](http://localhost/i)![wow!](http://localhost/i)\n" },
    };
    for (cases) |case| {
        try testMarkdownHTML(case[0], case[1]);
    }
}

test "browser.markdown: definition list" {
    try testMarkdownHTML("<dl><dt>Term</dt><dd>Definition</dd><dt>Other</dt><dd>Meaning</dd></dl>", "Term\nDefinition\nOther\nMeaning\n");
    try testMarkdownHTML("<dl>\n  <dt>Term</dt>\n  <dd>Definition</dd>\n</dl>", "Term\nDefinition\n");
    try testMarkdownHTML("<dd>D</dd><span>b</span>", "D\nb\n");
    try testMarkdownHTML("<table><tr><td><dl><dt>T</dt><dd>D</dd></dl></td><td>x</td></tr></table>", "\n| T D | x |\n|---|---|\n");
    try testMarkdownHTML("<table><tr><td>a<ul><li>T</li><li>D</li></ul></td><td>x</td></tr></table>", "\n| a - T - D | x |\n|---|---|\n");
}

test "browser.markdown: strikethrough" {
    try testMarkdownHTML("<s>deleted</s>", "~~deleted~~\n");
}

test "browser.markdown: task list" {
    try testMarkdownHTML(
        \\<input type="checkbox" checked><input type="checkbox">
    , "[x] [ ] \n");
}

test "browser.markdown: ordered list" {
    try testMarkdownHTML(
        \\<ol><li>First</li><li>Second</li></ol>
    , "1. First\n2. Second\n");
}

test "browser.markdown: ordered list start" {
    try testMarkdownHTML(
        \\<ol start="3"><li>Third</li><li>Fourth</li></ol>
    , "3. Third\n4. Fourth\n");
}

test "browser.markdown: ordered list start out of range" {
    try testMarkdownHTML(
        \\<ol start="18446744073709551615"><li>a</li><li>b</li></ol>
    , "1. a\n2. b\n");
    try testMarkdownHTML(
        \\<ol start="1234567890"><li>a</li></ol>
    , "999999999. a\n");
}

test "browser.markdown: table" {
    try testMarkdownHTML(
        \\<table><thead><tr><th>Head 1</th><th>Head 2</th></tr></thead>
        \\<tbody><tr><td>Cell 1</td><td>Cell 2</td></tr></tbody></table>
    ,
        \\
        \\| Head 1 | Head 2 |
        \\|---|---|
        \\| Cell 1 | Cell 2 |
        \\
    );
}

test "browser.markdown: nested table flattens into its cell" {
    try testMarkdownHTML(
        \\<table><tr><th>A</th><th>B</th></tr>
        \\<tr><td><table><tr><td>i1</td><td>i2</td></tr><tr><td>i3</td><td>i4</td></tr></table> x|y</td><td>b1</td></tr>
        \\<tr><td>a2</td><td>b2</td></tr></table>
        \\<p>after</p>
    ,
        \\
        \\| A | B |
        \\|---|---|
        \\| i1 i2 i3 i4 x\|y | b1 |
        \\| a2 | b2 |
        \\
        \\after
        \\
    );
}

test "browser.markdown: blocks in a table cell stay apart" {
    try testMarkdownHTML(
        \\<table><tr><td><div>a</div><div>b</div><p>c</p>d<b>e</b></td><td>
        \\  <div>x</div>
        \\</td><td><ul><li>l1</li><li>l2</li></ul><img src="/i.png" alt="i"></td></tr></table>
    , "\n| a b c d**e** | x | - l1 - l2 ![i](http://localhost/i.png) |\n|---|---|---|\n");
    try testMarkdownHTML(
        \\<table><tr><td><div>a</div><b>b</b><div>c</div><a href="/d">d</a></td></tr></table>
    , "\n| a **b** c [d](http://localhost/d) |\n|---|\n");
    // A space already written after a block fills the gap: no second one.
    try testMarkdownHTML(
        \\<table><tr><td><div>a</div><br>b</td><td><div style="display:flex"><div>c</div><a href="/d">d</a>g</div></td><td><div style="display:flex"><div>e</div>f</div></td></tr></table>
    , "\n| a b | c [d](http://localhost/d) g | e f |\n|---|---|---|\n");
}

test "browser.markdown: flex and grid items are separated" {
    try testMarkdownHTML(
        \\<a href="/p" style="display:flex">Title<b>Aug 04 2026</b></a>
    , "[Title **Aug 04 2026**](http://localhost/p)\n");
    try testMarkdownHTML(
        \\<div style="display:grid"><span>a</span><span>b</span> <span style="display:none">x</span><span>c</span></div>
    , "a b c\n");
    try testMarkdownHTML(
        \\<div style="display:inline-flex"> lead <b>x</b> tail </div>
    , "lead **x** tail\n");
    try testMarkdownHTML(
        \\<div style="display:flex"><div>a</div><div>b</div></div>
    , "a\nb\n");
    // In a code block each item is a line (Nextra makes its <code> a grid).
    try testMarkdownHTML(
        \\<pre><code style="display:grid"><span>npm init</span>
        \\<span>npm pkg set type=module</span></code></pre>
    , "\n```\nnpm init\nnpm pkg set type=module\n```\n");
    try testMarkdownHTML(
        \\<pre><code class="language-js" style="display:grid"><span>const a = {</span>
        \\<span>  // b</span>
        \\<span>  c: 1,</span>
        \\<span>}</span></code></pre>
    , "\n```js\nconst a = {\n  // b\n  c: 1,\n}\n```\n");
}

test "browser.markdown: flex from a stylesheet" {
    var page = try testing.pageTest("markdown_flex.html", .{});
    defer page.close();
    const frame = page.frame().?;

    var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    try dump(.{ .root = frame.window._document.asNode() }, .{}, &aw.writer, frame);
    try testing.expectString(
        \\[Title **Aug 04 2026**](http://127.0.0.1:9582/p)
        \\
        \\Title**date**
        \\
    , aw.written());
}

test "browser.markdown: nested lists" {
    try testMarkdownHTML(
        \\<ul><li>Parent<ul><li>Child</li></ul></li></ul>
    ,
        \\- Parent
        \\  - Child
        \\
    );
}

test "browser.markdown: hr after a paragraph" {
    try testMarkdownHTML("<p>Intro</p><hr><p>Next</p>", "\nIntro\n\n---\n\nNext\n");
}

test "browser.markdown: blockquote" {
    try testMarkdownHTML("<blockquote>Hello world</blockquote>", "\n> Hello world\n");
}

test "browser.markdown: blockquote with paragraphs" {
    try testMarkdownHTML(
        \\<blockquote><p>One</p><p>Two</p></blockquote><p>After</p>
    , "\n> One\n>\n> Two\n\nAfter\n");
}

test "browser.markdown: blockquote in a table cell stays on the row" {
    try testMarkdownHTML(
        \\<table><tr><td><blockquote>q</blockquote></td><td>x</td></tr></table>
    , "\n| > q | x |\n|---|---|\n");
}

test "browser.markdown: blockquote text is passed on as it is written" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var quote: QuoteWriter = .init(&out.writer);
    try quote.writer.writeAll("One\n\nTwo");
    try std.testing.expectEqualStrings("> One\n>\n> Two", out.written());
}

test "browser.markdown: links" {
    try testMarkdownHTML("<a href=\"/relative\">Link</a>", "[Link](http://localhost/relative)\n");
}

test "browser.markdown: images" {
    try testMarkdownHTML("<img src=\"logo.png\" alt=\"Logo\">", "![Logo](http://localhost/logo.png)\n");
}

test "browser.markdown: headings" {
    try testMarkdownHTML("<h1>Title</h1><h2>Subtitle</h2>",
        \\
        \\# Title
        \\
        \\## Subtitle
        \\
    );
}

test "browser.markdown: code" {
    try testMarkdownHTML(
        \\<p>Use git push</p>
        \\<pre><code>line 1
        \\line 2</code></pre>
    ,
        \\
        \\Use git push
        \\
        \\```
        \\line 1
        \\line 2
        \\```
        \\
    );
}

test "browser.markdown: inline code" {
    try testMarkdownHTML("<p>Set <code>max_retries</code> to <code>2*n</code></p>",
        \\
        \\Set `max_retries` to `2*n`
        \\
    );
    try testMarkdownHTML("<p><code>a`b</code> and <code>``x``</code></p>",
        \\
        \\`` a`b `` and ``` ``x`` ```
        \\
    );
    try testMarkdownHTML(
        \\<table><thead><tr><th>Type</th></tr></thead>
        \\<tbody><tr><td><code>string | null</code></td></tr></tbody></table>
    ,
        \\
        \\| Type |
        \\|---|
        \\| `string \| null` |
        \\
    );
}

test "browser.markdown: empty inline code" {
    try testMarkdownHTML("<p>a<code></code>b<code> </code>c<code><img src=\"/x.png\"></code>d</p>",
        \\
        \\ab c![](http://localhost/x.png)d
        \\
    );
}

test "browser.markdown: links inside inline code" {
    try testMarkdownHTML("<p>See <code><a href=\"/vec\">Vec</a></code> and <code><a href=\"/vec\">Vec</a>&lt;<a href=\"/t\">T</a>&gt;</code></p>",
        \\
        \\See [`Vec`](http://localhost/vec) and `Vec<T>`
        \\
    );
}

test "browser.markdown: inline markup inside code is literal" {
    try testMarkdownHTML("<p><code><b>x</b> <i>y</i> <img src=\"/e.png\" alt=\"z\"></code> <code>a<img alt=\"``\"></code></p><pre><a href=\"/f\">f</a>(<em>a</em>)</pre>",
        \\
        \\`x y z` ``` a`` ```
        \\
        \\```
        \\f(a)
        \\```
        \\
    );
}

test "browser.markdown: code fence keeps the language" {
    try testMarkdownHTML("<pre><code class=\"hljs language-zig\">const x = 1;</code></pre>",
        \\
        \\```zig
        \\const x = 1;
        \\```
        \\
    );
    try testMarkdownHTML("<pre class=\"lang-sh\">ls</pre>",
        \\
        \\```sh
        \\ls
        \\```
        \\
    );
    try testMarkdownHTML("<pre class=\"language-\">x</pre>",
        \\
        \\```
        \\x
        \\```
        \\
    );
}

test "browser.markdown: block link" {
    try testMarkdownHTML(
        \\<a href="https://example.com">
        \\  <h3>Title</h3>
        \\  <p>Description</p>
        \\</a>
    ,
        \\
        \\### Title
        \\
        \\Description
        \\[https://example.com/](https://example.com/)
        \\
    );
}

test "browser.markdown: block link with aria-label" {
    try testMarkdownHTML(
        \\<a href="https://example.com" aria-label="Docs">
        \\  <h3>Title</h3>
        \\  <p>Description</p>
        \\</a>
    ,
        \\
        \\### Title
        \\
        \\Description
        \\[Docs](https://example.com/)
        \\
    );
}

test "browser.markdown: block link with title" {
    try testMarkdownHTML(
        \\<a href="https://example.com" title="Docs">
        \\  <h3>Title</h3>
        \\  <p>Description</p>
        \\</a>
    ,
        \\
        \\### Title
        \\
        \\Description
        \\[Docs](https://example.com/)
        \\
    );
}

test "browser.markdown: inline link" {
    try testMarkdownHTML(
        \\<p>Visit <a href="https://example.com">Example</a>.</p>
    ,
        \\
        \\Visit [Example](https://example.com/).
        \\
    );
}

test "browser.markdown: standalone anchors" {
    // Inside main, with whitespace between anchors -> treated as blocks
    try testMarkdownHTML(
        \\<main>
        \\  <a href="1">Link 1</a>
        \\  <a href="2">Link 2</a>
        \\</main>
    ,
        \\[Link 1](http://localhost/1)
        \\[Link 2](http://localhost/2)
        \\
    );
}

test "browser.markdown: mixed anchors in main" {
    // Anchors surrounded by text should remain inline
    try testMarkdownHTML(
        \\<main>
        \\  Welcome <a href="1">Link 1</a>.
        \\</main>
    ,
        \\Welcome [Link 1](http://localhost/1). 
        \\
    );
}

test "browser.markdown: skip empty links" {
    try testMarkdownHTML(
        \\<a href="/"></a>
        \\<a href="/"><svg></svg></a>
    ,
        \\[](http://localhost/)
        \\[](http://localhost/)
        \\
    );
}

test "browser.markdown: resolve links" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    frame.url = "https://example.com/a/index.html";

    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<a href="b">Link</a>
        \\<img src="../c.png" alt="Img">
        \\<a href="/my page">Space</a>
    );

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try dump(.{ .root = div.asNode() }, .{}, &aw.writer, frame);

    try testing.expectString(
        \\[Link](https://example.com/a/b)
        \\![Img](https://example.com/c.png) 
        \\[Space](https://example.com/my%20page)
        \\
    , aw.written());
}

test "browser.markdown: anchor fallback label" {
    try testMarkdownHTML(
        \\<a href="/discord" aria-label="Discord Server"><svg></svg></a>
    , "[Discord Server](http://localhost/discord)\n");

    try testMarkdownHTML(
        \\<a href="/search" title="Search Site"><svg></svg></a>
    , "[Search Site](http://localhost/search)\n");

    try testMarkdownHTML(
        \\<a href="/no-label"><svg></svg></a>
    , "[](http://localhost/no-label)\n");
}

test "browser.markdown: anchor without href is plain text" {
    try testMarkdownHTML(
        \\<p>Read the <a class="term">glossary</a> first.</p>
    , "\nRead the glossary first.\n");

    try testMarkdownHTML(
        \\<nav><a class="x">Home</a><a class="x"><b>About</b></a></nav>
    , "Home\n**About**\n");

    try testMarkdownHTML(
        \\<a aria-label="Menu"><svg></svg></a>
    , "");
}

test "browser.markdown: inline aria-hidden is cut, block containers kept" {
    try testMarkdownHTML(
        \\<p>before</p>
        \\<p style="display:none">inline</p>
        \\<div hidden><p>attribute</p></div>
        \\<p aria-hidden="true">aria</p>
        \\<span aria-hidden="TRUE">aria caps</span>
        \\<span style="display:inline-block" aria-hidden="true">icon lig</span>
        \\<div aria-hidden="true"><span>kept child</span></div>
        \\<p aria-hidden="false">aria false</p>
        \\<details><summary>Summary</summary><p>collapsed</p></details><dialog><p>closed dialog</p></dialog><p>after</p>
    ,
        \\
        \\before
        \\
        \\aria
        \\kept child
        \\
        \\aria false
        \\Summary
        \\
        \\after
        \\
    );
}

test "browser.markdown: inline aria-hidden holding a block is kept" {
    try testMarkdownHTML(
        \\<x-root aria-hidden="true"><h1>Shop</h1></x-root>
        \\<x-root aria-hidden="true"><x-page><p>nested</p></x-page></x-root>
        \\<span aria-hidden="true"><div>wrapped</div></span>
    ,
        \\
        \\# Shop
        \\
        \\nested
        \\wrapped
        \\
    );
}

test "browser.markdown: inline aria-hidden with no rendered block is cut" {
    try testMarkdownHTML(
        \\<p>before</p>
        \\<span aria-hidden="true"><div style="display:none">hidden block</div>icon</span>
        \\<span aria-hidden="true"><svg><foreignObject><div>in svg</div></foreignObject></svg>glyph</span>
        \\<span aria-hidden="true"><b>nested</b> inline</span>
        \\<p>after</p>
    ,
        \\
        \\before
        \\
        \\after
        \\
    );
}

test "browser.markdown: inline aria-hidden shadow host follows its flat tree" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    frame.url = "http://localhost/";

    const doc = frame.window._document;
    const host = try doc.createElement("div", null, frame);
    try host.setHTMLUnsafe(
        \\<x-app aria-hidden="true"><template shadowrootmode="open"><p>shadow block</p></template></x-app>
        \\<x-icon aria-hidden="true"><template shadowrootmode="open"><span>star</span></template></x-icon>
    , null, frame);

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try dump(.{ .root = host.asNode() }, .{}, &aw.writer, frame);

    try testing.expectString("\nshadow block\n", aw.written());
}

test "browser.markdown: with_frames includes nested iframe content" {
    var page = try testing.pageTest("dump_frames.html", .{});
    defer page.close();
    const frame = page.frame().?;

    var without: std.Io.Writer.Allocating = .init(testing.allocator);
    defer without.deinit();
    try dump(.{ .root = frame.window._document.asNode() }, .{}, &without.writer, frame);
    try testing.expect(std.mem.find(u8, without.written(), "before") != null);
    try testing.expect(std.mem.find(u8, without.written(), "inner") == null);
    try testing.expect(std.mem.find(u8, without.written(), "deep") == null);

    var with: std.Io.Writer.Allocating = .init(testing.allocator);
    defer with.deinit();
    try dump(.{ .root = frame.window._document.asNode() }, .{ .with_frames = true }, &with.writer, frame);
    try testing.expect(std.mem.find(u8, with.written(), "before") != null);
    try testing.expect(std.mem.find(u8, with.written(), "inner") != null);
    try testing.expect(std.mem.find(u8, with.written(), "**deep**") != null);
    try testing.expect(std.mem.find(u8, with.written(), "after") != null);
    try testing.expect(std.mem.find(u8, with.written(), "ignored") == null);
}

test "browser.markdown: with_frames keeps a table row whole and skips a hidden iframe" {
    var page = try testing.pageTest("dump_frames_styled.html", .{});
    defer page.close();
    const frame = page.frame().?;

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try dump(.{ .root = frame.window._document.asNode() }, .{ .with_frames = true }, &aw.writer, frame);
    try testing.expectString(
        \\
        \\## cell
        \\
        \\two
        \\[link](https://frame.example/dir/page)
        \\
        \\| A | B |
        \\|---|---|
        \\| x  ## head one two y | z |
        \\
    , aw.written());
}

test "browser.markdown: aria-labelledby and aria-label recover text cut by aria-hidden" {
    try testMarkdownHTML(
        \\<p>Standard King Room</p>
        \\<div role="group" aria-labelledby="price"><span aria-hidden="true">EUR 287</span><span id="price" aria-hidden="true">Current price EUR 287</span></div>
        \\<p>Includes taxes and fees</p>
    ,
        \\
        \\Standard King Room
        \\Current price EUR 287
        \\
        \\Includes taxes and fees
        \\
    );

    try testMarkdownHTML(
        \\<p>Standard King Room</p>
        \\<div role="group" aria-label="Current price EUR 287"><span aria-hidden="true">EUR 287</span></div>
        \\<p>Includes taxes and fees</p>
    ,
        \\
        \\Standard King Room
        \\Current price EUR 287
        \\
        \\Includes taxes and fees
        \\
    );

    // Text that doesn't paint has no label to recover.
    try testMarkdownHTML(
        \\<p>before</p>
        \\<div style="content-visibility: hidden" aria-label="skipped"><span aria-hidden="true">x</span></div>
        \\<div aria-label="skipped child"><span aria-hidden="true" style="content-visibility: hidden; display: inline-block">x</span></div>
        \\<div aria-label="invisible"><span aria-hidden="true" style="visibility: hidden">x</span></div>
        \\<div aria-label="visible again"><span aria-hidden="true" style="visibility: hidden">x<i style="visibility: visible">y</i></span></div>
    ,
        \\
        \\before
        \\visible again
        \\
    );

    // When the referenced label is not aria-hidden, render it once with no duplication.
    try testMarkdownHTML(
        \\<div role="group" aria-labelledby="p2"><span aria-hidden="true">EUR 287</span><span id="p2">Current price EUR 287</span></div>
    ,
        \\Current price EUR 287
        \\
    );
}

test "browser.markdown: aria-label recovers text in an aria-hidden shadow host" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const div = try frame.window._document.createElement("div", null, frame);
    try div.setHTMLUnsafe(
        \\<div aria-label="EUR 287"><x-price aria-hidden="true"><template shadowrootmode="open"><span>287</span></template></x-price></div>
    , null, frame);

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try dump(.{ .root = div.asNode() }, .{}, &aw.writer, frame);
    try testing.expectString("EUR 287\n", aw.written());
}

test "browser.markdown: stylesheet display:none is skipped" {
    var page = try testing.pageTest("dump.html", .{});
    defer page.close();
    const frame = page.frame().?;

    var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    try dump(.{ .root = frame.window._document.asNode() }, .{}, &aw.writer, frame);

    try testing.expectString(
        \\
        \\# Title
        \\![]()
        \\
        \\visible & well
        \\
    , aw.written());
}

test "browser.markdown: anchor with only hidden content falls back to label" {
    try testMarkdownHTML(
        \\<a href="/x" aria-label="Label"><span hidden>secret</span></a>
    , "[Label](http://localhost/x)\n");
    try testMarkdownHTML(
        \\<a href="/x" aria-label="Label"><span style="visibility:hidden">secret</span></a>
    , "[Label](http://localhost/x)\n");
}

test "browser.markdown: visibility:hidden is omitted, visibility:visible descendants render" {
    try testMarkdownHTML(
        \\<p>Visible text</p><p style="visibility:hidden">Should not appear (visibility: hidden)</p><p style="display:none">Should not appear (display: none)</p>
    , "\nVisible text\n");

    // Collapsed menu structure: no list markers, links, checkboxes, images, or blank lines.
    try testMarkdownHTML(
        \\<p>Before</p>
        \\<div style="visibility:hidden">
        \\  <h2>Menu</h2>
        \\  <input type="checkbox">
        \\  <img src="/logo.png" alt="Logo">
        \\  <ul><li><a href="/main">Main page</a></li><li><a href="/about" aria-label="About"></a></li></ul>
        \\  <hr>
        \\</div>
        \\<p>After</p>
    , "\nBefore\n\nAfter\n");

    // visibility:collapse behaves like hidden; visibility:visible re-enables rendering.
    try testMarkdownHTML(
        \\<div style="visibility:hidden">gone<p style="visibility:visible">back</p>still gone</div>
        \\<p style="visibility:collapse">collapsed</p>
    , "\nback\n");

    try testMarkdownHTML(
        \\<p>a <span style="visibility:hidden">skip <b style="visibility:visible">shown</b> skip</span> c</p>
    , "\na **shown** c\n");

    // Visible anchor wrapping hidden text with a visible descendant.
    try testMarkdownHTML(
        \\<a href="/x"><span style="visibility:hidden">skip <b style="visibility:visible">real</b></span></a>
    , "[**real**](http://localhost/x)\n");

    // Inline code ignores visibility:hidden spans when checking emptiness, backtick runs, and sole link.
    try testMarkdownHTML(
        \\<p>before <code><span style="visibility:hidden">secret</span></code> after</p>
        \\<p><code><span style="visibility:hidden">skip</span><a href="/y">ok</a></code></p>
        \\<p><code>foo <span style="visibility:hidden">``bar``</span> baz</code></p>
    , "\nbefore  after\n\n[`ok`](http://localhost/y)\n\n`foo  baz`\n");

    // Hidden table cells keep their column slots; all-hidden rows and tables emit nothing.
    try testMarkdownHTML(
        \\<table>
        \\  <tr><th>A</th><th>B</th><th>C</th></tr>
        \\  <tr><td>1</td><td style="visibility:hidden">2</td><td>3</td></tr>
        \\  <tr style="visibility:hidden"><td>4</td><td>5</td><td>6</td></tr>
        \\  <tr style="visibility:hidden"><td>7</td><td style="visibility:visible">8</td><td>9</td></tr>
        \\</table>
        \\<div style="visibility:hidden"><table><tr><td>gone</td></tr></table></div>
        \\<table style="visibility:hidden"><tr><td><input type="checkbox" style="visibility:visible"></td></tr></table>
    ,
        \\
        \\| A | B | C |
        \\|---|---|---|
        \\| 1 |  | 3 |
        \\|  | 8 |  |
        \\
        \\| [ ]  |
        \\|---|
        \\
    );

    // A hidden <br> still breaks the line between visible text, without adding blank lines when nothing precedes it.
    try testMarkdownHTML(
        \\<p>line1<br style="visibility:hidden">line2</p>
        \\<div style="visibility:hidden">a<br>b<br>c</div>
        \\<table><tr><td>x<br style="visibility:hidden">y</td></tr></table>
    , "\nline1\nline2\n\n| x y |\n|---|\n");

    // Hidden blocks keep block boundaries, <pre> keeps its fence/whitespace for visible descendants,
    // and hidden lists/items keep nesting depth and <ol> numbering.
    try testMarkdownHTML(
        \\<span>a</span><div style="visibility:hidden"><span style="visibility:visible">b</span></div><span>c</span>
    , "a\nb\nc\n");
    try testMarkdownHTML(
        \\<p>a</p><p style="visibility:hidden"><span style="visibility:visible">b</span></p><p>c</p>
    , "\na\n\nb\n\nc\n");
    try testMarkdownHTML(
        \\<pre style="visibility:hidden">all hidden</pre>
        \\<pre style="visibility:hidden">skip<span style="visibility:visible">  a  b
        \\  c</span></pre>
    ,
        \\
        \\```
        \\  a  b
        \\  c
        \\```
        \\
    );
    try testMarkdownHTML(
        \\<ol><li>one</li><li style="visibility:hidden">two</li><li>three</li></ol>
        \\<ul style="visibility:hidden"><li>x<ul style="visibility:hidden"><li style="visibility:visible">nested</li></ul></li></ul>
    , "1. one\n3. three\n  - nested\n");
}

test "browser.markdown: stylesheet visibility:hidden is skipped" {
    const page = try testing.test_session.createPage();
    defer page.close();
    try page.navigate(
        "data:text/html,<style>.dropdown{visibility:hidden}.dropdown .shown{visibility:visible}</style>" ++
            "<p>Article</p><div class=dropdown><ul><li><a href=http://localhost/menu>Menu</a></li></ul><p class=shown>Open</p></div>",
        .{},
    );
    try testing.waitForFrame();
    const frame = page.frame().?;

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try dump(.{ .root = frame.document.asNode() }, .{}, &aw.writer, frame);

    try testing.expectString("\nArticle\n\nOpen\n", aw.written());
}

test "browser.markdown: visibility:hidden across shadow slot" {
    try testMarkdownShadow(
        \\hidden light text<span style="visibility:visible">shown light</span>
    ,
        \\<div style="visibility:hidden"><slot></slot></div>
    , "shown light\n");
}

test "browser.markdown: scoped dump of a hidden subtree still renders it" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    frame.url = "http://localhost/";

    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<div id="modal" style="display:none"><p>dialog text</p><p hidden>nested hidden</p></div>
    );
    const modal = div.asNode().firstChild().?;

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try dump(.{ .root = modal }, .{}, &aw.writer, frame);

    try testing.expectString("\ndialog text\n", aw.written());
}

test "browser.markdown: strip.ui drops images and other visual elements" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    frame.url = "http://localhost/";

    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), "<p>Text <img src=\"a.png\" alt=\"A\"> more<canvas>fallback</canvas></p>");

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try dump(.{ .root = div.asNode(), .strip = .{ .ui = true } }, .{}, &aw.writer, frame);

    try testing.expectString("\nText  more\n", aw.written());
}

test "browser.markdown: strip.shell drops page chrome" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    frame.url = "http://localhost/";

    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), "<nav><a href=\"/\">Home</a></nav><main><p>Body</p></main><footer>Legal</footer>");

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try dump(.{ .root = div.asNode(), .strip = .{ .shell = true } }, .{}, &aw.writer, frame);

    try testing.expectString("\nBody\n", aw.written());
}

test "browser.markdown: max_bytes leaves output untouched when under cap" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    frame.url = "http://localhost/";

    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), "<p>Short</p>");

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try dump(.{ .root = div.asNode() }, .{ .max_bytes = 1024 }, &aw.writer, frame);

    try testing.expectString("\nShort\n", aw.written());
}

test "browser.markdown: max_bytes truncates with marker" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    frame.url = "http://localhost/";

    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), "<p>" ++ (repeat("AAAA ", 100)) ++ "</p>");

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try dump(.{ .root = div.asNode() }, .{ .max_bytes = 50 }, &aw.writer, frame);

    const out = aw.written();
    try testing.expect(std.mem.endsWith(u8, out, "[truncated]\n"));
    try testing.expect(out.len <= 50 + truncation_marker.len);
}

test "browser.markdown: a text/markdown document is written as-is" {
    var page = try testing.pageTest("markdown_source.md", .{});
    defer page.close();
    const frame = page.frame().?;
    const source = @embedFile("tests/markdown_source.md");

    var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    try dump(.{ .root = frame.window._document.asNode() }, .{}, &aw.writer, frame);
    try testing.expectString(source, aw.written());

    var capped: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    try dump(.{ .root = frame.window._document.asNode() }, .{ .max_bytes = 7 }, &capped.writer, frame);
    try testing.expectString("# Title" ++ truncation_marker, capped.written());
}

test "browser.markdown: a text/markdown document keeps its leading newlines" {
    var page = try testing.pageTest("markdown_leading_blank.md", .{});
    defer page.close();
    const frame = page.frame().?;

    var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    try dump(.{ .root = frame.window._document.asNode() }, .{}, &aw.writer, frame);
    try testing.expectString(@embedFile("tests/markdown_leading_blank.md"), aw.written());
}

test "browser.markdown: text/plain is written as-is only as a followed alternate" {
    var page = try testing.pageTest("markdown_source.txt", .{});
    defer page.close();
    const frame = page.frame().?;
    const source = @embedFile("tests/markdown_source.txt");

    // Plain text loaded directly isn't necessarily markdown: it stays fenced.
    var direct: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    try dump(.{ .root = frame.window._document.asNode() }, .{}, &direct.writer, frame);
    try testing.expect(std.mem.find(u8, direct.written(), "```") != null);
    try testing.expect(!std.mem.eql(u8, direct.written(), source));

    var followed: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    try dumpAlternate(frame, null, &followed.writer);
    try testing.expectString(source, followed.written());
}

test "browser.markdown: alternateUrl" {
    {
        var page = try testing.pageTest("markdown_alternate.html", .{});
        defer page.close();
        const url = try alternateUrl(testing.arena_allocator, page.frame().?);
        try testing.expectString("http://127.0.0.1:9582/src/browser/tests/markdown_source.md", url.?);
    }
    {
        // Only http(s): a page can't point the reader at a local file.
        var page = try testing.pageTest("markdown_alternate_file.html", .{});
        defer page.close();
        try testing.expect(try alternateUrl(testing.arena_allocator, page.frame().?) == null);
    }
    {
        var page = try testing.pageTest("markdown_flex.html", .{});
        defer page.close();
        try testing.expect(try alternateUrl(testing.arena_allocator, page.frame().?) == null);
    }
}

// Builds a shadow host <div>, populates its light DOM with `light` and its
// (open) shadow tree with `shadow`, then dumps the host. Declarative shadow DOM
// parsing isn't implemented, so the shadow tree is attached imperatively.
fn testMarkdownShadow(light: []const u8, shadow: []const u8, expected: []const u8) !void {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    frame.url = "http://localhost/";

    const doc = frame.window._document;

    const host = try doc.createElement("div", null, frame);
    if (light.len > 0) {
        try Frame.parse.htmlAsChildren(frame, host.asNode(), light);
    }

    const sr = try host.attachShadow(.{ .mode = .open }, frame);
    try Frame.parse.htmlAsChildren(frame, sr.asNode(), shadow);

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try dump(.{ .root = host.asNode() }, .{}, &aw.writer, frame);

    try testing.expectString(expected, aw.written());
}

test "browser.markdown: shadow content is pierced" {
    try testMarkdownShadow("", "Shadow content", "Shadow content\n");
}

test "browser.markdown: slot projects assigned light DOM" {
    // The slotted <span> renders at the slot's position in the shadow tree
    // (inside the <h2>), and not a second time at its light-DOM position.
    try testMarkdownShadow(
        \\<span slot="title">Slotted</span>
    ,
        \\<h2><slot name="title"></slot></h2>
    , "\n## Slotted\n");
}

test "browser.markdown: unassigned light DOM is omitted" {
    // Light DOM is visible only through a <slot>; with no matching slot the
    // light <p> must not appear — only the shadow tree's content does.
    try testMarkdownShadow(
        \\<p>orphan</p>
    ,
        \\<div>only shadow</div>
    , "only shadow\n");
}

test "browser.markdown: slot fallback content when nothing assigned" {
    try testMarkdownShadow("",
        \\<slot name="x">Default text</slot>
    , "Default text\n");
}

// End-to-end: a declarative shadow root (parsed via setHTMLUnsafe) is attached
// as a real shadow tree, and markdown's composed-tree piercing then renders it.
test "browser.markdown: declarative shadow DOM renders through piercing" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    frame.url = "http://localhost/";

    const doc = frame.window._document;
    const host = try doc.createElement("div", null, frame);
    try host.setHTMLUnsafe(
        \\<div><template shadowrootmode="open"><p>shadow content</p></template></div>
    , null, frame);

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try dump(.{ .root = host.asNode() }, .{}, &aw.writer, frame);

    try testing.expectString("\nshadow content\n", aw.written());
}

test "browser.markdown: deep nesting doesn't overflow the native stack" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const depth = 50_000;
    const doc = frame.window._document;
    var top = (try doc.createElement("i", null, frame)).asNode();
    for (1..depth) |_| {
        const parent = (try doc.createElement("i", null, frame)).asNode();
        _ = try parent.appendChild(top, frame);
        top = parent;
    }

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try dump(.{ .root = top }, .{}, &aw.writer, frame);

    // Every <i> opens and closes with a '*', then dump's trailing newline.
    try testing.expectEqual(depth * 2 + 1, aw.written().len);
    try testing.expectString("**", aw.written()[0..2]);
}
