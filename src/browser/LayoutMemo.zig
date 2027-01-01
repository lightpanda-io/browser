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

//! Element's computed layout (see layout.zig), and what a change drops from
//! it. StyleManager decides what a change reaches, and calls in here for the
//! boxes it moves or resizes. Only lives in StyleManager.layout_memo.

const std = @import("std");
const lp = @import("lightpanda");

const layout = @import("layout.zig");
const StyleManager = @import("StyleManager.zig");
const GridPlacement = @import("GridPlacement.zig");

const Node = @import("webapi/Node.zig");
const Element = @import("webapi/Element.zig");
const TreeWalker = @import("webapi/TreeWalker.zig");

const log = lp.log;

const LayoutMemo = @This();

// The layoutVersion the entries are valid for
version: usize = 0,

// Whether the map holds a detached element (see StyleManager.detachedChanged)
detached: bool = false,

map: StyleManager.Records(Entry) = .{},

// A box that sizes others by its content couldn't be flagged (see
// setSizesOthers), in the current version.
unscoped_sizing: bool = false,

// Where Element.horizontalPosition stopped on a line, see LineResume
line_resume: ?LineResume = null,
// The last wrapping row's line layout.zig measured whole, see WrapLine
wrap_line: ?WrapLine = null,
// The rows measured, since a box last moved, in grids whose rows only follow
// their items (see layout.hasRows)
grid_lines: GridLines = .{},
// The align-content spreads of the last wrapping rows read, latest first
// (see SpreadRow)
spread_rows: [4]?SpreadRow = @splat(null),
// The columns of the last sized grids read, latest first (see SizedColumns)
sized_columns: [4]?SizedColumns = @splat(null),
forgotten: usize = 0, // see lastVersion
plain_grid: ?*Element = null, // see isPlain
plain_version: usize = 0,
// The same for how many columns a grid-auto-flow: column one has
column_counts: [4]?ColumnCount = @splat(null),
// How many columns each grid with a repeat(auto-fit) was last found to have
fitted: std.AutoHashMapUnmanaged(*Element, u32) = .empty,
// The last rows read whose items have an `order`, latest first (see OrderedRow)
ordered_rows: [4]OrderedRow = @splat(.{}),
// The last grids read whose items are placed, latest first (see PlacedGrid)
placed_grids: [4]PlacedGrid = @splat(.{}),
// Grids whose items weren't placed, and the child that changed since, null for
// several (see checkGrids)
changed_grids: std.AutoArrayHashMapUnmanaged(*Element, ?*Node) = .empty,
// Where layout.zig's last walk of a block flow stopped beside a float
flow_resume: ?FlowResume = null,
origin_memo: ?OriginMemo = null,

// Dropped with the escapes (see Entry.forgetEscapes)
bottom_margin: ?BottomMargin = null,
shift_memo: ?ShiftMemo = null,
reach_memo: ?ReachMemo = null,

// One per element read. (A call to Document.extent essentially reads element)
pub const Entry = struct {
    // rather than storing a bunch of optional f64 (box_width: ?f64)
    // we use a bitmap to track nullability.
    cached: std.StaticBitSet(16) = .empty,
    values: std.EnumArray(Measure, f64) = .initUndefined(),

    // offset is valid while position (among the parent's element
    // children) is under the parent's placed: how many of its first
    // children have theirs (see heightWritten).
    position: u32 = 0,
    placed: u32 = 0,
    // In a wrapping grid, the column the offset's row puts it at
    column: u16 = 0,

    marks: Marks = .{},
    // How its height flows down to the boxes under it (see heightWritten)
    heights: Heights = .{},
    // What its box parent makes of its height (see flexHeight): what it
    // depends on moves or restyles the element, which drops the entry
    flex: StyleManager.FlexHeight = .unknown,
    // A flex or grid container's: whether its items have an `order`, or a
    // place in the grid (see layout.hasOrder). Its children's offsets are then all cached at once,
    // and go together. recheck: its children changed, the cached offsets only
    // count if there's still no order.
    // together: there is none, but its rows follow its own height (see
    // setOffsetsTogether).
    ordered: enum(u8) { unknown, no, yes, recheck, together } = .unknown,

    // In `cached`, past the measures: for a grid, that its rows only follow its
    // items (see layout.hasRows), as long as it's not definite (see rowless)
    const rowless_bit = 15;

    // One byte: the entry is at its size budget
    const Marks = packed struct(u8) {
        // A width cached on another element reads this one's content or
        // children: a box sized by its content sizes the boxes inside it,
        // a flex row's items size each other. A change under it can't
        // keep the widths (see boxesMoved).
        sizes_others: bool = false,
        // Its content height wraps text at its computed width: dropping
        // that width drops the heights too (see dropLayout)
        height_reads_width: bool = false,
        // Its block flow went through a display: contents child to that
        // one's children, which take positions after it (see nextInFlow)
        walks_through: bool = false,
        // Whether a margin of its children can be outside it (see
        // layout.escapingChild), until a change under it
        top_margin: Escape = .unknown,
        bottom_margin: Escape = .unknown,
        // A flex column's item sized from its content's height, even with a
        // declared one: its automatic minimum (see setCacheItemHeight)
        sized_by_content: bool = false,
    };

    const Heights = packed struct(u8) {
        // A wrapping flex row whose items' offsets layout.zig placed on
        // lines: a change under one moves it and the items after it (see
        // boxesMoved)
        wraps_items: bool = false,
        // A box under it took its height from this one's, or found
        // whether this one's is definite (see layout.definiteHeight)
        read: bool = false,
        // It's that box, or an inline box between it and the one it read
        // (a percentage's containing block skips those)
        from_above: bool = false,
        // The cached box height doesn't follow its content: a write
        // under it stops there, as at a declared height
        fixed: bool = false,
        // A flex column whose items size each other (layout.sizeColumn)
        sizes_items: bool = false,
        // A flex column sizing its items: their heights aren't known yet,
        // so they aren't definite
        sizing_items: bool = false,
        // Whether its height is definite: unknown until layout asks
        definite: enum(u2) { unknown, yes, no } = .unknown,
    };

    fn fixedHeight(self: *const Entry) bool {
        return self.heights.fixed and self.cached.isSet(@backingInt(Measure.box_height));
    }

    // Its heights went (see dropLayout): what they flowed down goes with
    // them, until layout.zig caches them again
    fn forgetHeights(self: *Entry) void {
        self.heights = .{ .wraps_items = self.heights.wraps_items };
    }

    // What margins go out of it can change. Not what its style settles:
    // a restyle drops the entry.
    fn forgetEscapes(self: *Entry) void {
        if (self.marks.top_margin != .never) self.marks.top_margin = .unknown;
        if (self.marks.bottom_margin != .never) self.marks.bottom_margin = .unknown;
    }

    pub fn get(self: *const Entry, slot: Measure) ?f64 {
        return if (self.cached.isSet(@backingInt(slot))) self.values.get(slot) else null;
    }

    fn put(self: *Entry, slot: Measure, value: f64) void {
        self.values.set(slot, value);
        self.cached.set(@backingInt(slot));
    }

    fn drop(self: *Entry, slot: Measure) void {
        self.cached.unset(@backingInt(slot));
    }
};

// The LayoutKinds, plus the box's top from its parent's top (offset).
const Measure = blk: {
    const names = @typeInfo(LayoutKind).@"enum".field_names ++ .{"offset"};
    var values: [names.len]u8 = undefined;
    for (&values, 0..) |*value, i| {
        value.* = i;
    }
    break :blk @Enum(u8, .exhaustive, names, &values);
};

comptime {
    std.debug.assert(@sizeOf(Entry) <= 96);
}

// row_fit is how a flex row's items fit it (layout.rowFit), not a width.
// Offsets aren't a kind: see getCachedOffset.
pub const LayoutKind = enum { box_width, content_width, full_content_width, min_content_width, scrollable_content_width, row_fit, box_height, content_height };

/// The cursor of the last line Element.horizontalPosition walked, left at the
/// child it was asked for. Reading the left of every child of one parent in
/// order then measures each sibling once, where a cursor per read measures
/// every earlier one again. One line only: nothing is stored per element.
const LineResume = struct {
    version: usize, // hitVersion: no box moved, no text changed
    parent: *Node,
    cursor: Element.LineCursor,
};

