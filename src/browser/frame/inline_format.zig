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

// Inline formatting of editable content: bold, italic, underline and
// strikeThrough, for execCommand and for text typed after one of them.
//
// The markup is Chrome's (its ApplyStyleCommand), not the editing draft's:
// <b>, <i>, <u>, <strike>, or with styleWithCSS a style declaration. Turning
// bold or italic off where it comes from something we can't unwrap, a heading
// say, takes a font-weight (or font-style) normal span, in both modes.
//
// Whether text is formatted is read from the elements and their style
// attribute, not from stylesheets: the style manager doesn't resolve fonts.

const std = @import("std");

const Frame = @import("../Frame.zig");
const dump = @import("../dump.zig");
const Node = @import("../webapi/Node.zig");
const Range = @import("../webapi/Range.zig");
const AbstractRange = @import("../webapi/AbstractRange.zig");
const Element = @import("../webapi/Element.zig");
const Document = @import("../webapi/Document.zig");

pub const Format = enum {
    bold,
    italic,
    underline,
    strike_through,

    pub fn inputType(self: Format) []const u8 {
        return switch (self) {
            .bold => "formatBold",
            .italic => "formatItalic",
            .underline => "formatUnderline",
            .strike_through => "formatStrikeThrough",
        };
    }

    // font-weight and font-style are inherited, a nearer element can turn
    // them off. Text decorations add up: an ancestor's can't be undone.
    fn inherited(self: Format) bool {
        return self == .bold or self == .italic;
    }

    fn tag(self: Format) Element.Tag {
        return switch (self) {
            .bold => .b,
            .italic => .i,
            .underline => .u,
            .strike_through => .strike,
        };
    }

    fn property(self: Format) []const u8 {
        return switch (self) {
            .bold => "font-weight",
            .italic => "font-style",
            .underline, .strike_through => "text-decoration-line",
        };
    }

    fn value(self: Format, on: bool) []const u8 {
        return switch (self) {
            .bold => if (on) "bold" else "normal",
            .italic => if (on) "italic" else "normal",
            .underline => "underline",
            .strike_through => "line-through",
        };
    }

    fn style(self: Format) []const u8 {
        return switch (self) {
            .bold => "font-weight: bold;",
            .italic => "font-style: italic;",
            .underline => "text-decoration-line: underline;",
            .strike_through => "text-decoration-line: line-through;",
        };
    }
};

pub const State = struct {
    // every selected text is formatted (and there's at least one)
    all: bool = false,
    // some is
    any: bool = false,
};

// The state of `format` for the selection `range` in `host`. Like Chrome on
// Linux and Windows, and the spec: true when all the text is formatted,
// indeterminate when only some is. (Chrome on macOS looks at the start of the
// selection, and is never indeterminate.)
pub fn rangeState(frame: *Frame, host: *Element, range: *const AbstractRange, format: Format) State {
    const host_node = host.asNode();
    const first, const last = boundaryLeaves(
        host_node,
        range.getStartContainer(),
        range.getStartOffset(),
        range.getEndContainer(),
        range.getEndOffset(),
    ) orelse return .{};
    var state = State{ .all = true };
    var count: usize = 0;
    var node = first;
    while (true) {
        if (isFormattable(frame, host_node, node)) {
            count += 1;
            if (effectiveValue(node, format, frame)) {
                state.any = true;
            } else {
                state.all = false;
            }
        }
        if (node == last) {
            break;
        }
        node = nextNode(node, host_node) orelse break;
    }
    if (count == 0) {
        state.all = false;
    }
    return state;
}

// Whether text typed at a caret in `node` gets `format`.
pub fn caretState(frame: *Frame, node: *Node, format: Format) bool {
    if (pendingTypingStyle(frame.document)) |typing| {
        if (typing.get(format)) |on| {
            return on;
        }
    }
    return effectiveValue(node, format, frame);
}

// Formatting chosen with a collapsed selection, for the text typed next
// there. The values are the Selection's, pending while its range is flagged:
// moving the caret unflags it, text shifting it along doesn't.
pub const TypingStyle = std.EnumArray(Format, ?bool);

