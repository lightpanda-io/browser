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
// along with this program.  See <https://www.gnu.org/licenses/>.

const std = @import("std");
const lp = @import("lightpanda");

const interactive = @import("browser/interactive.zig");
const SelectorPath = @import("browser/SelectorPath.zig");

const CData = @import("browser/webapi/CData.zig");
const Element = @import("browser/webapi/Element.zig");
const Label = @import("browser/webapi/element/html/Label.zig");
const Node = @import("browser/webapi/Node.zig");
const AXNode = @import("server/cdp/AXNode.zig");

const NodeRegistry = @import("NodeRegistry.zig");
const isAllWhitespace = @import("string.zig").isAllWhitespace;
const isOneOf = @import("string.zig").isOneOf;

const log = lp.log;
const Frame = lp.Frame;

const Self = @This();

dom_node: *Node,
registry: Registry,
frame: *Frame,
arena: std.mem.Allocator,
prune: bool,
interactive_only: bool,
max_depth: u32,
max_bytes: ?u32,
ids: bool,
link_urls: bool,
with_frames: bool,
frame_depth: u8 = 0,

const max_frame_depth: u8 = 16;

pub const Registry = union(enum) {
    // ids a client can later resolve back to their node
    persisted: *NodeRegistry,
    // one-shot dump that can't be reversed, e.g. --dump semantic_tree
    ephemeral: *NodeRegistry.Id,
};

pub const Opts = struct {
    prune: bool = true,
    interactive_only: bool = false,
    max_depth: u32 = std.math.maxInt(u32) - 1,
    // Text output only.
    max_bytes: ?u32 = null,
    /// Text form: lead each line with its backendNodeId and mark interactive
    /// nodes `[i]`, for a reader that acts on nodes. A model that only reads
    /// the page gets nothing from either.
    ids: bool = true,
    /// Text form: follow each link with ` -> ` and where it goes, without the
    /// query or fragment, and as a bare path when it stays on this site.
    link_urls: bool = false,
    /// Descend into loaded iframe content documents under their `Iframe` node.
    with_frames: bool = false,
};

/// `frame` only seeds the owner lookup; the tree is walked with the frame
/// that owns `node`. A node whose document has no frame (DOMParser, XHR, or
/// a frame that has since navigated away) has no styles or layout to
/// describe.
pub fn init(arena: std.mem.Allocator, node: *Node, registry: Registry, frame: *Frame, opts: Opts) error{FramelessNode}!Self {
    return .{
        .dom_node = node,
        .registry = registry,
        .frame = node.ownerFrame(frame) orelse return error.FramelessNode,
        .arena = arena,
        .prune = opts.prune,
        .interactive_only = opts.interactive_only,
        .max_depth = opts.max_depth,
        .max_bytes = opts.max_bytes,
        .ids = opts.ids,
        .link_urls = opts.link_urls,
        .with_frames = opts.with_frames,
    };
}

/// Walk the pruned tree with `visitor`: `visit(*Node, *NodeData) !Walk`
/// says which descendants to visit, `leave() !void` closes a
/// visited node. An optional `visitPruned(*Node, *NodeData) !bool` sees the
/// nodes pruning skips, and returns whether to get a `leave()` for it too.
fn visitAll(self: @This(), visitor: anytype) error{WriteFailed}!void {
    var xpath_buffer: std.ArrayList(u8) = .empty;
    var names: std.Io.Writer.Allocating = .init(self.arena);
    var tag_counts: std.ArrayList(TagCounts) = .empty;
    const listener_targets = interactive.buildListenerTargetMap(self.frame, self.arena) catch |err| {
        log.err(.app, "listener map failed", .{ .err = err });
        return error.WriteFailed;
    };
    var label_index: Label.LabelByForIndex = .{};
    var ctx: WalkContext = .{
        .xpath_buffer = &xpath_buffer,
        .names = &names,
        .tag_counts = &tag_counts,
        .listener_targets = listener_targets,
        .label_index = &label_index,
    };
    self.walk(&ctx, visitor) catch |err| {
        log.err(.app, "semantic tree walk failed", .{ .err = err });
        return error.WriteFailed;
    };
}

pub fn jsonStringify(self: @This(), jw: *std.json.Stringify) error{WriteFailed}!void {
    var visitor = JsonVisitor{ .jw = jw, .tree = self };
    return self.visitAll(&visitor);
}

/// Past `max_bytes`, lines are kept by priority, records round-robin, and
/// dropped lines are counted in `[more]` markers.
pub fn textStringify(self: @This(), writer: *std.Io.Writer) error{WriteFailed}!void {
    const max_bytes = self.max_bytes orelse {
        var visitor: TextVisitor = .{ .writer = writer, .tree = self };
        return self.visitAll(&visitor);
    };
    var collector: LineCollector = .{
        .tree = self,
        .text = .init(self.arena),
    };
    try self.visitAll(&collector);
    const text = collector.text.written();
    if (text.len <= max_bytes) return writer.writeAll(text);
    const budget: Budget = Budget.init(self.arena, text, collector.lines.items, max_bytes) catch return error.WriteFailed;
    try budget.render(self.arena, writer);
}

const TextVisitor = struct {
    writer: *std.Io.Writer,
    tree: Self,
    depth: u32 = 0,
    /// Per open node, whether it took a line and so indents its children.
    indents: std.ArrayList(bool) = .empty,

    pub fn visit(self: *TextVisitor, node: *Node, data: *NodeData) !Walk {
        // Without ids, a wrapper with no role, name or state would be a blank
        // line: skip it and let its children take its place.
        if (!self.tree.ids and isBlankLine(node, data)) {
            try self.indents.append(self.tree.arena, false);
            return .all;
        }
        try self.indents.append(self.tree.arena, true);
        try self.writer.splatByteAll(' ', self.depth);
        const line = try self.tree.writeTextLine(self.writer, node, data);
        try self.writer.writeByte('\n');
        self.depth += 1;
        return line.children;
    }

    pub fn leave(self: *TextVisitor) !void {
        if (self.indents.pop().?) self.depth -= 1;
    }
};

const Priority = enum(u3) { critical, heading, named, text, chrome };

const Line = struct {
    id: NodeRegistry.Id,
    // Into the collector's text buffer, indent and newline included.
    start: u32,
    end: u32,
    depth: u32,
    parent: ?u32,
    priority: Priority,
    // Says something itself (a name, text or value), not only through children.
    contentful: bool,
    // A pruned row, list or landmark, or the pruned walk root: never printed,
    // but it groups its lines into a record and scopes their markers.
    hidden: bool,
    // Inside an alert or status message, all of which is critical.
    critical_subtree: bool,
    // Inside site navigation, all of which ranks last unless critical.
    chrome_subtree: bool,
    subtree_len: u32 = 1,
    // Printed lines in the subtree, this one included.
    printed_len: u32,

    fn childDepth(line: Line) u32 {
        return line.depth + @intFromBool(!line.hidden);
    }

    fn printedBelow(line: Line) u32 {
        return line.printed_len - @intFromBool(!line.hidden);
    }
};

const LineCollector = struct {
    tree: Self,
    text: std.Io.Writer.Allocating,
    lines: std.ArrayList(Line) = .empty,
    current: ?u32 = null,

    pub fn visit(self: *LineCollector, node: *Node, data: *NodeData) !Walk {
        const start = self.text.written().len;
        try self.text.writer.splatByteAll(' ', self.depth());
        const line = try self.tree.writeTextLine(&self.text.writer, node, data);
        try self.text.writer.writeByte('\n');
        try self.append(node, data, start, .{
            .hidden = false,
            .contentful = line.contentful,
            .priority = linePriority(node, data, self.tree.frame),
        });
        return line.children;
    }

    pub fn visitPruned(self: *LineCollector, node: *Node, data: *NodeData) !bool {
        // The walk root always gets a line, so the output has a single top.
        const anchor = (structural_roles.get(data.role) orelse .wrapper) == .anchor;
        if (self.current != null and !anchor) return false;
        try self.append(node, data, self.text.written().len, .{ .hidden = true, .contentful = false, .priority = .text });
        return true;
    }

    pub fn leave(self: *LineCollector) !void {
        const index = self.current.?;
        const line = &self.lines.items[index];
        line.subtree_len = @intCast(self.lines.items.len - index);
        self.current = line.parent;
        if (line.parent) |p| self.lines.items[p].printed_len += line.printed_len;
    }

    const Own = struct { hidden: bool, contentful: bool, priority: Priority };

    fn append(self: *LineCollector, node: *Node, data: *NodeData, start: usize, own: Own) !void {
        const inherited = if (self.current) |p| self.lines.items[p].critical_subtree else false;
        const role_scope = critical_roles.get(data.role);
        const critical = inherited or role_scope != null;
        const chrome = (if (self.current) |p| self.lines.items[p].chrome_subtree else false) or chrome_roles.has(data.role);

        // delay generating the id / tracking the node in the registry until
        // we know the node actually gets added.
        const id = try self.tree.nodeId(node, data);
        try self.lines.append(self.tree.arena, .{
            .id = id,
            .start = @intCast(start),
            .end = @intCast(self.text.written().len),
            .depth = self.depth(),
            .parent = self.current,
            .priority = if (critical) .critical else if (chrome) .chrome else own.priority,
            .contentful = own.contentful,
            .hidden = own.hidden,
            .critical_subtree = inherited or role_scope == .subtree,
            .chrome_subtree = chrome,
            .printed_len = @intFromBool(!own.hidden),
        });
        self.current = @intCast(self.lines.items.len - 1);
    }

    fn depth(self: *const LineCollector) u32 {
        return if (self.current) |p| self.lines.items[p].childDepth() else 0;
    }
};

