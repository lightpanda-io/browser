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

// document.execCommand and the queryCommand* methods.
// https://w3c.github.io/editing/docs/execCommand/
//
// A command is supported only once it does what Chrome does, events included:
// a caller that gets true skips its fallback. Every other command is
// unsupported, which the spec answers with false (or "" for the value), not an
// exception.

const std = @import("std");
const lp = @import("lightpanda");

const Frame = @import("../Frame.zig");
const Node = @import("../webapi/Node.zig");
const Range = @import("../webapi/Range.zig");
const Element = @import("../webapi/Element.zig");
const Document = @import("../webapi/Document.zig");
const EventTarget = @import("../webapi/EventTarget.zig");
const DataTransfer = @import("../webapi/DataTransfer.zig");
const ClipboardEvent = @import("../webapi/event/ClipboardEvent.zig");
const InputEvent = @import("../webapi/event/InputEvent.zig");
const user_input = @import("user_input.zig");
const inline_format = @import("inline_format.zig");

const Format = inline_format.Format;

const log = lp.log;

// Per-document options for other commands, set by styleWithCSS, useCSS and
// defaultParagraphSeparator.
pub const Settings = struct {
    // format with inline style rather than element, "style=font-weight: bold"
    // vs <b>..</b>
    css: bool = false,

    // the block insertParagraph makes when there's none to split
    paragraph_separator: enum { div, p } = .div,
};

const Command = enum {
    styleWithCSS,
    useCSS,
    defaultParagraphSeparator,
    insertText,
    delete,
    forwardDelete,
    selectAll,
    insertLineBreak,
    insertParagraph,
    formatBlock,
    copy,
    cut,
    bold,
    italic,
    underline,
    strikeThrough,
    // No paste: Chrome only lets extensions read the clipboard this way, a
    // page gets false. A real paste is Ctrl+V.

    // Command names are ASCII case-insensitive.
    fn parse(name: []const u8) ?Command {
        const info = @typeInfo(Command).@"enum";
        inline for (info.field_names, info.field_values) |field_name, field_value| {
            if (std.ascii.eqlIgnoreCase(field_name, name)) {
                return @fromBackingInt(@intCast(field_value));
            }
        }
        return null;
    }

    fn format(self: Command) ?Format {
        return switch (self) {
            .bold => .bold,
            .italic => .italic,
            .underline => .underline,
            .strikeThrough => .strike_through,
            else => null,
        };
    }
};

pub fn exec(doc: *Document, name: []const u8, value: []const u8) !bool {
    const command = Command.parse(name) orelse {
        log.info(.not_implemented, "document.execCommand", .{ .command = name });
        return false;
    };
    const frame = doc._frame orelse return false;
    if (doc._exec_command_running) {
        return false;
    }
    doc._exec_command_running = true;
    defer doc._exec_command_running = false;

    const settings = &doc._exec_command_settings;
    return switch (command) {
        .styleWithCSS => {
            settings.css = !std.ascii.eqlIgnoreCase(value, "false");
            return true;
        },
        .useCSS => {
            settings.css = std.ascii.eqlIgnoreCase(value, "false");
            return true;
        },
        .defaultParagraphSeparator => {
            if (std.ascii.eqlIgnoreCase(value, "div")) {
                settings.paragraph_separator = .div;
            } else if (std.ascii.eqlIgnoreCase(value, "p")) {
                settings.paragraph_separator = .p;
            }
            // Yes, ignore any other value, but still return true.
            return true;
        },
        .insertText => insertText(frame, value),
        .delete => delete(frame, false),
        .forwardDelete => delete(frame, true),
        .selectAll => {
            try user_input.selectAll(frame);
            return true;
        },
        .insertLineBreak => insertLineBreak(frame),
        .insertParagraph => insertParagraph(frame),
        .formatBlock => formatBlock(frame, value),
        .copy => copyOrCut(frame, .copy),
        .cut => copyOrCut(frame, .cut),
        .bold, .italic, .underline, .strikeThrough => formatSelection(frame, command.format().?),
    };
}