// The presentation Chromium carries from a consumed inline run into new
// text. Compare against the surviving parent so inherited editor styles do
// not become redundant markup.
pub const ReplacementStyle = struct {
    formats: TypingStyle = .initFill(null),
    color: ?[]const u8 = null,
    face: ?[]const u8 = null,
    size: ?[]const u8 = null,
    css: []const u8 = "",

    pub fn capture(frame: *Frame, source: *Element, parent: *Element, surviving_suffix: ?*Element) !ReplacementStyle {
        const declaration = @import("../webapi/css/CSSStyleDeclaration.zig");
        const properties = @import("../css/properties.zig");
        const sm = &frame._style_manager;
        try sm.prepareEditingCascade();
        var result: ReplacementStyle = .{};
        var css = std.Io.Writer.Allocating.init(frame.call_arena);
        for (std.enums.values(Format)) |format| {
            const on = replacementFormat(frame, source, format);
            // Upstream insertion carries the formatting difference across
            // the deletion. A property shared by both endpoints drops out.
            if (surviving_suffix) |suffix| {
                if (on == replacementFormat(frame, suffix, format)) continue;
            }
            if (on != replacementFormat(frame, parent, format)) {
                if (!on and format.inherited()) {
                    try css.writer.print("{s}: {s}; ", .{ format.property(), format.value(false) });
                } else result.formats.set(format, on);
            }
        }
        for ([_]properties.Id{ .color, .@"font-family", .@"font-size", .@"font-variant-caps", .@"letter-spacing", .@"text-transform", .@"word-spacing", .@"white-space", .@"background-color" }) |id| {
            const value = declaration.editingValue(frame, source, id);
            if (id == .@"font-size") {
                const size = sm.editingFontSize(source);
                if (size == sm.editingFontSize(parent) or (surviving_suffix != null and size == sm.editingFontSize(surviving_suffix.?))) continue;
            } else if (std.mem.eql(u8, value, declaration.editingValue(frame, parent, id)) or
                (surviving_suffix != null and std.mem.eql(u8, value, declaration.editingValue(frame, surviving_suffix.?, id)))) continue;
            switch (id) {
                .color => {
                    const parsed = try @import("../color.zig").parse(frame.call_arena, value);
                    if (parsed == .value) {
                        var buf = std.Io.Writer.Allocating.init(frame.call_arena);
                        try parsed.value.writeFontColor(&buf.writer);
                        result.color = buf.written();
                    }
                },
                .@"font-family" => {
                    var face = std.Io.Writer.Allocating.init(frame.call_arena);
                    var families = std.mem.splitScalar(u8, value, ',');
                    while (families.next()) |family| {
                        if (face.written().len > 0) try face.writer.writeAll(", ");
                        try face.writer.writeAll(std.mem.trim(u8, family, " \"'"));
                    }
                    result.face = face.written();
                },
                .@"font-size" => {
                    const sizes = std.StaticStringMap([]const u8).initComptime(.{ .{ "x-small", "1" }, .{ "small", "2" }, .{ "medium", "3" }, .{ "large", "4" }, .{ "x-large", "5" }, .{ "xx-large", "6" }, .{ "xxx-large", "7" } });
                    result.size = sizes.get(value);
                    if (result.size == null) try css.writer.print("font-size: {d}px; ", .{sm.editingFontSize(source)});
                },
                else => try css.writer.print("{s}: {s}; ", .{ properties.knownName(id).?, value }),
            }
        }
        if (hasOverline(frame, source) and !hasOverline(frame, parent) and (surviving_suffix == null or !hasOverline(frame, surviving_suffix.?))) try css.writer.writeAll("text-decoration-line: overline; ");
        result.css = std.mem.trimEnd(u8, css.written(), " ");
        return result;
    }

    // Install the presentation outside the semantic b/i/u/strike elements
    // that applyTypingStyle creates around the typed characters.
    pub fn install(self: ReplacementStyle, frame: *Frame, container: *Node, before: ?*Node, range: *Range) !void {
        var parent = container;
        var ref = before;
        if (self.color != null or self.face != null or self.size != null) {
            const font = try frame.document.createElement("font", null, frame);
            if (self.color) |v| try font.setAttributeSafe(.wrap("color"), .wrap(v), frame);
            if (self.face) |v| try font.setAttributeSafe(.wrap("face"), .wrap(v), frame);
            if (self.size) |v| try font.setAttributeSafe(.wrap("size"), .wrap(v), frame);
            _ = try parent.insertBefore(font.asNode(), ref, frame);
            parent = font.asNode();
            ref = null;
        }
        if (self.css.len > 0) {
            const span = try frame.document.createElement("span", null, frame);
            try span.setAttributeSafe(.wrap("style"), .wrap(self.css), frame);
            _ = try parent.insertBefore(span.asNode(), ref, frame);
            parent = span.asNode();
            ref = null;
        }
        if (parent != container) {
            try range.setStart(parent, 0);
            try range.setEnd(parent, 0);
        }
    }
};

// Appending beside existing text can keep its enclosing spans. Leave a
// hyperlink or conflicting bold or italic formatting at its trailing edge.
pub fn prefixBoundary(frame: *Frame, common: *Node, previous: *Node, source: *Element) !*Node {
    try frame._style_manager.prepareEditingCascade();
    var boundary = previous;
    var current = previous.parentElement();
    while (current) |el| : (current = el.parentElement()) {
        if (el.asNode() == common) break;
        if (el.getTag() == .a or
            (replacementFormat(frame, el, .bold) and !replacementFormat(frame, source, .bold)) or
            (replacementFormat(frame, el, .italic) and !replacementFormat(frame, source, .italic))) boundary = el.asNode();
    }
    return boundary;
}

// The original element stays around the suffix. If its semantic format
// conflicts with the first run, reserve its id for the leading fragment.
pub const SuffixSplit = struct {
    span: ?*Element,

    pub fn prepare(frame: *Frame, source: *Element, suffix: *Element) !?SuffixSplit {
        try frame._style_manager.prepareEditingCascade();
        for (std.enums.values(Format)) |format| {
            if (formatTag(suffix, format) and replacementFormat(frame, suffix, format) and !replacementFormat(frame, source, format)) break;
        } else return null;

        if (!suffix.hasAttributes()) return .{ .span = null };
        const span = try frame.document.createElement("span", null, frame);
        for (suffix.attributeEntries()) |*entry| {
            try span.setAttributeSafe(.wrap(entry.name()), .wrap(entry.value()), frame);
        }
        // Preserve unrelated declarations on both fragments. The new text
        // takes inherited text properties from the first run.
        if (span.inlineStyle(frame)) |inline_style| {
            const decl = inline_style.asCSSStyleDeclaration();
            const properties = @import("../css/properties.zig");
            const declaration = @import("../webapi/css/CSSStyleDeclaration.zig");
            for ([_]properties.Id{ .color, .@"font-family", .@"font-size", .@"font-weight", .@"font-style", .@"font-variant-caps", .@"letter-spacing", .@"word-spacing", .@"text-transform", .@"white-space" }) |id| {
                const name = properties.knownName(id).?;
                if (decl.getPropertyValue(name, frame).len == 0) continue;
                const same = switch (id) {
                    .@"font-weight" => replacementFormat(frame, source, .bold) == replacementFormat(frame, suffix, .bold),
                    .@"font-style" => replacementFormat(frame, source, .italic) == replacementFormat(frame, suffix, .italic),
                    else => std.mem.eql(u8, declaration.editingValue(frame, source, id), declaration.editingValue(frame, suffix, id)),
                };
                if (!same) _ = try decl.removeProperty(name, frame);
            }
        }
        return .{ .span = span };
    }

    pub fn install(self: SuffixSplit, frame: *Frame, suffix: *Element, before: *Node) !void {
        const span = self.span orelse return;
        try suffix.removeAttribute(.wrap("id"), frame);
        _ = try before.parentNode().?.insertBefore(span.asNode(), before, frame);
        _ = try span.asNode().appendChild(before, frame);
    }
};

fn hasOverline(frame: *Frame, element: *Element) bool {
    var current: ?*Element = element;
    while (current) |el| : (current = el.parentElement()) {
        const value = frame._style_manager.fullCascadeValue(frame.call_arena, el, .@"text-decoration-line") orelse continue;
        if (hasToken(value, "overline")) return true;
    }
    return false;
}