// Ordered: an inner scope can widen an outer one, never narrow it.
const critical_roles = std.StaticStringMap(enum { self, subtree }).initComptime(.{
    // Their message is their children.
    .{ "alert", .subtree },
    .{ "status", .subtree },
    // External stylesheets are off by default, so a menu or drawer that an
    // author class hides still looks like an open dialog: promoting its
    // controls would hand them the budget.
    .{ "dialog", .self },
    .{ "alertdialog", .self },
});

// Menus and footers often come before the content, with more links than it.
// A banner is left out: it holds the search box and the cart.
const chrome_roles = std.StaticStringMap(void).initComptime(.{
    .{ "navigation", {} },
    .{ "complementary", {} },
    .{ "contentinfo", {} },
});

fn linePriority(node: *Node, data: *const NodeData, frame: *Frame) Priority {
    if (node.is(Element)) |el| {
        if (frame.document._active_element == el) return .critical;
        if (std.mem.eql(u8, el.getAttributeSafe(comptime .wrap("aria-invalid")) orelse "", "true")) return .critical;
    }
    if (data.value != null or data.options != null or data.checked != null or data.aria.expanded != null or data.aria.checked != null) return .named;
    const named = data.name != null and data.name.?.len > 0;
    // Headings outline the page, and a record's title is often one.
    if (named and std.mem.eql(u8, data.role, "heading")) return .heading;
    if (named and !std.mem.eql(u8, data.role, "StaticText")) return .named;
    return .text;
}

const Budget = struct {
    text: []const u8,
    lines: []const Line,
    kept: []bool,
    // For a kept line: how many printed lines have it as their nearest kept ancestor.
    omitted: []u32,

    fn init(arena: std.mem.Allocator, text: []const u8, lines: []const Line, max_bytes: usize) !Budget {
        var self: Budget = .{
            .text = text,
            .lines = lines,
            .kept = try arena.alloc(bool, lines.len),
            .omitted = try arena.alloc(u32, lines.len),
        };
        @memset(self.kept, false);
        @memset(self.omitted, 0);

        // The walk root is always kept, so a tiny budget can still be exceeded.
        const root = lines[0];
        self.kept[0] = true;
        self.omitted[0] = root.printedBelow();
        var used = lineCost(root) + markerCost(root, self.omitted[0]);

        const limit = max_bytes -| trailerCost(root.printed_len);
        var chain: std.ArrayList(u32) = .empty;
        for (try candidateOrder(arena, lines)) |i| {
            if (self.kept[i]) continue;
            chain.clearRetainingCapacity();
            var c = i;
            while (!self.kept[c]) : (c = lines[c].parent.?) {
                try chain.append(arena, c);
            }
            const new_used = self.chainCost(chain.items, used);
            if (new_used <= limit) {
                self.keep(chain.items);
                used = new_used;
            }
        }
        return self;
    }

    /// `used` once `chain`, a candidate then its unkept ancestors, is kept.
    fn chainCost(self: *const Budget, chain: []const u32, used: usize) usize {
        var total = used;
        var below: u32 = 0;
        for (chain) |c| {
            const line = self.lines[c];
            total += lineCost(line) + markerCost(line, line.printedBelow() - below);
            below = line.printed_len;
        }
        const p = self.lines[chain[chain.len - 1]].parent.?;
        return total + markerCost(self.lines[p], self.omitted[p] - below) - markerCost(self.lines[p], self.omitted[p]);
    }

    fn keep(self: *Budget, chain: []const u32) void {
        var it = std.mem.reverseIterator(chain);
        while (it.next()) |c| {
            const line = self.lines[c];
            self.omitted[line.parent.?] -= line.printed_len;
            self.kept[c] = true;
            self.omitted[c] = line.printedBelow();
        }
    }

    fn render(self: *const Budget, arena: std.mem.Allocator, writer: *std.Io.Writer) error{WriteFailed}!void {
        var pending: std.ArrayList(u32) = .empty;
        var shown: usize = 0;
        for (self.lines, 0..) |line, i| {
            while (pending.getLastOrNull()) |p| {
                if (p + self.lines[p].subtree_len > i) break;
                try writeMarker(writer, self.lines[p], self.omitted[p]);
                _ = pending.pop();
            }
            if (!self.kept[i]) continue;
            try writer.writeAll(self.text[line.start..line.end]);
            shown += @intFromBool(!line.hidden);
            if (self.omitted[i] > 0) {
                pending.append(arena, @intCast(i)) catch return error.WriteFailed;
            }
        }
        while (pending.pop()) |p| {
            try writeMarker(writer, self.lines[p], self.omitted[p]);
        }
        try writer.print(trailer_fmt, .{ shown, self.lines[0].printed_len });
    }

    /// Contentful lines by (priority, rank among same-priority siblings): with
    /// rows and list items as hidden parents, that takes records round-robin.
    /// Containers only come in as the ancestors of a kept line.
    fn candidateOrder(arena: std.mem.Allocator, lines: []const Line) ![]u32 {
        const rank = try arena.alloc(u32, lines.len);
        const next = try arena.alloc(std.EnumArray(Priority, u32), lines.len);
        @memset(next, .initFill(0));
        var keys: std.ArrayList(u64) = .empty;
        rank[0] = 0;
        for (lines[1..], 1..) |line, i| {
            // Nested detail never outranks its parent.
            const parent = line.parent.?;
            if (line.hidden) {
                rank[i] = rank[parent];
                continue;
            }
            const counter = next[parent].getPtr(line.priority);
            rank[i] = @max(counter.*, rank[parent]);
            counter.* += 1;
            if (!line.contentful and line.priority != .critical) continue;
            const r: u64 = @min(rank[i], std.math.maxInt(u29));
            try keys.append(arena, @as(u64, @backingInt(line.priority)) << 61 | r << 32 | i);
        }
        std.mem.sort(u64, keys.items, {}, std.sort.asc(u64));

        const order = try arena.alloc(u32, keys.items.len);
        for (order, keys.items) |*o, key| o.* = @truncate(key);
        return order;
    }

    const trailer_fmt = "[showing {d} of {d} nodes; read a [+N more @id] with tree backendNodeId=id]\n";

    fn lineCost(line: Line) usize {
        return line.end - line.start;
    }

    fn markerCost(line: Line, omitted: u32) usize {
        if (omitted == 0) return 0;
        var counter: std.Io.Writer.Discarding = .init(&.{});
        writeMarker(&counter.writer, line, omitted) catch unreachable;
        return @intCast(counter.fullCount());
    }

    fn trailerCost(total: usize) usize {
        return std.fmt.count(trailer_fmt, .{ total, total });
    }

    fn writeMarker(writer: *std.Io.Writer, line: Line, omitted: u32) error{WriteFailed}!void {
        try writer.splatByteAll(' ', line.childDepth());
        // Scoping `tree` to the walk root returns the same budget problem.
        if (line.parent == null) {
            try writer.print("[+{d} more; raise maxBytes]\n", .{omitted});
        } else {
            try writer.print("[+{d} more @{d}]\n", .{ omitted, line.id });
        }
    }
};

const OptionData = struct {
    value: []const u8,
    text: []const u8,
    selected: bool,
};

const NodeData = struct {
    id: ?NodeRegistry.Id = null, // registered on first use
    axn: AXNode,
    role: []const u8,
    name: ?[]const u8,
    value: ?[]const u8,
    options: ?[]OptionData = null,
    checked: ?bool = null,
    aria: AXNode.Writer.AriaProperties = .{},
    // Null in a shadow tree: an XPath can't reach into one.
    xpath: ?[]const u8,
    interactive: bool,
    disabled: bool,
    tag_name: []const u8,
};

const TagCounts = std.StringArrayHashMapUnmanaged(usize);

const WalkContext = struct {
    xpath_buffer: *std.ArrayList(u8),
    // The names of the open nodes, one after the other.
    names: *std.Io.Writer.Allocating,
    // For the xpath index of an open node's children. Indexed at the node's
    // depth. TagCounts are re-used by this index (freeing into the Arena would
    // just "leak" memory in the arena)
    tag_counts: *std.ArrayList(TagCounts),
    listener_targets: interactive.ListenerTargetMap,
    label_index: *Label.LabelByForIndex,
};

