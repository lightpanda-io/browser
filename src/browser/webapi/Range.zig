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

const js = @import("../js/js.zig");
const Frame = @import("../Frame.zig");
const layout = @import("../layout.zig");
const text_measure = @import("../text_measure.zig");
const StyleManager = @import("../StyleManager.zig");

const Node = @import("Node.zig");
const DOMRect = @import("DOMRect.zig");
const AbstractRange = @import("AbstractRange.zig");
const DocumentFragment = @import("DocumentFragment.zig");

const Range = @This();

pub const Proto = AbstractRange;

_proto: *AbstractRange,

pub fn init(frame: *Frame) !*Range {
    return initIn(frame.document.asNode(), frame);
}

// Both boundary points start at (container, 0); document.createRange()
// passes the document it was called on, which is not necessarily the
// frame's main document.
pub fn initIn(container: *Node, frame: *Frame) !*Range {
    const arena = try frame.getArena("Range");
    errdefer arena.release();
    const range = try frame._factory.abstractRange(arena, Range{ ._proto = undefined }, frame);
    range._proto._start_container = container;
    range._proto._end_container = container;
    return range;
}

pub fn asAbstractRange(self: *Range) *AbstractRange {
    return self._proto;
}

fn getCommonAncestorContainer(self: *const Range) *Node {
    return self._proto.getCommonAncestorContainer();
}

pub fn setStart(self: *Range, node: *Node, offset: u32) !void {
    if (node._type == .document_type) {
        return error.InvalidNodeType;
    }

    if (offset > node.getLength()) {
        return error.IndexSizeError;
    }

    self._proto._has_typing_style = false;
    self._proto._start_container = node;
    self._proto._start_offset = offset;

    // If start is now after end, or nodes are in different trees, collapse to start
    const end_root = self._proto._end_container.getRootNode(.{});
    const start_root = node.getRootNode(.{});
    if (end_root != start_root or self._proto.isStartAfterEnd()) {
        self._proto._end_container = self._proto._start_container;
        self._proto._end_offset = self._proto._start_offset;
    }
}

pub fn setEnd(self: *Range, node: *Node, offset: u32) !void {
    if (node._type == .document_type) {
        return error.InvalidNodeType;
    }

    // Validate offset
    if (offset > node.getLength()) {
        return error.IndexSizeError;
    }

    self._proto._has_typing_style = false;
    self._proto._end_container = node;
    self._proto._end_offset = offset;

    // If end is now before start, or nodes are in different trees, collapse to end
    const start_root = self._proto._start_container.getRootNode(.{});
    const end_root = node.getRootNode(.{});
    if (start_root != end_root or self._proto.isStartAfterEnd()) {
        self._proto._start_container = self._proto._end_container;
        self._proto._start_offset = self._proto._end_offset;
    }
}

fn setStartBefore(self: *Range, node: *Node) !void {
    const parent = node.parentNode() orelse return error.InvalidNodeType;
    const offset = parent.getChildIndex(node) orelse return error.NotFound;
    try self.setStart(parent, offset);
}

fn setStartAfter(self: *Range, node: *Node) !void {
    const parent = node.parentNode() orelse return error.InvalidNodeType;
    const offset = parent.getChildIndex(node) orelse return error.NotFound;
    try self.setStart(parent, offset + 1);
}

fn setEndBefore(self: *Range, node: *Node) !void {
    const parent = node.parentNode() orelse return error.InvalidNodeType;
    const offset = parent.getChildIndex(node) orelse return error.NotFound;
    try self.setEnd(parent, offset);
}

fn setEndAfter(self: *Range, node: *Node) !void {
    const parent = node.parentNode() orelse return error.InvalidNodeType;
    const offset = parent.getChildIndex(node) orelse return error.NotFound;
    try self.setEnd(parent, offset + 1);
}

fn selectNode(self: *Range, node: *Node) !void {
    const parent = node.parentNode() orelse return error.InvalidNodeType;
    const offset = parent.getChildIndex(node) orelse return error.NotFound;
    try self.setStart(parent, offset);
    try self.setEnd(parent, offset + 1);
}

fn selectNodeContents(self: *Range, node: *Node) !void {
    const length = node.getLength();
    try self.setStart(node, 0);
    try self.setEnd(node, length);
}

pub fn collapse(self: *Range, to_start: ?bool) void {
    self._proto._has_typing_style = false;
    // Per spec, toStart defaults to false: collapse to the end point.
    if (to_start orelse false) {
        self._proto._end_container = self._proto._start_container;
        self._proto._end_offset = self._proto._start_offset;
    } else {
        self._proto._start_container = self._proto._end_container;
        self._proto._start_offset = self._proto._end_offset;
    }
}

pub fn detach(_: *Range) void {
    // Legacy no-op method kept for backwards compatibility
    // Modern spec: "The detach() method must do nothing."
}