pub fn isSupported(doc: *const Document, name: []const u8) bool {
    return doc._frame != null and Command.parse(name) != null;
}

pub fn isEnabled(doc: *Document, name: []const u8) bool {
    if (doc._frame == null) {
        return false;
    }
    const command = Command.parse(name) orelse return false;
    return switch (command) {
        .insertText, .delete, .forwardDelete => editTarget(doc) != null,
        .insertLineBreak, .insertParagraph => {
            const target = editTarget(doc) orelse return false;
            return switch (target) {
                .host => |host| user_input.selectionEditableIn(host, doc),
                .input, .textarea => true,
            };
        },
        inline .copy, .cut => |c| {
            const source = copySource(doc) orelse return false;
            if (isPassword(source) or source.collapsed()) {
                return false;
            }
            return c == .copy or source.editable(doc);
        },
        .bold, .italic, .underline, .strikeThrough, .formatBlock => formatHost(doc) != null,
        .selectAll, .styleWithCSS, .useCSS, .defaultParagraphSeparator => true,
    };
}

pub fn queryState(doc: *Document, name: []const u8) bool {
    const frame = doc._frame orelse return false;
    const command = Command.parse(name) orelse return false;
    if (command.format()) |format| {
        return formatState(frame, format).all;
    }
    return switch (command) {
        .styleWithCSS => doc._exec_command_settings.css,
        else => false,
    };
}

pub fn queryIndeterm(doc: *Document, name: []const u8) bool {
    const frame = doc._frame orelse return false;
    const command = Command.parse(name) orelse return false;
    const format = command.format() orelse return false;
    const state = formatState(frame, format);
    return state.any and !state.all;
}

pub fn queryValue(doc: *Document, name: []const u8) []const u8 {
    const frame = doc._frame orelse return "";
    const command = Command.parse(name) orelse return "";
    if (command.format()) |format| {
        // Chrome's, where the spec has ""
        return if (formatState(frame, format).all) "true" else "false";
    }
    return switch (command) {
        .defaultParagraphSeparator => @tagName(doc._exec_command_settings.paragraph_separator),
        .formatBlock => formatBlockValue(frame),
        else => "",
    };
}

const EditTarget = union(enum) {
    input: *Element.Html.Input,
    textarea: *Element.Html.TextArea,
    host: *Element,
};

fn editTarget(doc: *Document) ?EditTarget {
    const active = doc._active_element;
    if (active) |el| {
        if (el.is(Element.Html.Input)) |input| {
            if (input.acceptsTextEntry() == false or user_input.acceptsEdit(el) == false) {
                return null;
            }
            return .{ .input = input };
        }
        if (el.is(Element.Html.TextArea)) |textarea| {
            if (user_input.acceptsEdit(el) == false) {
                return null;
            }
            return .{ .textarea = textarea };
        }
    }

    if (doc._selection._range) |range| {
        const node = range.asAbstractRange().getStartContainer();
        if (node.is(Element) orelse node.parentElement()) |el| {
            if (el.isEditable()) {
                if (user_input.outermostEditingHost(el)) |host| {
                    return .{ .host = host };
                }
            }
        }
    }

    const el = active orelse return null;
    if (el.isEditable() == false) {
        return null;
    }
    const host = user_input.outermostEditingHost(el) orelse return null;
    return .{ .host = host };
}