// A node whose children are still being walked
const Open = struct {
    next_child: ?*Node,
    name: ?NameRange, // The children's parent_name
    names_len: usize,
    invisible: bool, // visibility:hidden, so its text children are too
    aria_disabled: bool, // effective aria-disabled state inherited by descendants
    controls_only: bool, // Walk.controls from it or an ancestor
    xpath_len: usize,
    children_xpath: ChildrenXPath,
    // Whether the visitor gets a `leave()` once the children are done.
    opened: bool,
};

// How an open node's children get their xpath.
const ChildrenXPath = enum {
    // Its DOM children, indexed in walk order.
    counted,
    // A slot's assigned nodes: the host's light children, indexed among them.
    slotted,
    // A shadow tree's nodes.
    none,
};

// Slice within WalkContext.names (memory moves as it grows, so we do it
// index-based)
const NameRange = struct {
    start: usize,
    len: usize,

    fn slice(self: NameRange, names: *std.Io.Writer.Allocating) []const u8 {
        return names.written()[self.start..][0..self.len];
    }
};

fn walk(self: @This(), ctx: *WalkContext, visitor: anytype) !void {
    var stack: std.ArrayList(Open) = .empty;
    defer stack.deinit(self.arena);

    const parent_aria_disabled = if (self.dom_node.flatTreeParent(self.frame)) |p| p.isAriaDisabled(self.frame) else false;
    try self.visitNode(ctx, &stack, self.dom_node, null, false, parent_aria_disabled, false, visitor, 1);
    while (stack.items.len > 0) {
        // Everything read from `top` is read before visitNode, which can grow (move) the stack.
        const top = &stack.items[stack.items.len - 1];
        if (top.next_child) |child| {
            top.next_child = child.flatNextSibling(self.frame);

            var index: ?usize = null;
            if (xpathTag(child)) |tag| switch (top.children_xpath) {
                .none => {},
                .counted => {
                    const gop = try ctx.tag_counts.items[stack.items.len - 1].getOrPut(self.arena, tag);
                    if (!gop.found_existing) {
                        gop.value_ptr.* = 0;
                    }
                    gop.value_ptr.* += 1;
                    index = gop.value_ptr.*;
                },
                // The slot's host is the nearest node with an xpath, so the
                // buffer holds its path.
                .slotted => if (!child.isInShadowTree()) {
                    index = lightIndex(child, tag);
                },
            };

            try self.visitNode(ctx, &stack, child, top.name, top.invisible, top.aria_disabled, top.controls_only, visitor, index);
            continue;
        }

        const done = stack.pop().?;
        if (done.opened) {
            try visitor.leave();
        }
        ctx.xpath_buffer.shrinkRetainingCapacity(done.xpath_len);
        ctx.names.shrinkRetainingCapacity(done.names_len);
    }
}

// Every ancestor of `node` below the root is open, so the stack's length is its depth.
fn visitNode(
    self: @This(),
    ctx: *WalkContext,
    stack: *std.ArrayList(Open),
    node: *Node,
    parent_name_range: ?NameRange,
    parent_invisible: bool,
    parent_aria_disabled: bool,
    controls_only: bool,
    visitor: anytype,
    // Its xpath index, null when it has no xpath.
    index: ?usize,
) !void {
    const current_depth = stack.items.len;
    if (current_depth > self.max_depth) return;

    // 1. Skip non-content nodes. An invisible element is passed through, not
    // cut: a descendant can be visible again.
    var invisible = false;
    if (node.is(Element)) |el| {
        const tag = el.getTag();
        if (tag.isMetadata() or tag == .svg) return;

        // We handle options/optgroups natively inside their parents, skip them in the general walk
        if (tag == .datalist or tag == .option or tag == .optgroup) return;

        // Not just the element's own display: a slotted element inherits
        // from its slot. The cascade applies the UA `[hidden]` fallback, so
        // an author `display` rule wins over the attribute.
        switch (self.frame._style_manager.rendering(el)) {
            .none => return,
            .invisible => invisible = true,
            .visible => {},
        }
    } else if (node.is(CData.Text)) |text_node| {
        if (parent_invisible or controls_only) return;
        if (node.parentElement()) |parent| {
            if (self.frame._style_manager.contentSkip(parent) == .contents) {
                // content-visibility: hidden renders the parent but not its text
                return;
            }
        }
        const text = text_node.ownData();
        if (isAllWhitespace(text)) {
            return;
        }
    } else if (node._type != .document and node._type != .document_fragment) {
        return;
    }

    const axn = AXNode.fromNode(node);
    const role = try axn.getRole();

    var is_interactive = false;
    var is_disabled = false;
    const own_aria_disabled = if (node.is(Element)) |el| el.ariaDisabledState() else null;
    const aria_disabled = own_aria_disabled orelse parent_aria_disabled;
    var value: ?[]const u8 = null;
    var options: ?[]OptionData = null;
    var checked: ?bool = null;
    var tag_name: []const u8 = "text";

    if (invisible) {
        // Never printed: skip reading its value and interactivity.
        tag_name = node.as(Element).getTagNameLower();
    } else if (node.is(Element)) |el| {
        tag_name = el.getTagNameLower();

        if (el.is(Element.Html.Input)) |input| {
            value = input.getRedactedValue();
            if (input._input_type == .checkbox or input._input_type == .radio) {
                checked = input.getChecked();
            }
            if (el.getAttributeSafe(comptime .wrap("list"))) |list_id| {
                options = try extractDataListOptions(list_id, self.frame, self.arena);
            }
        } else if (el.is(Element.Html.TextArea)) |textarea| {
            value = try textarea.getValue(self.arena);
        } else if (el.is(Element.Html.Select)) |select| {
            value = select.getValue(self.frame);
            options = try extractSelectOptions(el.asNode(), self.frame, self.arena);
        } else if (el.is(Element.Html.IFrame)) |iframe| {
            // The tree doesn't enter frames; the URL lets the agent open one.
            value = try iframe.currentURL(self.frame);
        }

        if (el.is(Element.Html)) |html_el| {
            if (interactive.classifyInteractivity(self.frame, el, html_el, ctx.listener_targets) != null) {
                is_interactive = true;
            }
        }

        is_disabled = el.isDisabled() or (own_aria_disabled orelse (parent_aria_disabled and (el.focusTabIndex() != null or el.getTag() == .option)));
    } else if (node._type == .document or node._type == .document_fragment) {
        tag_name = "root";
    }

    const initial_xpath_len = ctx.xpath_buffer.items.len;
    var xpath: ?[]const u8 = null;
    if (index) |i| {
        try appendXPathSegment(node, ctx.xpath_buffer, self.arena, i);
        xpath = ctx.xpath_buffer.items;
    }

    const has_explicit_label = if (node.is(Element)) |el|
        !isAllWhitespace(el.getAttributeInterned("aria-label") orelse "") or el.getAttributeInterned("title") != null
    else
        false;

    const structural = isStructuralRole(role);

    // No computed concatenated names for generic containers without explicit labels.
    // This prevents token bloat and ensures their StaticText children aren't incorrectly pruned.
    // We ignore interactivity because a generic wrapper with an event listener still shouldn't hoist all text.
    // Not computing it also keeps a deep chain of containers from being O(depth²).
    const names_len = ctx.names.written().len;
    var name_range: ?NameRange = null;
    if (invisible == false and (structural == false or has_explicit_label)) {
        if (try axn.writeNameInto(ctx.names, self.frame, ctx.label_index)) |text| {
            name_range = .{
                .start = @intFromPtr(text.ptr) - @intFromPtr(ctx.names.written().ptr),
                .len = text.len,
            };
            // keep the name, drop what was trimmed after it
            ctx.names.shrinkRetainingCapacity(name_range.?.start + text.len);
        } else {
            ctx.names.shrinkRetainingCapacity(names_len);
        }
    }
    // Resolved once the buffer has stopped moving: nothing below writes to it.
    const name: ?[]const u8 = if (name_range) |range| range.slice(ctx.names) else null;
    const parent_name: ?[]const u8 = if (parent_name_range) |range| range.slice(ctx.names) else null;

    var should_visit = true;
    if (invisible) {
        should_visit = false;
    } else if (controls_only) {
        should_visit = is_interactive or interactive.isInteractiveRole(role);
    } else if (self.interactive_only) {
        var keep = false;
        if (interactive.isInteractiveRole(role)) {
            keep = true;
        } else if (interactive.isContentRole(role)) {
            if (name != null and name.?.len > 0) {
                keep = true;
            }
        } else if (std.mem.eql(u8, role, "RootWebArea")) {
            keep = true;
        } else if (is_interactive) {
            keep = true;
        }
        if (!keep) {
            should_visit = false;
        }
    } else if (self.prune) {
        if (structural and !is_interactive and !has_explicit_label) {
            should_visit = false;
        }

        if (std.mem.eql(u8, role, "StaticText") and node._parent != null) {
            if (parent_name != null and name != null and std.mem.find(u8, parent_name.?, name.?) != null) {
                should_visit = false;
            }
        }
    }

    var opened = false;
    var children: Walk = .all;
    var data: NodeData = .{
        .axn = axn,
        .role = role,
        .name = name,
        .value = value,
        .options = options,
        .checked = checked,
        .aria = if (invisible) .{} else if (node.is(Element)) |el| AXNode.Writer.ariaProperties(el, role) else .{},
        .xpath = xpath,
        .interactive = is_interactive,
        .disabled = is_disabled,
        .tag_name = tag_name,
    };

    if (should_visit) {
        children = try visitor.visit(node, &data);
        opened = true;
    } else if (@hasDecl(@TypeOf(visitor.*), "visitPruned")) {
        opened = try visitor.visitPruned(node, &data);
    }

    // visibility: hidden on the iframe hides its whole document, whatever that sets.
    if (self.with_frames and !invisible and children != .none and
        self.frame_depth < max_frame_depth and current_depth < self.max_depth)
    {
        if (node.is(Element.Html.IFrame)) |iframe| {
            if (iframe.getContentDocument()) |doc| {
                if (doc.asNode().ownerFrame(self.frame)) |child_frame| {
                    var child_st = self;
                    child_st.dom_node = doc.asNode();
                    child_st.frame = child_frame;
                    child_st.max_depth = self.max_depth - @as(u32, @intCast(current_depth)) - 1;
                    child_st.frame_depth = self.frame_depth + 1;
                    // Links and focus resolve against the document being written.
                    const parent_st = visitor.tree;
                    visitor.tree = child_st;
                    defer visitor.tree = parent_st;
                    try child_st.visitAll(visitor);
                    if (opened) try visitor.leave();
                    ctx.xpath_buffer.shrinkRetainingCapacity(initial_xpath_len);
                    ctx.names.shrinkRetainingCapacity(names_len);
                    return;
                }
            }
        }
    }

    // Its text is the only thing saying what it is, as outside a heading.
    const nameless_control = should_visit and (name == null or name.?.len == 0);
    if (current_depth < ctx.tag_counts.items.len) {
        ctx.tag_counts.items[current_depth].clearRetainingCapacity();
    } else {
        try ctx.tag_counts.append(self.arena, .empty);
    }
    try stack.append(self.arena, .{
        // The flat tree, as a reader sees it: a shadow host's shadow tree
        // (closed roots too) in place of its light children, which show
        // only through their <slot>.
        .next_child = if (children != .none) node.flatFirstChild(self.frame) else null,
        .name = name_range,
        .names_len = names_len,
        .invisible = invisible,
        .aria_disabled = aria_disabled,
        .controls_only = children == .controls or (controls_only and !nameless_control),
        .xpath_len = initial_xpath_len,
        .children_xpath = childrenXPath(node, index != null, self.frame),
        .opened = opened,
    });
}