fn replacementFormat(frame: *Frame, element: *Element, format: Format) bool {
    const sm = &frame._style_manager;
    var current: ?*Element = element;
    while (current) |el| : (current = el.parentElement()) {
        switch (format) {
            .bold => if (sm.fullCascadeValue(frame.call_arena, el, .@"font-weight")) |v| {
                if (std.ascii.eqlIgnoreCase(v, "initial")) return false;
                if (std.ascii.eqlIgnoreCase(v, "inherit") or std.ascii.eqlIgnoreCase(v, "unset")) continue;
                if (inlineFontWeight(el, v, frame)) |weight| return weight >= 600;
            },
            .italic => if (sm.fullCascadeValue(frame.call_arena, el, .@"font-style")) |v| {
                if (std.ascii.eqlIgnoreCase(v, "normal") or std.ascii.eqlIgnoreCase(v, "initial")) return false;
                if (std.ascii.eqlIgnoreCase(v, "inherit") or std.ascii.eqlIgnoreCase(v, "unset")) continue;
                if (std.ascii.startsWithIgnoreCase(v, "italic") or std.ascii.startsWithIgnoreCase(v, "oblique")) return true;
            },
            .underline, .strike_through => {
                const v = sm.fullCascadeValue(frame.call_arena, el, .@"text-decoration-line") orelse
                    sm.fullCascadeValue(frame.call_arena, el, .@"text-decoration");
                if (v) |decoration| {
                    if (hasToken(decoration, format.value(true))) return true;
                    continue;
                }
            },
        }
        if (formatTag(el, format) or defaultValue(el, format)) return true;
    }
    return false;
}

pub fn pendingTypingStyle(doc: *Document) ?TypingStyle {
    const range = (doc._selection._range orelse return null).asAbstractRange();
    if (!range._has_typing_style or !range.getCollapsed()) {
        return null;
    }
    return doc._selection._typing_style;
}

pub fn takeTypingStyle(doc: *Document) ?TypingStyle {
    const range = doc._selection._range orelse return null;
    defer range.asAbstractRange()._has_typing_style = false;
    return pendingTypingStyle(doc);
}

pub fn setTypingStyle(doc: *Document, typing: TypingStyle) void {
    const range = doc._selection._range orelse return;
    doc._selection._typing_style = typing;
    range.asAbstractRange()._has_typing_style = true;
}

pub fn setTypingFormat(doc: *Document, format: Format, on: bool) void {
    var typing = pendingTypingStyle(doc) orelse TypingStyle.initFill(null);
    typing.set(format, on);
    setTypingStyle(doc, typing);
}

// Formats the text just typed, `text` from `start` to `end`, with the typing
// style. Returns where the caret goes: at the end of that text, now a node
// of its own.
pub fn applyTypingStyle(frame: *Frame, host: *Element, text: *Node.CData.Text, start: u32, end: u32, typing: TypingStyle) !struct { *Node, u32 } {
    var typed = text;
    if (end < typed.asCData().getLength()) {
        _ = try typed.splitText(end, frame);
    }
    if (start > 0) {
        typed = try typed.splitText(start, frame);
    }
    const node = typed.asCData().asNode();
    try formatTypedNode(frame, host, node, typing);
    return .{ node, end - start };
}

pub fn formatTypedNode(frame: *Frame, host: *Element, node: *Node, typing: TypingStyle) !void {
    // in order: <b><i><u><strike>X, whatever order they were chosen in
    var added: [std.enums.values(Format).len]Format = undefined;
    var count: usize = 0;
    var formatter = Formatter{
        .frame = frame,
        .host = host.asNode(),
        .format = .bold,
        .on = true,
        .css = frame.document._exec_command_settings.css,
    };
    for (std.enums.values(Format)) |format| {
        formatter.format = format;
        formatter.on = typing.get(format) orelse continue;
        try formatter.pushDown(node);
        if (effectiveValue(node, format, frame) == formatter.on) {
            continue;
        }
        if (formatter.on) {
            added[count] = format;
            count += 1;
        } else if (format.inherited()) {
            try formatter.addStyle(node, node, &.{format}, false);
        }
    }
    if (count > 0) {
        try formatter.addStyle(node, node, added[0..count], true);
    }
}

// Sets `format` on or off for the selection, which isn't collapsed, and
// leaves it on the formatted text, as Chrome does.
pub fn apply(frame: *Frame, host: *Element, format: Format, on: bool) !void {
    const selection = &frame.document._selection;
    const range = (selection._range orelse return).asAbstractRange();
    const backward = selection._direction == .backward;

    var formatter = Formatter{
        .frame = frame,
        .host = host.asNode(),
        .format = format,
        .on = on,
        .css = frame.document._exec_command_settings.css,
    };
    const first, const last = try formatter.isolate(range) orelse return;
    try formatter.selectLeaves(first, last);

    try formatter.pushDown(first);
    if (last != first) {
        try formatter.pushDown(last);
    }
    for (try formatter.containedElements()) |el| {
        const value = specifiedValue(el, format, frame) orelse continue;
        if (value != on) {
            try formatter.clear(el);
        }
    }
    try formatter.formatRuns(first, last);

    const start, const start_offset = boundaryBefore(first);
    const end, const end_offset = boundaryAfter(last);
    if (backward) {
        try selection.setBaseAndExtent(end, end_offset, start, start_offset, frame);
    } else {
        try selection.setBaseAndExtent(start, start_offset, end, end_offset, frame);
    }
}