fn compareBoundaryPoints(self: *const Range, how_raw: i32, source_range: *const Range) !i16 {
    // Convert how parameter per WebIDL unsigned short conversion
    // This handles negative numbers and out-of-range values
    const how_mod = @mod(how_raw, 65536);
    const how: u16 = if (how_mod < 0) @intCast(@as(i32, how_mod) + 65536) else @intCast(how_mod);

    // If how is not one of 0, 1, 2, or 3, throw NotSupportedError
    if (how > 3) {
        return error.NotSupported;
    }

    // If the two ranges' root is different, throw WrongDocumentError
    const this_root = self._proto._start_container.getRootNode(.{});
    const source_root = source_range._proto._start_container.getRootNode(.{});
    if (this_root != source_root) {
        return error.WrongDocument;
    }

    // Determine which boundary points to compare based on how parameter
    const result = switch (how) {
        0 => AbstractRange.compareBoundaryPoints( // START_TO_START
            self._proto._start_container,
            self._proto._start_offset,
            source_range._proto._start_container,
            source_range._proto._start_offset,
        ),
        1 => AbstractRange.compareBoundaryPoints( // START_TO_END
            self._proto._end_container,
            self._proto._end_offset,
            source_range._proto._start_container,
            source_range._proto._start_offset,
        ),
        2 => AbstractRange.compareBoundaryPoints( // END_TO_END
            self._proto._end_container,
            self._proto._end_offset,
            source_range._proto._end_container,
            source_range._proto._end_offset,
        ),
        3 => AbstractRange.compareBoundaryPoints( // END_TO_START
            self._proto._start_container,
            self._proto._start_offset,
            source_range._proto._end_container,
            source_range._proto._end_offset,
        ),
        else => unreachable,
    };

    return switch (result) {
        .before => -1,
        .equal => 0,
        .after => 1,
    };
}

pub fn comparePoint(self: *const Range, node: *Node, offset: u32) !i16 {
    // Check if node is in a different tree than the range
    const node_root = node.getRootNode(.{});
    const start_root = self._proto._start_container.getRootNode(.{});
    if (node_root != start_root) {
        return error.WrongDocument;
    }

    if (node._type == .document_type) {
        return error.InvalidNodeType;
    }

    if (offset > node.getLength()) {
        return error.IndexSizeError;
    }

    // Compare point with start boundary
    const cmp_start = AbstractRange.compareBoundaryPoints(
        node,
        offset,
        self._proto._start_container,
        self._proto._start_offset,
    );

    if (cmp_start == .before) {
        return -1;
    }

    const cmp_end = AbstractRange.compareBoundaryPoints(
        node,
        offset,
        self._proto._end_container,
        self._proto._end_offset,
    );

    return if (cmp_end == .after) 1 else 0;
}

fn isPointInRange(self: *const Range, node: *Node, offset: u32) !bool {
    // If node's root is different from the context object's root, return false
    const node_root = node.getRootNode(.{});
    const start_root = self._proto._start_container.getRootNode(.{});
    if (node_root != start_root) {
        return false;
    }

    if (node._type == .document_type) {
        return error.InvalidNodeType;
    }

    // If offset is greater than node's length, throw IndexSizeError
    if (offset > node.getLength()) {
        return error.IndexSizeError;
    }

    // If (node, offset) is before start or after end, return false
    const cmp_start = AbstractRange.compareBoundaryPoints(
        node,
        offset,
        self._proto._start_container,
        self._proto._start_offset,
    );

    if (cmp_start == .before) {
        return false;
    }

    const cmp_end = AbstractRange.compareBoundaryPoints(
        node,
        offset,
        self._proto._end_container,
        self._proto._end_offset,
    );

    return cmp_end != .after;
}

pub fn intersectsNode(self: *const Range, node: *Node) bool {
    // If node's root is different from the context object's root, return false
    const node_root = node.getRootNode(.{});
    const start_root = self._proto._start_container.getRootNode(.{});
    if (node_root != start_root) {
        return false;
    }

    // Let parent be node's parent
    const parent = node.parentNode() orelse {
        // If parent is null, return true
        return true;
    };

    // Let offset be node's index
    const offset = parent.getChildIndex(node) orelse {
        // Should not happen if node has a parent
        return false;
    };

    // If (parent, offset) is before end and (parent, offset + 1) is after start, return true
    const before_end = AbstractRange.compareBoundaryPoints(
        parent,
        offset,
        self._proto._end_container,
        self._proto._end_offset,
    );

    const after_start = AbstractRange.compareBoundaryPoints(
        parent,
        offset + 1,
        self._proto._start_container,
        self._proto._start_offset,
    );

    if (before_end == .before and after_start == .after) {
        return true;
    }

    // Return false
    return false;
}

fn cloneRange(self: *const Range, frame: *Frame) !*Range {
    const arena = try frame.getArena("Range.clone");
    errdefer arena.release();

    const clone = try frame._factory.abstractRange(arena, Range{ ._proto = undefined }, frame);
    clone._proto._end_offset = self._proto._end_offset;
    clone._proto._start_offset = self._proto._start_offset;
    clone._proto._end_container = self._proto._end_container;
    clone._proto._start_container = self._proto._start_container;
    return clone;
}