fn extractSelectOptions(node: *Node, frame: *Frame, arena: std.mem.Allocator) ![]OptionData {
    var options: std.ArrayList(OptionData) = .empty;
    var it = node.childrenIterator();
    while (it.next()) |child| {
        if (child.is(Element)) |el| {
            if (el.getTag() == .option) {
                if (el.is(Element.Html.Option)) |opt| {
                    const text = opt.getText(frame);
                    const value = opt.getValue(frame);
                    const selected = opt.getSelected();
                    try options.append(arena, .{ .text = text, .value = value, .selected = selected });
                }
            } else if (el.getTag() == .optgroup) {
                var group_it = child.childrenIterator();
                while (group_it.next()) |group_child| {
                    if (group_child.is(Element.Html.Option)) |opt| {
                        const text = opt.getText(frame);
                        const value = opt.getValue(frame);
                        const selected = opt.getSelected();
                        try options.append(arena, .{ .text = text, .value = value, .selected = selected });
                    }
                }
            }
        }
    }
    return options.toOwnedSlice(arena);
}

fn extractDataListOptions(list_id: []const u8, frame: *Frame, arena: std.mem.Allocator) !?[]OptionData {
    if (frame.document.getElementById(list_id)) |referenced_el| {
        if (referenced_el.getTag() == .datalist) {
            return try extractSelectOptions(referenced_el.asNode(), frame, arena);
        }
    }
    return null;
}

fn childrenXPath(node: *Node, has_xpath: bool, frame: *Frame) ChildrenXPath {
    if (node.is(Element)) |el| {
        if (el.hostedShadowRoot(frame) != null) return .none;
        if (el.is(Element.Html.Slot)) |slot| {
            if (slot._assigned.items.len > 0) return .slotted;
        }
    }
    return if (has_xpath) .counted else .none;
}

// The node test its xpath segment uses, null for a node it skips.
fn xpathTag(node: *Node) ?[]const u8 {
    if (node.is(Element)) |el| return el.getTagNameLower();
    if (node.is(CData.Text) != null) return "text()";
    return null;
}

// Its index among its DOM siblings, for a slotted node, which the walk reaches
// apart from them.
fn lightIndex(node: *Node, tag: []const u8) usize {
    var index: usize = 1;
    var sibling = node.previousSibling();
    while (sibling) |s| : (sibling = s.previousSibling()) {
        const t = xpathTag(s) orelse continue;
        if (std.mem.eql(u8, t, tag)) index += 1;
    }
    return index;
}

fn appendXPathSegment(node: *Node, buffer: *std.ArrayList(u8), allocator: std.mem.Allocator, index: usize) !void {
    if (node.is(Element)) |el| {
        const tag = el.getTagNameLower();
        try buffer.print(allocator, "/{s}[{d}]", .{ tag, index });
    } else if (node.is(CData.Text)) |_| {
        try buffer.print(allocator, "/text()[{d}]", .{index});
    }
}

const JsonVisitor = struct {
    jw: *std.json.Stringify,
    tree: Self,

    pub fn visit(self: *JsonVisitor, node: *Node, data: *NodeData) !Walk {
        try self.jw.beginObject();

        const id = try self.tree.nodeId(node, data);
        try self.jw.objectField("nodeId");
        try self.jw.write(try self.tree.arena.print("{d}", .{id}));

        try self.jw.objectField("backendDOMNodeId");
        try self.jw.write(id);

        try self.jw.objectField("nodeName");
        try self.jw.write(data.tag_name);

        if (data.xpath) |xpath| {
            try self.jw.objectField("xpath");
            try self.jw.write(xpath);
        }

        if (node.is(Element)) |el| {
            try self.jw.objectField("nodeType");
            try self.jw.write(1);

            try self.jw.objectField("isInteractive");
            try self.jw.write(data.interactive);

            if (data.disabled) {
                try self.jw.objectField("isDisabled");
                try self.jw.write(true);
            }

            try self.jw.objectField("role");
            try self.jw.write(data.role);

            if (data.name) |name| {
                if (name.len > 0) {
                    try self.jw.objectField("name");
                    try self.jw.write(name);
                }
            }

            if (data.value) |value| {
                try self.jw.objectField("value");
                try self.jw.write(value);
            }

            if (!el._attributes.isEmpty()) {
                try self.jw.objectField("attributes");
                try self.jw.beginObject();
                for (el.attributeEntries()) |*attr| {
                    try self.jw.objectField(attr.name());
                    try self.jw.write(attr.value());
                }
                try self.jw.endObject();
            }

            if (data.checked) |checked| {
                try self.jw.objectField("checked");
                try self.jw.write(checked);
            }
            if (data.aria.expanded) |expanded| {
                try self.jw.objectField("ariaExpanded");
                try self.jw.write(expanded);
            }
            if (data.aria.checked) |checked| {
                try self.jw.objectField("ariaChecked");
                try self.jw.write(@tagName(checked));
            }

            if (data.options) |options| {
                try self.jw.objectField("options");
                try self.jw.beginArray();
                for (options) |opt| {
                    try self.jw.beginObject();
                    try self.jw.objectField("value");
                    try self.jw.write(opt.value);
                    try self.jw.objectField("text");
                    try self.jw.write(opt.text);
                    try self.jw.objectField("selected");
                    try self.jw.write(opt.selected);
                    try self.jw.endObject();
                }
                try self.jw.endArray();
            }
        } else if (node.is(CData.Text)) |text_node| {
            try self.jw.objectField("nodeType");
            try self.jw.write(3);
            try self.jw.objectField("nodeValue");
            try self.jw.write(text_node.ownData());
        } else {
            try self.jw.objectField("nodeType");
            try self.jw.write(9);
        }

        try self.jw.objectField("children");
        try self.jw.beginArray();

        if (data.options != null) {
            // Signal to not walk children, as we handled them natively
            return .none;
        }

        return .all;
    }

    pub fn leave(self: *JsonVisitor) !void {
        try self.jw.endArray();
        try self.jw.endObject();
    }
};