const Formatter = struct {
    frame: *Frame,
    host: *Node,
    format: Format,
    on: bool,
    css: bool,
    // The selected leaves. Empty for typed text.
    leaves: std.AutoHashMapUnmanaged(*Node, void) = .empty,

    // Splits the text nodes the selection starts and ends in, so the selected
    // text has nodes of its own. Returns its first and last leaves, null when
    // nothing is selected.
    fn isolate(self: *Formatter, range: *const AbstractRange) !?struct { *Node, *Node } {
        const frame = self.frame;
        var rest: ?*Node = null;
        const end = range.getEndContainer();
        const end_offset = range.getEndOffset();
        if (end.is(Node.CData.Text)) |text| {
            if (end_offset > 0 and end_offset < text.asCData().getLength()) {
                rest = (try text.splitText(end_offset, frame)).asCData().asNode();
            }
        }
        var selected: ?*Node = null;
        const start = range.getStartContainer();
        const start_offset = range.getStartOffset();
        if (start.is(Node.CData.Text)) |text| {
            if (start_offset > 0 and start_offset < text.asCData().getLength()) {
                selected = (try text.splitText(start_offset, frame)).asCData().asNode();
            }
        }

        // splitText keeps the range on the selected text. Splitting the
        // parents moves nodes, which doesn't: the leaves are read first.
        const leaves = boundaryLeaves(self.host, range.getStartContainer(), range.getStartOffset(), range.getEndContainer(), range.getEndOffset());
        if (rest) |node| {
            try self.splitParent(node);
        }
        if (selected) |node| {
            try self.splitParent(node);
        }
        return leaves;
    }

    // After a text split at `at`: when its parent formats it the other way,
    // the parent is split there too. The part that isn't selected keeps its
    // element, <em> say, rather than being formatted again with ours.
    fn splitParent(self: *Formatter, at: *Node) !void {
        const frame = self.frame;
        const parent = at.parentNode() orelse return;
        if (parent == self.host) {
            return;
        }
        const el = parent.is(Element) orelse return;
        const value = specifiedValue(el, self.format, frame) orelse return;
        if (value == self.on or !el.isRichlyEditable() or !isInline(frame, el)) {
            return;
        }
        const grandparent = parent.parentNode() orelse return;
        const before = try parent.cloneNode(false, frame);
        _ = try grandparent.insertBefore(before, parent, frame);
        while (parent.firstChild()) |child| {
            if (child == at) {
                break;
            }
            _ = try before.appendChild(child, frame);
        }
        // an id can't be on both
        if (el.hasAttributeSafe(comptime .wrap("id"))) {
            try el.removeAttribute(comptime .wrap("id"), frame);
        }
    }

    fn selectLeaves(self: *Formatter, first: *Node, last: *Node) !void {
        var node = first;
        while (true) {
            if (isLeaf(node)) {
                try self.leaves.put(self.frame.call_arena, node, {});
            }
            if (node == last) {
                break;
            }
            node = nextNode(node, self.host) orelse break;
        }
    }

    // Whether all of `node` is selected: a leaf in the selection, or an
    // element with its leaves in it.
    fn contained(self: *const Formatter, node: *Node) bool {
        if (isLeaf(node)) {
            return self.leaves.contains(node);
        }
        const first = firstLeafIn(node) orelse return false;
        const last = lastLeafIn(node) orelse return false;
        return self.leaves.contains(first) and self.leaves.contains(last);
    }

    // Every editable element the selection contains, in tree order.
    fn containedElements(self: *const Formatter) ![]const *Element {
        var list: std.ArrayList(*Element) = .empty;
        try self.collectContained(self.host, &list);
        return list.items;
    }

    fn collectContained(self: *const Formatter, parent: *Node, list: *std.ArrayList(*Element)) !void {
        var child = parent.firstChild();
        while (child) |c| : (child = c.nextSibling()) {
            const el = c.is(Element) orelse continue;
            if (self.contained(c)) {
                try self.collectEditable(el, list);
            } else {
                try self.collectContained(c, list);
            }
        }
    }

    // `el` and its descendants, without what's hidden or not editable.
    fn collectEditable(self: *const Formatter, el: *Element, list: *std.ArrayList(*Element)) !void {
        if (!el.isRichlyEditable() or self.frame._style_manager.isHidden(el, .{})) {
            return;
        }
        try list.append(self.frame.call_arena, el);
        var child = el.asNode().firstChild();
        while (child) |c| : (child = c.nextSibling()) {
            if (c.is(Element)) |child_el| {
                try self.collectEditable(child_el, list);
            }
        }
    }

    // An inline ancestor that formats `node` the other way, and isn't all
    // selected, is cleared: the rest of its content is formatted again to
    // keep what it had.
    fn pushDown(self: *Formatter, node: *Node) !void {
        const frame = self.frame;
        var ancestors: std.ArrayList(*Element) = .empty;
        var current = node.parentNode();
        while (current) |n| : (current = n.parentNode()) {
            const el = n.is(Element) orelse break;
            if (!el.isRichlyEditable()) {
                break;
            }
            // A block's decoration has to move onto its unselected content:
            // nothing on a descendant cancels it.
            if ((n == self.host or !isInline(frame, el)) and self.format.inherited()) {
                break;
            }
            try ancestors.append(frame.call_arena, el);
            if (n == self.host) {
                break;
            }
        }

        var top: ?usize = null;
        for (ancestors.items, 0..) |el, i| {
            const value = specifiedValue(el, self.format, frame) orelse continue;
            if (value != self.on and !self.contained(el.asNode())) {
                top = i;
            }
        }
        var i = (top orelse return) + 1;
        var propagated: ?bool = null;
        while (i > 0) {
            i -= 1;
            const ancestor = ancestors.items[i];
            const on_path = if (i == 0) node else ancestors.items[i - 1].asNode();
            const content = try children(frame, ancestor.asNode());
            if (specifiedValue(ancestor, self.format, frame)) |value| {
                propagated = value;
                if (ancestor.asNode() == self.host) {
                    try removeStyleValue(ancestor, self.format, frame);
                } else {
                    try self.clear(ancestor);
                }
            }
            const value = propagated orelse continue;
            for (content) |child| {
                if (child != on_path) {
                    try self.force(child, value);
                }
            }
        }
    }

    // Formats `node`, which pushDown took out of its formatting element.
    fn force(self: *Formatter, node: *Node, value: bool) !void {
        if (node.is(Element)) |el| {
            if (el.getTag() == .br or self.frame._style_manager.isHidden(el, .{})) {
                return;
            }
            if (!isInline(self.frame, el)) {
                for (try children(self.frame, node)) |child| {
                    try self.force(child, value);
                }
                return;
            }
        } else if (node.is(Node.CData.Text)) |text| {
            if (text.asCData().getLength() == 0) {
                return;
            }
        } else {
            return;
        }
        if (effectiveValue(node, self.format, self.frame) == value) {
            return;
        }
        if (!value and !self.format.inherited()) {
            // nothing turns an ancestor's text decoration off
            return;
        }
        try self.addStyle(node, node, &.{self.format}, value);
    }

    // Blink's ApplyInlineStyleToNodeRange. From the highest selected ancestor
    // of `first`, in tree order: each node that can be formatted starts a run
    // with the siblings after it that can share its wrapper.
    fn formatRuns(self: *Formatter, first: *Node, last: *Node) !void {
        const frame = self.frame;
        const style_manager = &frame._style_manager;
        const past_end = nextSkippingChildren(last, self.host);

        var start = first;
        while (start.parentNode()) |parent| {
            if (parent == self.host or !self.contained(parent)) {
                break;
            }
            start = parent;
        }

        var next: ?*Node = start;
        while (next) |node| {
            if (node == past_end) {
                break;
            }
            next = nextNode(node, self.host);
            if (node.is(Element)) |el| {
                if (!el.isRichlyEditable() or style_manager.hasDisplayNone(el)) {
                    if (node.contains(past_end)) {
                        break;
                    }
                    next = nextSkippingChildren(node, self.host);
                    continue;
                }
                if (!style_manager.isInlineLevel(el)) {
                    // a block can't go in a <b>: its content does
                    continue;
                }
                if (node.firstChild() != null and (node.contains(past_end) or containsEditingBoundary(node))) {
                    continue;
                }
            } else if (!isFormattable(frame, self.host, node)) {
                continue;
            }

            var run_end = node;
            while (run_end.nextSibling()) |sibling| {
                if (sibling == past_end or sibling.contains(past_end)) {
                    break;
                }
                if (sibling.is(Element)) |el| {
                    if (!el.isRichlyEditable() or containsEditingBoundary(sibling)) {
                        break;
                    }
                    if (!style_manager.hasDisplayNone(el) and !style_manager.isInlineLevel(el)) {
                        break;
                    }
                }
                run_end = sibling;
            }
            next = nextSkippingChildren(run_end, self.host);
            try self.formatRun(node, run_end);
        }
    }

    // The siblings from `run_start` to `run_end` get one wrapper, unless
    // they're all formatted already. What formats part of them goes first.
    fn formatRun(self: *Formatter, run_start: *Node, run_end: *Node) !void {
        const frame = self.frame;
        if (self.runHasValue(run_start, run_end, self.format, self.on)) {
            return;
        }

        // Clearing can replace the ends of the run: find them again from
        // what's around it.
        const parent = run_start.parentNode() orelse return;
        const before = run_start.previousSibling();
        const after = run_end.nextSibling();

        // Chrome takes a strikethrough out to put it back inside the
        // underline: <u><strike>. Only when the whole run has it: Chrome goes
        // by the start of the run, which strikes, or loses it on, the rest.
        var strike = self.*;
        strike.format = .strike_through;
        const restrike = self.on and self.format == .underline and self.runHasValue(run_start, run_end, .strike_through, true);
        if (restrike) {
            try strike.clearBetween(parent, before, after);
        }
        try self.clearBetween(parent, before, after);

        const start = (if (before) |b| b.nextSibling() else parent.firstChild()) orelse return;
        const end = (if (after) |a| a.previousSibling() else parent.lastChild()) orelse return;
        if (start == after) {
            return;
        }

        // Like Chrome, the start of the run decides for all of it.
        const leaf = self.firstFormattable(start, end) orelse return;
        if (effectiveValue(leaf, self.format, frame) == self.on) {
            return;
        }
        if (!self.on and !self.format.inherited()) {
            // nothing turns an ancestor's text decoration off
            return;
        }
        if (restrike and !effectiveValue(leaf, .strike_through, frame)) {
            return self.addStyle(start, end, &.{ .underline, .strike_through }, true);
        }
        try self.addStyle(start, end, &.{self.format}, self.on);
    }

    // Clears the format from the elements between two siblings, null for
    // the ends of `parent`.
    fn clearBetween(self: *Formatter, parent: *Node, before: ?*Node, after: ?*Node) !void {
        var elements: std.ArrayList(*Element) = .empty;
        var sibling = if (before) |b| b.nextSibling() else parent.firstChild();
        while (sibling) |s| : (sibling = s.nextSibling()) {
            if (s == after) {
                break;
            }
            if (s.is(Element)) |el| {
                try self.collectEditable(el, &elements);
            }
        }
        for (elements.items) |el| {
            if (specifiedValue(el, self.format, self.frame) != null) {
                try self.clear(el);
            }
        }
    }

    fn runHasValue(self: *const Formatter, run_start: *Node, run_end: *Node, format: Format, value: bool) bool {
        const past = nextSkippingChildren(run_end, self.host);
        var current: ?*Node = run_start;
        while (current) |node| : (current = nextNode(node, self.host)) {
            if (node == past) {
                break;
            }
            if (isLeaf(node) and isFormattable(self.frame, self.host, node) and effectiveValue(node, format, self.frame) != value) {
                return false;
            }
        }
        return true;
    }

    fn firstFormattable(self: *const Formatter, start: *Node, end: *Node) ?*Node {
        const past = nextSkippingChildren(end, self.host);
        var current: ?*Node = start;
        while (current) |node| : (current = nextNode(node, self.host)) {
            if (node == past) {
                break;
            }
            if (isLeaf(node) and isFormattable(self.frame, self.host, node)) {
                return node;
            }
        }
        return null;
    }

    // Blink's ApplyInlineStyleChange: gives the siblings from `first` to
    // `last` the formats, the first one outermost. A lone element is
    // formatted from inside, <a><b>x</b></a>, and with styleWithCSS takes the
    // declarations itself rather than a new span.
    fn addStyle(self: *Formatter, first: *Node, last: *Node, formats: []const Format, on: bool) !void {
        const frame = self.frame;
        var start = first;
        var end = last;
        var container: ?*Element = null;
        while (start == end) {
            const el = start.is(Element) orelse break;
            const child = start.firstChild() orelse break;
            if (el._type != .html or !el.isRichlyEditable()) {
                break;
            }
            if (el.getTag() == .span or container == null or container.?.getTag() != .span) {
                container = el;
            }
            end = start.lastChild().?;
            start = child;
        }

        if (on and !self.css) {
            var outer: ?*Node = null;
            for (formats) |format| {
                const wrapper = try frame.document.createElement(@tagName(format.tag()), null, frame);
                try surround(frame, start, end, wrapper.asNode());
                if (outer == null) {
                    outer = wrapper.asNode();
                }
            }
            return mergeSiblings(frame, outer orelse return);
        }

        const el = container orelse blk: {
            const span = try frame.document.createElement("span", null, frame);
            try surround(frame, start, end, span.asNode());
            break :blk span;
        };
        const decl = (try el.getOrCreateStyle(frame)).asCSSStyleDeclaration();
        for (formats) |format| {
            if (!format.inherited()) {
                // a decoration joins the ones already there
                const current = decl.getPropertyValue(format.property(), frame);
                if (current.len > 0 and !std.ascii.eqlIgnoreCase(current, "none")) {
                    const both = try std.fmt.allocPrint(frame.call_arena, "{s} {s}", .{ current, format.value(on) });
                    try decl.setProperty(format.property(), both, "", frame);
                    continue;
                }
            }
            try decl.setProperty(format.property(), format.value(on), "", frame);
        }
        if (container == null) {
            try mergeSiblings(frame, el.asNode());
        }
    }

    // The element that gives `format`: with styleWithCSS, a span.
    fn newWrapper(self: *const Formatter, format: Format) !*Element {
        const frame = self.frame;
        if (!self.css) {
            return frame.document.createElement(@tagName(format.tag()), null, frame);
        }
        const span = try frame.document.createElement("span", null, frame);
        try span.setAttributeSafe(comptime .wrap("style"), .wrap(format.style()), frame);
        return span;
    }

    // Removes the formatting `el` itself gives: unwraps a plain <b>, drops
    // the declaration from a style attribute, makes a <b> with other
    // attributes a <span>.
    fn clear(self: *Formatter, el: *Element) !void {
        const frame = self.frame;
        if (isSimpleModifiable(el, frame)) {
            return unwrap(frame, el.asNode());
        }
        try removeStyleValue(el, self.format, frame);
        if (el.getTag() == .span and !el.hasAttributes()) {
            return unwrap(frame, el.asNode());
        }
        if (!self.format.inherited() and (el.getTag() == .span or formatTag(el, self.format))) {
            const remaining: Format = if (self.format == .underline) .strike_through else .underline;
            if (isSimpleModifiable(el, frame) and styleValue(el, remaining, frame) == true) {
                return replaceWrapper(frame, el, try self.newWrapper(remaining));
            }
        }
        if (formatTag(el, self.format)) {
            const span = try frame.document.createElement("span", null, frame);
            for (el.attributeEntries()) |*entry| {
                try span.setAttributeSafe(.wrap(entry.name()), .wrap(entry.value()), frame);
            }
            try replaceWrapper(frame, el, span);
        }
    }
};