/// A child of a flex row whose items have an `order`.
pub const RowChild = struct {
    el: *Element,
    left: f64, // from the row's content left
    line_height: f64 = 0, // its line's, in a wrapping row
};

/// Where layout.zig placed the children of such a row: each one's place needs
/// all of the items sorted. A few, for rows in rows.
const OrderedRow = struct {
    version: usize = 0, // hitVersion: no box moved, no text changed
    row: ?*Element = null,
    children: std.ArrayList(RowChild) = .empty,
    // After the last one read: most are read one after the other
    next: usize = 0,
};

/// An item of a grid, and its cell
pub const GridItem = struct {
    item: union(enum) {
        el: *Element,
        text: struct {
            first: *Node,
            // What it asks of its column, `full` never 0
            min: f64,
            full: f64,
        },
        generated: StyleManager.GeneratedBox,
    },
    cell: GridPlacement.Cell,
};

/// A row of a grid, its top from the grid's content
pub const GridRow = struct { top: f64, height: f64 };

/// Where layout.zig placed the items of a grid that aren't one after the other
/// (see layout.hasOrder). A few, for grids in grids.
const PlacedGrid = struct {
    version: usize = 0, // hitVersion: no box moved, no text changed
    grid: ?*Element = null,
    placement: GridPlacement = undefined,
    items: std.ArrayList(GridItem) = .empty,
    // None until they're measured
    rows: std.ArrayList(GridRow) = .empty,
    // The grid's content height, null until then
    height: ?f64 = null,
    // After the last one read: most are read one after the other
    next: usize = 0,
};

const GridLines = struct {
    version: ?usize = null, // hitVersion: no box moved, no text changed
    // Each of their items, with the height of its row
    items: std.AutoHashMapUnmanaged(*Element, f64) = .empty,
};

/// The columns layout.zig sized for a grid: every item's left reads them,
/// and they can come from every item's content. A few, for grids in grids.
pub const SizedColumns = struct {
    version: usize, // hitVersion: no box moved, no text changed
    grid: *Element,
    columns: Columns,
    // columns.widths'
    memory: std.ArrayList(f64) = .empty,

    pub const Columns = struct {
        // Only until other grids' are sized
        widths: []const f64,
        // What justify-content puts before the first one
        lead: f64,
        // Between two of them: the grid's gap, and justify-content's
        gap: f64,
    };
};

const ColumnCount = struct {
    version: usize, // hitVersion: no item came or went
    grid: *Element,
    count: u32,
};

/// The height of the last line of a wrapping flex row that layout.zig
/// measured to its end: its stretched items, read in order, share it. Like
/// LineResume, one line only.
const WrapLine = struct {
    version: usize, // hitVersion: no box moved, no text changed
    row: *Element,
    // The line's children, by index among the row's element children
    first: u32,
    end: u32,
    height: f64,
};

/// What align-content adds to a wrapping flex row's lines: reading each of
/// its items would otherwise walk all its lines again.
const SpreadRow = struct {
    version: usize, // lastVersion
    row: *Element,
    spread: layout.Spread,
};

const FlowResume = struct {
    // layoutVersion: the offsets it was saved with are the cached ones, as
    // far as the parent's placed count reaches
    version: usize,
    state: layout.FlowResume,
};

/// The document origin of the last parent layout.boxOrigin walked up from:
/// reading every child of one parent then walks its ancestors once. Like
/// LineResume, one parent only.
const OriginMemo = struct {
    version: usize, // hitVersion: no box moved, no transform written
    // A fixed box among the ancestors moves with the scroll
    scroll_x: u32,
    scroll_y: u32,
    el: *Element,
    origin: layout.Origin,
    moved: layout.Origin, // how much of it transforms put in
};

/// The scroll shift of the content of the last box layout.scrollShift
/// walked up from, like OriginMemo. The window's scroll doesn't move it.
const ShiftMemo = struct {
    version: usize, // hitVersion: no box moved, nothing scrolled
    el: *Element,
    x: f64,
    y: f64,
};

const ReachMemo = struct {
    version: usize, // geometryVersion without scrolls: no box moved
    el: *Element,
    x: f64,
    y: f64,
};

// The last bottom margin layout.outerMargin found, its positive and negative
// parts. Measuring nested boxes asks for each one's right after its last
// child's, so one is enough not to walk the chain below at every level.
const BottomMargin = struct {
    version: usize, // layoutVersion
    el: *Element,
    margin: [2]f64,
};

fn styleManager(self: *LayoutMemo) *StyleManager {
    return @fieldParentPtr("layout_memo", self);
}

// hitVersion, past the changes forgetLast is told of
fn lastVersion(self: *LayoutMemo) usize {
    return self.styleManager().hitVersion() + self.forgotten;
}

/// Forgets the last box, line or flow read, for a change no version tracks
pub fn forgetLast(self: *LayoutMemo) void {
    self.line_resume = null;
    self.wrap_line = null;
    // Those that keep lastVersion, memory included: every node made comes here
    self.forgotten += 1;
    self.flow_resume = null;
    self.origin_memo = null;
    self.bottom_margin = null;
    self.shift_memo = null;
    self.reach_memo = null;
}

/// Drops el's entry, and with it the offsets of its children
pub fn remove(self: *LayoutMemo, el: *Element) void {
    _ = self.map.remove(el);
    if (self.flow_resume) |saved| {
        // Its state came from children that can be placed anew, at the same
        // positions
        if (saved.state.parent == el) {
            self.flow_resume = null;
        }
    }
}

// An item that comes, or one's new styles, can have all of a grid's items
// placed (see layout.hasOrder), in columns of other widths. Only its styles
// tell, which an invalidation can't read: the next read does, first.
fn gridChanged(self: *LayoutMemo, grid: *Element, node: ?*Node) void {
    const sm = self.styleManager();
    const changed = self.changed_grids.getOrPut(sm.arena.allocator(), grid) catch {
        sm.bumpLayout();
        return;
    };
    if (changed.found_existing == false) {
        changed.value_ptr.* = node;
    } else if (changed.value_ptr.* != node) {
        changed.value_ptr.* = null;
    }
}

/// Drops the layout of the grids whose items have to be placed now
pub fn checkGrids(self: *LayoutMemo) void {
    const sm = self.styleManager();
    var changed_grids = self.changed_grids;
    self.changed_grids = .empty;
    defer if (self.changed_grids.count() == 0) {
        // Its memory, for the next ones
        changed_grids.clearRetainingCapacity();
        self.changed_grids = changed_grids;
    };
    if (self.live() == false) {
        return;
    }
    for (changed_grids.keys(), changed_grids.values()) |grid, node| {
        const entry = self.map.getPtr(grid) orelse continue;
        if (entry.ordered == .yes) {
            continue;
        }
        if (layout.startsPlacing(grid, node, sm.frame)) {
            self.setItemsOrdered(grid, true);
        } else if (self.fitted.get(grid)) |count| {
            // Its repeat(auto-fit) can keep more columns, or fewer
            if (layout.fittedColumns(grid, sm.frame) == count) {
                continue;
            }
            self.forgetOffsetsFrom(grid, 0, grid.asNode().flatFirstChild(sm.frame), null);
        } else {
            continue;
        }
        self.dropLayout(grid.asNode(), .{ .widths = true, .heights = true });
    }
}

// Whether it holds entries the next read keeps
pub fn live(self: *LayoutMemo) bool {
    return self.map.count() != 0 and self.version == self.styleManager().layoutVersion();
}

// Drops the entries of an older version. False when the rules can't be
// rebuilt: rebuilding resets the arena the memo lives in, so it runs first.
fn fresh(self: *LayoutMemo) bool {
    const sm = self.styleManager();
    sm.rebuildIfDirty() catch return false;
    const version = sm.layoutVersion();
    if (self.version != version) {
        self.unscoped_sizing = false;
        self.detached = false;
        self.map.clear();
        self.version = version;
    }
    return true;
}

// el's entry in the (fresh) layout memo, added empty if it has none
fn layoutEntry(self: *LayoutMemo, el: *Element) ?*Entry {
    const sm = self.styleManager();
    if (self.map.getPtr(el)) |entry| {
        return entry;
    }
    const index = sm.claimSlot(el) orelse return null;
    self.map.put(sm.arena.allocator(), index, .{}) catch |err| {
        log.warn(.browser, "StyleManager layout memo", .{ .err = err });
        return null;
    };
    if (self.detached == false and el.asNode().isConnected() == false) {
        self.detached = true;
    }
    return self.map.getPtr(el).?;
}