// DOM §5.5 "insert" node into the range, step by step: what's checked before
// the text is split, and where a collapsed range's end goes.
fn insertNode(self: *Range, node: *Node, frame: *Frame) !void {
    const start = self._proto._start_container;
    const offset = self._proto._start_offset;
    const start_text = start.is(Node.CData.Text);

    // 1. Not into a comment, a processing instruction, an orphan text, or
    // the node itself
    if (start == node) {
        return error.HierarchyError;
    }
    if (start.is(Node.CData)) |_| {
        if (start_text == null or start.parentNode() == null) {
            return error.HierarchyError;
        }
    }

    // 2-5. Before the text, or the child at the offset
    var reference: ?*Node = if (start_text != null) start else start.getChildAt(offset);
    const parent = if (reference) |r| r.parentNode().? else start;

    // 6. Checked before anything changes
    try Node.ensurePreInsertValidity(parent, node, reference, .insert);

    // 7. A text is split at the offset, even at its start or end
    if (start_text) |text| {
        reference = (try text.splitText(offset, frame)).asCData().asNode();
    }

    // 8. A node inserted before itself goes before what follows it
    if (reference == node) {
        reference = node.nextSibling();
    }

    // 9-11. Where a collapsed range's end goes: past what's inserted, as the
    // parent's children are once node leaves its own
    const was_collapsed = self._proto.getCollapsed();
    if (node.parentNode()) |old_parent| {
        _ = try old_parent.removeChild(node, frame);
    }
    var new_offset = if (reference) |r| parent.getChildIndex(r).? else parent.getLength();
    new_offset += if (node.is(DocumentFragment) != null) node.getLength() else 1;

    // 12
    _ = try parent.insertBefore(node, reference, frame);

    // 13
    if (was_collapsed) {
        try self.setEnd(parent, new_offset);
    }
}

// Range offsets in CharacterData are UTF-16 code units; convert one to a
// byte index into the UTF-8 data. An offset inside a surrogate pair rounds
// down to the code point and out-of-range offsets clamp to the end — the
// conversion is monotonic, so a (start, end) offset pair always converts to
// ordered byte offsets (an error-clamp here turned a mid-surrogate start
// into data.len, producing start > end and a slice panic).
fn byteOffset(data: []const u8, utf16_offset: u32) usize {
    return Node.CData.utf16OffsetToUtf8Floor(data, utf16_offset);
}

pub fn deleteContents(self: *Range, frame: *Frame) !void {
    if (self._proto.getCollapsed()) {
        return;
    }

    const start_node = self._proto._start_container;
    const start_offset = self._proto._start_offset;
    const end_node = self._proto._end_container;
    const end_offset = self._proto._end_offset;

    // Same CharacterData container: replace the data in place.
    if (start_node == end_node) {
        if (start_node.is(Node.CData)) |cdata| {
            try cdata.replaceData(start_offset, end_offset - start_offset, "", frame);
            try self.setStart(start_node, start_offset);
            try self.setEnd(start_node, start_offset);
            return;
        }
    }

    // Contained nodes whose parent isn't also contained, in tree order.
    var to_remove: std.ArrayList(*Node) = .empty;
    try self.collectContained(self._proto.getCommonAncestorContainer(), &to_remove, frame.call_arena);

    // Where the collapsed range ends up: the start point if the start node
    // is an inclusive ancestor of the end node; otherwise just after the
    // highest partially-contained ancestor of the start node.
    var new_node = start_node;
    var new_offset = start_offset;
    if (start_node != end_node and !start_node.contains(end_node)) {
        var reference = start_node;
        while (reference.parentNode()) |parent| {
            if (parent == end_node or parent.contains(end_node)) break;
            reference = parent;
        }
        new_node = reference.parentNode().?;
        new_offset = (new_node.getChildIndex(reference) orelse 0) + 1;
    }

    if (start_node.is(Node.CData)) |cdata| {
        const length: u32 = @intCast(cdata.getLength());
        try cdata.replaceData(start_offset, length - start_offset, "", frame);
    }

    for (to_remove.items) |node| {
        if (node.parentNode()) |parent| {
            _ = try parent.removeChild(node, frame);
        }
    }

    if (end_node.is(Node.CData)) |cdata| {
        try cdata.replaceData(0, end_offset, "", frame);
    }

    try self.setStart(new_node, new_offset);
    try self.setEnd(new_node, new_offset);
}

// A node is contained in the range when its whole extent lies between the
// range's boundary points. Appends the top-most contained nodes (those whose
// parent isn't contained) under `node`, without descending into them.
fn collectContained(self: *const Range, node: *Node, list: *std.ArrayList(*Node), arena: std.mem.Allocator) !void {
    var it = node.childrenIterator();
    while (it.next()) |c| {
        if (self.nodeContained(c)) {
            try list.append(arena, c);
        } else if (c.contains(self._proto._start_container) or c.contains(self._proto._end_container)) {
            // A non-contained child either straddles a boundary point or lies
            // entirely outside the range; only the former can have contained
            // descendants, so don't descend into the rest.
            try self.collectContained(c, list, arena);
        }
    }
}