// Unlike typed text, no beforeinput or textInput: just the edit and input.
fn insertText(frame: *Frame, text: []const u8) !bool {
    const target = editTarget(frame.document) orelse return false;
    if (text.len == 0 and isCollapsed(frame.document, target)) {
        // nothing to replace and nothing to insert
        return true;
    }

    switch (target) {
        .input => |input| {
            // a single-line control turns line breaks into spaces
            const scratch = try frame.getArena("execCommand.insertText");
            defer scratch.release();
            const line = try scratch.allocator().dupe(u8, text);
            std.mem.replaceScalar(u8, line, '\n', ' ');
            try input.rememberValueBeforeEdit(frame);
            try input.innerInsert(line, line, "insertText", frame);
        },
        .textarea => |textarea| {
            try textarea.rememberValueBeforeEdit(frame);
            var it = std.mem.splitScalar(u8, text, '\n');
            if (it.next()) |line| {
                if (line.len > 0) {
                    try textarea.innerInsert(line, line, "insertText", frame);
                }
            }
            while (it.next()) |line| {
                try textarea.innerInsert("\n", null, "insertText", frame);
                if (line.len > 0) {
                    try textarea.innerInsert(line, line, "insertText", frame);
                }
            }
        },
        .host => |host| {
            if (std.mem.indexOfScalar(u8, text, '\n') != null) {
                // Chrome splits the block at a line break, which needs an editing
                // pipeline. Safer to refuse (return false) and hope the caller
                // has a fallback when we return false.
                log.info(.not_implemented, "execCommand.insertText", .{ .line_break = true });
                return false;
            }
            if (selectionInSelect(frame.document)) {
                return false;
            }
            try user_input.insertAtSelection(frame, host, text);
        },
    }
    return true;
}

// Like typed Backspace or Delete, with no beforeinput: just the edit and input.
// At either end of the content there's nothing to delete; that still succeeds,
// with no event.
fn delete(frame: *Frame, forward: bool) !bool {
    const target = editTarget(frame.document) orelse return false;
    const input_type = if (forward) "deleteContentForward" else "deleteContentBackward";
    switch (target) {
        inline .input, .textarea => |ctl| {
            try ctl.rememberValueBeforeEdit(frame);
            try ctl.innerDelete(forward, input_type, frame);
        },
        .host => |host| {
            if (selectionInSelect(frame.document)) {
                return false;
            }
            if (try user_input.deleteAtSelection(frame, host, forward, input_type) == false) {
                // Chrome merges blocks, deletes a <br>, an image, ...
                log.info(.not_implemented, "execCommand.delete", .{ .forward = forward });
                return false;
            }
        },
    }
    return true;
}

// Like Shift+Enter, with no beforeinput: just the edit and input.
fn insertLineBreak(frame: *Frame) !bool {
    const target = editTarget(frame.document) orelse return false;
    switch (target) {
        // a single-line control has nowhere to put it, yet it succeeds
        .input => {},
        .textarea => |textarea| {
            try textarea.rememberValueBeforeEdit(frame);
            try textarea.innerInsert("\n", null, "insertLineBreak", frame);
        },
        .host => |host| {
            if (selectionInSelect(frame.document)) {
                return false;
            }
            if (try user_input.insertLineBreakAtSelection(frame, host, "insertLineBreak") == false) {
                // Chrome merges blocks for a selection across them
                log.info(.not_implemented, "execCommand.insertLineBreak", .{});
                return false;
            }
        },
    }
    return true;
}

// Like Enter. No `beforeinput`, just edit the input
fn insertParagraph(frame: *Frame) !bool {
    const target = editTarget(frame.document) orelse return false;
    switch (target) {
        .input => {}, // does nothing except succeeds
        .textarea => |textarea| {
            try textarea.rememberValueBeforeEdit(frame);
            try textarea.innerInsert("\n", null, "insertParagraph", frame);
        },
        .host => |host| {
            if (selectionInSelect(frame.document)) {
                return false;
            }
            if (try user_input.insertParagraphAtSelection(frame, host) == false) {
                log.info(.not_implemented, "execCommand.insertParagraph", .{});
                return false;
            }
        },
    }
    return true;
}

