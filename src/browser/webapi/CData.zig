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

const js = @import("../js/js.zig");
const Frame = @import("../Frame.zig");
const Factory = @import("../Factory.zig");

const Node = @import("Node.zig");
const Element = @import("Element.zig");
pub const Text = @import("cdata/Text.zig");
pub const Comment = @import("cdata/Comment.zig");
pub const CDATASection = @import("cdata/CDATASection.zig");
pub const ProcessingInstruction = @import("cdata/ProcessingInstruction.zig");

const String = lp.String;

const CData = @This();

pub const Proto = Node;

_type: Type,
_data: String = .empty,
// In debug, set so that we can check that we have a proper contiguous block
// of memory for the entire chain (and thus, simple pointer arithmetics will
// work to resolve the proto).
_proto_canary: if (lp.IS_DEBUG) *Node else void = undefined,

// The subtype's struct is not a payload here: it's the member laid out after
// the CData in the factory chain (see Factory.cdataNode), reachable via
// `subtype`.
pub const Type = enum(u8) {
    text,
    comment,
    cdata_section,
    processing_instruction,
};

pub fn Subtype(comptime tag: Type) type {
    return switch (tag) {
        .text => Text,
        .comment => Comment,
        .cdata_section => CDATASection,
        .processing_instruction => ProcessingInstruction,
    };
}

fn tagOf(comptime T: type) Type {
    if (T == Text) return .text;
    if (T == Comment) return .comment;
    if (T == CDATASection) return .cdata_section;
    if (T == ProcessingInstruction) return .processing_instruction;
    @compileError(@typeName(T) ++ " is not a CData subtype");
}

// Takes a const cdata but returns a mutable subtype; see Node.subtype.
pub fn subtype(self: *const CData, comptime T: type) *T {
    const offset = comptime Factory.chainOffsetOf(T, T) - Factory.chainOffsetOf(T, CData);
    const sub: *T = @ptrFromInt(@intFromPtr(self) + offset);
    if (comptime lp.IS_DEBUG) {
        // the arithmetic rides on factory-chain contiguity; the stored
        // back-pointer doubles as its canary
        if (comptime T == CDATASection) {
            std.debug.assert(sub._proto_canary._proto_canary == self);
        } else {
            std.debug.assert(sub._proto_canary == self);
        }
    }
    return sub;
}

/// Count UTF-16 code units in a UTF-8 string.
/// 4-byte UTF-8 sequences (codepoints >= U+10000) produce 2 UTF-16 code units (surrogate pair),
/// everything else produces 1.
pub fn utf16Len(data: []const u8) usize {
    // All-ASCII data (the common case) is one code unit per byte.
    for (data) |byte| {
        if (byte >= 0x80) {
            break;
        }
    } else return data.len;

    var count: usize = 0;
    var i: usize = 0;
    while (i < data.len) {
        const byte = data[i];
        const seq_len = std.unicode.utf8ByteSequenceLength(byte) catch {
            // Invalid UTF-8 byte — count as 1 code unit, advance 1 byte
            i += 1;
            count += 1;
            continue;
        };
        if (i + seq_len > data.len) {
            // Truncated sequence
            count += 1;
            i += 1;
            continue;
        }
        if (seq_len == 4) {
            count += 2; // surrogate pair
        } else {
            count += 1;
        }
        i += seq_len;
    }
    return count;
}

/// Convert a UTF-16 code unit offset to a UTF-8 byte offset.
/// Returns IndexSizeError if utf16_offset > utf16 length of data.
pub fn utf16OffsetToUtf8(data: []const u8, utf16_offset: usize) error{IndexSizeError}!usize {
    var utf16_pos: usize = 0;
    var i: usize = 0;
    while (i < data.len) {
        if (utf16_pos == utf16_offset) return i;
        const byte = data[i];
        const seq_len = std.unicode.utf8ByteSequenceLength(byte) catch {
            i += 1;
            utf16_pos += 1;
            continue;
        };
        if (i + seq_len > data.len) {
            utf16_pos += 1;
            i += 1;
            continue;
        }
        if (seq_len == 4) {
            utf16_pos += 2;
        } else {
            utf16_pos += 1;
        }
        i += seq_len;
    }
    // At end of string — valid only if offset equals total length
    if (utf16_pos == utf16_offset) return i;
    return error.IndexSizeError;
}