fn isStructuralRole(role: []const u8) bool {
    return structural_roles.has(role);
}

// Pruned from the tree. In the text output, anchors still group their lines
// into records and scope the `[more]` markers for what's dropped.
const structural_roles = std.StaticStringMap(enum { wrapper, anchor }).initComptime(.{
    .{ "none", .wrapper },
    .{ "generic", .wrapper },
    .{ "InlineTextBox", .wrapper },
    .{ "rowgroup", .wrapper },
    .{ "cell", .wrapper },
    .{ "banner", .anchor },
    .{ "navigation", .anchor },
    .{ "main", .anchor },
    .{ "list", .anchor },
    .{ "listitem", .anchor },
    .{ "table", .anchor },
    .{ "row", .anchor },
    .{ "region", .anchor },
});

/// Resolved href, query and fragment stripped; path alone when it stays on
/// this site.
fn linkTarget(self: Self, node: *Node) ?[]const u8 {
    const el = node.is(Element) orelse return null;
    const raw = el.getAttributeInterned("href") orelse return null;
    const frame = self.frame;
    const resolved = node.resolveURL(raw, frame, .{ .allocator = self.arena }) catch return raw;
    if (lp.URL.isSameOrigin(resolved, frame.url)) {
        const path = lp.URL.getPathname(resolved);
        return if (path.len == 0) "/" else path;
    }
    const end = std.mem.findAny(u8, resolved, "?#") orelse resolved.len;
    return resolved[0..end];
}

const Walk = enum {
    all,
    none,
    // Only the interactive descendants: the rest is already in the name.
    controls,
};

const TextLine = struct {
    children: Walk,
    // A name, text or value of its own, not only children.
    contentful: bool,
};

fn textName(node: *Node, data: *const NodeData) ?[]const u8 {
    if (data.name) |n| {
        return if (n.len > 0) n else null;
    }
    const text_node = node.is(CData.Text) orelse return null;
    const trimmed = std.mem.trim(u8, text_node.ownData(), " \t\r\n");
    return if (trimmed.len > 0) trimmed else null;
}

fn nodeId(self: Self, node: *Node, data: *NodeData) !NodeRegistry.Id {
    if (data.id) |id| return id;
    const id = try self.newId(node);
    data.id = id;
    return id;
}

fn newId(self: Self, node: *Node) !NodeRegistry.Id {
    switch (self.registry) {
        .persisted => |registry| return (try registry.register(node)).id,
        .ephemeral => |last_id| {
            last_id.* += 1;
            return last_id.*;
        },
    }
}

fn isTextOnly(data: *const NodeData) bool {
    return isOneOf(data.role, &.{ "StaticText", "none", "generic" });
}

fn contentful(node: *Node, data: *const NodeData) bool {
    if (textName(node, data) != null) return true;
    if (data.value) |v| if (v.len > 0) return true;
    return data.checked != null or data.aria.expanded != null or data.aria.checked != null;
}

fn isBlankLine(node: *Node, data: *const NodeData) bool {
    return isTextOnly(data) and data.options == null and !contentful(node, data);
}

fn writeTextLine(self: Self, writer: *std.Io.Writer, node: *Node, data: *NodeData) !TextLine {
    const name_to_print = textName(node, data);

    // Fields are space-separated; without an id the line starts at its
    // first field.
    var sep: []const u8 = "";
    if (self.ids) {
        try writer.print("{d}", .{try self.nodeId(node, data)});
        if (data.interactive) {
            try writer.writeAll(if (data.disabled) " [i:disabled]" else " [i]");
        }
        sep = " ";
    }
    if (!isTextOnly(data)) {
        try writer.print("{s}{s}", .{ sep, data.role });
        sep = " ";
    }
    if (name_to_print) |n| {
        try writer.print("{s}'", .{sep});
        try writeOneLine(writer, n);
        try writer.writeByte('\'');
        sep = " ";
    }
    if (self.link_urls and std.mem.eql(u8, data.role, "link")) {
        if (self.linkTarget(node)) |target| {
            try writer.print("{s}-> {s}", .{ sep, target });
            sep = " ";
        }
    }

    if (data.value) |v| {
        if (v.len > 0) {
            try writer.print("{s}value='", .{sep});
            try writeEscapedNewlines(writer, v);
            try writer.writeByte('\'');
        }
    }

    if (data.checked) |c| {
        if (c) {
            try writer.writeAll(" [checked]");
        } else {
            try writer.writeAll(" [unchecked]");
        }
    }

    if (data.aria.expanded) |expanded| {
        try writer.writeAll(if (expanded) " [expanded]" else " [collapsed]");
    }
    if (data.aria.checked) |checked| {
        try writer.writeAll(switch (checked) {
            .true => " [checked]",
            .false => " [unchecked]",
            .mixed => " [mixed]",
        });
    }

    if (data.options) |options| {
        try writer.writeAll(" options=[");
        for (options, 0..) |opt, i| {
            if (i > 0) try writer.writeAll(",");
            try writer.writeByte('\'');
            try writeEscapedNewlines(writer, opt.value);
            try writer.writeByte('\'');
            if (opt.selected) {
                try writer.writeAll("*");
            }
        }
        try writer.writeAll("]");
        return .{ .children = .none, .contentful = true }; // Native handling complete, do not walk children
    }
    const has_content = contentful(node, data);

    // A named one already says what its children say, but a heading or
    // code can still wrap a link.
    const named = data.name != null and data.name.?.len > 0;
    const children: Walk = if (!named)
        .all
    else if (std.mem.eql(u8, data.role, "link") or std.mem.eql(u8, data.role, "button"))
        .none
    else if (std.mem.eql(u8, data.role, "heading") or std.mem.eql(u8, data.role, "code"))
        .controls
    else
        .all;
    return .{ .children = children, .contentful = has_content };
}

/// Each node is one line: a newline in a name would start another.
fn writeOneLine(writer: *std.Io.Writer, s: []const u8) !void {
    var words = std.mem.tokenizeAny(u8, s, &std.ascii.whitespace);
    if (words.next()) |first| try writer.writeAll(first);
    while (words.next()) |word| {
        try writer.writeByte(' ');
        try writer.writeAll(word);
    }
}

/// Unlike a name, a value is kept exact: only its line breaks are escaped.
fn writeEscapedNewlines(writer: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| switch (c) {
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        else => try writer.writeByte(c),
    };
}

const NodeDetails = struct {
    backendNodeId: NodeRegistry.Id,
    tag_name: []const u8,
    role: []const u8,
    name: ?[]const u8,
    interactive: bool,
    disabled: bool,
    value: ?[]const u8 = null,
    input_type: ?[]const u8 = null,
    placeholder: ?[]const u8 = null,
    href: ?[]const u8 = null,
    id: ?[]const u8 = null,
    class: ?[]const u8 = null,
    selector: ?[]const u8 = null,
    checked: ?bool = null,
    options: ?[]OptionData = null,

    pub fn jsonStringify(self: *const NodeDetails, jw: anytype) !void {
        try jw.beginObject();

        try jw.objectField("backendNodeId");
        try jw.write(self.backendNodeId);

        try jw.objectField("tagName");
        try jw.write(self.tag_name);

        try jw.objectField("role");
        try jw.write(self.role);

        if (self.name) |n| {
            try jw.objectField("name");
            try jw.write(n);
        }

        try jw.objectField("isInteractive");
        try jw.write(self.interactive);

        if (self.disabled) {
            try jw.objectField("isDisabled");
            try jw.write(true);
        }

        if (self.value) |v| {
            try jw.objectField("value");
            try jw.write(v);
        }

        if (self.input_type) |v| {
            try jw.objectField("inputType");
            try jw.write(v);
        }

        if (self.placeholder) |v| {
            try jw.objectField("placeholder");
            try jw.write(v);
        }

        if (self.href) |v| {
            try jw.objectField("href");
            try jw.write(v);
        }

        if (self.id) |v| {
            try jw.objectField("id");
            try jw.write(v);
        }

        if (self.class) |v| {
            try jw.objectField("class");
            try jw.write(v);
        }

        if (self.selector) |v| {
            try jw.objectField("selector");
            try jw.write(v);
        }

        if (self.checked) |c| {
            try jw.objectField("checked");
            try jw.write(c);
        }

        if (self.options) |opts| {
            try jw.objectField("options");
            try jw.beginArray();
            for (opts) |opt| {
                try jw.beginObject();
                try jw.objectField("value");
                try jw.write(opt.value);
                try jw.objectField("text");
                try jw.write(opt.text);
                if (opt.selected) {
                    try jw.objectField("selected");
                    try jw.write(true);
                }
                try jw.endObject();
            }
            try jw.endArray();
        }

        try jw.endObject();
    }
};