fn selectionInSelect(doc: *Document) bool {
    const range = doc._selection._range orelse return false;
    const abstract = range.asAbstractRange();
    return inSelect(abstract.getStartContainer()) or inSelect(abstract.getEndContainer());
}

// Edits never land inside a <select>, no mater the selection.
fn inSelect(node: *Node) bool {
    var current: ?*Node = node;
    while (current) |n| : (current = n.parentNode()) {
        const el = n.is(Element) orelse continue;
        if (el.is(Element.Html.Select) != null or el.is(Element.Html.Option) != null or el.is(Element.Html.OptGroup) != null) {
            return true;
        }
    }
    return false;
}

fn isCollapsed(doc: *Document, target: EditTarget) bool {
    return switch (target) {
        inline .input, .textarea => |ctl| ctl._selection_start == ctl._selection_end,
        .host => {
            const range = doc._selection._range orelse return true;
            return range.asAbstractRange().getCollapsed();
        },
    };
}

// Where copy and cut take the selected text from: the focused text control,
// else the document's selection. Chrome's selection stays put when focus moves
// to something without text, a button say.
const CopySource = union(enum) {
    input: *Element.Html.Input,
    textarea: *Element.Html.TextArea,
    range: *Range,

    fn collapsed(self: CopySource) bool {
        return switch (self) {
            inline .input, .textarea => |ctl| ctl._selection_start == ctl._selection_end,
            .range => |range| range.asAbstractRange().getCollapsed(),
        };
    }

    fn editable(self: CopySource, doc: *Document) bool {
        return switch (self) {
            inline .input, .textarea => |ctl| user_input.acceptsEdit(ctl.asElement()),
            .range => self.editingHost(doc) != null,
        };
    }

    // For a document selection, the host a cut deletes it from.
    fn editingHost(self: CopySource, doc: *Document) ?*Element {
        if (self != .range or selectionInSelect(doc)) {
            return null;
        }
        const node = self.range.asAbstractRange().getStartContainer();
        const el = node.is(Element) orelse node.parentElement() orelse return null;
        if (el.isEditable() == false) {
            return null;
        }
        const host = user_input.outermostEditingHost(el) orelse return null;
        return if (user_input.selectionEditableIn(host, doc)) host else null;
    }

    fn text(self: CopySource, frame: *Frame) ![]const u8 {
        return switch (self) {
            inline .input, .textarea => |ctl| ctl.selectedText(frame),
            .range => |range| range.toSelectionString(frame),
        };
    }

    // The copy or cut event's target: the control, else where the selection
    // starts.
    fn eventTarget(self: CopySource) ?*EventTarget {
        return switch (self) {
            inline .input, .textarea => |ctl| ctl.asElement().asEventTarget(),
            .range => |range| {
                const node = range.asAbstractRange().getStartContainer();
                const el = node.is(Element) orelse node.parentElement() orelse return null;
                return el.asEventTarget();
            },
        };
    }
};

fn copySource(doc: *Document) ?CopySource {
    if (doc._active_element) |el| {
        if (el.is(Element.Html.Input)) |input| {
            if (input.tracksSelection()) {
                return .{ .input = input };
            }
        } else if (el.is(Element.Html.TextArea)) |textarea| {
            return .{ .textarea = textarea };
        }
    }
    const range = doc._selection._range orelse return null;
    return .{ .range = range };
}