/// Convert a UTF-16 code unit offset to a UTF-8 byte offset, rounding an
/// offset that lands inside a surrogate pair down to the code point's start
/// and clamping an offset past the end to data.len. Unlike the exact-or-error
/// variant above, this is total and monotonic, so converting a start/end pair
/// always yields ordered byte offsets.
pub fn utf16OffsetToUtf8Floor(data: []const u8, utf16_offset: usize) usize {
    var utf16_pos: usize = 0;
    var i: usize = 0;
    while (i < data.len) {
        if (utf16_pos == utf16_offset) return i;
        const byte = data[i];
        const seq_len = std.unicode.utf8ByteSequenceLength(byte) catch {
            i += 1;
            utf16_pos += 1;
            continue;
        };
        if (i + seq_len > data.len) {
            utf16_pos += 1;
            i += 1;
            continue;
        }
        if (seq_len == 4) {
            if (utf16_offset == utf16_pos + 1) {
                // Between the two code units of a surrogate pair.
                return i;
            }
            utf16_pos += 2;
        } else {
            utf16_pos += 1;
        }
        i += seq_len;
    }
    return i;
}

/// Convert a UTF-16 code unit range to UTF-8 byte offsets in a single pass.
/// Returns IndexSizeError if utf16_start > utf16 length of data.
/// Clamps utf16_end to the actual string length if it exceeds it.
fn utf16RangeToUtf8(data: []const u8, utf16_start: usize, utf16_end: usize) !struct { start: usize, end: usize } {
    var i: usize = 0;
    var utf16_pos: usize = 0;
    var byte_start: ?usize = null;

    while (i < data.len) {
        // Record start offset when we reach it
        if (utf16_pos == utf16_start) {
            byte_start = i;
        }
        // If we've found start and reached end, return both
        if (utf16_pos == utf16_end and byte_start != null) {
            return .{ .start = byte_start.?, .end = i };
        }

        const byte = data[i];
        const seq_len = std.unicode.utf8ByteSequenceLength(byte) catch {
            i += 1;
            utf16_pos += 1;
            continue;
        };
        if (i + seq_len > data.len) {
            utf16_pos += 1;
            i += 1;
            continue;
        }
        utf16_pos += if (seq_len == 4) 2 else 1;
        i += seq_len;
    }

    // At end of string
    if (utf16_pos == utf16_start) {
        byte_start = i;
    }
    const start = byte_start orelse return error.IndexSizeError;
    // End is either exactly at utf16_end or clamped to string end
    return .{ .start = start, .end = i };
}

pub fn asNode(self: *CData) *Node {
    return Factory.protoOf(self);
}

pub fn is(self: *CData, comptime T: type) ?*T {
    if (self._type == comptime tagOf(T)) {
        return self.subtype(T);
    }
    if (T == Text and self._type == .cdata_section) {
        return self.subtype(Text);
    }
    return null;
}

pub fn getData(self: *const CData) String {
    return self._data;
}

const RenderOpts = struct {
    trim_left: bool = true,
    trim_right: bool = true,
};
// Replace successives whitespaces with one whitespace.
// Trims left and right according to the options.
// Returns true if the string ends with a trimmed whitespace.
pub fn render(self: *const CData, writer: *std.Io.Writer, opts: RenderOpts) !bool {
    var start: usize = 0;
    var prev_w: ?bool = null;
    var is_w: bool = undefined;
    const s = self._data.str();

    for (s, 0..) |c, i| {
        is_w = isCollapsibleSpace(c);

        // Detect the first char type.
        if (prev_w == null) {
            prev_w = is_w;
        }
        // The current char is the same kind of char, the chunk continues.
        if (prev_w.? == is_w) {
            continue;
        }

        // Starting here, the chunk changed.
        if (is_w) {
            // We have a chunk of non-whitespaces, we write it as it.
            try writer.writeAll(s[start..i]);
        } else {
            // We have a chunk of whitespaces, replace with one space,
            // depending the position.
            if (start > 0 or !opts.trim_left) {
                try writer.writeByte(' ');
            }
        }
        // Start the new chunk.
        prev_w = is_w;
        start = i;
    }
    // Write the reminder chunk.
    if (is_w) {
        // Last chunk is whitespaces.
        // If the string contains only whitespaces, don't write it.
        if (start > 0 and opts.trim_right == false) {
            try writer.writeByte(' ');
        } else {
            return true;
        }
    } else {
        // last chunk is non whitespaces.
        try writer.writeAll(s[start..]);
    }

    return false;
}