pub fn nodeDetails(self: Self) !NodeDetails {
    const arena = self.arena;
    const node = self.dom_node;
    const frame = self.frame;

    const id = try self.newId(node);
    const axn = AXNode.fromNode(node);
    const role = try axn.getRole();
    var labels: Label.LabelByForIndex = .{};
    const name = try axn.getName(frame, arena, &labels);

    var is_interactive = false;
    var is_disabled = false;
    var tag_name: []const u8 = "text";
    var value: ?[]const u8 = null;
    var input_type: ?[]const u8 = null;
    var placeholder: ?[]const u8 = null;
    var href: ?[]const u8 = null;
    var id_attr: ?[]const u8 = null;
    var class_attr: ?[]const u8 = null;
    var selector: ?[]const u8 = null;
    var checked: ?bool = null;
    var options: ?[]OptionData = null;

    if (node.is(Element)) |el| {
        tag_name = el.getTagNameLower();
        id_attr = el.getId();
        class_attr = el.getClassName();
        selector = try SelectorPath.init(arena, frame).build(el);
        placeholder = el.getAttributeInterned("placeholder");

        if (el.getAttributeInterned("href")) |h| {
            const URL = lp.URL;
            href = URL.resolve(arena, frame.base(), h, .{ .encoding = frame.charset }) catch h;
        }

        if (el.is(Element.Html.Input)) |input| {
            value = input.getRedactedValue();
            input_type = input._input_type.toString();
            if (input._input_type == .checkbox or input._input_type == .radio) {
                checked = input.getChecked();
            }
            if (el.getAttributeSafe(comptime .wrap("list"))) |list_id| {
                options = try extractDataListOptions(list_id, frame, arena);
            }
        } else if (el.is(Element.Html.TextArea)) |textarea| {
            value = try textarea.getValue(arena);
        } else if (el.is(Element.Html.Select)) |select| {
            value = select.getValue(frame);
            options = try extractSelectOptions(el.asNode(), frame, arena);
        } else if (el.is(Element.Html.IFrame)) |iframe| {
            value = try iframe.currentURL(frame);
        }

        if (el.is(Element.Html)) |html_el| {
            const listener_targets = try interactive.buildListenerTargetMap(frame, arena);
            if (interactive.classifyInteractivity(frame, el, html_el, listener_targets) != null) {
                is_interactive = true;
            }
        }

        is_disabled = el.isDisabled() or el.isAriaDisabled(frame);
    }

    return .{
        .backendNodeId = id,
        .tag_name = tag_name,
        .role = role,
        .name = name,
        .interactive = is_interactive,
        .disabled = is_disabled,
        .value = value,
        .input_type = input_type,
        .placeholder = placeholder,
        .href = href,
        .id = id_attr,
        .class = class_attr,
        .selector = selector,
        .checked = checked,
        .options = options,
    };
}

const testing = @import("testing.zig");

test "SemanticTree backendDOMNodeId" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/registry1.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const st: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .persisted = &registry }, frame, .{ .prune = false });

    const json_str = try std.json.Stringify.valueAlloc(testing.allocator, st, .{});
    defer testing.allocator.free(json_str);

    try testing.expect(std.mem.find(u8, json_str, "\"backendDOMNodeId\":") != null);
}

test "SemanticTree: ephemeral ids count the printed nodes" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/registry1.html", .{});
    defer page.close();
    const frame = page.frame().?;
    const root = frame.window._document.asNode();

    // Both register on print, so a fresh registry hands out the same ids.
    var want: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const persisted: Self = try .init(testing.arena_allocator, root, .{ .persisted = &registry }, frame, .{});
    try persisted.textStringify(&want.writer);

    var last_id: NodeRegistry.Id = 0;
    var got: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const ephemeral: Self = try .init(testing.arena_allocator, root, .{ .ephemeral = &last_id }, frame, .{});
    try ephemeral.textStringify(&got.writer);

    try testing.expectEqual(want.written(), got.written());
    try testing.expect(std.mem.startsWith(u8, got.written(), "1 "));
    try testing.expectEqual(registry.lookup_by_id.count(), last_id);
}

test "SemanticTree: JSON exposes custom ARIA states without changing native checked" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/ax_aria_states.html", .{});
    defer page.close();
    const frame = page.frame().?;
    const st: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .persisted = &registry }, frame, .{ .prune = false });

    const json = try std.json.Stringify.valueAlloc(testing.allocator, st, .{});
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();

    const find = struct {
        fn named(node: std.json.Value, name: []const u8) ?std.json.Value {
            if (node != .object) return null;
            if (node.object.get("name")) |n| {
                if (n == .string and std.mem.eql(u8, n.string, name)) return node;
            }
            if (node.object.get("children")) |children| {
                for (children.array.items) |child| {
                    if (named(child, name)) |found| return found;
                }
            }
            return null;
        }
    }.named;

    const expanded = find(parsed.value, "Uppercase expanded") orelse return error.NodeNotFound;
    try testing.expect(expanded.object.get("ariaExpanded").?.bool);
    const collapsed = find(parsed.value, "Collapsed details") orelse return error.NodeNotFound;
    try testing.expect(!collapsed.object.get("ariaExpanded").?.bool);
    const generic = find(parsed.value, "Generic expanded") orelse return error.NodeNotFound;
    try testing.expect(generic.object.get("ariaExpanded") == null);
    const mixed = find(parsed.value, "Uppercase mixed") orelse return error.NodeNotFound;
    try testing.expectString("mixed", mixed.object.get("ariaChecked").?.string);
    const switch_mixed = find(parsed.value, "Switch mixed") orelse return error.NodeNotFound;
    try testing.expectString("false", switch_mixed.object.get("ariaChecked").?.string);
    const invalid = find(parsed.value, "Invalid details") orelse return error.NodeNotFound;
    try testing.expect(invalid.object.get("ariaExpanded").?.bool);
    const empty_expanded = find(parsed.value, "Empty expanded") orelse return error.NodeNotFound;
    try testing.expect(empty_expanded.object.get("ariaExpanded") == null);
    const spaced_checked = find(parsed.value, "Spaced checked") orelse return error.NodeNotFound;
    try testing.expectString("true", spaced_checked.object.get("ariaChecked").?.string);
    const option_mixed = find(parsed.value, "Option mixed") orelse return error.NodeNotFound;
    try testing.expectString("mixed", option_mixed.object.get("ariaChecked").?.string);
    const native = find(parsed.value, "Native terms") orelse return error.NodeNotFound;
    try testing.expect(native.object.get("checked").?.bool);
    try testing.expect(native.object.get("ariaChecked") == null);
}

test "SemanticTree text without ids, with link targets" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    frame.url = "http://localhost/";

    const div = try frame.window._document.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<div><div><a href="/account/login?next=%2Fq3">Continue</a></div></div>
        \\<a href="https://ad.example.net/clk;kw=acme?ord=1#top">Learn more</a>
        \\<a href="http://localhost">Home</a>
        \\<button>Send</button>
    );

    const st: Self = try .init(testing.arena_allocator, div.asNode(), .{ .persisted = &registry }, frame, .{ .ids = false, .link_urls = true });
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try st.textStringify(&aw.writer);
    const text = aw.written();

    try testing.expect(std.mem.find(u8, text, "link 'Continue' -> /account/login\n") != null);
    try testing.expect(std.mem.find(u8, text, "link 'Learn more' -> https://ad.example.net/clk;kw=acme\n") != null);
    try testing.expect(std.mem.find(u8, text, "link 'Home' -> /\n") != null);
    try testing.expect(std.mem.find(u8, text, "button 'Send'\n") != null);
    try testing.expect(std.mem.find(u8, text, "[i]") == null);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (lines.next()) |line| {
        const field = std.mem.trimStart(u8, line, " ");
        try testing.expect(field.len > 0);
        try testing.expect(!std.ascii.isDigit(field[0]));
    }
}

test "SemanticTree max_depth" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/registry1.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const st: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .persisted = &registry }, frame, .{ .prune = false, .max_depth = 1 });

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try st.textStringify(&aw.writer);
    const text_str = aw.written();

    try testing.expect(std.mem.find(u8, text_str, "other") == null);
}

test "SemanticTree: XHTML CDATA" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();
    var page = try testing.pageTest("frames/support/xhtml_page.xhtml", .{});
    defer page.close();
    const frame = page.frame().?;
    const st: Self = try .init(testing.arena_allocator, frame.document.asNode(), .{ .persisted = &registry }, frame, .{ .prune = false });
    var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    try st.textStringify(&aw.writer);
    try testing.expect(std.mem.find(u8, aw.written(), "Visible CDATA") != null);
}

test "SemanticTree: a slotted element inherits its slot's display" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/slotted_hidden.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const st: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .persisted = &registry }, frame, .{ .prune = false });

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try st.textStringify(&aw.writer);

    try testing.expect(std.mem.find(u8, aw.written(), "slotted-shown") != null);
    try testing.expect(std.mem.find(u8, aw.written(), "slotted-hidden") == null);
}

