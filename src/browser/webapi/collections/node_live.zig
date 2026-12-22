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

const Frame = @import("../../Frame.zig");

const Node = @import("../Node.zig");
const Element = @import("../Element.zig");
const TreeWalker = @import("../TreeWalker.zig");
const Selector = @import("../selector/Selector.zig");
const Form = @import("../element/html/Form.zig");
const Table = @import("../element/html/Table.zig");
const HTMLDocument = @import("../HTMLDocument.zig");

const String = lp.String;

const Mode = enum {
    tag,
    tag_name,
    tag_name_ns,
    class_name,
    name,
    all_elements,
    child_elements,
    child_tag,
    cells,
    table_rows,
    select_options,
    selected_options,
    links,
    anchors,
    form,
    listed,
    document_named,
};

const ClassNameFilter = struct {
    arena: *lp.Arena,
    names: [][]const u8,
    // getElementsByClassName matches class names ASCII case-insensitively
    // when the document is in quirks mode.
    case_insensitive: bool = false,
};

const TagNameFilter = struct {
    name: String,
    arena: *lp.Arena,
};

const TagNameNsFilter = struct {
    namespace: ?Element.Namespace, // null means wildcard "*"
    local_name: String,
    // null for a comptime local name (DataList's options), which owns nothing.
    arena: ?*lp.Arena = null,
};

const Filters = union(Mode) {
    tag: Element.Tag,
    tag_name: TagNameFilter,
    tag_name_ns: TagNameNsFilter,
    class_name: ClassNameFilter,
    name: []const u8,
    all_elements,
    child_elements,
    child_tag: Element.Tag,
    cells,
    table_rows,
    select_options,
    selected_options,
    links,
    anchors,
    form: struct { form: *Form, form_id: ?[]const u8, image_buttons: bool, outputs: bool, listed: bool },
    listed,
    document_named: []const u8,

    fn TypeOf(comptime mode: Mode) type {
        @setEvalBranchQuota(10_000);
        return @FieldType(Filters, @tagName(mode));
    }
};

// Operations on the live DOM can be inefficient. Do we really have to walk
// through the entire tree, filtering out elements we don't care about, every
// time .length is called?
// To improve this, we track the "version" of the DOM (root.version). If the
// version changes between operations, than we have to restart and pay the full
// price.
// But, if the version hasn't changed, then we can leverage other stateful data
// to improve performance. For example, we cache the length property. So once
// we've walked the tree to figure the length, we can re-use the cached property
// if the DOM is unchanged (i.e. if our _cached_version == page.collectionVersion()).
//
// We do something similar for indexed getter (e.g. coll[4]), by preserving the
// last node visited in the tree (implicitly by not resetting the TreeWalker).
// If the DOM version is unchanged and the new index >= the last one, we can do
// not have to reset our TreeWalker. This optimizes the common case of accessing
// the collection via incrementing indexes.
// The element that walk returned is kept alongside its index (see _cursor_element), so
// re-reading the same index - `coll[i].a` then `coll[i].b` - is free too.
//
// Decrementing indexes (for (i = coll.length - 1; i >= 0; i--) coll[i]) are
// covered too: length leaves the cursor on the last element, and a smaller index
// steps back from the cursor when that's closer than starting over.