// CSS document white space. Form feed and vertical tab, whitespace to
// std.ascii, are ordinary characters to CSS and are never collapsed.
pub fn isCollapsibleSpace(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r' => true,
        else => false,
    };
}

pub fn setData(self: *CData, value: ?[]const u8, frame: *Frame) !void {
    const old_value = self._data;

    if (value) |v| {
        self._data = try frame.dupeSSO(v);
    } else {
        self._data = .empty;
    }

    self.dataChanged(old_value, frame);
}

/// JS bridge wrapper for `data` setter.
/// Per spec, setting .data runs replaceData(0, this.length, value),
/// which includes live range updates.
/// Handles [LegacyNullToEmptyString]: null → "" per spec.
fn _setData(self: *CData, value: js.Value, frame: *Frame) !void {
    const new_value: []const u8 = if (value.isNull()) "" else try value.toZig([]const u8);
    const length = self.getLength();
    try self.replaceData(0, length, new_value, frame);
}

pub fn format(self: *const CData, writer: *std.Io.Writer) !void {
    return switch (self._type) {
        .text => writer.print("<text>{f}</text>", .{self._data}),
        .comment => writer.print("<!-- {f} -->", .{self._data}),
        .cdata_section => writer.print("<![CDATA[{f}]]>", .{self._data}),
        .processing_instruction => writer.print("<?{s} {f}?>", .{ self.subtype(ProcessingInstruction)._target, self._data }),
    };
}

pub fn getLength(self: *const CData) usize {
    return utf16Len(self._data.str());
}

pub fn isEqualNode(self: *const CData, other: *const CData) bool {
    if (self._type != other._type) {
        return false;
    }

    if (self._type == .processing_instruction) {
        @branchHint(.unlikely);
        const self_target = self.subtype(ProcessingInstruction)._target;
        const other_target = other.subtype(ProcessingInstruction)._target;
        if (std.mem.eql(u8, self_target, other_target) == false) {
            return false;
        }
        // if the _targets are equal, we still want to compare the data
    }

    return self._data.eql(other._data);
}

fn dataChanged(self: *CData, old: String, frame: *Frame) void {
    Frame.change.textChanged(self, old, frame);
    if (self.asNode()._parent) |parent| {
        if (parent.is(Element.Html.Style)) |style| {
            style.childrenChanged(frame);
        }
    }
    Frame.observers.notifyCharacterDataChange(frame, self.asNode(), old);
}

fn appendData(self: *CData, data: []const u8, frame: *Frame) !void {
    // Per DOM spec, appendData(data) is replaceData(length, 0, data).
    const length = self.getLength();
    try self.replaceData(length, 0, data, frame);
}

fn deleteData(self: *CData, offset: usize, count: usize, frame: *Frame) !void {
    const end_utf16 = std.math.add(usize, offset, count) catch std.math.maxInt(usize);
    const range = try utf16RangeToUtf8(self._data.str(), offset, end_utf16);

    // Update live ranges per DOM spec replaceData steps (deleteData = replaceData with data="")
    const length = self.getLength();
    const effective_count: u32 = @intCast(@min(count, length - offset));
    frame.updateRangesForCharacterDataReplace(self.asNode(), @intCast(offset), effective_count, 0);

    const old_data = self._data;
    const old_value = old_data.str();
    if (range.start == 0) {
        self._data = try frame.dupeSSO(old_value[range.end..]);
    } else if (range.end >= old_value.len) {
        self._data = try frame.dupeSSO(old_value[0..range.start]);
    } else {
        // Deleting from middle - concat prefix and suffix
        self._data = try String.concat(frame.page_arena, &.{
            old_value[0..range.start],
            old_value[range.end..],
        });
    }
    self.dataChanged(old_data, frame);
}