pub fn getCachedLayout(self: *LayoutMemo, el: *Element, comptime kind: LayoutKind) ?f64 {
    if (self.fresh() == false) {
        return null;
    }
    const entry = self.map.getPtr(el) orelse return null;
    return entry.get(@field(Measure, @tagName(kind)));
}

pub fn setCacheLayout(self: *LayoutMemo, el: *Element, comptime kind: LayoutKind, value: f64) void {
    if (self.fresh() == false) {
        return;
    }
    const entry = self.layoutEntry(el) orelse return;
    entry.put(@field(Measure, @tagName(kind)), value);
}

/// Whether a margin of a box's children goes out of it
pub const Escape = enum(u2) {
    unknown,
    none, // now, but a change under it can make one
    never, // its own style keeps them in
    some,
};

pub const Edge = enum { top, bottom };

/// Whether el's children's margins go out of it, as setMarginEscape saved it
// inline: see getCachedPlaced
pub inline fn marginEscape(self: *LayoutMemo, el: *Element, comptime edge: Edge) Escape {
    if (self.fresh() == false) {
        return .unknown;
    }
    const entry = self.map.getPtr(el) orelse return .unknown;
    return @field(entry.marks, @tagName(edge) ++ "_margin");
}

pub fn setMarginEscape(self: *LayoutMemo, el: *Element, comptime edge: Edge, escape: Escape) void {
    if (self.fresh() == false) {
        return;
    }
    const entry = self.layoutEntry(el) orelse return;
    @field(entry.marks, @tagName(edge) ++ "_margin") = escape;
}

pub fn bottomMargin(self: *LayoutMemo, el: *Element) ?[2]f64 {
    const sm = self.styleManager();
    const saved = self.bottom_margin orelse return null;
    return if (saved.el == el and saved.version == sm.layoutVersion()) saved.margin else null;
}

pub fn setBottomMargin(self: *LayoutMemo, el: *Element, parts: [2]f64) void {
    const sm = self.styleManager();
    self.bottom_margin = .{ .version = sm.layoutVersion(), .el = el, .margin = parts };
}

pub const CachedHeights = struct {
    box: ?f64 = null,
    content: ?f64 = null,
    flex: StyleManager.FlexHeight = .unknown,
};

/// getCachedLayout of box_height and content_height, in one read, with what
/// setFlexHeight saved
// inline: every height read starts here, and LLVM stops inlining it on its own
pub inline fn getCachedHeights(self: *LayoutMemo, el: *Element) CachedHeights {
    if (self.fresh() == false) {
        return .{};
    }
    const entry = self.map.getPtr(el) orelse return .{};
    return .{ .box = entry.get(.box_height), .content = entry.get(.content_height), .flex = entry.flex };
}

/// Whether el's cached height doesn't follow its content (see
/// setCacheBoxHeight)
pub fn heightIsFixed(self: *LayoutMemo, el: *Element) bool {
    if (self.fresh() == false) {
        return false;
    }
    const entry = self.map.getPtr(el) orelse return false;
    return entry.fixedHeight();
}

/// What flexHeight found for el
pub fn setFlexHeight(self: *LayoutMemo, el: *Element, flex: StyleManager.FlexHeight) void {
    if (self.fresh() == false) {
        return;
    }
    const entry = self.layoutEntry(el) orelse return;
    entry.flex = flex;
}

/// setCacheLayout of content_height and box_height, in one write
pub fn setCacheHeights(self: *LayoutMemo, el: *Element, content: f64, box: f64) void {
    if (self.fresh() == false) {
        return;
    }
    const entry = self.layoutEntry(el) orelse return;
    entry.put(.content_height, content);
    entry.put(.box_height, box);
    entry.heights.fixed = false;
}

/// setCacheLayout of box_height, and whether it follows el's content: one
/// that doesn't (`fixed`) stops a height change under el (see heightWritten)
pub fn setCacheBoxHeight(self: *LayoutMemo, el: *Element, height: f64, fixed: bool) void {
    if (self.fresh() == false) {
        return;
    }
    const entry = self.layoutEntry(el) orelse return;
    entry.put(.box_height, height);
    entry.heights.fixed = fixed;
}

/// Whether el's height is definite, as layout.definiteHeight last found
pub fn getCachedDefinite(self: *LayoutMemo, el: *Element) ?bool {
    if (self.fresh() == false) {
        return null;
    }
    const entry = self.map.getPtr(el) orelse return null;
    return switch (entry.heights.definite) {
        .unknown => null,
        .yes => true,
        .no => false,
    };
}

pub fn setCachedDefinite(self: *LayoutMemo, el: *Element, definite: bool) void {
    if (self.fresh() == false) {
        return;
    }
    const entry = self.layoutEntry(el) orelse return;
    entry.heights.definite = if (definite) .yes else .no;
}

/// `reader` takes its height from `container`'s, an ancestor, or found
/// whether that one's is definite (see Entry.heights): a change to
/// container's height drops reader's (see dropReaders).
pub fn setHeightFrom(self: *LayoutMemo, reader: *Element, container: *Element) void {
    const sm = self.styleManager();
    if (self.fresh() == false) {
        return;
    }
    var el = reader;
    while (el != container) {
        const entry = self.layoutEntry(el) orelse {
            // Can't be remembered: the next change drops everything
            self.unscoped_sizing = true;
            return;
        };
        entry.heights.from_above = true;
        el = el.asNode().flatTreeParentElement(sm.frame) orelse break;
    }
    if (self.layoutEntry(container)) |entry| {
        entry.heights.read = true;
    } else {
        self.unscoped_sizing = true;
    }
}

/// Whether container's items have an `order`, null when that isn't known yet
pub fn itemsOrdered(self: *LayoutMemo, container: *Element) ?bool {
    if (self.fresh() == false) {
        return null;
    }
    const entry = self.map.getPtr(container) orelse return null;
    return switch (entry.ordered) {
        .unknown, .recheck => null,
        .no, .together => false,
        .yes => true,
    };
}

/// Whether `grid` is the last one whose items weren't placed (see
/// layout.isPlaced), and nothing changed since
pub inline fn isPlain(self: *LayoutMemo, grid: *Element) bool {
    self.styleManager().rebuildIfDirty() catch return false;
    return self.plain_grid == grid and self.plain_version == self.lastVersion();
}

pub fn setPlain(self: *LayoutMemo, grid: *Element) void {
    self.plain_grid = grid;
    self.plain_version = self.lastVersion();
}

pub fn setItemsOrdered(self: *LayoutMemo, container: *Element, ordered: bool) void {
    if (self.fresh() == false) {
        return;
    }
    const entry = self.layoutEntry(container) orelse return;
    if (ordered == false and entry.ordered == .together) {
        return;
    }
    entry.ordered = if (ordered) .yes else .no;
    if (ordered) {
        self.plain_grid = null;
        // What was cached is in the source's order
        self.forgetOffsetsFrom(container, 0, null, null);
    }
}

/// Starts sizing a flex column's items (layout.sizeColumn); false when that
/// can't be remembered, which leaves them at their own heights.
pub fn beginSizingItems(self: *LayoutMemo, column: *Element) bool {
    const sm = self.styleManager();
    if (self.fresh() == false) {
        return false;
    }
    const entry = self.layoutEntry(column) orelse return false;
    entry.heights.sizing_items = true;
    // Until they're sized, their heights aren't definite: a box under one
    // asking finds out from the column (layout.definiteHeight)
    var children: ItemWalk = .init(column, sm);
    while (children.next()) |el| {
        if (self.map.getPtr(el)) |item| {
            item.heights.definite = .unknown;
            self.forgetDefiniteReaders(el);
        }
    }
    return true;
}

// A flex container's element children, and those of its display: contents
// ones, which are its items too.
const ItemWalk = struct {
    container: *Element,
    next_node: ?*Node,
    sm: *StyleManager,

    fn init(container: *Element, sm: *StyleManager) ItemWalk {
        return .{ .container = container, .next_node = container.asNode().flatFirstChild(sm.frame), .sm = sm };
    }

    fn next(self: *ItemWalk) ?*Element {
        while (self.next_node) |node| {
            const el = node.is(Element) orelse {
                self.next_node = layout.flowNext(node, self.container, false, self.sm.frame);
                continue;
            };
            self.next_node = layout.flowNext(node, self.container, self.sm.generatesBox(el) == false, self.sm.frame);
            return el;
        }
        return null;
    }
};