fn nodeContained(self: *const Range, node: *Node) bool {
    return containedBetween(
        node,
        self._proto._start_container,
        self._proto._start_offset,
        self._proto._end_container,
        self._proto._end_offset,
    );
}

fn cloneContents(self: *const Range, frame: *Frame) !*DocumentFragment {
    const fragment = try DocumentFragment.init(self._proto._start_container.getDocument(frame), frame);
    if (self._proto.getCollapsed()) return fragment;

    try cloneContentsBetween(
        frame,
        fragment.asNode(),
        self._proto._start_container,
        self._proto._start_offset,
        self._proto._end_container,
        self._proto._end_offset,
    );
    return fragment;
}

// The DOM "clone the contents of a range" algorithm, on explicit boundary
// points so the partially-contained recursion doesn't need Range objects.
fn cloneContentsBetween(frame: *Frame, out: *Node, start_node: *Node, start_offset: u32, end_node: *Node, end_offset: u32) !void {
    if (start_node == end_node) {
        if (start_node.is(Node.CData)) |cdata| {
            const data = cdata.getData().str();
            const cloned = (try start_node.cloneNodeForAppending(false, out.getDocument(frame), frame)) orelse return;
            try cloned.setData(data[byteOffset(data, start_offset)..byteOffset(data, end_offset)], frame);
            _ = try out.appendChild(cloned, frame);
            return;
        }
    }

    // The closest common ancestor of the two boundary points.
    var common = start_node;
    while (common != end_node and !common.contains(end_node)) {
        common = common.parentNode() orelse break;
    }

    var child = common.firstChild();
    while (child) |c| : (child = c.nextSibling()) {
        const contains_start = c == start_node or c.contains(start_node);
        const contains_end = c == end_node or c.contains(end_node);

        if (contains_start) {
            // First partially contained child.
            if (c.is(Node.CData)) |cdata| {
                // c is the start node itself.
                const data = cdata.getData().str();
                const cloned = (try c.cloneNodeForAppending(false, out.getDocument(frame), frame)) orelse continue;
                try cloned.setData(data[byteOffset(data, start_offset)..], frame);
                _ = try out.appendChild(cloned, frame);
            } else {
                const cloned = (try c.cloneNodeForAppending(false, out.getDocument(frame), frame)) orelse continue;
                _ = try out.appendChild(cloned, frame);
                try cloneContentsBetween(frame, cloned, start_node, start_offset, c, c.getLength());
            }
        } else if (contains_end) {
            // Last partially contained child.
            if (c.is(Node.CData)) |cdata| {
                // c is the end node itself.
                const data = cdata.getData().str();
                const cloned = (try c.cloneNodeForAppending(false, out.getDocument(frame), frame)) orelse continue;
                try cloned.setData(data[0..byteOffset(data, end_offset)], frame);
                _ = try out.appendChild(cloned, frame);
            } else {
                const cloned = (try c.cloneNodeForAppending(false, out.getDocument(frame), frame)) orelse continue;
                _ = try out.appendChild(cloned, frame);
                try cloneContentsBetween(frame, cloned, c, 0, end_node, end_offset);
            }
        } else if (containedBetween(c, start_node, start_offset, end_node, end_offset)) {
            if (c._type == .document_type) {
                return error.HierarchyError;
            }
            const cloned = (try c.cloneNodeForAppending(true, out.getDocument(frame), frame)) orelse continue;
            _ = try out.appendChild(cloned, frame);
        }
    }
}

fn containedBetween(node: *Node, start_node: *Node, start_offset: u32, end_node: *Node, end_offset: u32) bool {
    const after_start = AbstractRange.compareBoundaryPoints(node, 0, start_node, start_offset) == .after;
    if (!after_start) return false;
    return AbstractRange.compareBoundaryPoints(node, node.getLength(), end_node, end_offset) == .before;
}

fn extractContents(self: *Range, frame: *Frame) !*DocumentFragment {
    const fragment = try DocumentFragment.init(self._proto._start_container.getDocument(frame), frame);
    if (self._proto.getCollapsed()) return fragment;

    const start_node = self._proto._start_container;
    const start_offset = self._proto._start_offset;
    const end_node = self._proto._end_container;
    const end_offset = self._proto._end_offset;

    // Where the range collapses to afterwards; same rule as deleteContents.
    var new_node = start_node;
    var new_offset = start_offset;
    if (start_node != end_node and !start_node.contains(end_node)) {
        var reference = start_node;
        while (reference.parentNode()) |parent| {
            if (parent == end_node or parent.contains(end_node)) break;
            reference = parent;
        }
        new_node = reference.parentNode().?;
        new_offset = (new_node.getChildIndex(reference) orelse 0) + 1;
    }

    try extractContentsBetween(frame, fragment.asNode(), start_node, start_offset, end_node, end_offset);

    try self.setStart(new_node, new_offset);
    try self.setEnd(new_node, new_offset);
    return fragment;
}