pub fn insertData(self: *CData, offset: usize, data: []const u8, frame: *Frame) !void {
    const byte_offset = try utf16OffsetToUtf8(self._data.str(), offset);

    // Update live ranges per DOM spec replaceData steps (insertData = replaceData with count=0)
    frame.updateRangesForCharacterDataReplace(self.asNode(), @intCast(offset), 0, @intCast(utf16Len(data)));

    const old_value = self._data;
    const existing = old_value.str();
    self._data = try String.concat(frame.page_arena, &.{
        existing[0..byte_offset],
        data,
        existing[byte_offset..],
    });
    self.dataChanged(old_value, frame);
}

pub fn replaceData(self: *CData, offset: usize, count: usize, data: []const u8, frame: *Frame) !void {
    const end_utf16 = std.math.add(usize, offset, count) catch std.math.maxInt(usize);
    const range = try utf16RangeToUtf8(self._data.str(), offset, end_utf16);

    // Update live ranges per DOM spec replaceData steps
    const length = self.getLength();
    const effective_count: u32 = @intCast(@min(count, length - offset));
    frame.updateRangesForCharacterDataReplace(self.asNode(), @intCast(offset), effective_count, @intCast(utf16Len(data)));

    const old_value = self._data;
    const existing = old_value.str();
    self._data = try String.concat(frame.page_arena, &.{
        existing[0..range.start],
        data,
        existing[range.end..],
    });
    self.dataChanged(old_value, frame);
}

fn substringData(self: *const CData, offset: usize, count: usize) ![]const u8 {
    const end_utf16 = std.math.add(usize, offset, count) catch std.math.maxInt(usize);
    const range = try utf16RangeToUtf8(self._data.str(), offset, end_utf16);
    return self._data.str()[range.start..range.end];
}

pub fn remove(self: *CData, frame: *Frame) !void {
    const node = self.asNode();
    const parent = node.parentNode() orelse return;
    _ = try parent.removeChild(node, frame);
}

pub fn before(self: *CData, nodes: js.Variadic(Node.NodeOrText), frame: *Frame) !void {
    const node = self.asNode();
    const parent = node.parentNode() orelse return;

    for (nodes.values) |node_or_text| {
        const child = try node_or_text.toNode(node.getDocument(frame));
        _ = try parent.insertBefore(child, node, frame);
    }
}

pub fn after(self: *CData, nodes: js.Variadic(Node.NodeOrText), frame: *Frame) !void {
    const node = self.asNode();
    const parent = node.parentNode() orelse return;
    const viable_next = Node.NodeOrText.viableNextSibling(node, nodes.values);

    for (nodes.values) |node_or_text| {
        const child = try node_or_text.toNode(node.getDocument(frame));
        _ = try parent.insertBefore(child, viable_next, frame);
    }
}

pub fn replaceWith(self: *CData, nodes: js.Variadic(Node.NodeOrText), frame: *Frame) !void {
    return self.asNode().replaceWithNodes(nodes.values, frame);
}

pub fn nextElementSibling(self: *CData) ?*Node.Element {
    var maybe_sibling = self.asNode().nextSibling();
    while (maybe_sibling) |sibling| {
        if (sibling.is(Node.Element)) |el| return el;
        maybe_sibling = sibling.nextSibling();
    }
    return null;
}