// https://w3c.github.io/clipboard-apis/#fire-a-clipboard-event
// The clipboard is the Browser's, never the system's, the one
// navigator.clipboard reads. Unlike Chrome, no user activation is needed: we
// don't track it, as for writeText.
fn copyOrCut(frame: *Frame, comptime kind: enum { copy, cut }) !bool {
    const doc = frame.document;
    if (isPassword(copySource(doc))) {
        // Chrome: no event, nothing copied, yet it succeeds
        return true;
    }

    const target: *EventTarget = blk: {
        if (copySource(doc)) |source| {
            if (source.eventTarget()) |t| {
                break :blk t;
            }
        }
        if (doc.getBody()) |body| {
            break :blk body.asEventTarget();
        }
        break :blk doc.asEventTarget();
    };

    const browser = frame._session.browser;
    const data_transfer = try DataTransfer.init(frame);
    data_transfer.acquireRef();
    defer data_transfer.releaseRef(frame.page_group);
    data_transfer._effect_allowed = "uninitialized";

    const event = try ClipboardEvent.initTrusted(@tagName(kind), .{
        .bubbles = true,
        .cancelable = true,
        .composed = true,
        .clipboardData = data_transfer,
    }, frame);
    const cancelled = try frame._event_manager.dispatchCancelable(target, event.asEvent());
    if (cancelled and data_transfer._items.items.len > 0) {
        // What the listeners put there: "" when they set no text/plain.
        try browser.setClipboard(try data_transfer.getData("text/plain", frame));
    }
    // A listener keeping clipboardData finds it empty and unchangeable.
    try data_transfer.clearItems(frame);
    data_transfer._mode = .protected;
    if (cancelled) {
        return true;
    }

    // A listener can move focus or the selection: take the text from wherever
    // it is now.
    const source = copySource(doc) orelse return true;
    if (isPassword(source) or source.collapsed()) {
        return true;
    }
    if (kind == .cut and source.editable(doc) == false) {
        // Chrome copies nothing either
        return true;
    }
    try browser.setClipboard(try source.text(frame));
    if (kind == .copy) {
        return true;
    }

    switch (source) {
        inline .input, .textarea => |ctl| {
            try ctl.rememberValueBeforeEdit(frame);
            try ctl.innerDelete(false, "deleteByCut", frame);
        },
        .range => {
            const host = source.editingHost(doc).?;
            if (try user_input.deleteAtSelection(frame, host, false, "deleteByCut") == false) {
                log.info(.not_implemented, "execCommand.cut", .{});
                return false;
            }
        },
    }
    return true;
}

fn isPassword(source: ?CopySource) bool {
    const s = source orelse return false;
    return s == .input and s.input._input_type == .password;
}

// bold, italic, underline and strikeThrough.
// https://w3c.github.io/editing/docs/execCommand/#inline-formatting-commands
//
// A command toggles: when every selected text is already formatted it's
// removed, otherwise it's applied to all of it.

// The editing host formatting applies to: the selection's, in rich editable
// content. A text control can't hold formatting.
fn formatHost(doc: *Document) ?*Element {
    if (doc._active_element) |el| {
        if (el.is(Element.Html.Input) != null or el.is(Element.Html.TextArea) != null) {
            return null;
        }
    }
    const range = doc._selection._range orelse return null;
    if (selectionInSelect(doc)) {
        return null;
    }
    const abstract = range.asAbstractRange();
    const node = abstract.getStartContainer();
    const el = node.is(Element) orelse node.parentElement() orelse return null;
    const end = abstract.getEndContainer();
    const end_el = end.is(Element) orelse end.parentElement() orelse return null;
    if (el.isRichlyEditable() == false or end_el.isRichlyEditable() == false) {
        return null;
    }
    const host = user_input.outermostEditingHost(el) orelse return null;
    return if (user_input.selectionEditableIn(host, doc)) host else null;
}

// Like Chrome, a selection outside editable content has no state, whatever
// its formatting.
fn formatState(frame: *Frame, format: Format) inline_format.State {
    const doc = frame.document;
    const host = formatHost(doc) orelse return .{};
    const range = doc._selection._range.?.asAbstractRange();
    if (range.getCollapsed()) {
        const node, _ = user_input.canonicalCaret(&frame._style_manager, range.getStartContainer(), range.getStartOffset());
        return .{ .all = inline_format.caretState(frame, node, format) };
    }
    return inline_format.rangeState(frame, host, range, format);
}