pub fn NodeLive(comptime mode: Mode) type {
    const Filter = Filters.TypeOf(mode);
    const TW = switch (mode) {
        .tag, .tag_name, .tag_name_ns, .class_name, .name, .all_elements, .links, .anchors, .form, .listed, .document_named => TreeWalker.FullExcludeSelf,
        .child_elements, .child_tag, .cells => TreeWalker.Children,
        .table_rows => Table.RowWalker,
        // A select's options can sit anywhere below it, so these two walk the
        // subtree and filter on the option's ancestors instead.
        .select_options, .selected_options => TreeWalker.FullExcludeSelf,
    };
    return struct {
        _tw: TW,
        _filter: Filter,
        // The cursor is the last element we handed out, and the index it was
        // handed out for. The TreeWalker is parked immediately after it, so the
        // next element it yields is the one at `_cursor_index + 1`. A null
        // element means there is no cursor: the TreeWalker is back at its start
        // position and _cursor_index is meaningless.
        _cursor_element: ?*Element,
        // A collection's length is a u32, so an index always fits.
        _cursor_index: u32,
        // no_length until the length has been counted.
        _last_length: u32,
        _cached_version: usize,

        const Self = @This();

        const no_length = std.math.maxInt(u32);

        // Table.RowWalker's order isn't tree order, it can only go forward.
        const can_step_back = mode != .table_rows;

        pub fn init(root: *Node, filter: Filter, frame: *Frame) Self {
            return .{
                ._cursor_element = null,
                ._cursor_index = 0,
                ._last_length = no_length,
                ._filter = filter,
                ._tw = TW.init(root, .{}),
                ._cached_version = frame.page.collectionVersion(),
            };
        }

        pub fn deinit(self: *const Self) void {
            switch (comptime mode) {
                .tag_name, .class_name => self._filter.arena.release(),
                .tag_name_ns => if (self._filter.arena) |arena| arena.release(),
                else => {},
            }
        }

        pub fn length(self: *Self, frame: *const Frame) u32 {
            if (self.versionCheck(frame)) {
                // the DOM version hasn't changed, use the cached version if
                // we have one
                if (self._last_length != no_length) {
                    return self._last_length;
                }
                // not ideal, but this can happen if list[x] is called followed
                // by list.length.
                self._tw.reset();
                self._cursor_element = null;
            }
            // If we're here, it means it's either the first time we're called
            // or the DOM version has changed. Either way, the _tw should be
            // at the start position, with no cursor. This should always be the
            // case, but we're asserting to make sure, else we'd count from the
            // middle of the collection.
            lp.assert(self._cursor_element == null, "NodeLives.length", .{ .index = self._cursor_index });

            const tw = &self._tw;

            var l: u32 = 0;
            var last: ?*Element = null;
            while (self.nextTw(tw)) |el| {
                l += 1;
                last = el;
            }

            self._last_length = l;
            if (comptime can_step_back) {
                if (last) |el| {
                    // coll[coll.length - 1] is often next
                    self.setCursor(el, l - 1);
                    return l;
                }
            }
            tw.reset();
            return l;
        }

        pub fn getAtIndex(self: *Self, index: usize, frame: *const Frame) ?*Element {
            _ = self.versionCheck(frame);

            var current: usize = 0;
            if (self._cursor_element) |cursor_element| {
                const cursor_index: usize = self._cursor_index;
                if (index == cursor_index) {
                    // asking for the element we just handed out
                    return cursor_element;
                }
                if (index > cursor_index) {
                    // the walker is parked after cursor_element
                    current = cursor_index + 1;
                } else {
                    if (comptime can_step_back) {
                        // Both distances are in elements of the collection
                        if (cursor_index - index <= index + 1) {
                            if (self.stepBack(cursor_element, cursor_index - index)) |el| {
                                self.setCursor(el, @intCast(index));
                                return el;
                            }
                        }
                    }
                    self._tw.reset();
                    self._cursor_element = null;
                }
            }

            const tw = &self._tw;
            while (self.nextTw(tw)) |el| {
                if (index == current) {
                    self._cursor_index = @intCast(current);
                    self._cursor_element = el;
                    return el;
                }
                current += 1;
            }

            // Out of range, and the walker is now spent. Rewind, so that a
            // null cursor keeps meaning "the walker is at its start".
            tw.reset();
            self._cursor_element = null;
            return null;
        }

        // The element `count` places before `from` in the collection
        fn stepBack(self: *const Self, from: *Element, count: usize) ?*Element {
            var remaining = count;
            var node = from.asNode();
            while (self._tw.before(node)) |previous| {
                node = previous;
                if (self.matches(node)) {
                    remaining -= 1;
                    if (remaining == 0) {
                        return node.as(Element);
                    }
                }
            }
            return null;
        }

        fn setCursor(self: *Self, el: *Element, index: u32) void {
            self._tw.parkAfter(el.asNode());
            self._cursor_index = index;
            self._cursor_element = el;
        }

        pub fn getByName(self: *Self, name: []const u8) ?*Element {
            // The id map holds the root's first element with that id.
            const by_id = Frame.getElementByIdFromNode(self._tw._root, name);
            if (by_id) |element| {
                const node = element.asNode();
                if (self._tw.contains(node) and self.matches(node)) {
                    return element;
                }
            }

            // Walk the collection. That first element can be outside it while a
            // later one with the same id is inside, so ids are checked here too
            // (only when the id exists at all). An id match wins over a name match.

            // Gives us a TreeWalker based on the original, but reset to the
            // root. Doing this preserves any cache data we have for other calls
            // (like length or getAtIndex)
            const check_id = by_id != null;
            var first_named: ?*Element = null;
            var tw = self._tw.clone();
            while (self.nextTw(&tw)) |element| {
                if (check_id) {
                    if (element.getId()) |id| {
                        if (std.mem.eql(u8, id, name)) {
                            return element;
                        }
                    }
                }
                if (first_named != null) {
                    continue;
                }
                // Per spec, only HTML-namespace elements are exposed via
                // their name attribute (ids expose any element).
                if (element._namespace != .html) {
                    continue;
                }
                const element_name = element.getName() orelse continue;
                if (std.mem.eql(u8, element_name, name)) {
                    if (check_id == false) {
                        return element;
                    }
                    first_named = element;
                }
            }
            return first_named;
        }

        // Advances the shared TreeWalker, keeping the cursor in step with it so
        // that this can be mixed with getAtIndex.
        pub fn next(self: *Self) ?*Element {
            const el = self.nextTw(&self._tw) orelse return null;
            self._cursor_index = if (self._cursor_element == null) 0 else self._cursor_index + 1;
            self._cursor_element = el;
            return el;
        }

        pub fn nextTw(self: *Self, tw: *TW) ?*Element {
            while (tw.next()) |node| {
                if (self.matches(node)) {
                    return node.as(Element);
                }
            }
            return null;
        }

        fn matches(self: *const Self, node: *Node) bool {
            switch (mode) {
                .tag => {
                    const el = node.is(Element) orelse return false;
                    // For HTML namespace elements, we can use the optimized tag comparison.
                    // For other namespaces (XML, SVG custom elements, etc.), fall back to string comparison.
                    if (el._namespace == .html) {
                        return el.getTag() == self._filter;
                    }
                    // For non-HTML elements, compare by tag name string
                    const element_tag = el.getTagNameLower();
                    return std.mem.eql(u8, element_tag, @tagName(self._filter));
                },
                .tag_name => {
                    // If we're in `tag_name` mode, then the tag_name isn't
                    // a known tag. It could be a custom element, heading, or
                    // any generic element. Compare against the element's tag name.
                    // Per spec, getElementsByTagName is case-insensitive for HTML
                    // namespace elements, case-sensitive for others.
                    const el = node.is(Element) orelse return false;
                    const element_tag = el.getTagNameLower();
                    if (el._namespace == .html) {
                        return std.ascii.eqlIgnoreCase(element_tag, self._filter.name.str());
                    }
                    return std.mem.eql(u8, element_tag, self._filter.name.str());
                },
                .tag_name_ns => {
                    const el = node.is(Element) orelse return false;
                    if (self._filter.namespace) |ns| {
                        if (el._namespace != ns) return false;
                    }
                    // ok, namespace matches, check local name
                    if (self._filter.local_name.eql(comptime .wrap("*"))) {
                        // wildcard, match-all
                        return true;
                    }
                    return self._filter.local_name.eqlSlice(el.getLocalName());
                },
                .class_name => {
                    if (self._filter.names.len == 0) {
                        return false;
                    }

                    const el = node.is(Element) orelse return false;
                    const class_attr = el.getAttributeInterned("class") orelse return false;
                    for (self._filter.names) |class_name| {
                        if (!Selector.classAttributeContainsCase(class_attr, class_name, self._filter.case_insensitive)) {
                            return false;
                        }
                    }
                    return true;
                },
                .name => {
                    const el = node.is(Element) orelse return false;
                    // getElementsByName only considers HTML elements.
                    if (el._namespace != .html) return false;
                    const name_attr = el.getName() orelse return false;
                    return std.mem.eql(u8, name_attr, self._filter);
                },
                .all_elements => return node._type == .element,
                .child_elements => return node._type == .element,
                .child_tag => {
                    const el = node.is(Element) orelse return false;
                    // getTag() is namespace-blind: an SVG "tr" reports .tr
                    if (el._namespace != .html) return false;
                    return el.getTag() == self._filter;
                },
                .cells => {
                    // HTMLTableRowElement.cells: td and th children.
                    const el = node.is(Element) orelse return false;
                    return el.is(Element.Html.TableCell) != null;
                },
                // the RowWalker only yields rows
                .table_rows => return true,
                .select_options, .selected_options => {
                    const opt = node.is(Element.Html.Option) orelse return false;

                    // only if it's in the root <select>'s list of options
                    const parent = node.parentNode() orelse return false;
                    const pos = Element.Html.Select.listPosition(parent) orelse return false;
                    if (pos.select.asNode() != self._tw._root) {
                        return false;
                    }

                    return if (comptime mode == .selected_options) opt.getSelected() else true;
                },
                .links => {
                    // Links are <a> elements with href attribute (TODO: also <area> when implemented)
                    const el = node.is(Element) orelse return false;
                    const Anchor = Element.Html.Anchor;
                    if (el.is(Anchor) == null) return false;
                    return el.hasAttributeInterned("href");
                },
                .anchors => {
                    // Anchors are <a> elements with name attribute
                    const el = node.is(Element) orelse return false;
                    const Anchor = Element.Html.Anchor;
                    if (el.is(Anchor) == null) return false;
                    return el.hasName();
                },
                .form => {
                    const el = node.is(Element) orelse return false;
                    if (el._type != .html) {
                        return false;
                    }
                    const is_control = isFormControl(el) or switch (el.getTag()) {
                        .output => self._filter.outputs or self._filter.listed,
                        .fieldset, .object => self._filter.listed,
                        else => false,
                    };
                    if (is_control == false) {
                        return false;
                    }
                    if (self._filter.image_buttons == false) {
                        if (el.is(Element.Html.Input)) |input| {
                            if (input._input_type == .image) {
                                return false;
                            }
                        }
                    }

                    if (self._filter.form_id) |form_id| {
                        if (el.getAttributeSafe(comptime .wrap("form"))) |element_form_attr| {
                            return std.mem.eql(u8, element_form_attr, form_id);
                        }
                    } else if (el.hasAttributeSafe(comptime .wrap("form"))) {
                        // Form has no id, element explicitly references another form
                        return false;
                    }

                    // No form attribute - match if descendant of our form
                    // This does an O(depth) ancestor walk for each control in the form.
                    //
                    // TODO: If profiling shows this is a bottleneck:
                    // When we first encounter the form element during tree walk, we could
                    // do a one-time reverse walk to find the LAST control that belongs to
                    // this form (checking both form controls and their form= attributes).
                    // Store that element in a new FormState. Then as we traverse
                    // forward:
                    //   - Set is_within_form = true when we enter the form element
                    //   - Return true immediately for any control while is_within_form
                    //   - Set is_within_form = false when we reach that last element
                    // This trades one O(form_size) reverse walk for N O(depth) ancestor
                    // checks, where N = number of controls. For forms with many nested
                    // controls, this could be significantly faster.
                    return self._filter.form.asNode().contains(node);
                },
                .listed => {
                    const el = node.is(Element) orelse return false;
                    if (el._type != .html) {
                        return false;
                    }
                    return isFormControl(el) or switch (el.getTag()) {
                        .output, .fieldset, .object => true,
                        else => false,
                    };
                },
                .document_named => {
                    const el = node.is(Element) orelse return false;
                    return HTMLDocument.isNamed(el, self._filter);
                },
            }
        }

        fn isFormControl(el: *Element) bool {
            const html = el.subtype(Element.Html);
            return switch (html._type) {
                .input, .button, .select, .textarea => true,
                .custom => html.subtype(Element.Html.Custom).isFormAssociated(),
                else => false,
            };
        }

        fn versionCheck(self: *Self, frame: *const Frame) bool {
            const current = frame.page.collectionVersion();
            if (current == self._cached_version) {
                return true;
            }

            self._tw.reset();
            self._cursor_element = null;
            self._last_length = no_length;
            self._cached_version = current;
            return false;
        }

        const HTMLCollection = @import("HTMLCollection.zig");

        pub fn runtimeGenericWrap(self: Self, frame: *Frame) !*HTMLCollection {
            return frame._factory.create(self.htmlCollectionValue());
        }

        pub fn htmlCollectionValue(self: Self) HTMLCollection {
            return switch (mode) {
                .name => @compileError("name mode wraps as a NodeList"),
                .tag => .{ ._data = .{ .tag = self } },
                .tag_name => .{ ._data = .{ .tag_name = self } },
                .tag_name_ns => .{ ._data = .{ .tag_name_ns = self } },
                .class_name => .{ ._data = .{ .class_name = self } },
                .all_elements => .{ ._data = .{ .all_elements = self } },
                .child_elements => .{ ._data = .{ .child_elements = self } },
                .child_tag => .{ ._data = .{ .child_tag = self } },
                .cells => .{ ._data = .{ .cells = self } },
                .table_rows => .{ ._data = .{ .table_rows = self } },
                .select_options => .{ ._data = .{ .select_options = self } },
                .selected_options => .{ ._data = .{ .selected_options = self } },
                .links => .{ ._data = .{ .links = self } },
                .anchors => .{ ._data = .{ .anchors = self } },
                .form => .{ ._data = .{ .form = self } },
                .listed => .{ ._data = .{ .listed = self } },
                .document_named => .{ ._data = .{ .document_named = self } },
            };
        }
    };
}