pub fn previousElementSibling(self: *CData) ?*Node.Element {
    var maybe_sibling = self.asNode().previousSibling();
    while (maybe_sibling) |sibling| {
        if (sibling.is(Node.Element)) |el| return el;
        maybe_sibling = sibling.previousSibling();
    }
    return null;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CData);

    pub const Meta = struct {
        pub const name = "CharacterData";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const data = bridge.accessor(CData.getData, CData._setData, .{ .ce_reactions = true });
    pub const length = bridge.accessor(CData.getLength, null, .{});

    pub const appendData = bridge.function(CData.appendData, .{ .ce_reactions = true });
    pub const deleteData = bridge.function(CData.deleteData, .{ .ce_reactions = true });
    pub const insertData = bridge.function(CData.insertData, .{ .ce_reactions = true });
    pub const replaceData = bridge.function(CData.replaceData, .{ .ce_reactions = true });
    pub const substringData = bridge.function(CData.substringData, .{});

    pub const remove = bridge.function(CData.remove, .{ .ce_reactions = true, .unscopable = true });
    pub const before = bridge.function(CData.before, .{ .ce_reactions = true, .unscopable = true });
    pub const after = bridge.function(CData.after, .{ .ce_reactions = true, .unscopable = true });
    pub const replaceWith = bridge.function(CData.replaceWith, .{ .ce_reactions = true, .unscopable = true });

    pub const nextElementSibling = bridge.accessor(CData.nextElementSibling, null, .{});
    pub const previousElementSibling = bridge.accessor(CData.previousElementSibling, null, .{});
};

const testing = @import("../../testing.zig");
test "WebApi: CData" {
    try testing.htmlRunner("cdata", .{});
}

test "WebApi: CData.render" {
    const allocator = std.testing.allocator;

    const TestCase = struct {
        value: []const u8,
        expected: []const u8,
        result: bool = false,
        opts: RenderOpts = .{},
    };

    const test_cases = [_]TestCase{
        .{ .value = "   ", .expected = "", .result = true },
        .{ .value = "   ", .expected = "", .opts = .{ .trim_left = false, .trim_right = false }, .result = true },
        .{ .value = "foo bar", .expected = "foo bar" },
        .{ .value = "foo  bar", .expected = "foo bar" },
        .{ .value = "  foo bar", .expected = "foo bar" },
        .{ .value = "foo bar  ", .expected = "foo bar", .result = true },
        .{ .value = "  foo  bar  ", .expected = "foo bar", .result = true },
        .{ .value = "foo\n\tbar", .expected = "foo bar" },
        .{ .value = "\tfoo bar   baz   \t\n yeah\r\n", .expected = "foo bar baz yeah", .result = true },
        .{ .value = "  foo bar", .expected = " foo bar", .opts = .{ .trim_left = false } },
        .{ .value = "foo bar  ", .expected = "foo bar ", .opts = .{ .trim_right = false } },
        .{ .value = "  foo bar  ", .expected = " foo bar ", .opts = .{ .trim_left = false, .trim_right = false } },
    };

    var buffer = std.Io.Writer.Allocating.init(allocator);
    defer buffer.deinit();
    for (test_cases) |test_case| {
        buffer.clearRetainingCapacity();

        const cdata = CData{
            ._type = .text,
            ._data = .wrap(test_case.value),
        };

        const result = try cdata.render(&buffer.writer, test_case.opts);

        try std.testing.expectEqualStrings(test_case.expected, buffer.written());
        try std.testing.expect(result == test_case.result);
    }
}

test "utf16Len" {
    // ASCII: 1 byte = 1 code unit each
    try std.testing.expectEqual(@as(usize, 0), utf16Len(""));
    try std.testing.expectEqual(@as(usize, 5), utf16Len("hello"));
    // CJK: 3 bytes UTF-8 = 1 UTF-16 code unit each
    try std.testing.expectEqual(@as(usize, 2), utf16Len("資料")); // 6 bytes, 2 code units
    // Emoji U+1F320: 4 bytes UTF-8 = 2 UTF-16 code units (surrogate pair)
    try std.testing.expectEqual(@as(usize, 2), utf16Len("🌠")); // 4 bytes, 2 code units
    // Mixed: 🌠(2) + " test "(6) + 🌠(2) + " TEST"(5) = 15
    try std.testing.expectEqual(@as(usize, 15), utf16Len("🌠 test 🌠 TEST"));
    // 2-byte UTF-8 (e.g. é U+00E9): 1 UTF-16 code unit
    try std.testing.expectEqual(@as(usize, 4), utf16Len("café")); // c(1) + a(1) + f(1) + é(1)
}