test "SemanticTree: walks the flat tree" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/shadow_dom.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const st: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .persisted = &registry }, frame, .{ .prune = false });

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try st.textStringify(&aw.writer);

    const text = aw.written();
    for ([_][]const u8{ "button 'Apply'", "button 'in-closed'", "link 'in-closed-link'", "slotted-text" }) |want| {
        try testing.expect(std.mem.find(u8, text, want) != null);
    }
    try testing.expect(std.mem.find(u8, text, "unslotted-text") == null);
}

test "SemanticTree: an xpath stays in the light tree" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/shadow_dom_refs.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const st: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .persisted = &registry }, frame, .{ .prune = false });
    const json = try std.json.Stringify.valueAlloc(testing.arena_allocator, st, .{});
    const root = try std.json.parseFromSliceLeaky(std.json.Value, testing.arena_allocator, json, .{});

    var xpaths: std.StringHashMapUnmanaged(?[]const u8) = .empty;
    var pending: std.ArrayList(std.json.Value) = .empty;
    try pending.append(testing.arena_allocator, root);
    while (pending.pop()) |value| {
        const obj = value.object;
        const xpath = if (obj.get("xpath")) |x| x.string else null;
        if (obj.get("nodeValue")) |text| try xpaths.put(testing.arena_allocator, text.string, xpath);
        if (obj.get("attributes")) |attrs| if (attrs.object.get("id")) |id| try xpaths.put(testing.arena_allocator, id.string, xpath);
        for (obj.get("children").?.array.items) |child| try pending.append(testing.arena_allocator, child);
    }

    try testing.expectEqual("/html[1]/body[1]/x-host[1]/button[1]", xpaths.get("light").?.?);
    try testing.expectEqual("/html[1]/body[1]/x-host[1]/button[1]/text()[1]", xpaths.get("light-btn").?.?);
    try testing.expectEqual(null, xpaths.get("shadow").?);
    try testing.expectEqual(null, xpaths.get("shadow-btn").?);
}

test "SemanticTree: visibility:hidden drops the element, not a visible descendant" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/visibility_hidden.html", .{});
    defer page.close();
    const frame = page.frame().?;

    for ([_]bool{ false, true }) |prune| {
        const st: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .persisted = &registry }, frame, .{ .prune = prune });

        var aw: std.Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        try st.textStringify(&aw.writer);
        const text = aw.written();

        try testing.expect(std.mem.find(u8, text, "We use cookies") == null);
        try testing.expect(std.mem.find(u8, text, "Accept all") == null);
        try testing.expect(std.mem.find(u8, text, "Inherited hidden") == null);
        try testing.expect(std.mem.find(u8, text, "Shown again") != null);
        try testing.expect(std.mem.find(u8, text, "Page content") != null);
    }
}

test "SemanticTree: content-visibility: hidden drops the element's contents" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/skipped_contents.html", .{});
    defer page.close();
    const frame = page.frame().?;

    for ([_]bool{ false, true }) |prune| {
        const st: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .persisted = &registry }, frame, .{ .prune = prune });

        var aw: std.Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        try st.textStringify(&aw.writer);
        const text = aw.written();

        try testing.expect(std.mem.find(u8, text, "Skipped") == null);
        try testing.expect(std.mem.find(u8, text, "Collapsed section") == null);
        // Not on a plain inline box
        try testing.expect(std.mem.find(u8, text, "Inline still shown") != null);
        try testing.expect(std.mem.find(u8, text, "Page content") != null);
    }
}

test "SemanticTree: the cascade decides whether `hidden` hides, not the raw attribute" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/hidden_cascade.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const st: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .persisted = &registry }, frame, .{ .prune = false });

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try st.textStringify(&aw.writer);
    const text = aw.written();

    // The UA stylesheet's `[hidden] { display: none }` fallback loses to the
    // author rule `#card { display: grid }`, so the card renders — innerText
    // shows it, and the tree has to show it too.
    try testing.expect(std.mem.find(u8, text, "Card Link") != null);
    // Without an author display rule the fallback still cuts the subtree.
    try testing.expect(std.mem.find(u8, text, "Plain hidden") == null);
    try testing.expect(std.mem.find(u8, text, "Page content") != null);
}

test "SemanticTree: deep nesting doesn't overflow the native stack" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    // The link's name comes from its content: the whole chain. The <g>s are
    // pruned, so the JSON only nests link > text. SVG, as an HTML element's
    // pointer-events lookup walks its ancestors: O(depth²).
    const depth = 50_000;
    const doc = frame.window._document;
    var top = try doc.createTextNode("deep");
    for (0..depth) |_| {
        const parent = (try doc.createElementNS("http://www.w3.org/2000/svg", "g", frame)).asNode();
        _ = try parent.appendChild(top, frame);
        top = parent;
    }
    const link = try doc.createElement("a", null, frame);
    try link.setAttribute(.wrap("href"), .wrap("#"), frame);
    _ = try link.asNode().appendChild(top, frame);

    const st: Self = try .init(testing.arena_allocator, link.asNode(), .{ .persisted = &registry }, frame, .{});
    const json_str = try std.json.Stringify.valueAlloc(testing.allocator, st, .{});
    defer testing.allocator.free(json_str);

    try testing.expect(std.mem.find(u8, json_str, "\"role\":\"link\",\"name\":\"deep\"") != null);
    try testing.expectEqual(depth, std.mem.count(u8, json_str, "/g[1]"));
    try testing.expect(std.mem.endsWith(u8, json_str, "/text()[1]\",\"nodeType\":3,\"nodeValue\":\"deep\",\"children\":[]}]}"));
}

test "SemanticTree: a named heading or code keeps its links" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/tree_heading_links.html", .{});
    defer page.close();
    const frame = page.frame().?;

    for ([_]bool{ false, true }) |interactive_only| {
        const st: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .persisted = &registry }, frame, .{ .interactive_only = interactive_only });

        var aw: std.Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        try st.textStringify(&aw.writer);
        const out = aw.written();

        try testing.expect(std.mem.find(u8, out, "heading 'Post title'\n") != null);
        try testing.expect(std.mem.find(u8, out, "link 'Post title'\n") != null);
        try testing.expect(std.mem.find(u8, out, "button 'Follow'\n") != null);
        try testing.expect(std.mem.find(u8, out, "link 'ls'\n") != null);
        // A control without a name keeps the text that says what it is.
        if (!interactive_only) try testing.expectEqual(2, std.mem.count(u8, out, "'Clickable title'"));
        // The rest of a heading's text is in its name, not repeated below it.
        try testing.expectEqual(1, std.mem.count(u8, out, "Acme"));
    }
}

test "SemanticTree: a multi-line name or value stays on its node's line" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/tree_multiline.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const st: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .persisted = &registry }, frame, .{});

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try st.textStringify(&aw.writer);
    const out = aw.written();

    try testing.expect(std.mem.find(u8, out, "button 'Close dialog'\n") != null);
    try testing.expect(std.mem.find(u8, out, "textbox value='first line\\nsecond line'\n") != null);
    try testing.expect(std.mem.find(u8, out, "textbox value='a   b'\n") != null);
}

test "SemanticTree: maxBytes keeps alerts and controls, marks the rest" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/tree_budget.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const max_bytes = 500;
    const st: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .persisted = &registry }, frame, .{ .max_bytes = max_bytes });

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try st.textStringify(&aw.writer);
    const out = aw.written();

    try testing.expect(out.len <= max_bytes);
    try testing.expect(std.mem.find(u8, out, "'Email is invalid'") != null);
    try testing.expect(std.mem.find(u8, out, "textbox 'Email' value='nope'") != null);
    try testing.expect(std.mem.find(u8, out, "button 'Submit'") != null);
    // The list item, pruned from the output, scopes the marker for its text.
    try testing.expect(std.mem.find(u8, out, "link 'Result four'\n  [+1 more @") != null);
    try testing.expect(std.mem.find(u8, out, "Lorem ipsum") == null);
    try testing.expect(std.mem.find(u8, out, "paragraph") == null);
    try testing.expect(std.mem.find(u8, out, "[showing ") != null);
}

test "SemanticTree: maxBytes keeps a dialog, not its text" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/tree_budget_dialog.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const max_bytes = 300;
    const st: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .persisted = &registry }, frame, .{ .max_bytes = max_bytes });

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try st.textStringify(&aw.writer);
    const out = aw.written();

    try testing.expect(out.len <= max_bytes);
    try testing.expect(std.mem.find(u8, out, "dialog 'Your privacy'") != null);
    try testing.expect(std.mem.find(u8, out, "1,042 partners") == null);
}

test "SemanticTree: maxBytes ranks headings first and navigation last" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/tree_budget_nav.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const max_bytes = 300;
    const st: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .persisted = &registry }, frame, .{ .max_bytes = max_bytes });

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try st.textStringify(&aw.writer);
    const out = aw.written();

    try testing.expect(out.len <= max_bytes);
    try testing.expect(std.mem.find(u8, out, "heading 'Mini PC 128GB'") != null);
    try testing.expect(std.mem.find(u8, out, "heading 'Warranty'") != null);
    try testing.expect(std.mem.find(u8, out, "button 'Add to cart'") != null);
    try testing.expect(std.mem.find(u8, out, "'$3,879.00'") != null);
    try testing.expect(std.mem.find(u8, out, "Category 1'") == null);
    try testing.expect(std.mem.find(u8, out, "Footer link 1'") == null);
}