// Forgets whether the boxes under el that found theirs from above
// (Entry.heights.from_above) are definite, and so on down from those: it
// may have followed el's.
fn forgetDefiniteReaders(self: *LayoutMemo, el: *Element) void {
    const sm = self.styleManager();
    var children: TreeWalker.FlatChildren = .init(el.asNode(), .{ .frame = sm.frame });
    while (children.next()) |node| {
        const child = node.is(Element) orelse continue;
        const reader = self.map.getPtr(child) orelse continue;
        if (reader.heights.from_above == false) {
            continue;
        }
        reader.heights.definite = .unknown;
        self.forgetDefiniteReaders(child);
    }
}

/// The items are sized: their heights are cached, and one changing changes
/// the others (see itemsResized).
pub fn endSizingItems(self: *LayoutMemo, column: *Element) void {
    if (self.fresh() == false) {
        return;
    }
    const entry = self.map.getPtr(column) orelse return;
    entry.heights.sizing_items = false;
    entry.heights.sizes_items = true;
}

/// Whether the column is sizing its items, so their heights aren't known
pub fn sizingItems(self: *LayoutMemo, column: *Element) bool {
    if (self.fresh() == false) {
        return false;
    }
    const entry = self.map.getPtr(column) orelse return false;
    return entry.heights.sizing_items;
}

/// A flex column sized el, its item. `content`: the column's sizing read
/// el's content height (its base or its minimum), so a change in it sizes
/// the column's items again (see Entry.heights.fixed). Measuring that content
/// found el's height not yet definite: what was cached under it then goes,
/// now that it is.
pub fn setCacheItemHeight(self: *LayoutMemo, el: *Element, height: f64, content: bool) void {
    if (self.fresh() == false) {
        return;
    }
    const entry = self.layoutEntry(el) orelse return;
    const display = self.styleManager().visibilityProps(el).display;
    if (entry.heights.read and (content or display == .grid)) {
        self.dropReaders(el);
    }
    if (display == .flex or display == .grid) {
        // Its own items found it not definite without marking it (see
        // layout.definiteFor), whether or not this column read its content
        entry.drop(.content_height);
        self.itemsRedefined(el);
    }
    entry.put(.box_height, height);
    entry.heights.fixed = content == false;
    entry.marks.sized_by_content = content;
    entry.heights.definite = .yes;
}

/// el's content height wraps text at its computed width (see
/// Entry.Marks.height_reads_width).
pub fn setHeightReadsWidth(self: *LayoutMemo, el: *Element) void {
    if (self.fresh() == false) {
        return;
    }
    if (self.layoutEntry(el)) |entry| {
        entry.marks.height_reads_width = true;
    } else {
        // Can't be remembered: the next change drops everything
        self.unscoped_sizing = true;
    }
}

/// el is a wrapping flex row whose items' offsets are being cached (see
/// Entry.wraps_items). Returns walksThrough: every walk of the row asks both.
pub fn setWrapsItems(self: *LayoutMemo, el: *Element) bool {
    if (self.fresh() == false) {
        return false;
    }
    const entry = self.layoutEntry(el) orelse {
        // Can't be remembered: the next change drops everything
        self.unscoped_sizing = true;
        return false;
    };
    entry.heights.wraps_items = true;
    return entry.marks.walks_through;
}

/// A width being cached reads el's content, or its children (see
/// Entry.Marks.sizes_others).
pub fn setSizesOthers(self: *LayoutMemo, el: *Element) void {
    if (self.fresh() == false) {
        return;
    }
    if (self.layoutEntry(el)) |entry| {
        entry.marks.sizes_others = true;
    } else {
        // Can't be remembered: the next change drops everything
        self.unscoped_sizing = true;
    }
}

/// Whether parent's block flow went through a display: contents child (see
/// Entry.Marks.walks_through)
pub fn walksThrough(self: *LayoutMemo, parent: *Element) bool {
    if (self.fresh() == false) {
        return false;
    }
    const entry = self.map.getPtr(parent) orelse return false;
    return entry.marks.walks_through;
}

/// parent's block flow went through a display: contents child (see
/// Entry.Marks.walks_through)
pub fn setWalksThrough(self: *LayoutMemo, parent: *Element) void {
    if (self.fresh() == false) {
        return;
    }
    const entry = self.layoutEntry(parent) orelse return;
    entry.marks.walks_through = true;
}

/// el's top, from parent's top. parent is el's flat-tree parent.
pub fn getCachedOffset(self: *LayoutMemo, el: *Element, parent: *Element) ?f64 {
    const placement = self.getCachedPlacement(el, parent) orelse return null;
    return placement.offset;
}

pub const CachedOffset = struct {
    offset: f64,
    // el's index among parent's element children
    position: u32,
    // its column, when parent is a wrapping grid
    column: u16,
};

/// Like getCachedOffset, with where el sits among its siblings.
pub fn getCachedPlacement(self: *LayoutMemo, el: *Element, parent: *Element) ?CachedOffset {
    if (self.fresh() == false) {
        return null;
    }
    const entry = self.map.getPtr(el) orelse return null;
    const offset = entry.get(.offset) orelse return null;
    const up = self.map.getPtr(parent) orelse return null;
    if (up.ordered == .recheck) {
        return null;
    }
    return if (entry.position < up.placed) .{ .offset = offset, .position = entry.position, .column = entry.column } else null;
}

/// How many of parent's first element children have their offset cached.
// inline: LLVM stops inlining it on its own, which costs the float walk
pub inline fn getCachedPlaced(self: *LayoutMemo, parent: *Element) u32 {
    if (self.fresh() == false) {
        return 0;
    }
    const entry = self.map.getPtr(parent) orelse return 0;
    return entry.placed;
}

/// Caches el's offset, el being its parent's index-th element child. Only
/// valid once setCachePlaced covers index.
pub fn setCacheOffset(self: *LayoutMemo, el: *Element, index: u32, offset: f64, column: u16) bool {
    return self.putOffset(el, index, offset, column) != null;
}

inline fn putOffset(self: *LayoutMemo, el: *Element, index: u32, offset: f64, column: u16) ?*Entry {
    const sm = self.styleManager();
    if (self.fresh() == false) {
        return null;
    }
    const entry = self.layoutEntry(el) orelse return null;
    if (comptime lp.IS_TEST) {
        sm.offsets_placed += 1;
    }
    entry.put(.offset, offset);
    entry.position = index;
    entry.column = column;
    return entry;
}

/// setCacheOffset for an item of a grid: what the grid makes of its height (see
/// flexHeight), from the same read. Null when it can't be cached.
pub fn setGridOffset(self: *LayoutMemo, el: *Element, index: u32, offset: f64, column: u16) ?StyleManager.FlexHeight {
    const entry = self.putOffset(el, index, offset, column) orelse return null;
    return entry.flex;
}

/// The first `count` of parent's element children have their offsets cached.
pub fn setCachePlaced(self: *LayoutMemo, parent: *Element, count: u32) void {
    if (self.fresh() == false) {
        return;
    }
    const entry = self.layoutEntry(parent) orelse return;
    entry.placed = @max(entry.placed, count);
}

/// The height of the line row's index-th element child is on, when it's the
/// line last measured and no box moved since.
pub fn wrapLineHeight(self: *LayoutMemo, row: *Element, index: u32) ?f64 {
    const sm = self.styleManager();
    const saved = self.wrap_line orelse return null;
    if (saved.row != row or index < saved.first or index >= saved.end or saved.version != sm.hitVersion()) {
        return null;
    }
    return saved.height;
}

pub fn orderedChild(self: *LayoutMemo, row: *Element, el: *Element) ?RowChild {
    if (self.fresh() == false) {
        return null;
    }
    const version = self.lastVersion();
    for (&self.ordered_rows, 0..) |*slot, i| {
        if (slot.row != row or slot.version != version) {
            continue;
        }
        // The rows in its items don't push it out
        const saved = slot.*;
        std.mem.copyBackwards(OrderedRow, self.ordered_rows[1 .. i + 1], self.ordered_rows[0..i]);
        self.ordered_rows[0] = saved;
        const latest = &self.ordered_rows[0];
        const children = latest.children.items;
        for (0..children.len) |n| {
            const at = (latest.next + n) % children.len;
            if (children[at].el == el) {
                latest.next = at + 1;
                return children[at];
            }
        }
        return null;
    }
    return null;
}