const testing = @import("../../../testing.zig");
test "WebApi: NodeLive" {
    try testing.htmlRunner("collections/live_collections.html", .{});
}

// Indexed access is linear when the cursor works and quadratic when it doesn't,
// which no assertion on the returned elements can tell apart. So scan two
// collections a factor of TIMES apart and compare: linear work grows by TIMES,
// quadratic by TIMES squared. Comparing two back-to-back measurements on the
// same machine keeps this out of reach of how fast that machine is.
test "NodeLive: indexed reads stay linear" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const SMALL = 2000;
    const TIMES = 10;
    // well above TIMES, well below TIMES squared
    const LIMIT = TIMES * 3;

    const small = try buildSpans(frame, SMALL);
    const large = try buildSpans(frame, SMALL * TIMES);

    {
        const ratio = growth(frame, small, SMALL, large, SMALL * TIMES, ascendingScan);
        try testing.expect(ratio < LIMIT);
    }

    {
        const ratio = growth(frame, small, SMALL, large, SMALL * TIMES, repeatedScan);
        try testing.expect(ratio < LIMIT);
    }

    {
        const ratio = growth(frame, small, SMALL, large, SMALL * TIMES, descendingScan);
        try testing.expect(ratio < LIMIT);
    }
}

fn buildSpans(frame: *Frame, count: usize) !*Node {
    const div = try frame.window._document.createElement("div", null, frame);
    const html = try frame.page_arena.alloc(u8, count * "<span></span>".len);
    var i: usize = 0;
    while (i < html.len) : (i += "<span></span>".len) {
        @memcpy(html[i..][0.."<span></span>".len], "<span></span>");
    }
    try Frame.parse.htmlAsChildren(frame, div.asNode(), html);
    return div.asNode();
}