test "SemanticTree: with_frames descends into nested iframe content" {
    var page = try testing.pageTest("dump_frames.html", .{});
    defer page.close();
    const frame = page.frame().?;

    var without_id: NodeRegistry.Id = 0;
    const st_without: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .ephemeral = &without_id }, frame, .{});
    var without: std.Io.Writer.Allocating = .init(testing.allocator);
    defer without.deinit();
    try st_without.textStringify(&without.writer);
    try testing.expect(std.mem.find(u8, without.written(), "'before'") != null);
    try testing.expect(std.mem.find(u8, without.written(), "'inner'") == null);
    try testing.expect(std.mem.find(u8, without.written(), "'deep'") == null);

    var with_id: NodeRegistry.Id = 0;
    const st_with: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .ephemeral = &with_id }, frame, .{ .with_frames = true });
    var with: std.Io.Writer.Allocating = .init(testing.allocator);
    defer with.deinit();
    try st_with.textStringify(&with.writer);
    try testing.expect(std.mem.find(u8, with.written(), "'before'") != null);
    try testing.expect(std.mem.find(u8, with.written(), "'inner'") != null);
    try testing.expect(std.mem.find(u8, with.written(), "'deep'") != null);
    try testing.expect(std.mem.find(u8, with.written(), "'after'") != null);
    try testing.expect(std.mem.find(u8, with.written(), "'ignored'") == null);
}

test "SemanticTree: with_frames skips a visibility:hidden iframe and stops at max_depth" {
    var page = try testing.pageTest("dump_frames_styled.html", .{});
    defer page.close();
    const frame = page.frame().?;
    const doc = frame.window._document.asNode();

    const full = try framesText(doc, frame, .{ .with_frames = true, .link_urls = true });
    try testing.expect(std.mem.find(u8, full, "'unseen'") == null);
    try testing.expect(std.mem.find(u8, full, "'cell'") != null);
    // Resolved against the frame's own <base>.
    try testing.expect(std.mem.find(u8, full, "https://frame.example/dir/page") != null);

    // document > html > body > iframe: the frame's document is one level further.
    const at_iframe = try framesText(doc, frame, .{ .with_frames = true, .max_depth = 3 });
    try testing.expectEqual(1, std.mem.count(u8, at_iframe, "RootWebArea"));
    const at_document = try framesText(doc, frame, .{ .with_frames = true, .max_depth = 4 });
    try testing.expectEqual(2, std.mem.count(u8, at_document, "RootWebArea"));
}

test "SemanticTree: with_frames keeps a frame's focused element under maxBytes" {
    var page = try testing.pageTest("dump_frames_styled.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const child = frame.child_frames.items[0];
    const link = child.document.getElementById("link").?;
    child.document._active_element = link;

    var data: NodeData = .{
        .axn = .fromNode(link.asNode()),
        .role = "StaticText",
        .name = null,
        .value = null,
        .xpath = null,
        .interactive = false,
        .disabled = false,
        .tag_name = "a",
    };
    try testing.expectEqual(.critical, linePriority(link.asNode(), &data, child));
    try testing.expectEqual(.text, linePriority(link.asNode(), &data, frame));
}

fn framesText(node: *Node, frame: *Frame, opts: Opts) ![]const u8 {
    var id: NodeRegistry.Id = 0;
    const st: Self = try .init(testing.arena_allocator, node, .{ .ephemeral = &id }, frame, opts);
    var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    try st.textStringify(&aw.writer);
    return aw.written();
}

test "SemanticTree: aria-disabled marks focusable descendants, own attributes, and overrides" {
    var registry: NodeRegistry = .init(testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/aria_disabled.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const st: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .persisted = &registry }, frame, .{});
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try st.textStringify(&aw.writer);
    const out = aw.written();

    for ([_][]const u8{
        "[i:disabled] button 'Aria Disabled'",
        "[i:disabled] button 'Custom Disabled'",
        "[i:disabled] button 'Nested Disabled'",
        "[i:disabled] button 'Nested Empty'",
        // Child aria-disabled="false" overrides ancestor aria-disabled="true".
        "[i] button 'Nested False'",
        "[i] button 'Reset Enabled'",
        "[i:disabled] button 'Re-Disabled'",
        "[i] button 'After Re-Disabled'",
        "[i:disabled] button 'After Reset'",
        "[i] button 'Explicitly Enabled'",
        // Shadow DOM host propagates aria-disabled and respects shadow overrides.
        "[i:disabled] button 'Shadow Disabled'",
        "[i] button 'Shadow False'",
    }) |needle| {
        try testing.expect(std.mem.find(u8, out, needle) != null);
    }
    // Non-widget elements inside <div aria-disabled="true"> are not marked disabled.
    for ([_][]const u8{
        ":disabled] heading 'Disabled Section'",
        ":disabled] paragraph 'Disabled Paragraph'",
        ":disabled] listitem",
        ":disabled] image 'Disabled Image'",
    }) |needle| {
        try testing.expect(std.mem.find(u8, out, needle) == null);
    }

    // Scoped subtree still inherits aria-disabled from its ancestor.
    const nested = frame.document.getElementById("nestedBtn").?;
    const scoped: Self = try .init(testing.arena_allocator, nested.asNode(), .{ .persisted = &registry }, frame, .{});
    var scoped_aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer scoped_aw.deinit();
    try scoped.textStringify(&scoped_aw.writer);
    try testing.expect(std.mem.find(u8, scoped_aw.written(), "[i:disabled] button 'Nested Disabled'") != null);

    // JsonVisitor: "isDisabled": true on disabled controls, absent on non-widgets and overrides.
    const st_unpruned: Self = try .init(testing.arena_allocator, frame.window._document.asNode(), .{ .persisted = &registry }, frame, .{ .prune = false });
    const json_str = try std.json.Stringify.valueAlloc(testing.allocator, st_unpruned, .{});
    defer testing.allocator.free(json_str);
    const json_root = try std.json.parseFromSliceLeaky(std.json.Value, testing.arena_allocator, json_str, .{});

    const findJsonById = struct {
        fn call(val: std.json.Value, target_id: []const u8) ?std.json.ObjectMap {
            const obj = val.object;
            if (obj.get("attributes")) |attrs| {
                if (attrs.object.get("id")) |id_val| {
                    if (std.mem.eql(u8, id_val.string, target_id)) return obj;
                }
            }
            if (obj.get("children")) |children| {
                for (children.array.items) |child| {
                    if (call(child, target_id)) |hit| return hit;
                }
            }
            return null;
        }
    }.call;

    for ([_]struct { []const u8, ?bool }{
        .{ "ariaBtn", true },
        .{ "nestedBtn", true },
        .{ "nestedFalse", null },
        .{ "shadowBtn", true },
        .{ "shadowFalse", null },
        // Own aria-disabled="true" disables regardless of role.
        .{ "group", true },
        .{ "explicitDisabledPara", true },
        .{ "headingBtn", true },
        // Inherited aria-disabled="true" applies only to focusable descendants.
        .{ "disabledHeading", null },
        .{ "disabledPara", null },
        .{ "disabledLi", null },
        .{ "disabledImg", null },
        .{ "shadowPara", null },
        .{ "inhRoleBtnNoTab", null },
        .{ "inhRow", null },
        .{ "inhHeader", null },
        .{ "inhTabRow", true },
        .{ "inhTabHeader", true },
        .{ "inhTabPara", true },
        // Date, month, color and file inputs honor aria-disabled.
        .{ "ariaDate", true },
        .{ "ariaMonth", true },
        .{ "ariaColor", true },
        .{ "ariaFile", true },
    }) |case| {
        const id, const expected = case;
        const node_obj = findJsonById(json_root, id) orelse return error.JsonNodeNotFound;
        if (expected) |b| {
            try testing.expectEqual(b, node_obj.get("isDisabled").?.bool);
        } else {
            try testing.expectEqual(null, node_obj.get("isDisabled"));
        }
    }

    // nodeDetails: own aria-disabled="true" disables unconditionally; inherited requires focusability.
    for ([_]struct { []const u8, bool }{
        .{ "nestedBtn", true },
        .{ "nestedFalse", false },
        .{ "disabledPara", false },
        .{ "explicitDisabledPara", true },
        .{ "inhRoleBtnNoTab", false },
        .{ "inhTabPara", true },
    }) |case| {
        const id, const expected = case;
        const el = frame.document.getElementById(id).?;
        const details = try (try Self.init(testing.arena_allocator, el.asNode(), .{ .persisted = &registry }, frame, .{})).nodeDetails();
        try testing.expectEqual(expected, details.disabled);
    }
}