pub fn setOrderedRow(self: *LayoutMemo, row: *Element, children: []const RowChild) void {
    const sm = self.styleManager();
    if (self.fresh() == false) {
        return;
    }
    const saved = &self.ordered_rows;
    // The oldest one's memory
    var list = saved[saved.len - 1].children;
    list.clearRetainingCapacity();
    std.mem.copyBackwards(OrderedRow, saved[1..], saved[0 .. saved.len - 1]);
    saved[0] = .{ .children = list };
    saved[0].children.appendSlice(sm.arena.allocator(), children) catch return;
    saved[0].row = row;
    saved[0].version = self.lastVersion();
}

fn placedGrid(self: *LayoutMemo, grid: *Element) ?*PlacedGrid {
    if (self.fresh() == false) {
        return null;
    }
    const version = self.lastVersion();
    for (&self.placed_grids, 0..) |*slot, i| {
        if (slot.grid == grid and slot.version == version) {
            // The grids in its items don't push it out
            const saved = slot.*;
            std.mem.copyBackwards(PlacedGrid, self.placed_grids[1 .. i + 1], self.placed_grids[0..i]);
            self.placed_grids[0] = saved;
            return &self.placed_grids[0];
        }
    }
    return null;
}

pub fn gridPlacement(self: *LayoutMemo, grid: *Element) ?GridPlacement {
    const saved = self.placedGrid(grid) orelse return null;
    return saved.placement;
}

/// Only until another grid is placed
pub fn gridItems(self: *LayoutMemo, grid: *Element) ?[]const GridItem {
    const saved = self.placedGrid(grid) orelse return null;
    return saved.items.items;
}

pub fn gridCell(self: *LayoutMemo, grid: *Element, el: *Element) ?GridPlacement.Cell {
    const saved = self.placedGrid(grid) orelse return null;
    const items = saved.items.items;
    for (0..items.len) |n| {
        const at = (saved.next + n) % items.len;
        if (items[at].item == .el and items[at].item.el == el) {
            saved.next = at + 1;
            return items[at].cell;
        }
    }
    return null;
}

pub fn setPlacedGrid(self: *LayoutMemo, grid: *Element, placement: GridPlacement, items: []const GridItem) void {
    const sm = self.styleManager();
    if (self.fresh() == false) {
        return;
    }
    const saved = &self.placed_grids;
    // The oldest one's memory
    var list = saved[saved.len - 1].items;
    list.clearRetainingCapacity();
    var rows = saved[saved.len - 1].rows;
    rows.clearRetainingCapacity();
    std.mem.copyBackwards(PlacedGrid, saved[1..], saved[0 .. saved.len - 1]);
    saved[0] = .{ .items = list, .rows = rows };
    saved[0].items.appendSlice(sm.arena.allocator(), items) catch return;
    saved[0].grid = grid;
    saved[0].placement = placement;
    saved[0].version = self.lastVersion();
}

/// The content height of a grid whose rows are measured
pub fn gridHeight(self: *LayoutMemo, grid: *Element) ?f64 {
    const saved = self.placedGrid(grid) orelse return null;
    return saved.height;
}

/// The rows a cell takes, when they're measured
pub fn gridRow(self: *LayoutMemo, grid: *Element, cell: GridPlacement.Cell) ?GridRow {
    const saved = self.placedGrid(grid) orelse return null;
    const rows = saved.rows.items;
    if (saved.height == null or cell.row + cell.rows > rows.len) {
        return null;
    }
    const first = rows[cell.row];
    const last = rows[cell.row + cell.rows - 1];
    return .{ .top = first.top, .height = last.top + last.height - first.top };
}

pub fn setGridRows(self: *LayoutMemo, grid: *Element, rows: []const GridRow, height: f64) void {
    const saved = self.placedGrid(grid) orelse return;
    saved.rows.clearRetainingCapacity();
    saved.rows.appendSlice(self.styleManager().arena.allocator(), rows) catch return;
    saved.height = height;
}

// Its height, or whether it's definite, changed without a change of version:
// what its rows were measured in
fn forgetGridRows(self: *LayoutMemo, grid: *Element) void {
    if (self.map.getPtr(grid)) |entry| {
        if (entry.cached.isSet(Entry.rowless_bit)) {
            // It can have rows of its own now
            self.grid_lines.version = null;
            entry.cached.unset(Entry.rowless_bit);
        }
    }
    for (&self.placed_grids) |*saved| {
        if (saved.grid == grid) {
            saved.height = null;
        }
    }
}

/// The height of the row an item of such a grid is on, when it was measured
pub fn gridLineHeight(self: *LayoutMemo, item: *Element) ?f64 {
    const lines = &self.grid_lines;
    if (self.fresh() == false or lines.version != self.lastVersion()) {
        return null;
    }
    return lines.items.get(item);
}

pub fn setGridLine(self: *LayoutMemo, items: []const *Element, height: f64) void {
    const sm = self.styleManager();
    const lines = &self.grid_lines;
    if (self.fresh() == false) {
        return;
    }
    const version = self.lastVersion();
    if (lines.version != version) {
        lines.version = version;
        lines.items.clearRetainingCapacity();
    }
    for (items) |item| {
        lines.items.put(sm.arena.allocator(), item, height) catch return;
    }
}

/// Whether layout.hasRows said no for that grid, and would again: it also
/// depends on its items being placed and its height being definite, which are
/// kept apart
pub fn rowless(self: *LayoutMemo, grid: *Element) bool {
    if (self.fresh() == false) {
        return false;
    }
    const entry = self.map.getPtr(grid) orelse return false;
    return entry.cached.isSet(Entry.rowless_bit) and entry.heights.definite == .no and entry.ordered != .yes and entry.ordered != .recheck;
}

pub fn setRowless(self: *LayoutMemo, grid: *Element) void {
    if (self.layoutEntry(grid)) |entry| {
        entry.cached.set(Entry.rowless_bit);
    }
}

/// The offsets of a grid's children, all cached at once though they're in their
/// source's order, go together too
pub fn setOffsetsTogether(self: *LayoutMemo, grid: *Element) void {
    if (self.layoutEntry(grid)) |entry| {
        if (entry.ordered != .yes) {
            entry.ordered = .together;
        }
    }
}

pub fn getSizedColumns(self: *LayoutMemo, grid: *Element) ?SizedColumns.Columns {
    if (self.fresh() == false) {
        return null;
    }
    const version = self.lastVersion();
    for (self.sized_columns, 0..) |saved_, i| {
        const saved = saved_ orelse continue;
        if (saved.grid == grid and saved.version == version) {
            // The grids in its items don't push it out
            std.mem.copyBackwards(?SizedColumns, self.sized_columns[1 .. i + 1], self.sized_columns[0..i]);
            self.sized_columns[0] = saved;
            return saved.columns;
        }
    }
    return null;
}

pub fn setSizedColumns(self: *LayoutMemo, grid: *Element, columns: SizedColumns.Columns) void {
    const saved = &self.sized_columns;
    // The oldest one's memory
    var memory: std.ArrayList(f64) = if (saved[saved.len - 1]) |oldest| oldest.memory else .empty;
    memory.clearRetainingCapacity();
    std.mem.copyBackwards(?SizedColumns, saved[1..], saved[0 .. saved.len - 1]);
    saved[0] = null;
    memory.appendSlice(self.styleManager().arena.allocator(), columns.widths) catch return;
    saved[0] = .{
        .version = self.lastVersion(),
        .grid = grid,
        .columns = .{ .widths = memory.items, .lead = columns.lead, .gap = columns.gap },
        .memory = memory,
    };
}

pub fn setFitted(self: *LayoutMemo, grid: *Element, count: u32) void {
    self.fitted.put(self.styleManager().arena.allocator(), grid, count) catch {
        self.unscoped_sizing = true;
    };
}

pub fn getColumnCount(self: *LayoutMemo, grid: *Element) ?u32 {
    if (self.fresh() == false) {
        return null;
    }
    const version = self.lastVersion();
    for (self.column_counts) |saved_| {
        const saved = saved_ orelse continue;
        if (saved.grid == grid and saved.version == version) {
            return saved.count;
        }
    }
    return null;
}