// The DOM "extract" algorithm: contained nodes MOVE into the output
// (preserving identity); only the partially contained boundary
// CharacterData nodes and the partially contained element shells are cloned.
// Children are classified before anything moves, since moving a contained
// child shifts the indices the boundary comparisons rely on.
fn extractContentsBetween(frame: *Frame, out: *Node, start_node: *Node, start_offset: u32, end_node: *Node, end_offset: u32) !void {
    if (start_node == end_node) {
        if (start_node.is(Node.CData)) |cdata| {
            const data = cdata.getData().str();
            const cloned = (try start_node.cloneNodeForAppending(false, out.getDocument(frame), frame)) orelse return;
            try cloned.setData(data[byteOffset(data, start_offset)..byteOffset(data, end_offset)], frame);
            _ = try out.appendChild(cloned, frame);
            try cdata.replaceData(start_offset, end_offset - start_offset, "", frame);
            return;
        }
    }

    var common = start_node;
    while (common != end_node and !common.contains(end_node)) {
        common = common.parentNode() orelse break;
    }

    var first_partial: ?*Node = null;
    var last_partial: ?*Node = null;
    var contained: std.ArrayList(*Node) = .empty;

    var child = common.firstChild();
    while (child) |c| : (child = c.nextSibling()) {
        if (c == start_node or c.contains(start_node)) {
            first_partial = c;
        } else if (c == end_node or c.contains(end_node)) {
            last_partial = c;
        } else if (containedBetween(c, start_node, start_offset, end_node, end_offset)) {
            if (c._type == .document_type) {
                return error.HierarchyError;
            }
            try contained.append(frame.call_arena, c);
        }
    }

    if (first_partial) |c| {
        if (c.is(Node.CData)) |cdata| {
            // c is the start node itself.
            const data = cdata.getData().str();
            const byte_start = byteOffset(data, start_offset);
            const cloned = (try c.cloneNodeForAppending(false, out.getDocument(frame), frame)) orelse return;
            try cloned.setData(data[byte_start..], frame);
            _ = try out.appendChild(cloned, frame);
            const length: u32 = @intCast(cdata.getLength());
            try cdata.replaceData(start_offset, length - start_offset, "", frame);
        } else {
            const cloned = (try c.cloneNodeForAppending(false, out.getDocument(frame), frame)) orelse return;
            _ = try out.appendChild(cloned, frame);
            try extractContentsBetween(frame, cloned, start_node, start_offset, c, c.getLength());
        }
    }

    for (contained.items) |c| {
        _ = try out.appendChild(c, frame);
    }

    if (last_partial) |c| {
        if (c.is(Node.CData)) |cdata| {
            // c is the end node itself.
            const data = cdata.getData().str();
            const cloned = (try c.cloneNodeForAppending(false, out.getDocument(frame), frame)) orelse return;
            try cloned.setData(data[0..byteOffset(data, end_offset)], frame);
            _ = try out.appendChild(cloned, frame);
            try cdata.replaceData(0, end_offset, "", frame);
        } else {
            const cloned = (try c.cloneNodeForAppending(false, out.getDocument(frame), frame)) orelse return;
            _ = try out.appendChild(cloned, frame);
            try extractContentsBetween(frame, cloned, c, 0, end_node, end_offset);
        }
    }
}

// DOM §5.5: the order matters, as what's extracted and emptied stays so when
// inserting throws
fn surroundContents(self: *Range, new_parent: *Node, frame: *Frame) !void {
    // 1. A node other than a text only partly in the range can't move into
    // new_parent whole
    const common = self.getCommonAncestorContainer();
    inline for (.{ self._proto._start_container, self._proto._end_container }) |boundary| {
        var node: ?*Node = boundary;
        while (node) |n| : (node = n.parentNode()) {
            if (n == common) break;
            if (n.is(Node.CData.Text) == null) {
                return error.InvalidStateError;
            }
        }
    }

    // 2
    switch (new_parent._type) {
        .document, .document_type, .document_fragment => return error.InvalidNodeType,
        else => {},
    }

    // 3. Extract contents
    const contents = try self.extractContents(frame);

    // 4. new_parent's own children go
    try new_parent.replaceChildren(&.{}, frame);

    // 5. Insert the new parent
    try self.insertNode(new_parent, frame);

    // Move contents into new parent
    _ = try new_parent.appendChild(contents.asNode(), frame);

    // Select the new parent's contents
    try self.selectNodeContents(new_parent);
}