// Puts the siblings from `start` to `end` in `wrapper`, in their place.
fn surround(frame: *Frame, start: *Node, end: *Node, wrapper: *Node) !void {
    const parent = start.parentNode() orelse return;
    _ = try parent.insertBefore(wrapper, start, frame);
    var child: ?*Node = start;
    while (child) |c| {
        child = if (c == end) null else c.nextSibling();
        _ = try wrapper.appendChild(c, frame);
    }
}

// "<b>a</b>b" with b bold is "<b>ab</b>"
fn mergeSiblings(frame: *Frame, wrapper: *Node) !void {
    const parent = wrapper.parentNode() orelse return;
    if (wrapper.nextSibling()) |next| {
        if (identical(wrapper, next)) {
            try moveChildren(frame, next, wrapper, null);
            _ = try parent.removeChild(next, frame);
        }
    }
    if (wrapper.previousSibling()) |previous| {
        if (identical(previous, wrapper)) {
            try moveChildren(frame, wrapper, previous, null);
            _ = try parent.removeChild(wrapper, frame);
        }
    }
}

// Two elements that can be one: the same tag and attributes.
fn identical(a: *Node, b: *Node) bool {
    const first = a.is(Element) orelse return false;
    const second = b.is(Element) orelse return false;
    if (first._type != .html or second._type != .html or first.getTag() != second.getTag()) {
        return false;
    }
    if (!first.isRichlyEditable() or !second.isRichlyEditable()) {
        return false;
    }
    const entries = first.attributeEntries();
    if (entries.len != second.attributeEntries().len) {
        return false;
    }
    for (entries) |*entry| {
        const other = second.getAttributeSafe(.wrap(entry.name())) orelse return false;
        if (!std.mem.eql(u8, entry.value(), other)) {
            return false;
        }
    }
    return true;
}