pub fn setColumnCount(self: *LayoutMemo, grid: *Element, count: u32) void {
    const saved = &self.column_counts;
    std.mem.copyBackwards(?ColumnCount, saved[1..], saved[0 .. saved.len - 1]);
    saved[0] = .{ .version = self.lastVersion(), .grid = grid, .count = count };
}

pub fn spreadOf(self: *LayoutMemo, row: *Element) ?layout.Spread {
    const version = self.lastVersion();
    for (self.spread_rows) |saved| {
        const s = saved orelse continue;
        if (s.row == row and s.version == version) {
            return s.spread;
        }
    }
    return null;
}

pub fn setSpread(self: *LayoutMemo, row: *Element, spread: layout.Spread) void {
    const saved = &self.spread_rows;
    std.mem.copyBackwards(?SpreadRow, saved[1..], saved[0 .. saved.len - 1]);
    saved[0] = .{ .version = self.lastVersion(), .row = row, .spread = spread };
}

pub fn setWrapLine(self: *LayoutMemo, row: *Element, first: u32, end: u32, height: f64) void {
    const sm = self.styleManager();
    self.wrap_line = .{ .version = sm.hitVersion(), .row = row, .first = first, .end = end, .height = height };
}

/// The state layout.zig's walk of parent's children saved, when the element
/// it stopped at keeps its cached offset: nothing before it moved since (see
/// forgetOffsetsFrom).
pub fn flowResume(self: *LayoutMemo, parent: *Element) ?*const layout.FlowResume {
    const sm = self.styleManager();
    const saved = if (self.flow_resume) |*saved| saved else return null;
    if (saved.state.parent != parent or saved.version != sm.layoutVersion()) {
        return null;
    }
    const placement = self.getCachedPlacement(saved.state.el, parent) orelse return null;
    if (placement.position != saved.state.position) {
        return null;
    }
    return &saved.state;
}

pub fn setFlowResume(self: *LayoutMemo, state: layout.FlowResume) void {
    const sm = self.styleManager();
    self.flow_resume = .{ .version = sm.layoutVersion(), .state = state };
}

/// el's document origin as layout.boxOrigin last computed it; null when it
/// wasn't el's, or a box moved or the window scrolled since.
pub fn originMemo(self: *LayoutMemo, el: *Element) ?OriginMemo {
    const sm = self.styleManager();
    sm.rebuildIfDirty() catch return null;
    const saved = self.origin_memo orelse return null;
    if (saved.el != el or saved.version != sm.hitVersion()) {
        return null;
    }
    const window = sm.frame.window;
    if (saved.scroll_x != window.getScrollX() or saved.scroll_y != window.getScrollY()) {
        return null;
    }
    return saved;
}

pub fn setOriginMemo(self: *LayoutMemo, el: *Element, origin: layout.Origin, moved: layout.Origin) void {
    const sm = self.styleManager();
    const window = sm.frame.window;
    self.origin_memo = .{ .version = sm.hitVersion(), .scroll_x = window.getScrollX(), .scroll_y = window.getScrollY(), .el = el, .origin = origin, .moved = moved };
}

pub fn shiftMemo(self: *LayoutMemo, el: *Element) ?struct { x: f64, y: f64 } {
    const sm = self.styleManager();
    sm.rebuildIfDirty() catch return null;
    const saved = self.shift_memo orelse return null;
    if (saved.el != el or saved.version != sm.hitVersion()) {
        return null;
    }
    return .{ .x = saved.x, .y = saved.y };
}

pub fn setShiftMemo(self: *LayoutMemo, el: *Element, x: f64, y: f64) void {
    const sm = self.styleManager();
    self.shift_memo = .{ .version = sm.hitVersion(), .el = el, .x = x, .y = y };
}

/// What layout.positionedReach found for el, kept for the last scroller read:
/// a scroll moves no box, so the scroll writes clamped by it keep it.
pub fn reachMemo(self: *LayoutMemo, el: *Element) ?struct { x: f64, y: f64 } {
    const sm = self.styleManager();
    sm.rebuildIfDirty() catch return null;
    const saved = self.reach_memo orelse return null;
    if (saved.el != el or saved.version != sm.geometryVersion() - sm.scroll_bumps) {
        return null;
    }
    return .{ .x = saved.x, .y = saved.y };
}

pub fn setReachMemo(self: *LayoutMemo, el: *Element, x: f64, y: f64) void {
    const sm = self.styleManager();
    self.reach_memo = .{ .version = sm.geometryVersion() - sm.scroll_bumps, .el = el, .x = x, .y = y };
}

/// Null when the last line walked wasn't `parent`'s, or a box moved since.
pub fn lineResume(self: *LayoutMemo, parent: *Node) ?*Element.LineCursor {
    const sm = self.styleManager();
    sm.rebuildIfDirty() catch return null;
    const saved = &(self.line_resume orelse return null);
    if (saved.parent != parent or saved.version != sm.hitVersion()) {
        return null;
    }
    return &saved.cursor;
}

pub fn setLineResume(self: *LayoutMemo, parent: *Node, cursor: *const Element.LineCursor) void {
    const sm = self.styleManager();
    self.line_resume = .{ .version = sm.hitVersion(), .parent = parent, .cursor = cursor.* };
}

// Part of the optimization: invalidate only the layout a height change can
// move. Take this tree:
//
//  A
//   B
//    C
//     D
//     E
//    F
//     G
//    H
//   I
//
// If F's height changes, nothing before or inside it moves: not D or E in C,
// not G in F, not C in B, not B in A. Only the siblings after F (H) move, so
// their offsets get invalidated.
//
// If B's height is auto, it grows with F, so B's height goes too, and the
// siblings after B (I) move. And so on up, until a parent with a declared
// height (it doesn't grow) or the root (the document's height changes).
//
// Each entry keeps `placed`: how many of its first children have a correct
// offset. Each child keeps its `position` among them. Here B.placed becomes
// F.position + 1 = 2 (C and F are still correct, H isn't), and if B is auto,
// A.placed becomes B.position + 1 = 1 (B is correct, I isn't). The next read
// of H sees its position isn't under B.placed and re-stacks B's children.
//
// A height can also flow down (layout.definiteHeight): a percentage of it, a
// flex row's stretched items, a flex column's items, and whether any of these
// is definite at all. Those boxes mark the one they read (Entry.heights.read),
// and a height that changes there drops what's under it. A height that
// doesn't follow its content (a declared one, a percentage, a stretched or
// flexed item's) stops the walk as a declared one does, and a flex column
// the walk reaches sizes its items again.
pub fn heightWritten(self: *LayoutMemo, el: *Element) void {
    const sm = self.styleManager();
    self.bottom_margin = null;
    if (self.version != sm.layoutVersion()) {
        // stale: the next read resets it
        return;
    }
    if (self.unscoped_sizing) {
        // A box under it may have read a height without marking it
        sm.bumpLayout();
        return;
    }
    if (self.map.getPtr(el)) |entry| {
        // Whether it's definite can change with it
        entry.heights.definite = .unknown;
        // and whether its grid stretches it
        entry.flex = .unknown;
        entry.forgetEscapes();
        entry.drop(.box_height);
        if (entry.heights.read) {
            self.dropReaders(el);
        }
    }
    const display = sm.visibilityProps(el).display;
    if (display == .flex or display == .grid) {
        // Its items found out whether its height is definite without
        // marking it (layout.definiteFor)
        self.itemsRedefined(el);
    }
    // Takes no room in its parent's flow (see layout.Flow.advance)
    if (sm.hasDisplayNone(el) or sm.isOutOfFlow(el)) {
        return;
    }

    var child = el;
    while (child.asNode().flatTreeParentElement(sm.frame)) |parent| : (child = parent) {
        // Not placed: nothing after it is either
        const index: ?u32 = if (self.map.getPtr(child)) |c| (if (c.get(.offset) != null) c.position else null) else null;
        const entry = self.layoutEntry(parent) orelse {
            sm.bumpLayout();
            return;
        };
        if (index) |i| {
            self.forgetOffsetsFrom(parent, i + 1, self.nextInFlow(child.asNode(), parent), null);
        }
        entry.drop(.content_height);
        entry.forgetEscapes();
        if (entry.heights.sizes_items) {
            self.itemsResized(parent);
        }
        // html and body take the document's height, so they never stop it,
        // nor does a display: contents parent: its children are its box
        // parent's (see layout.throughBox)
        if (parent.isRootContainer() == false and sm.generatesBox(parent) and (entry.fixedHeight() or (entry.marks.sized_by_content == false and parent.getElementAxis(sm.frame, .height).explicit and sm.hasSizedBasis(parent) == false))) {
            return;
        }
        self.boxHeightChanged(parent, entry);
    }
    sm.extent_bumps += 1;
}