fn createContextualFragment(self: *const Range, html: []const u8, frame: *Frame) !*DocumentFragment {
    var context_node = self._proto._start_container;

    // If start container is a text node, use its parent as context
    if (context_node.is(Node.CData)) |_| {
        context_node = context_node.parentNode() orelse context_node;
    }

    const document = context_node.getDocument(frame);
    const fragment = try DocumentFragment.init(document, frame);

    if (html.len == 0) {
        return fragment;
    }

    // Create a temporary element of the same type as the context for parsing
    // This preserves the parsing context without modifying the original node
    const temp_node = if (context_node.is(Node.Element)) |el|
        try Frame.node_factory.createElementNS(document, el._namespace, el.getTagNameLower(), null)
    else
        try Frame.node_factory.createElementNS(document, .html, "div", null);

    try Frame.parse.contextualFragment(frame, temp_node, html);

    // Move all parsed children to the fragment
    // Keep removing first child until temp element is empty
    const fragment_node = fragment.asNode();
    while (temp_node.firstChild()) |child| {
        frame.removeNode(temp_node, child, .{ .reconnect_to = fragment_node });
        try frame.appendNode(fragment_node, child, .{});
    }

    return fragment;
}

pub fn toString(self: *const Range, frame: *Frame) ![]const u8 {
    // Simplified implementation: just extract text content
    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    try self.writeTextContent(&buf.writer, null);
    return buf.written();
}

// Selection.toString is almost like Range.toString, except it does not include
// the text that an inert element hides.
pub fn toSelectionString(self: *const Range, frame: *Frame) ![]const u8 {
    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    try self.writeTextContent(&buf.writer, frame);
    return buf.written();
}

fn writeTextContent(self: *const Range, writer: *std.Io.Writer, skip_inert: ?*const Frame) !void {
    if (self._proto.getCollapsed()) return;

    const start_node = self._proto._start_container;
    const end_node = self._proto._end_container;
    const start_offset = self._proto._start_offset;
    const end_offset = self._proto._end_offset;

    // Same text node — just substring
    if (start_node == end_node) {
        if (start_node.is(Node.CData)) |cdata| {
            if (includeText(cdata, skip_inert)) {
                const data = cdata.getData().str();
                const s = byteOffset(data, start_offset);
                const e = byteOffset(data, end_offset);
                try writer.writeAll(data[s..e]);
            }
            return;
        }
    }

    const root = self._proto.getCommonAncestorContainer();

    // Partial start: if start container is a text node, write from offset to end
    if (start_node.is(Node.CData)) |cdata| {
        if (includeText(cdata, skip_inert)) {
            const data = cdata.getData().str();
            const s = byteOffset(data, start_offset);
            try writer.writeAll(data[s..]);
        }
    }

    // Walk fully-contained text nodes between the boundaries.
    // For text containers, the walk starts after that node.
    // For element containers, the walk starts at the child at offset.
    const walk_start: ?*Node = if (start_node.is(Node.CData) != null)
        nextInTreeOrder(start_node, root)
    else
        start_node.getChildAt(start_offset) orelse nextAfterSubtree(start_node, root);

    const walk_end: ?*Node = if (end_node.is(Node.CData) != null)
        end_node
    else
        end_node.getChildAt(end_offset) orelse nextAfterSubtree(end_node, root);

    if (walk_start) |start| {
        var current: ?*Node = start;
        while (current) |n| {
            if (walk_end) |we| {
                if (n == we) break;
            }
            if (n.is(Node.CData)) |cdata| {
                if (includeText(cdata, skip_inert)) {
                    try writer.writeAll(cdata.getData().str());
                }
            }
            current = nextInTreeOrder(n, root);
        }
    }

    // Partial end: if end container is a different text node, write from start to offset
    if (start_node != end_node) {
        if (end_node.is(Node.CData)) |cdata| {
            if (includeText(cdata, skip_inert)) {
                const data = cdata.getData().str();
                const e = byteOffset(data, end_offset);
                try writer.writeAll(data[0..e]);
            }
        }
    }
}

fn includeText(cdata: *Node.CData, skip_inert: ?*const Frame) bool {
    if (isCommentOrPI(cdata)) {
        return false;
    }
    const frame = skip_inert orelse return true;
    return cdata.asNode().isInert(frame) == false;
}

fn isCommentOrPI(cdata: *Node.CData) bool {
    return cdata.is(Node.CData.Comment) != null or cdata.is(Node.CData.ProcessingInstruction) != null;
}

fn nextInTreeOrder(node: *Node, root: *Node) ?*Node {
    if (node.firstChild()) |child| return child;
    return nextAfterSubtree(node, root);
}

fn nextAfterSubtree(node: *Node, root: *Node) ?*Node {
    var current = node;
    while (current != root) {
        if (current.nextSibling()) |sibling| return sibling;
        current = current.parentNode() orelse return null;
    }
    return null;
}