fn formatSelection(frame: *Frame, format: Format) !bool {
    const doc = frame.document;
    const host = formatHost(doc) orelse return false;
    const on = formatState(frame, format).all == false;
    if (doc._selection._range.?.asAbstractRange().getCollapsed()) {
        // Nothing to format: remember it for the next typed text. No input
        // event, as in Chrome.
        inline_format.setTypingFormat(doc, format, on);
        return true;
    }

    try inline_format.apply(frame, host, format, on);

    const event = try InputEvent.initTrusted(comptime .wrap("input"), .{
        .bubbles = true,
        .composed = true,
        .data = null,
        .inputType = format.inputType(),
    }, frame);
    try frame._event_manager.dispatch(host.asEventTarget(), event.asEvent());
    return true;
}

fn parseFormatBlockTag(raw: []const u8) ?Element.Tag {
    var trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (trimmed.len >= 2 and trimmed[0] == '<' and trimmed[trimmed.len - 1] == '>') {
        trimmed = trimmed[1 .. trimmed.len - 1];
    }
    if (trimmed.len == 0 or trimmed.len > 16) return null;
    var lower_buf: [16]u8 = undefined;
    const lower = std.ascii.lowerString(&lower_buf, trimmed);
    const tag = std.meta.stringToEnum(Element.Tag, lower) orelse return null;
    return if (isFormattableBlock(tag)) tag else null;
}

fn isFormattableBlock(tag: Element.Tag) bool {
    return switch (tag) {
        .address, .article, .aside, .blockquote, .dd, .div, .dl, .dt, .footer, .h1, .h2, .h3, .h4, .h5, .h6, .header, .hgroup, .main, .nav, .p, .pre, .section => true,
        else => false,
    };
}

fn isBlockSeparator(node: *Node) bool {
    const el = node.is(Element) orelse return false;
    return switch (el.getTag()) {
        .address, .article, .aside, .blockquote, .dd, .details, .dialog, .div, .dl, .dt, .fieldset, .figcaption, .figure, .footer, .form, .h1, .h2, .h3, .h4, .h5, .h6, .header, .hgroup, .hr, .li, .main, .nav, .ol, .p, .pre, .section, .table, .ul => true,
        else => false,
    };
}

fn enclosingFormattableBlock(node: *Node, host: *Element) ?*Element {
    const host_node = host.asNode();
    var current: ?*Node = node;
    while (current) |n| : (current = n.parentNode()) {
        if (n == host_node) return null;
        if (n.is(Element)) |el| {
            if (isFormattableBlock(el.getTag())) {
                return el;
            }
        }
    }
    return null;
}

fn formatBlockValue(frame: *Frame) []const u8 {
    const doc = frame.document;
    const host = formatHost(doc) orelse return "";
    const range = (doc._selection._range orelse return "").asAbstractRange();
    const block = enclosingFormattableBlock(range.getStartContainer(), host) orelse return "";
    return @tagName(block.getTag());
}