fn ascendingScan(root: *Node, count: usize, frame: *Frame) void {
    var nodes = NodeLive(.tag).init(root, .span, frame);
    for (0..count) |i| {
        std.debug.assert(nodes.getAtIndex(i, frame) != null);
    }
}

fn descendingScan(root: *Node, count: usize, frame: *Frame) void {
    var nodes = NodeLive(.tag).init(root, .span, frame);
    var i: usize = nodes.length(frame);
    std.debug.assert(i == count);
    while (i > 0) {
        i -= 1;
        std.debug.assert(nodes.getAtIndex(i, frame) != null);
    }
}

fn repeatedScan(root: *Node, count: usize, frame: *Frame) void {
    // the shape of `list[i].foo; list[i].bar`
    var nodes = NodeLive(.tag).init(root, .span, frame);
    for (0..count) |i| {
        std.debug.assert(nodes.getAtIndex(i, frame) != null);
        std.debug.assert(nodes.getAtIndex(i, frame) != null);
    }
}

fn growth(
    frame: *Frame,
    small: *Node,
    small_count: usize,
    large: *Node,
    large_count: usize,
    scan: fn (*Node, usize, *Frame) void,
) f64 {
    var small_us: u64 = std.math.maxInt(u64);
    var large_us: u64 = std.math.maxInt(u64);
    // A pause (preemption, page fault) only ever adds time, so the fastest of
    // a few runs is the work itself. A single run is ~1ms on the large set, so
    // one 2ms hiccup on a busy CI runner was enough to trip LIMIT.
    for (0..5) |_| {
        const start_small = lp.datetime.microTimestamp(.awake);
        scan(small, small_count, frame);
        small_us = @min(small_us, lp.datetime.microTimestamp(.awake) - start_small);

        const start_large = lp.datetime.microTimestamp(.awake);
        scan(large, large_count, frame);
        large_us = @min(large_us, lp.datetime.microTimestamp(.awake) - start_large);
    }

    return @as(f64, @floatFromInt(large_us)) / @as(f64, @floatFromInt(@max(small_us, 1)));
}