// el's height can change: a definite one's descendants may have taken
// theirs from it. One that isn't definite gave them nothing but that.
fn boxHeightChanged(self: *LayoutMemo, el: *Element, entry: *Entry) void {
    entry.drop(.box_height);
    if (entry.heights.read and entry.heights.definite == .yes) {
        self.dropReaders(el);
    }
}

// A flex container's height was written: whether it's definite can
// change, and with it its items' heights.
fn itemsRedefined(self: *LayoutMemo, container: *Element) void {
    const sm = self.styleManager();
    self.forgetGridRows(container);
    if (self.map.getPtr(container)) |entry| {
        entry.heights.sizes_items = false;
    }
    self.forgetOffsetsFrom(container, 0, container.asNode().flatFirstChild(sm.frame), null);
    var children: ItemWalk = .init(container, sm);
    const in_row = sm.visibilityProps(container).flex_column == false;
    while (children.next()) |el| {
        const item = self.map.getPtr(el) orelse continue;
        item.drop(.box_height);
        if (sm.generatesBox(el) == false) {
            // As tall as the items in it
            item.drop(.content_height);
        }
        item.heights.definite = .unknown;
        if (item.heights.read) {
            self.dropReaders(el);
        }
        const display = sm.visibilityProps(el).display;
        if (in_row and (display == .flex or display == .grid)) {
            // The row can give it a height (layout.stretchedHeight). A column
            // sizes its items, which redefines theirs: setCacheItemHeight.
            item.drop(.content_height);
            self.itemsRedefined(el);
        }
    }
}

/// Drops the heights a grid gave its items, if it did
pub fn forgetItemHeights(self: *LayoutMemo, grid: *Element) void {
    const entry = self.map.getPtr(grid) orelse return;
    if (entry.heights.sizes_items) {
        self.itemsResized(grid);
    }
}

// A flex column's items size each other (layout.sizeColumn): one changed,
// so all of their heights can, and the offsets they place.
fn itemsResized(self: *LayoutMemo, column: *Element) void {
    const sm = self.styleManager();
    const entry = self.map.getPtr(column) orelse return;
    if (sm.visibilityProps(column).display == .grid) {
        // It measures each item without the height it gives it, and so what's
        // in the ones that are containers
        return self.itemsRedefined(column);
    }
    entry.heights.sizes_items = false;
    self.forgetOffsetsFrom(column, 0, column.asNode().flatFirstChild(sm.frame), null);
    var children: ItemWalk = .init(column, sm);
    while (children.next()) |el| {
        if (self.map.getPtr(el)) |item| {
            if (sm.generatesBox(el) == false) {
                // As tall as the items in it
                item.drop(.content_height);
            }
            self.boxHeightChanged(el, item);
        }
    }
}

// Like heightWritten, for a change that can be anything: `parent`'s children
// from `index` on (null: none that is placed) changed, appeared or left.
// Their later siblings move, `parent` and its auto-height ancestors grow or
// shrink, and so on up. Widths flow the other way, so only the ancestors'
// content widths can change: unless one of them sizes other boxes by its
// content (see Entry.Marks.sizes_others). Then every width under the topmost one
// that does goes, and with them the heights there (text wraps at them) and
// the offsets those place. `restyled`, a child of `parent` whose subtree
// loses its entries next, may have changed whether layout goes through it.
// `changed`: the child that appeared, left or was restyled.
pub fn boxesMoved(self: *LayoutMemo, parent: *Element, index: ?u32, at: ?*Node, restyled: ?*Node, changed: *Node) bool {
    const sm = self.styleManager();
    self.bottom_margin = null;
    var el = parent;
    var from = index;
    // The child at `from`, or the first node after where it would be
    var first = at;
    var heights = true;
    // Whether the change can reach el's first in-flow child, whose top margin
    // can be outside el: el moves then, and what's around it grows or shrinks
    var tops = sm.startsFlow(parent, if (at) |node| node.previousSibling() else parent.asNode().lastChild());
    var sizing: ?*Element = null;
    // Whether el's items changed, not only what's in them: their order can too
    var items_changed = sm.mayOrder();
    while (true) {
        var entry_: ?*Entry = null;
        if (self.map.getPtr(el)) |entry| {
            if (entry.ordered == .together) {
                self.forgetOffsetsFrom(el, 0, null, restyled);
            }
        }
        if (items_changed) {
            items_changed = sm.generatesBox(el) == false;
            const display = sm.visibilityProps(el).display;
            if (items_changed == false and (display == .flex or display == .grid)) {
                // A child that comes first now moves all the others. Whether one
                // does is found out at the next read.
                if (self.map.getPtr(el)) |entry| {
                    if (display == .grid and entry.ordered != .yes and entry.ordered != .recheck) {
                        self.gridChanged(el, if (entry.ordered == .unknown) null else changed);
                    } else {
                        if (entry.ordered == .yes) {
                            self.forgetOffsetsFrom(el, 0, null, restyled);
                        }
                        entry.ordered = .recheck;
                    }
                }
            }
        }
        if (self.map.getPtr(el)) |entry| {
            if (entry.marks.sizes_others) {
                sizing = el;
            }
            if (from) |i| {
                self.forgetOffsetsFrom(el, i, first, restyled);
            }
            inline for (.{ .content_width, .full_content_width, .min_content_width, .scrollable_content_width }) |kind| {
                entry.drop(kind);
            }
            if (heights) {
                entry.drop(.content_height);
            }
            if (tops and entry.marks.top_margin == .never) {
                tops = false;
            }
            entry.forgetEscapes();
            entry_ = entry;
        }
        if (heights) {
            if (entry_) |entry| {
                if (entry.heights.sizes_items) {
                    self.itemsResized(el);
                }
            }
        }
        // A declared height doesn't grow: nothing above it moves, nor does
        // one that doesn't follow its content (see heightWritten). html and
        // body take the document's height, so they never stop it.
        if (heights and el.isRootContainer() == false) {
            const fixed = if (entry_) |entry| entry.fixedHeight() else false;
            const by_content = if (entry_) |entry| entry.marks.sized_by_content else false;
            if (fixed or (by_content == false and sm.memoizedHeightDeclared(el))) {
                heights = false;
            }
        }
        from = null;
        if (heights) {
            if (entry_) |entry| {
                self.boxHeightChanged(el, entry);
                // el stays put, the siblings after it don't
                if (entry.get(.offset) != null) {
                    from = entry.position + 1;
                    first = if (el.asNode().flatTreeParentElement(sm.frame)) |up| self.nextInFlow(el.asNode(), up) else null;
                }
            }
        }
        const up = el.asNode().flatTreeParentElement(sm.frame) orelse break;
        if (self.flow_resume) |saved| {
            // It holds the floats before it, whose widths can change whatever
            // their heights
            const before = if (entry_) |entry| entry.get(.offset) == null or entry.position < saved.state.position else true;
            if (saved.state.parent == up and before) {
                self.flow_resume = null;
            }
        }
        if (self.map.getPtr(up)) |row| {
            if (row.heights.wraps_items) {
                // In a wrapping row an item's line follows its width, and the
                // row's height its lines: el moves too, and the row can grow
                // or shrink, whatever el's own height
                if (entry_) |entry| {
                    if (entry.get(.offset) != null) {
                        from = entry.position;
                        first = el.asNode();
                    }
                }
                heights = true;
            }
        }
        if (tops) {
            if (entry_) |entry| {
                if (entry.get(.offset) != null) {
                    from = entry.position;
                    first = el.asNode();
                }
            }
            heights = true;
            tops = sm.startsFlow(up, el.asNode().previousSibling());
        }
        el = up;
    }
    if (sizing) |root| {
        const rewraps = self.heightsReadWidths(root.asNode());
        if (rewraps) {
            // Its own height can change too: what's after it moves, and its
            // ancestors grow or shrink. Before its subtree goes, which takes
            // the placed counts this reads.
            self.heightWritten(root);
        }
        self.dropLayout(root.asNode(), .{ .widths = true, .heights = rewraps });
    }
    // Document.extent reads the root's children
    sm.extent_bumps += 1;
    return true;
}