fn formatBlock(frame: *Frame, value: []const u8) !bool {
    const tag = parseFormatBlockTag(value) orelse return false;
    const doc = frame.document;
    const host = formatHost(doc) orelse return false;
    const selection = &doc._selection;
    const range = (selection._range orelse return false).asAbstractRange();
    const backward = selection._direction == .backward;

    var start_node = range.getStartContainer();
    var start_offset = range.getStartOffset();
    var end_node = range.getEndContainer();
    var end_offset = range.getEndOffset();

    const host_node = host.asNode();
    if (enclosingFormattableBlock(start_node, host)) |block| {
        if (block.getTag() != tag) {
            const parent = block.asNode().parentNode() orelse return false;
            const replacement = (try Frame.node_factory.createElementNS(doc, .html, @tagName(tag), null)).as(Element);
            _ = try parent.insertBefore(replacement.asNode(), block.asNode(), frame);
            while (block.asNode().firstChild()) |child| {
                _ = try replacement.asNode().appendChild(child, frame);
            }
            _ = try parent.removeChild(block.asNode(), frame);
            if (start_node == block.asNode()) start_node = replacement.asNode();
            if (end_node == block.asNode()) end_node = replacement.asNode();
        }
    } else {
        // Find the direct child of `host` containing the caret/start, or wrap
        // contiguous inline/text siblings at the caret position.
        var anchor_child: ?*Node = null;
        if (start_node == host_node) {
            var idx: u32 = 0;
            var cur = host_node.firstChild();
            while (cur) |c| : (cur = c.nextSibling()) {
                if (idx == start_offset) {
                    anchor_child = c;
                    break;
                }
                idx += 1;
            }
            if (anchor_child == null) anchor_child = host_node.lastChild();
        } else {
            var cur: ?*Node = start_node;
            while (cur) |n| : (cur = n.parentNode()) {
                if (n.parentNode() == host_node) {
                    anchor_child = n;
                    break;
                }
            }
        }

        const replacement = (try Frame.node_factory.createElementNS(doc, .html, @tagName(tag), null)).as(Element);
        if (anchor_child) |anchor| {
            if (!isBlockSeparator(anchor)) {
                var run_first = anchor;
                while (run_first.previousSibling()) |prev| {
                    if (isBlockSeparator(prev)) break;
                    run_first = prev;
                }
                var run_last = anchor;
                while (run_last.nextSibling()) |next| {
                    if (isBlockSeparator(next)) break;
                    run_last = next;
                }

                // Count index of run_first among host's children for host-offset remapping.
                var first_idx: u32 = 0;
                var scan = host_node.firstChild();
                while (scan) |s| : (scan = s.nextSibling()) {
                    if (s == run_first) break;
                    first_idx += 1;
                }
                var moved_count: u32 = 0;

                _ = try host_node.insertBefore(replacement.asNode(), run_first, frame);
                var cur: ?*Node = run_first;
                while (cur) |n| {
                    const is_last = n == run_last;
                    const next = n.nextSibling();
                    _ = try replacement.asNode().appendChild(n, frame);
                    moved_count += 1;
                    if (is_last) break;
                    cur = next;
                }

                if (start_node == host_node) {
                    start_node = replacement.asNode();
                    start_offset = @min(start_offset -| first_idx, moved_count);
                }
                if (end_node == host_node) {
                    end_node = replacement.asNode();
                    end_offset = @min(end_offset -| first_idx, moved_count);
                }
            } else {
                _ = try host_node.insertBefore(replacement.asNode(), anchor, frame);
                start_node = replacement.asNode();
                start_offset = 0;
                end_node = replacement.asNode();
                end_offset = 0;
            }
        } else {
            _ = try host_node.appendChild(replacement.asNode(), frame);
            start_node = replacement.asNode();
            start_offset = 0;
            end_node = replacement.asNode();
            end_offset = 0;
        }
    }

    if (backward) {
        try selection.setBaseAndExtent(end_node, end_offset, start_node, start_offset, frame);
    } else {
        try selection.setBaseAndExtent(start_node, start_offset, end_node, end_offset, frame);
    }

    const event = try InputEvent.initTrusted(comptime .wrap("input"), .{
        .bubbles = true,
        .composed = true,
        .data = null,
        .inputType = "formatBlock",
    }, frame);
    try frame._event_manager.dispatch(host.asEventTarget(), event.asEvent());
    return true;
}

const testing = @import("../../testing.zig");
test "WebApi: execCommand copy and cut" {
    const browser = testing.test_session.browser;
    defer {
        browser.clearPermissions();
        browser.allocator.free(browser.clipboard);
        browser.clipboard = "";
    }
    // to read back what was copied
    try browser.setPermission("clipboard-read", .granted);
    try testing.htmlRunner("clipboard_exec_command.html", .{});
}