// One rect per selected element whose parent isn't selected, and one per
// selected piece of text, including text inside those elements.
fn clientRects(self: *const Range, frame: *Frame) ![]DOMRect.Data {
    if (self._proto.getCollapsed()) {
        return &.{};
    }
    const start_node = self._proto._start_container;
    const end_node = self._proto._end_container;
    const start_offset = self._proto._start_offset;
    const end_offset = self._proto._end_offset;

    var rects: std.ArrayList(DOMRect.Data) = .empty;

    if (start_node == end_node) {
        if (start_node.is(Node.CData)) |cdata| {
            try appendTextRect(&rects, cdata, start_offset, end_offset, frame);
            return rects.items;
        }
    }

    if (start_node.is(Node.CData)) |cdata| {
        try appendTextRect(&rects, cdata, start_offset, null, frame);
    }

    const root = self._proto.getCommonAncestorContainer();
    var current: ?*Node = if (start_node.is(Node.CData) != null)
        nextInTreeOrder(start_node, root)
    else
        start_node.getChildAt(start_offset) orelse nextAfterSubtree(start_node, root);
    const walk_end: ?*Node = if (end_node.is(Node.CData) != null)
        end_node
    else
        end_node.getChildAt(end_offset) orelse nextAfterSubtree(end_node, root);

    // The last element whose rect was added: its descendants add only text
    var covering: ?*Node = null;
    while (current) |node| : (current = nextInTreeOrder(node, root)) {
        if (node == walk_end) {
            break;
        }
        if (node.is(Node.CData)) |cdata| {
            try appendTextRect(&rects, cdata, 0, null, frame);
            continue;
        }
        const el = node.is(Node.Element) orelse continue;
        if (covering) |c| {
            if (c.contains(node)) {
                continue;
            }
            covering = null;
        }
        // An ancestor of the end boundary is only partly selected
        if (node.contains(end_node)) {
            continue;
        }
        covering = node;
        if (el.isVisible(frame)) {
            try rects.append(frame.local_arena, el.boundingClientRectValuesForVisible(frame));
        }
    }

    if (start_node != end_node) {
        if (end_node.is(Node.CData)) |cdata| {
            try appendTextRect(&rects, cdata, 0, end_offset, frame);
        }
    }
    return rects.items;
}

// The rect of cdata's text between two UTF-16 offsets; a null end is its end.
fn appendTextRect(rects: *std.ArrayList(DOMRect.Data), cdata: *Node.CData, start: u32, end: ?u32, frame: *Frame) !void {
    const rect = textRangeRect(cdata, start, end, frame) orelse return;
    try rects.append(frame.local_arena, rect);
}

// The rect of a whole text node, in the viewport of its own frame.
// null when the text has no box: a comment or PI, a hidden parent, only
// whitespace.
pub fn textRect(cdata: *Node.CData, frame: *Frame) ?DOMRect.Data {
    return textRangeRect(cdata, 0, null, frame);
}

fn textRangeRect(cdata: *Node.CData, start: u32, end: ?u32, frame: *Frame) ?DOMRect.Data {
    if (isCommentOrPI(cdata)) {
        return null;
    }
    // The element whose box holds the text: its parent, or the shadow host.
    const parent = cdata.asNode().parentNode() orelse return null;
    const element = layoutElement(parent) orelse return null;
    const data = cdata.getData().str();
    const s = byteOffset(data, start);
    const e = if (end) |offset| byteOffset(data, offset) else data.len;
    return measureText(element, data[s..e], frame);
}

// null when nothing in the range has a box
fn clientRect(self: *const Range, frame: *Frame) !?DOMRect.Data {
    if (self._proto.getCollapsed()) {
        return null;
    }

    if (self.textParent()) |parent| {
        // The range is over text that is covered by a single element
        return measureText(parent, try self.toString(frame), frame);
    }
    const element = self.getContainerElement(frame) orelse return null;
    if (element.isVisible(frame) == false) {
        return null;
    }
    return element.boundingClientRectValuesForVisible(frame);
}

// null if the range is contained within a single element
fn textParent(self: *const Range) ?*Node.Element {
    const start = self._proto._start_container;
    const end = self._proto._end_container;
    const start_is_text = start.is(Node.CData) != null;
    const end_is_text = end.is(Node.CData) != null;

    const parent = (if (start_is_text) start.parentNode() else start) orelse return null;
    const end_parent = (if (end_is_text) end.parentNode() else end) orelse return null;
    if (parent != end_parent) {
        return null;
    }
    const element = layoutElement(parent) orelse return null;
    if (start == end and start_is_text) {
        return element;
    }

    // Every child between the boundaries must be text
    const until: ?*Node = if (end_is_text) end else end.getChildAt(self._proto._end_offset);
    var current = if (start_is_text) start.nextSibling() else start.getChildAt(self._proto._start_offset);
    while (current) |node| : (current = node.nextSibling()) {
        if (node == until) {
            break;
        }
        if (node.is(Node.CData) == null) {
            return null;
        }
    }
    return element;
}