// The element placed last in `parent`'s flow of `before` and what's under
// it: past a display: contents one that layout walked through, whose
// children took the positions after it (see nextInFlow), the last of those.
// Null where the flat tree isn't the DOM's.
pub fn lastInFlow(self: *LayoutMemo, parent: *Element, before: *Element) ?*Element {
    const sm = self.styleManager();
    const entry = self.map.getPtr(parent) orelse return before;
    if (entry.marks.walks_through == false) {
        return before;
    }
    var last = before;
    while (sm.flowsThrough(last)) {
        if (last._flags.shadow_host or last.is(Element.Html.Slot) != null) {
            return null;
        }
        const child = StyleManager.previousElement(last.asNode().lastChild()) orelse break;
        last = child.as(Element);
    }
    return last;
}

// The node placed after `node` among `parent`'s children.
fn nextInFlow(self: *LayoutMemo, node: *Node, parent: *Element) ?*Node {
    const sm = self.styleManager();
    const entry = self.map.getPtr(parent) orelse return node.flatNextSibling(sm.frame);
    if (entry.marks.walks_through == false) {
        return node.flatNextSibling(sm.frame);
    }
    return self.nextThrough(node, parent, null);
}

// Never through `restyled` (see forgetOffsetsFrom)
fn nextThrough(self: *LayoutMemo, node: *Node, parent: *Element, restyled: ?*Node) ?*Node {
    const sm = self.styleManager();
    // A none (a hidden slot can have a contents box) has no children placed:
    // going through it only drops what isn't there
    const through = if (node.is(Element)) |el| node != restyled and sm.generatesBox(el) == false else false;
    return layout.flowNext(node, parent, through, sm.frame);
}

// `parent`'s children from `index` on, `next` being the first of them, are
// no longer placed. Their offsets go with it: an element inserted before
// one moves it to another index, and `placed` growing back over its old
// one would make a stale offset valid again. So no child past `placed`
// ever holds an offset, and every cut of `placed` comes through here.
// `restyled` lost its styles: see boxesMoved.
fn forgetOffsetsFrom(self: *LayoutMemo, parent: *Element, index_: u32, next_: ?*Node, restyled: ?*Node) void {
    const sm = self.styleManager();
    const entry = self.map.getPtr(parent) orelse return;
    // Positions are in the items' order there, not their source's
    const ordered = entry.ordered == .yes or entry.ordered == .together;
    const index = if (ordered) 0 else index_;
    const next = if (ordered) parent.asNode().flatFirstChild(sm.frame) else next_;
    if (entry.placed <= index) {
        return;
    }
    var stale = if (ordered) std.math.maxInt(u32) else entry.placed - index;
    entry.placed = index;
    if (self.flow_resume) |saved| {
        // Its state came from the siblings before it: a walk caching its
        // offset again doesn't always save a new one
        if (saved.state.parent == parent and saved.state.position >= index) {
            self.flow_resume = null;
        }
    }
    // Each of the `stale` positions was an element's that layout has seen. They
    // include a display: contents child's children, where layout walked through
    // one (see nextInFlow). Not a restyled one's: whether layout went through
    // it was its old style's call, and its subtree's entries, which hold
    // positions in its own box if it had one, are about to go. Counting
    // those could stop before a placed sibling after it.
    const walks_through = entry.marks.walks_through;
    var sibling = next;
    while (sibling) |s| : (sibling = if (walks_through) self.nextThrough(s, parent, restyled) else s.flatNextSibling(sm.frame)) {
        const el = s.is(Element) orelse continue;
        const e = self.map.getPtr(el) orelse continue;
        e.drop(.offset);
        stale -= 1;
        if (stale == 0) {
            return;
        }
    }
}

// el's height, or whether it's definite, changed: so can the heights of
// the boxes under it that took theirs from it (Entry.heights.from_above),
// and the offsets they place, and so on down from those. The rest of el's
// subtree keeps its layout.
fn dropReaders(self: *LayoutMemo, el: *Element) void {
    const sm = self.styleManager();
    self.bottom_margin = null;
    const entry = self.map.getPtr(el) orelse return;
    entry.drop(.content_height);
    entry.forgetEscapes();
    entry.heights.read = false;
    var moved = false;
    var children: TreeWalker.FlatChildren = .init(el.asNode(), .{ .frame = sm.frame });
    while (children.next()) |node| {
        const child = node.is(Element) orelse continue;
        const reader = self.map.getPtr(child) orelse continue;
        if (reader.heights.from_above == false) {
            continue;
        }
        moved = true;
        reader.forgetEscapes();
        reader.drop(.box_height);
        reader.heights.from_above = false;
        reader.heights.definite = .unknown;
        // The boxes under it that took theirs from it, or (an inline box
        // between) from el
        self.dropReaders(child);
        const display = sm.visibilityProps(child).display;
        if (display == .flex or display == .grid) {
            // Its items too, which found it not definite without marking it
            // (see heightWritten)
            self.itemsRedefined(child);
        }
    }
    self.forgetGridRows(el);
    // A grid's rows can follow its own height (see layout.measureRows)
    if (moved or sm.visibilityProps(el).display == .grid) {
        self.forgetOffsetsFrom(el, 0, el.asNode().flatFirstChild(sm.frame), null);
    }
}

const Dropped = struct { widths: bool, heights: bool };

// Drops the widths of `root`'s flat subtree, and with them what made a
// change under it reach this far: no cached width reads another box's
// content anymore, until layout.zig caches one again. So a batch of changes
// under the same row walks it once. With `heights` (text wraps at the
// widths, or a height above flows down to them), its heights too.
fn dropLayout(self: *LayoutMemo, root: *Node, dropped: Dropped) void {
    const sm = self.styleManager();
    self.bottom_margin = null;
    // The floats it holds were placed by their widths
    self.flow_resume = null;
    var tw = TreeWalker.Full.Elements.init(root, .{});
    while (tw.next()) |el| {
        if (comptime lp.IS_TEST) {
            sm.walked += 1;
        }
        if (self.map.getPtr(el)) |entry| {
            if (dropped.widths) {
                inline for (.{ .box_width, .content_width, .full_content_width, .min_content_width, .scrollable_content_width, .row_fit }) |kind| {
                    entry.drop(kind);
                }
                entry.marks.sizes_others = false;
            }
            if (dropped.heights) {
                // The heights go, and the offsets they place, with the
                // counts (see forgetOffsetsFrom). root's own offset stays,
                // its parent placed it.
                entry.drop(.content_height);
                entry.drop(.box_height);
                if (el.asNode() != root) {
                    entry.drop(.offset);
                }
                entry.placed = 0;
                entry.forgetEscapes();
                entry.marks.height_reads_width = false;
                entry.forgetHeights();
            }
        }
        if (el.hostedShadowRoot(sm.frame)) |shadow| {
            self.dropLayout(shadow.asNode(), dropped);
        }
        if (el.is(Element.Html.Slot)) |slot| {
            for (slot._assigned.items) |assigned| {
                // The slot placed it, and the slot is under root
                if (dropped.heights) {
                    if (assigned.is(Element)) |a| {
                        if (self.map.getPtr(a)) |entry| {
                            entry.drop(.offset);
                        }
                    }
                }
                self.dropLayout(assigned, dropped);
            }
        }
    }
}

// Whether a cached height under root wrapped text at a computed width
// (Entry.Marks.height_reads_width): dropping the widths there drops it too.
fn heightsReadWidths(self: *LayoutMemo, root: *Node) bool {
    const sm = self.styleManager();
    var tw = TreeWalker.Full.Elements.init(root, .{});
    while (tw.next()) |el| {
        if (self.map.getPtr(el)) |entry| {
            if (entry.marks.height_reads_width) {
                return true;
            }
        }
        if (el.hostedShadowRoot(sm.frame)) |shadow| {
            if (self.heightsReadWidths(shadow.asNode())) {
                return true;
            }
        }
        if (el.is(Element.Html.Slot)) |slot| {
            for (slot._assigned.items) |assigned| {
                if (self.heightsReadWidths(assigned)) {
                    return true;
                }
            }
        }
    }
    return false;
}