// https://w3c.github.io/editing/docs/execCommand/#specified-command-value
// The formatting `el` gives, by itself: its style attribute, else its tag.
// Null when it doesn't say.
fn specifiedValue(el: *Element, format: Format, frame: *Frame) ?bool {
    if (el._type != .html) {
        return null;
    }
    if (styleValue(el, format, frame)) |value| {
        return value;
    }
    return if (formatTag(el, format)) true else null;
}

// The tags formatting commands make and remove.
fn formatTag(el: *Element, format: Format) bool {
    return switch (format) {
        .bold => el.getTag() == .b or el.getTag() == .strong,
        .italic => el.getTag() == .i or el.getTag() == .em,
        .underline => el.getTag() == .u,
        .strike_through => el.getTag() == .s or el.getTag() == .strike,
    };
}

// Formatting from the user agent's stylesheet, which no command removes.
fn defaultValue(el: *Element, format: Format) bool {
    if (el._type != .html) {
        return false;
    }
    return switch (format) {
        .bold => switch (el.getTag()) {
            .h1, .h2, .h3, .h4, .h5, .h6, .th => true,
            else => false,
        },
        .italic => switch (el.getTag()) {
            .cite, .dfn, .@"var", .address => true,
            else => false,
        },
        .underline => el.getTag() == .ins,
        .strike_through => el.getTag() == .del,
    };
}