// Text inside a `display: contents` element has a box even though the element
// doesn't.
fn measureText(parent: *Node.Element, text: []const u8, frame: *Frame) ?DOMRect.Data {
    if (parent.isVisible(frame) == false) {
        return null;
    }
    const owner = parent.ownerFrame(frame) orelse return null;
    const style_manager = &owner._style_manager;
    const box = style_manager.boxElement(parent) orelse return null;
    // A drop-down's options: the select shows its chosen one itself
    if (StyleManager.inMenuList(parent)) {
        return null;
    }

    const font_size = style_manager.computedFontSize(parent);
    const lines = text_measure.layout(text, font_size, lineWidth(box, owner), style_manager.whiteSpace(parent));
    if (lines.count == 0) {
        return null;
    }

    // The text starts inside its box's padding
    const origin = box.clientOrigin(frame);
    return .{
        .x = origin.x + layout.contentStart(box, .width, owner),
        .y = origin.y + layout.contentStart(box, .height, owner),
        .width = lines.width,
        .height = lines.height(font_size),
    };
}

fn lineWidth(box: *Node.Element, owner: *Frame) f64 {
    const block = owner._style_manager.blockContainer(box) orelse {
        return @floatFromInt(owner.page.getViewport().width);
    };
    return layout.innerWidth(block, owner);
}

fn getContainerElement(self: *const Range, frame: *Frame) ?*Node.Element {
    const container = self._proto.getCommonAncestorContainer();
    const el = layoutElement(container) orelse blk: {
        const parent = container.parentNode() orelse return null;
        break :blk layoutElement(parent) orelse return null;
    };
    const owner = el.ownerFrame(frame) orelse return el;
    return owner._style_manager.boxElement(el);
}

// The element a node's children are laid out in: a shadow root's are its
// host's.
fn layoutElement(node: *Node) ?*Node.Element {
    if (node.is(Node.Element)) |el| {
        return el;
    }
    const shadow_root = node.is(Node.ShadowRoot) orelse return null;
    return shadow_root.getHost();
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Range);

    pub const Meta = struct {
        pub const name = "Range";
        pub var class_id: bridge.ClassId = undefined;
    };

    // Constants for compareBoundaryPoints
    pub const START_TO_START = bridge.property(0, .{ .template = true });
    pub const START_TO_END = bridge.property(1, .{ .template = true });
    pub const END_TO_END = bridge.property(2, .{ .template = true });
    pub const END_TO_START = bridge.property(3, .{ .template = true });

    pub const constructor = bridge.constructor(Range.init, .{});
    pub const commonAncestorContainer = bridge.accessor(Range.getCommonAncestorContainer, null, .{});
    pub const setStart = bridge.function(Range.setStart, .{});
    pub const setEnd = bridge.function(Range.setEnd, .{});
    pub const setStartBefore = bridge.function(Range.setStartBefore, .{});
    pub const setStartAfter = bridge.function(Range.setStartAfter, .{});
    pub const setEndBefore = bridge.function(Range.setEndBefore, .{});
    pub const setEndAfter = bridge.function(Range.setEndAfter, .{});
    pub const selectNode = bridge.function(Range.selectNode, .{});
    pub const selectNodeContents = bridge.function(Range.selectNodeContents, .{});
    pub const collapse = bridge.function(Range.collapse, .{});
    pub const detach = bridge.function(Range.detach, .{});
    pub const compareBoundaryPoints = bridge.function(Range.compareBoundaryPoints, .{});
    pub const comparePoint = bridge.function(Range.comparePoint, .{});
    pub const isPointInRange = bridge.function(Range.isPointInRange, .{});
    pub const intersectsNode = bridge.function(Range.intersectsNode, .{});
    pub const cloneRange = bridge.function(Range.cloneRange, .{});
    pub const insertNode = bridge.function(Range.insertNode, .{ .ce_reactions = true });
    pub const deleteContents = bridge.function(Range.deleteContents, .{ .ce_reactions = true });
    pub const cloneContents = bridge.function(Range.cloneContents, .{ .ce_reactions = true });
    pub const extractContents = bridge.function(Range.extractContents, .{ .ce_reactions = true });
    pub const surroundContents = bridge.function(Range.surroundContents, .{ .ce_reactions = true });
    pub const createContextualFragment = bridge.function(Range.createContextualFragment, .{ .ce_reactions = true });
    pub const toString = bridge.function(Range.toString, .{});
    pub const getBoundingClientRect = bridge.function(struct {
        fn wrap(self: *const Range, frame: *Frame) !js.NoIdentity(DOMRect) {
            return .wrap(try DOMRect.create(try self.clientRect(frame) orelse .{}, frame._factory));
        }
    }.wrap, .{});
    pub const getClientRects = bridge.function(struct {
        fn wrap(self: *const Range, frame: *Frame) ![]js.NoIdentity(DOMRect) {
            const rects = try self.clientRects(frame);
            const wrapped = try frame.local_arena.alloc(js.NoIdentity(DOMRect), rects.len);
            for (rects, wrapped) |rect, *w| {
                w.* = .wrap(try DOMRect.create(rect, frame._factory));
            }
            return wrapped;
        }
    }.wrap, .{});
};

const testing = @import("../../testing.zig");
test "WebApi: Range" {
    try testing.htmlRunner("range.html", .{});
}
test "WebApi: Range mutations" {
    try testing.htmlRunner("range_mutations.html", .{});
}