test "utf16OffsetToUtf8" {
    // ASCII: offsets map 1:1
    try std.testing.expectEqual(@as(usize, 0), try utf16OffsetToUtf8("hello", 0));
    try std.testing.expectEqual(@as(usize, 3), try utf16OffsetToUtf8("hello", 3));
    try std.testing.expectEqual(@as(usize, 5), try utf16OffsetToUtf8("hello", 5)); // end
    try std.testing.expectError(error.IndexSizeError, utf16OffsetToUtf8("hello", 6)); // past end

    // CJK "資料" (6 bytes, 2 UTF-16 code units)
    try std.testing.expectEqual(@as(usize, 0), try utf16OffsetToUtf8("資料", 0)); // before 資
    try std.testing.expectEqual(@as(usize, 3), try utf16OffsetToUtf8("資料", 1)); // before 料
    try std.testing.expectEqual(@as(usize, 6), try utf16OffsetToUtf8("資料", 2)); // end
    try std.testing.expectError(error.IndexSizeError, utf16OffsetToUtf8("資料", 3));

    // Emoji "🌠AB" (4+1+1 = 6 bytes; 2+1+1 = 4 UTF-16 code units)
    try std.testing.expectEqual(@as(usize, 0), try utf16OffsetToUtf8("🌠AB", 0)); // before 🌠
    // offset 1 lands inside the surrogate pair — still valid UTF-16 offset
    try std.testing.expectEqual(@as(usize, 4), try utf16OffsetToUtf8("🌠AB", 2)); // before A
    try std.testing.expectEqual(@as(usize, 5), try utf16OffsetToUtf8("🌠AB", 3)); // before B
    try std.testing.expectEqual(@as(usize, 6), try utf16OffsetToUtf8("🌠AB", 4)); // end

    // Empty string: only offset 0 is valid
    try std.testing.expectEqual(@as(usize, 0), try utf16OffsetToUtf8("", 0));
    try std.testing.expectError(error.IndexSizeError, utf16OffsetToUtf8("", 1));
}

test "utf16OffsetToUtf8Floor" {
    // ASCII: identical to the exact variant, clamps past the end
    try std.testing.expectEqual(@as(usize, 0), utf16OffsetToUtf8Floor("hello", 0));
    try std.testing.expectEqual(@as(usize, 3), utf16OffsetToUtf8Floor("hello", 3));
    try std.testing.expectEqual(@as(usize, 5), utf16OffsetToUtf8Floor("hello", 5));
    try std.testing.expectEqual(@as(usize, 5), utf16OffsetToUtf8Floor("hello", 6)); // clamped

    // Emoji "🌠AB" (4+1+1 = 6 bytes; 2+1+1 = 4 UTF-16 code units).
    // Offset 1 lands inside the surrogate pair and rounds down to its start.
    try std.testing.expectEqual(@as(usize, 0), utf16OffsetToUtf8Floor("🌠AB", 0));
    try std.testing.expectEqual(@as(usize, 0), utf16OffsetToUtf8Floor("🌠AB", 1)); // mid-surrogate
    try std.testing.expectEqual(@as(usize, 4), utf16OffsetToUtf8Floor("🌠AB", 2));
    try std.testing.expectEqual(@as(usize, 5), utf16OffsetToUtf8Floor("🌠AB", 3));
    try std.testing.expectEqual(@as(usize, 6), utf16OffsetToUtf8Floor("🌠AB", 4));
    try std.testing.expectEqual(@as(usize, 6), utf16OffsetToUtf8Floor("🌠AB", 5)); // clamped

    // Trailing surrogate pair: mid-surrogate at the very end still floors
    try std.testing.expectEqual(@as(usize, 1), utf16OffsetToUtf8Floor("A🌠", 2)); // mid-surrogate
    try std.testing.expectEqual(@as(usize, 5), utf16OffsetToUtf8Floor("A🌠", 3));

    // Empty string
    try std.testing.expectEqual(@as(usize, 0), utf16OffsetToUtf8Floor("", 0));
    try std.testing.expectEqual(@as(usize, 0), utf16OffsetToUtf8Floor("", 1)); // clamped
}