fn styleValue(el: *Element, format: Format, frame: *Frame) ?bool {
    const style = el.inlineStyle(frame) orelse return null;
    const decl = style.asCSSStyleDeclaration();
    switch (format) {
        .bold => {
            const value = std.mem.trim(u8, decl.getPropertyValue("font-weight", frame), " ");
            if (value.len == 0) {
                return null;
            }
            return (inlineFontWeight(el, value, frame) orelse return null) >= 600;
        },
        .italic => {
            const value = std.mem.trim(u8, decl.getPropertyValue("font-style", frame), " ");
            if (value.len == 0) {
                return null;
            }
            return std.ascii.startsWithIgnoreCase(value, "italic") or std.ascii.startsWithIgnoreCase(value, "oblique");
        },
        .underline, .strike_through => {
            for ([_][]const u8{ "text-decoration-line", "text-decoration" }) |property| {
                if (hasToken(decl.getPropertyValue(property, frame), format.value(true))) {
                    return true;
                }
            }
            return null;
        },
    }
}

// Relative font weights use the inherited numeric weight (CSS Fonts 4).
fn inlineFontWeight(el: *Element, value: []const u8, frame: *Frame) ?f64 {
    if (std.ascii.eqlIgnoreCase(value, "bold")) return 700;
    if (std.ascii.eqlIgnoreCase(value, "normal")) return 400;
    const bolder = std.ascii.eqlIgnoreCase(value, "bolder");
    if (!bolder and !std.ascii.eqlIgnoreCase(value, "lighter")) return std.fmt.parseFloat(f64, value) catch null;
    var parent = el.parentElement();
    const inherited: f64 = while (parent) |ancestor| : (parent = ancestor.parentElement()) {
        if (ancestor.inlineStyle(frame)) |style| {
            const weight = style.asCSSStyleDeclaration().getPropertyValue("font-weight", frame);
            if (weight.len != 0) {
                if (inlineFontWeight(ancestor, weight, frame)) |w| break w;
            }
        }
        if (formatTag(ancestor, .bold) or defaultValue(ancestor, .bold)) break 700;
    } else 400;
    if (bolder) return if (inherited < 350) 400 else if (inherited < 550) 700 else @max(900, inherited);
    return if (inherited < 550) @min(100, inherited) else if (inherited < 750) 400 else 700;
}

fn hasToken(value: []const u8, token: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, value, " \t\n");
    while (it.next()) |word| {
        if (std.ascii.eqlIgnoreCase(word, token)) {
            return true;
        }
    }
    return false;
}

// Drops the declaration of `format` from `el`'s style attribute, and the
// attribute when that leaves it empty.
fn removeStyleValue(el: *Element, format: Format, frame: *Frame) !void {
    const style = el.inlineStyle(frame) orelse return;
    const decl = style.asCSSStyleDeclaration();
    switch (format) {
        .bold => _ = try decl.removeProperty("font-weight", frame),
        .italic => _ = try decl.removeProperty("font-style", frame),
        .underline, .strike_through => for ([_][]const u8{ "text-decoration-line", "text-decoration" }) |property| {
            const value = decl.getPropertyValue(property, frame);
            if (!hasToken(value, format.value(true))) {
                continue;
            }
            var rest: std.ArrayList(u8) = .empty;
            var it = std.mem.tokenizeAny(u8, value, " \t\n");
            while (it.next()) |word| {
                if (std.ascii.eqlIgnoreCase(word, format.value(true))) {
                    continue;
                }
                if (rest.items.len > 0) {
                    try rest.append(frame.call_arena, ' ');
                }
                try rest.appendSlice(frame.call_arena, word);
            }
            if (rest.items.len == 0) {
                _ = try decl.removeProperty(property, frame);
            } else {
                try decl.setProperty(property, rest.items, decl.getPropertyPriority(property, frame), frame);
            }
        },
    }
    if (decl.length() == 0 and el.hasAttributeSafe(comptime .wrap("style"))) {
        try el.removeAttribute(comptime .wrap("style"), frame);
    }
}

// https://w3c.github.io/editing/docs/execCommand/#effective-command-value
fn effectiveValue(node: *Node, format: Format, frame: *Frame) bool {
    var current: ?*Element = node.is(Element) orelse node.parentElement();
    while (current) |el| : (current = el.asNode().parentElement()) {
        const value = specifiedValue(el, format, frame) orelse (if (defaultValue(el, format)) true else continue);
        if (format.inherited() or value) {
            return value;
        }
    }
    return false;
}

// https://w3c.github.io/editing/docs/execCommand/#simple-modifiable-element
// A formatting element that's only there for its formatting: without
// attributes, or with a style attribute of one declaration that fits it.
fn isSimpleModifiable(el: *Element, frame: *Frame) bool {
    if (el._type != .html) {
        return false;
    }
    const tag = el.getTag();
    switch (tag) {
        .a, .b, .em, .font, .i, .s, .span, .strike, .strong, .sub, .sup, .u => {},
        else => return false,
    }
    if (!el.hasAttributes()) {
        return true;
    }
    if (el.attributeEntries().len != 1 or !el.hasAttributeSafe(comptime .wrap("style"))) {
        return false;
    }
    const style = el.inlineStyle(frame) orelse return true;
    const decl = style.asCSSStyleDeclaration();
    if (decl.length() == 0) {
        return true;
    }
    if (decl.length() != 1) {
        return false;
    }
    const property = decl.item(0, frame);
    const decoration = std.mem.eql(u8, property, "text-decoration") or std.mem.eql(u8, property, "text-decoration-line");
    if (decoration) {
        if (decl.getPropertyPriority(property, frame).len != 0) {
            return false;
        }
        const value = decl.getPropertyValue(property, frame);
        if (!std.ascii.eqlIgnoreCase(value, "underline") and !std.ascii.eqlIgnoreCase(value, "line-through")) {
            return false;
        }
    }
    return switch (tag) {
        .b, .strong => std.mem.eql(u8, property, "font-weight"),
        .i, .em => std.mem.eql(u8, property, "font-style"),
        .a, .font, .span => true,
        .s, .strike, .u => decoration,
        else => false,
    };
}