test "utf16RangeToUtf8" {
    // ASCII: basic range
    {
        const result = try utf16RangeToUtf8("hello", 1, 4);
        try std.testing.expectEqual(@as(usize, 1), result.start);
        try std.testing.expectEqual(@as(usize, 4), result.end);
    }

    // ASCII: range to end
    {
        const result = try utf16RangeToUtf8("hello", 2, 5);
        try std.testing.expectEqual(@as(usize, 2), result.start);
        try std.testing.expectEqual(@as(usize, 5), result.end);
    }

    // ASCII: range past end (should clamp)
    {
        const result = try utf16RangeToUtf8("hello", 2, 100);
        try std.testing.expectEqual(@as(usize, 2), result.start);
        try std.testing.expectEqual(@as(usize, 5), result.end); // clamped
    }

    // ASCII: full range
    {
        const result = try utf16RangeToUtf8("hello", 0, 5);
        try std.testing.expectEqual(@as(usize, 0), result.start);
        try std.testing.expectEqual(@as(usize, 5), result.end);
    }

    // ASCII: start past end
    try std.testing.expectError(error.IndexSizeError, utf16RangeToUtf8("hello", 6, 10));

    // CJK "資料" (6 bytes, 2 UTF-16 code units)
    {
        const result = try utf16RangeToUtf8("資料", 0, 1);
        try std.testing.expectEqual(@as(usize, 0), result.start);
        try std.testing.expectEqual(@as(usize, 3), result.end); // after 資
    }

    {
        const result = try utf16RangeToUtf8("資料", 1, 2);
        try std.testing.expectEqual(@as(usize, 3), result.start); // before 料
        try std.testing.expectEqual(@as(usize, 6), result.end); // end
    }

    {
        const result = try utf16RangeToUtf8("資料", 0, 2);
        try std.testing.expectEqual(@as(usize, 0), result.start);
        try std.testing.expectEqual(@as(usize, 6), result.end);
    }

    // Emoji "🌠AB" (4+1+1 = 6 bytes; 2+1+1 = 4 UTF-16 code units)
    {
        const result = try utf16RangeToUtf8("🌠AB", 0, 2);
        try std.testing.expectEqual(@as(usize, 0), result.start);
        try std.testing.expectEqual(@as(usize, 4), result.end); // after 🌠
    }

    {
        const result = try utf16RangeToUtf8("🌠AB", 2, 3);
        try std.testing.expectEqual(@as(usize, 4), result.start); // before A
        try std.testing.expectEqual(@as(usize, 5), result.end); // before B
    }

    {
        const result = try utf16RangeToUtf8("🌠AB", 0, 4);
        try std.testing.expectEqual(@as(usize, 0), result.start);
        try std.testing.expectEqual(@as(usize, 6), result.end);
    }

    // Empty string
    {
        const result = try utf16RangeToUtf8("", 0, 0);
        try std.testing.expectEqual(@as(usize, 0), result.start);
        try std.testing.expectEqual(@as(usize, 0), result.end);
    }

    {
        const result = try utf16RangeToUtf8("", 0, 100);
        try std.testing.expectEqual(@as(usize, 0), result.start);
        try std.testing.expectEqual(@as(usize, 0), result.end); // clamped
    }

    // Mixed "🌠 test 🌠" (4+1+4+1+4 = 14 bytes; 2+1+4+1+2 = 10 UTF-16 code units)
    {
        const result = try utf16RangeToUtf8("🌠 test 🌠", 3, 7);
        try std.testing.expectEqual(@as(usize, 5), result.start); // before 'test'
        try std.testing.expectEqual(@as(usize, 9), result.end); // after 'test', before second space
    }
}