// Text a formatting command formats, and whose formatting decides its state.
fn isFormattable(frame: *Frame, host: *Node, node: *Node) bool {
    const el = node.is(Element) orelse node.parentElement() orelse return false;
    if (!el.isRichlyEditable() or frame._style_manager.isHidden(el, .{})) {
        return false;
    }
    if (node.is(Element) != null) {
        return el.getTag() == .img or el.getTag() == .br;
    }
    const text = node.is(Node.CData.Text) orelse return false;
    if (text.asCData().getLength() == 0) {
        return false;
    }
    const data = text.asCData().getData().str();
    if (std.mem.trim(u8, data, " \t\n\r\x0c").len != 0) {
        return true;
    }
    // Whitespace between blocks, which doesn't show: Chrome leaves it be.
    const parent = node.parentElement() orelse return false;
    if (node.parentNode() != host and isInline(frame, parent)) {
        return true;
    }
    for ([_]?*Node{ node.previousSibling(), node.nextSibling() }) |sibling| {
        const s = sibling orelse return false;
        if (s.is(Element)) |sibling_el| {
            if (!isInline(frame, sibling_el)) {
                return false;
            }
        }
    }
    return true;
}

// An element <b> can hold: an inline one. A block, a table cell, ... has its
// content formatted instead.
fn isInline(frame: *Frame, el: *Element) bool {
    const style_manager = &frame._style_manager;
    return !style_manager.hasDisplayNone(el) and style_manager.isInlineLevel(el);
}

// Wrapping an entire inline ancestor would style the protected island too.
fn containsEditingBoundary(root: *Node) bool {
    var child = root.firstChild();
    while (child) |node| : (child = nextNode(node, root)) {
        const el = node.is(Element) orelse continue;
        if (el.contentEditableState() != null and !el.isRichlyEditable()) {
            return true;
        }
    }
    return false;
}

// What a selection covers is a run of leaves in tree order: text nodes and
// void elements (<br>, <img>).
fn isLeaf(node: *Node) bool {
    if (node.is(Node.CData.Text) != null) {
        return true;
    }
    const el = node.is(Element) orelse return false;
    return dump.isVoidElement(el);
}

// The first and last leaf from (start, start_offset) to (end, end_offset),
// within `root`. Null when there's none. A text node the selection only
// touches the edge of isn't in it.
fn boundaryLeaves(root: *Node, start: *Node, start_offset: u32, end: *Node, end_offset: u32) ?struct { *Node, *Node } {
    var first: ?*Node = blk: {
        if (start.is(Node.CData)) |cdata| {
            if (start.is(Node.CData.Text) != null and start_offset < cdata.getLength()) {
                break :blk start;
            }
            break :blk nextSkippingChildren(start, root);
        }
        break :blk start.getChildAt(start_offset) orelse nextSkippingChildren(start, root);
    };
    while (first) |n| {
        if (isLeaf(n)) break;
        first = nextNode(n, root);
    }

    var last: ?*Node = blk: {
        if (end.is(Node.CData) != null) {
            if (end.is(Node.CData.Text) != null and end_offset > 0) {
                break :blk end;
            }
            break :blk previousNode(end, root);
        }
        if (end_offset > 0) {
            if (end.getChildAt(end_offset - 1)) |child| {
                break :blk lastDescendant(child);
            }
        }
        break :blk previousNode(end, root);
    };
    while (last) |n| {
        if (isLeaf(n)) break;
        last = previousNode(n, root);
    }

    const f = first orelse return null;
    const l = last orelse return null;
    if (f != l and f.compareDocumentPosition(l) & 0x04 == 0) {
        // the last is before the first: nothing in between
        return null;
    }
    return .{ f, l };
}

fn nextNode(node: *Node, root: *Node) ?*Node {
    if (node.firstChild()) |child| {
        return child;
    }
    return nextSkippingChildren(node, root);
}

fn nextSkippingChildren(node: *Node, root: *Node) ?*Node {
    var current = node;
    while (current != root) {
        if (current.nextSibling()) |next| {
            return next;
        }
        current = current.parentNode() orelse return null;
    }
    return null;
}

fn previousNode(node: *Node, root: *Node) ?*Node {
    if (node == root) {
        return null;
    }
    if (node.previousSibling()) |prev| {
        return lastDescendant(prev);
    }
    const parent = node.parentNode() orelse return null;
    return if (parent == root) null else parent;
}

fn lastDescendant(node: *Node) *Node {
    var current = node;
    while (current.lastChild()) |child| {
        current = child;
    }
    return current;
}

fn firstLeafIn(root: *Node) ?*Node {
    var current = root.firstChild();
    while (current) |n| : (current = nextNode(n, root)) {
        if (isLeaf(n)) {
            return n;
        }
    }
    return null;
}

fn lastLeafIn(root: *Node) ?*Node {
    var current: ?*Node = if (root.lastChild()) |c| lastDescendant(c) else null;
    while (current) |n| : (current = previousNode(n, root)) {
        if (isLeaf(n)) {
            return n;
        }
    }
    return null;
}

pub fn boundaryBefore(leaf: *Node) struct { *Node, u32 } {
    if (leaf.is(Node.CData.Text) != null) {
        return .{ leaf, 0 };
    }
    const parent = leaf.parentNode().?;
    return .{ parent, parent.getChildIndex(leaf).? };
}

pub fn boundaryAfter(leaf: *Node) struct { *Node, u32 } {
    if (leaf.is(Node.CData.Text)) |text| {
        return .{ leaf, @intCast(text.asCData().getLength()) };
    }
    const parent = leaf.parentNode().?;
    return .{ parent, parent.getChildIndex(leaf).? + 1 };
}

// `node`'s children, as they are now: what's done with them can move them.
fn children(frame: *Frame, node: *Node) ![]const *Node {
    var list: std.ArrayList(*Node) = .empty;
    var child = node.firstChild();
    while (child) |c| : (child = c.nextSibling()) {
        try list.append(frame.call_arena, c);
    }
    return list.items;
}

fn moveChildren(frame: *Frame, from: *Node, to: *Node, before: ?*Node) !void {
    while (from.firstChild()) |child| {
        _ = try to.insertBefore(child, before, frame);
    }
}

fn replaceWrapper(frame: *Frame, old: *Element, new: *Element) !void {
    const node = old.asNode();
    const parent = node.parentNode().?;
    _ = try parent.insertBefore(new.asNode(), node, frame);
    try moveChildren(frame, node, new.asNode(), null);
    _ = try parent.removeChild(node, frame);
}

// Replaces `node` with its children.
fn unwrap(frame: *Frame, node: *Node) !void {
    const parent = node.parentNode() orelse return;
    try moveChildren(frame, node, parent, node);
    _ = try parent.removeChild(node, frame);
}
