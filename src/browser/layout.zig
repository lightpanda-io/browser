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
const lp = @import("lightpanda");
const log = lp.log;

const Frame = @import("Frame.zig");
const LayoutMemo = @import("LayoutMemo.zig");
const GridPlacement = @import("GridPlacement.zig");
const GridRows = @import("GridRows.zig");
const StyleManager = @import("StyleManager.zig");

const Node = @import("webapi/Node.zig");
const Element = @import("webapi/Element.zig");
const TreeWalker = @import("webapi/TreeWalker.zig");
const text_measure = @import("text_measure.zig");
const isAllWhitespace = @import("../string.zig").isAllWhitespace;

// Width flows down (height flows up): a block in normal flow is as wide as
// its containing block.
pub fn boxWidth(self: *Element, owner: *Frame) f64 {
    if (comptime lp.IS_DEBUG) {
        if (StyleManager.Oracle.top(owner)) |oracle| {
            return oracle.check("boxWidth", self, boxWidth, .{ self, owner });
        }
    }
    const style_manager = &owner._style_manager;
    if (style_manager.layout_memo.getCachedLayout(self, .box_width)) |width| {
        return width;
    }
    const fill = StyleManager.fill_check.enter(style_manager);
    defer StyleManager.fill_check.exit(fill);

    const own = self.getElementAxis(owner, .width);
    const width = blk: {
        if (self.isRootContainer()) {
            // html/body take their set value regardless of children, or
            // else fill the viewport, less margins: body's UA 8px
            break :blk if (own.explicit) own.value else fillWidth(self, owner);
        }
        const sizing = style_manager.widthSizing(self);
        if (sizing == .contents) {
            break :blk 0;
        }
        const edges: Edges = .of(self, .width, true, owner);
        if (style_manager.gridOf(self) orelse placedGridOf(self, owner)) |grid| {
            if (own.explicit == false) {
                if (sizedItemWidth(self, grid, owner)) |width| {
                    break :blk width;
                }
            }
            const width = if (own.explicit) edges.outer(own.value) else gridItemWidth(self, grid, sizing, edges, owner);
            break :blk clampWidth(self, width, .box, edges, owner);
        }
        if (style_manager.isFlexRowItem(self)) {
            const row = style_manager.boxParent(self).?;
            // The row's items size each other where rowFit and grownWidth
            // read them, which mark it
            const row_width = innerWidth(row, owner);
            const item = flexBase(self, row_width, owner);
            const ratio = rowShrinkRatio(row, owner);
            if (ratio == 0) {
                break :blk if (style_manager.itemGrows(self)) grownWidth(self, row, row_width, owner) else lineWidth(self, item, edges, row, row_width, owner);
            }
            break :blk clampWidth(self, @max(item.floor, snapWidth(shrunkBase(self, item, ratio, style_manager))), .box, edges, owner);
        }
        if (style_manager.isTableCell(self)) {
            if (tableCellWidth(self, owner)) |width| {
                break :blk width;
            }
        }
        const width = if (own.explicit) tableFloor(self, edges.outer(own.value), edges, owner) else switch (sizing) {
            .fixed => |width| tableFloor(self, edges.outer(width), edges, owner),
            .percent => |percent| tableFloor(self, edges.outer(@max(0, percent.of(containingBlockWidth(self, owner)))), edges, owner),
            .fill => if (style_manager.gridItemFits(self)) fitContent(self, fillWidth(self, owner), edges, owner) else fillWidth(self, owner),
            // Shrink-to-fit (CSS 2 §10.3.5): its content's width, its text
            // wrapping at the space it has. A control other than a button
            // keeps its own size, a select its longest option's.
            .grow, .shrink => if (self.getTag().isReplacedOrControl() and self.getTag() != .button)
                @max(own.value, intrinsicWidth(self, edges, owner))
            else
                @max(own.value, fitContent(self, fillWidth(self, owner), edges, owner)),
            .intrinsic => @max(own.value, intrinsicWidth(self, edges, owner)),
            .contents => unreachable,
        };
        break :blk clampWidth(self, width, .box, edges, owner);
    };
    style_manager.layout_memo.setCacheLayout(self, .box_width, width);
    return width;
}

// The padding and borders on an axis's two sides together, and the box a
// declared size is. Every size here is a border box's: the content sits
// inside it at contentStart.
const Edges = struct {
    total: f64,
    border_box: bool,

    // A percentage is of the containing block's width. A box's contribution
    // to that width can't read it: the percentage is 0 there.
    fn of(el: *Element, comptime axis: Element.Axis, resolve_percent: bool, owner: *Frame) Edges {
        const style_manager = &owner._style_manager;
        const edges = style_manager.boxEdges(el, axis);
        var padding = edges.padding.px;
        if (resolve_percent and edges.padding.fraction != 0) {
            if (axis == .height) {
                style_manager.layout_memo.setHeightReadsWidth(el);
            }
            padding = edges.padding.of(containingBlockWidth(el, owner));
        }
        return .{ .total = @max(0, padding) + edges.border, .border_box = edges.border_box };
    }

    // A declared size, as the border box's: one narrower than its edges
    // is all edges
    fn outer(self: Edges, size: f64) f64 {
        return if (self.border_box) @max(size, self.total) else size + self.total;
    }

    // A border box's size, as the content box's
    fn inner(self: Edges, size: f64) f64 {
        return @max(0, size - self.total);
    }
};

/// The width of the box's content box: what its children fill, and where
/// its text wraps.
pub fn innerWidth(self: *Element, owner: *Frame) f64 {
    return Edges.of(self, .width, true, owner).inner(boxWidth(self, owner));
}

/// The height of the box's content box
pub fn innerHeight(self: *Element, owner: *Frame) f64 {
    return Edges.of(self, .height, true, owner).inner(boxHeight(self, owner));
}

/// The content box height a size container's queries see. Never its
/// content's, which they style: a height boxHeight takes from the content is
/// an empty box's here.
pub fn queryHeight(self: *Element, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    const edges: Edges = .of(self, .height, true, owner);
    if (self.isRootContainer() or
        self.getElementAxis(owner, .height).explicit or
        style_manager.heightInsets(self) != null or
        style_manager.aspectRatio(self) != null)
    {
        return edges.inner(boxHeight(self, owner));
    }
    return edges.inner(clampHeight(self, edges.total, edges, owner));
}

/// How far the box's children start from its left (.width) or top (.height)
/// edge: its border and padding on that side. One with no box (display:
/// contents) has neither to put them in.
pub fn contentStart(self: *Element, comptime axis: Element.Axis, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    const edge = style_manager.startEdge(self, axis);
    const padding = edge.padding;
    const border = edge.border;
    if (padding.fraction == 0 and padding.px == 0 and border == 0) {
        return 0;
    }
    if (style_manager.boxElement(self) != self) {
        return 0;
    }
    if (padding.fraction == 0) {
        return border + padding.px;
    }
    return border + @max(0, padding.of(containingBlockWidth(self, owner)));
}

/// The box's left (.width) or top (.height) border: how far its padding box
/// sits inside it.
pub fn borderStart(self: *Element, comptime axis: Element.Axis, owner: *Frame) f64 {
    return owner._style_manager.borderWidth(self, if (axis == .width) .left else .top);
}

/// The size of the box's padding box: its border box less its borders. What
/// absolutely positioned boxes sit in, and overflow is clipped to.
pub fn paddingBoxSize(self: *Element, comptime axis: Element.Axis, owner: *Frame) f64 {
    const size = switch (axis) {
        .width => boxWidth(self, owner),
        .height => boxHeight(self, owner),
    };
    return @max(0, size - owner._style_manager.borderSum(self, axis));
}

/// Where the padding box starts and ends on the axis, for a border box that
/// starts at `start`
pub fn paddingSpan(self: *Element, comptime axis: Element.Axis, start: f64, owner: *Frame) [2]f64 {
    const from = start + borderStart(self, axis, owner);
    return .{ from, from + paddingBoxSize(self, axis, owner) };
}

/// The box's margin on one side: its left one moves it from where the flow
/// puts it. One with no box (display: contents) has no margins, and neither
/// does a table's cell or row.
pub fn marginOn(self: *Element, comptime side: StyleManager.Side, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    switch (style_manager.margin(self, side)) {
        .auto => {
            if (side == .right or style_manager.takesMargins(self) == false) {
                return 0;
            }
            return autoMarginLeft(self, owner);
        },
        .length => |margin| {
            if (margin.fraction == 0 and margin.px == 0) {
                return 0;
            }
            if (style_manager.takesMargins(self) == false) {
                return 0;
            }
            return resolveMargin(self, margin, owner);
        },
    }
}

/// The box's left and right margins together, an auto one 0: with its width,
/// the room it takes on its line.
pub fn inlineMargins(self: *Element, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    const margin = style_manager.inlineMarginSum(self);
    if (margin.fraction == 0 and margin.px == 0) {
        return 0;
    }
    if (style_manager.takesMargins(self) == false) {
        return 0;
    }
    return resolveMargin(self, margin, owner);
}

fn resolveMargin(self: *Element, margin: StyleManager.Percent, owner: *Frame) f64 {
    if (margin.fraction == 0) {
        return margin.px;
    }
    return margin.of(containingBlockWidth(self, owner));
}

/// The box's top and bottom margins (see StyleManager.blockMargins). Like a
/// left or right one, a percentage is of the containing block's width.
pub fn blockMargins(self: *Element, owner: *Frame) [2]f64 {
    const top, const bottom = owner._style_manager.blockMargins(self);
    return .{ resolveMargin(self, top, owner), resolveMargin(self, bottom, owner) };
}

/// Margins that meet collapse into one: the largest positive one less the
/// largest negative one's size (CSS 2 §8.3.1).
const Collapsed = struct {
    positive: f64 = 0,
    negative: f64 = 0,

    fn of(margin: f64) Collapsed {
        return .{ .positive = @max(0, margin), .negative = @min(0, margin) };
    }

    fn with(self: Collapsed, other: Collapsed) Collapsed {
        return .{ .positive = @max(self.positive, other.positive), .negative = @min(self.negative, other.negative) };
    }

    fn size(self: Collapsed) f64 {
        return self.positive + self.negative;
    }

    fn isNone(self: Collapsed) bool {
        return self.positive == 0 and self.negative == 0;
    }
};

// The margin outside a block in a block flow: its own, collapsed with its
// first (.top) or last (.bottom) child's when nothing keeps that one in.
fn outerMargin(self: *Element, comptime edge: LayoutMemo.Edge, owner: *Frame) Collapsed {
    return withEscaping(self, edge, blockMargins(self, owner)[if (edge == .top) 0 else 1], owner);
}

// outerMargin, for a caller that has its own. Most boxes let nothing out,
// and that's known.
inline fn withEscaping(self: *Element, comptime edge: LayoutMemo.Edge, own: f64, owner: *Frame) Collapsed {
    return switch (owner._style_manager.layout_memo.marginEscape(self, edge)) {
        .none, .never => .of(own),
        .some, .unknown => withEscapingChild(self, edge, own, owner),
    };
}

// Down the chain of first (last) children, in a loop: scripts nest boxes
// deeper than the stack
noinline fn withEscapingChild(self: *Element, comptime edge: LayoutMemo.Edge, own: f64, owner: *Frame) Collapsed {
    const style_manager = &owner._style_manager;
    var margin: Collapsed = .of(own);
    var el = self;
    while (escapingChild(el, edge, owner)) |child| {
        if (edge == .bottom) {
            if (endsAtContent(el, owner) == false) {
                break;
            }
            // Heights are measured from the innermost box out, so the child's
            // is usually the last one found
            if (style_manager.layout_memo.bottomMargin(child)) |known| {
                margin = margin.with(.{ .positive = known[0], .negative = known[1] });
                break;
            }
        }
        margin = margin.with(.of(blockMargins(child, owner)[if (edge == .top) 0 else 1]));
        el = child;
    }
    if (edge == .bottom) {
        style_manager.layout_memo.setBottomMargin(self, .{ margin.positive, margin.negative });
    }
    return margin;
}

// The child whose margin on `edge` goes out of `self`, null when none does or
// it has none: the first (last) box in its flow, a block.
fn escapingChild(self: *Element, comptime edge: LayoutMemo.Edge, owner: *Frame) ?*Element {
    return switch (owner._style_manager.layout_memo.marginEscape(self, edge)) {
        .none, .never => null,
        .some => edgeChild(self, edge, owner),
        .unknown => findEscapingChild(self, edge, owner),
    };
}

// escapingChild, for the boxes down self's chain of first (last) children
// too, as what goes out of self follows from them. Keeps what it finds.
noinline fn findEscapingChild(self: *Element, comptime edge: LayoutMemo.Edge, owner: *Frame) ?*Element {
    const style_manager = &owner._style_manager;
    const fill = StyleManager.fill_check.enter(style_manager);
    defer StyleManager.fill_check.exit(fill);

    // Down to one that's known, or that lets nothing out: `inner`
    var buf: [16]*Element = undefined;
    var chain: std.ArrayList(*Element) = .initBuffer(&buf);
    var inner = self;
    while (true) {
        if (style_manager.makesMarginFlow(inner) == false) {
            // One with no box doesn't keep them in: its children are in the
            // flow around it
            style_manager.layout_memo.setMarginEscape(inner, edge, if (style_manager.hasDisplayContents(inner)) .none else .never);
            break;
        }
        // The document ends below html's last margin: html holds it
        const child = if (edge == .bottom and inner.getTag() == .html and inner.isRootContainer()) null else edgeChild(inner, edge, owner);
        if (child == null) {
            style_manager.layout_memo.setMarginEscape(inner, edge, .none);
            break;
        }
        if (chain.items.len == buf.len and chain.items.ptr == &buf) {
            // Few chains are this long: on the heap from here
            var longer: std.ArrayList(*Element) = .empty;
            longer.appendSlice(owner.local_arena, chain.items) catch {
                style_manager.layout_memo.setMarginEscape(inner, edge, .none);
                break;
            };
            chain = longer;
        }
        chain.append(owner.local_arena, inner) catch {
            style_manager.layout_memo.setMarginEscape(inner, edge, .none);
            break;
        };
        inner = child.?;
        if (style_manager.layout_memo.marginEscape(inner, edge) != .unknown) {
            break;
        }
    }
    if (chain.items.len == 0) {
        return null;
    }

    // And back up, each one's margin out of the next
    const side = if (edge == .top) 0 else 1;
    var child = inner;
    var outer: Collapsed = if (style_manager.layout_memo.marginEscape(inner, edge) == .some)
        outerMargin(inner, edge, owner)
    else
        .of(blockMargins(inner, owner)[side]);
    while (chain.pop()) |box| {
        var escape: LayoutMemo.Escape = .none;
        if (outer.isNone() == false) {
            // Read last: few boxes have a margin to let out
            if (style_manager.enclosesMargin(box, edge)) {
                escape = .never;
            } else if (blankLineAt(box, edge, child, owner) == false) {
                escape = .some;
            }
        }
        style_manager.layout_memo.setMarginEscape(box, edge, escape);
        if (box == self) {
            return if (escape == .some) child else null;
        }
        const own: Collapsed = .of(blockMargins(box, owner)[side]);
        outer = if (escape == .some and (edge == .top or endsAtContent(box, owner))) own.with(outer) else own;
        child = box;
    }
    return null;
}

// Whether a preserved newline makes a line between `child` and self's edge,
// in text that edgeChild skipped as white space
fn blankLineAt(self: *Element, comptime edge: LayoutMemo.Edge, child: *Element, owner: *Frame) bool {
    // white-space last: with no rule declaring it, it's found up the
    // ancestors, every one of them in a chain of boxes
    if (newlineAt(self, edge, child, owner) == false) {
        return false;
    }
    return owner._style_manager.whiteSpace(self).newlines;
}

fn newlineAt(self: *Element, comptime edge: LayoutMemo.Edge, child: *Element, owner: *Frame) bool {
    var through = false;
    var next = if (edge == .top) self.asNode().flatFirstChild(owner) else flowNext(child.asNode(), self, false, owner);
    while (next) |node| : (next = flowNext(node, self, through, owner)) {
        through = false;
        if (node == child.asNode()) {
            return false;
        }
        if (node.is(Element)) |el| {
            through = owner._style_manager.flowsThrough(el);
        } else if (node.is(Node.CData.Text)) |text| {
            if (std.mem.findScalar(u8, text.ownData(), '\n') != null) {
                return true;
            }
        }
    }
    return false;
}

// The first or last box of self's block flow, when it's a block: not a line,
// and not one that clears a float before it, which stays below that.
fn edgeChild(self: *Element, comptime edge: LayoutMemo.Edge, owner: *Frame) ?*Element {
    const style_manager = &owner._style_manager;
    const first = self.asNode().flatFirstChild(owner);
    if (edge == .bottom) {
        // From the last, where the DOM is the flat tree and no child is
        // display: contents
        const backwards = self._flags.shadow_host == false and self.is(Element.Html.Slot) == null;
        if (backwards) {
            var node = self.asNode().lastChild();
            while (node) |n| : (node = n.previousSibling()) {
                switch (EdgeBox.of(n, style_manager)) {
                    .skipped => {},
                    // Its parent holds it (see Flow.height)
                    .line, .float => return null,
                    .block => |el| return el,
                    .through => break,
                }
            } else return null;
        }
    }
    var last: ?*Element = null;
    var floats = false;
    var through = false;
    var next = first;
    while (next) |node| : (next = flowNext(node, self, through, owner)) {
        through = false;
        switch (EdgeBox.of(node, style_manager)) {
            .skipped => {},
            .float => {
                floats = true;
                last = null;
            },
            .through => through = true,
            .line => {
                if (edge == .top) return null;
                last = null;
            },
            .block => |el| {
                if (edge == .top) {
                    return if (floats and style_manager.floatPlacement(el).clear != .none) null else el;
                }
                last = el;
            },
        }
    }
    return last;
}

// What a node is to the edge of its parent's flow
const EdgeBox = union(enum) {
    skipped, // not in the flow
    float,
    line,
    through, // display: contents
    block: *Element,

    fn of(node: *Node, style_manager: *StyleManager) EdgeBox {
        const el = node.is(Element) orelse {
            const text = node.is(Node.CData.Text) orelse return .skipped;
            return if (isAllWhitespace(text.ownData())) .skipped else .line;
        };
        return switch (style_manager.flowRole(el)) {
            .none, .out_of_flow => .skipped,
            .float => .float,
            .line => if (style_manager.flowsThrough(el)) .through else .line,
            .line_break => .line,
            .block => .{ .block = el },
        };
    }
};

// Whether a block ends where its content does: its last margin is inside it
// otherwise, when its height comes from elsewhere, or min-height or
// max-height changes it
fn endsAtContent(self: *Element, owner: *Frame) bool {
    const style_manager = &owner._style_manager;
    // Finds where it comes from
    const height = boxHeight(self, owner);
    if (style_manager.layout_memo.heightIsFixed(self) or style_manager.aspectRatio(self) != null) {
        return false;
    }
    const limits = heightLimits(self, owner);
    if (limits.min orelse 0 == 0 and limits.max == null) {
        return true;
    }
    return height == contentHeight(self, owner) + Edges.of(self, .height, true, owner).total;
}

// A block narrower than its containing block: an auto left margin takes the
// room left over, or half of it when the right one is auto too (centred). A
// flex row shares its free space among its items' auto margins instead (see
// rowSpace); on a line, and for a box the flow doesn't place, auto is 0. A
// grid's item is in its area.
fn autoMarginLeft(self: *Element, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    const place = style_manager.placeOf(self);
    const containing = switch (place.alongside) {
        .block => containingBlockWidth(self, owner),
        .grid => GridArea.of(self, place.parent.?, owner).width,
        .line, .row, .float => return 0,
    };
    return autoMarginShare(self, containing - boxWidth(self, owner), containing, owner);
}

// What an auto left margin takes of `free`, the room its box leaves before
// its right margin.
fn autoMarginShare(self: *Element, free: f64, containing: f64, owner: *Frame) f64 {
    return switch (owner._style_manager.margin(self, .right)) {
        .auto => @max(0, free) / 2,
        .length => |right| @max(0, free - right.of(containing)),
    };
}

/// The box's size as getComputedStyle resolves it: the box `box-sizing` names.
pub fn declaredBoxSize(self: *Element, comptime axis: Element.Axis, owner: *Frame) f64 {
    const size = switch (axis) {
        .width => boxWidth(self, owner),
        .height => boxHeight(self, owner),
    };
    if (self.isRootContainer()) {
        return size;
    }
    const edges: Edges = .of(self, axis, true, owner);
    return if (edges.border_box) size else edges.inner(size);
}

// How a box that clips its overflow counts toward its ancestors' content.
// Out-of-flow boxes take no room in their parent's flow, so they don't size
// it, but they still extend a scroller's scrollable area.
// Text that wraps is as wide as the line it wraps at (see textLineWidth).
pub const ContentMode = enum {
    full,
    clipped,
    // clipped, with wrapping text at its longest word: the least it takes
    min,
    // clipped, with out-of-flow boxes counted
    scrollable,
};

// What the box, with its margins, adds to its parent's content width.
fn widthContribution(self: *Element, comptime mode: ContentMode, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    const own = self.getElementAxis(owner, .width);
    const sizing = style_manager.widthSizing(self);
    if (own.explicit == false and sizing == .contents) {
        return contentWidth(self, mode, owner);
    }
    const edges: Edges = .of(self, .width, false, owner);
    const width = if (own.explicit) tableFloor(self, edges.outer(own.value), edges, owner) else switch (sizing) {
        .fixed => |width| tableFloor(self, edges.outer(width), edges, owner),
        .shrink, .grow, .intrinsic => @max(own.value, contentWidth(self, mode, owner) + edges.total),
        // A control's own size counts, not its children's, except for
        // min-content, where a percentage lets it compress to nothing (CSS
        // Sizing §5.2.2)
        .percent => if (mode != .min and self.getTag().isReplacedOrControl())
            @max(own.value, contentWidth(self, mode, owner) + edges.total)
        else
            edges.total + if (mode != .full and mode != .clipped and style_manager.clipsOverflowX(self)) 0 else contentWidth(self, mode, owner),
        // A box that clips its overflow keeps it out of what overflows, and
        // lets a flex item shrink past it (no min-content model for its
        // lines here), but a box sized by its content counts it (CSS Sizing
        // 3 §5.1)
        .fill => edges.total + if (mode != .full and mode != .clipped and style_manager.clipsOverflowX(self)) 0 else contentWidth(self, mode, owner),
        .contents => unreachable,
    };
    const clamped = clampWidth(self, width, .contribution, edges, owner);
    // A table's cells and rows take no margins
    return if (style_manager.takesMargins(self)) clamped + style_manager.inlineMargins(self, null) else clamped;
}

// A table is never narrower than its content's least width, whatever width
// it declares (CSS 2 §17.5.2.2): its cells don't overflow it
fn tableFloor(self: *Element, width: f64, edges: Edges, owner: *Frame) f64 {
    if (self.getTag() != .table) {
        return width;
    }
    return @max(width, contentWidth(self, .min, owner) + edges.total);
}

// The width of a table's cell: that of the columns it spans. All of the
// table's cells are cached at once, so each is measured once. Null for a cell
// outside a table, or a table TableColumns can't measure.
fn tableCellWidth(cell: *Element, owner: *Frame) ?f64 {
    const style_manager = &owner._style_manager;
    const row = style_manager.boxParent(cell) orelse return null;
    // A cell straight in a table is in a row of its own (CSS 2 §17.2.1)
    var table = switch (style_manager.tablePart(row)) {
        .row => style_manager.boxParent(row) orelse return null,
        .table => row,
        else => return null,
    };
    if (style_manager.tablePart(table) == .group) {
        table = style_manager.boxParent(table) orelse return null;
    }
    if (style_manager.tablePart(table) != .table) {
        return null;
    }
    if (hasFixedColumns(table, owner)) {
        return fixedColumns(cell, table, owner);
    }
    const columns = TableColumns.measure(table, .full, owner) orelse return null;
    // One cell's content sizes the cells of every row
    style_manager.layout_memo.setSizesOthers(table);
    const widths = columns.widths(innerWidth(table, owner));

    var own: ?f64 = null;
    var cells: TableCells = .init(table, owner);
    while (cells.next()) |c| {
        var width: f64 = 0;
        for (widths[c.column .. c.column + c.span]) |w| {
            width += w;
        }
        width = snapWidth(width);
        if (c.el == cell) {
            own = width;
        } else {
            style_manager.layout_memo.setCacheLayout(c.el, .box_width, width);
        }
    }
    return own;
}

// A table's columns, for its automatic layout (CSS 2 §17.5.2.2, CSS Tables 3
// §3.9; no spacing, collapsed borders or row spans)
const TableColumns = struct {
    count: usize = 0,
    // The least and largest widths of each column's cells. A declared width is
    // the largest.
    least: [TableCells.columns]f64 = @splat(0),
    largest: [TableCells.columns]f64 = @splat(0),
    // Of the table's width, 0 for none
    percent: [TableCells.columns]f64 = @splat(0),
    // Whether a cell declares a width that isn't a percentage
    sized: [TableCells.columns]bool = @splat(false),

    // Null without cells, or with too many columns
    fn measure(table: *Element, comptime mode: ContentMode, owner: *Frame) ?TableColumns {
        const style_manager = &owner._style_manager;
        var self: TableColumns = .{};
        // One column's cells first, then what those spanning more need past them
        for ([_]bool{ false, true }) |spanning| {
            var cells: TableCells = .init(table, owner);
            while (cells.next()) |c| {
                if ((c.span > 1) != spanning) {
                    continue;
                }
                const end = c.column + c.span;
                if (end > TableCells.columns) {
                    return null;
                }
                self.count = @max(self.count, end);

                const edges: Edges = .of(c.el, .width, false, owner);
                const min = clampWidth(c.el, contentWidth(c.el, .min, owner) + edges.total, .contribution, edges, owner);
                const own = c.el.getElementAxis(owner, .width);
                var percent: f64 = 0;
                const declared: ?f64 = if (own.explicit) own.value else switch (style_manager.widthSizing(c.el)) {
                    .fixed => |width| width,
                    .percent => |value| blk: {
                        percent = value.fraction;
                        break :blk null;
                    },
                    else => null,
                };
                const max = @max(min, clampWidth(c.el, if (declared) |width| edges.outer(width) else contentWidth(c.el, mode, owner) + edges.total, .contribution, edges, owner));

                const least = self.least[c.column..end];
                const largest = self.largest[c.column..end];
                if (spanning == false) {
                    least[0] = @max(least[0], min);
                    largest[0] = @max(largest[0], max);
                    self.percent[c.column] = @max(self.percent[c.column], percent);
                    self.sized[c.column] = self.sized[c.column] or declared != null;
                    continue;
                }
                const span: f64 = @floatFromInt(c.span);
                const more_min = @max(0, min - sum(least)) / span;
                const more_max = @max(0, max - sum(largest)) / span;
                for (least, largest) |*l, *m| {
                    l.* += more_min;
                    m.* = @max(m.* + more_max, l.*);
                }
            }
        }
        if (self.count == 0) {
            return null;
        }
        // Past 100%, the later columns' percentages don't count
        var left: f64 = 1;
        for (self.percent[0..self.count]) |*percent| {
            percent.* = std.math.clamp(percent.*, 0, left);
            left -= percent.*;
        }
        return self;
    }

    // The least the table can be
    fn minWidth(self: *const TableColumns) f64 {
        return sum(self.least[0..self.count]);
    }

    // The width at which every column has its largest, and its percentage
    fn maxWidth(self: *const TableColumns) f64 {
        var width = sum(self.largest[0..self.count]);
        var others: f64 = 0;
        var left: f64 = 1;
        for (self.largest[0..self.count], self.percent[0..self.count]) |largest, percent| {
            if (percent > 0) {
                width = @max(width, largest / percent);
                left -= percent;
            } else {
                others += largest;
            }
        }
        return if (left > 1e-6) @max(width, others / left) else width;
    }

    // Shares `room` between the columns. Each kind goes from its least width to
    // its largest before the next starts: percentages, declared widths, the
    // rest. What's left goes to the last kind there is.
    fn widths(self: *const TableColumns, room: f64) [TableCells.columns]f64 {
        const Kind = enum { percent, sized, auto };
        var result = self.least;
        var kinds: [TableCells.columns]Kind = undefined;
        var wanted: [TableCells.columns]f64 = undefined;
        for (0..self.count) |i| {
            kinds[i] = if (self.percent[i] > 0) .percent else if (self.sized[i]) .sized else .auto;
            wanted[i] = if (kinds[i] == .percent) @max(self.least[i], room * self.percent[i]) else self.largest[i];
        }
        var free = room - self.minWidth();
        if (free <= 0) {
            return result;
        }

        for ([_]Kind{ .percent, .sized, .auto }) |kind| {
            var more: f64 = 0;
            for (0..self.count) |i| {
                if (kinds[i] == kind) more += wanted[i] - self.least[i];
            }
            if (more == 0) {
                continue;
            }
            const share = @min(1, free / more);
            for (0..self.count) |i| {
                if (kinds[i] == kind) result[i] += (wanted[i] - self.least[i]) * share;
            }
            free -= more * share;
            if (share < 1) {
                return result;
            }
        }

        for ([_]Kind{ .auto, .sized, .percent }) |kind| {
            var weight: f64 = 0;
            var count: f64 = 0;
            for (0..self.count) |i| {
                if (kinds[i] == kind) {
                    weight += wanted[i];
                    count += 1;
                }
            }
            if (count == 0) {
                continue;
            }
            for (0..self.count) |i| {
                if (kinds[i] == kind) result[i] += if (weight > 0) free * wanted[i] / weight else free / count;
            }
            break;
        }
        return result;
    }
};

// Whether table-layout: fixed applies: only to a table with a width, in
// pixels or a percentage (CSS 2 §17.5.2)
fn hasFixedColumns(table: *Element, owner: *Frame) bool {
    const style_manager = &owner._style_manager;
    if (style_manager.tableFixed(table) == false) {
        return false;
    }
    if (table.getElementAxis(owner, .width).explicit) {
        return true;
    }
    return switch (style_manager.widthSizing(table)) {
        .fixed, .percent => true,
        else => false,
    };
}

// What the first row's cells declare for the columns of a table-layout: fixed
// table (CSS 2 §17.5.2.1), a spanning cell's width spread evenly
const FirstRow = struct {
    count: usize = 0,
    // 0 for a column without a width
    widths: [TableCells.columns]f64 = @splat(0),
    sized: [TableCells.columns]bool = @splat(false),

    // room is the table's inner width, null when that's what is being
    // measured: a percentage is then no width
    fn measure(table: *Element, room: ?f64, owner: *Frame) ?FirstRow {
        const style_manager = &owner._style_manager;
        var self: FirstRow = .{};
        var cells: TableCells = .init(table, owner);
        while (cells.next()) |c| {
            // A later row starts again at column 0
            if (self.count > 0 and c.column == 0) break;
            const end = c.column + c.span;
            if (end > TableCells.columns) {
                return null;
            }
            self.count = end;
            const edges: Edges = .of(c.el, .width, room != null, owner);
            const own = c.el.getElementAxis(owner, .width);
            const width = if (own.explicit) edges.outer(own.value) else switch (style_manager.widthSizing(c.el)) {
                .fixed => |w| edges.outer(w),
                .percent => |percent| edges.outer(@max(0, percent.of(room orelse continue))),
                else => continue,
            };
            const span: f64 = @floatFromInt(c.span);
            @memset(self.widths[c.column..end], width / span);
            @memset(self.sized[c.column..end], true);
        }
        return if (self.count == 0) null else self;
    }
};

// tableCellWidth for a table-layout: fixed table: the columns its first row
// doesn't size share what remains of the table's width; with none of those,
// the extra goes to all in proportion.
fn fixedColumns(cell: *Element, table: *Element, owner: *Frame) ?f64 {
    const style_manager = &owner._style_manager;
    // One cell's width sizes the cells of every row
    style_manager.layout_memo.setSizesOthers(table);
    const room = innerWidth(table, owner);
    const row = FirstRow.measure(table, room, owner) orelse return null;
    const count = row.count;
    const sized = row.sized;
    var widths = row.widths;
    const used = sum(widths[0..count]);
    const auto = std.mem.countScalar(bool, sized[0..count], false);
    const left = @max(0, room - used);
    if (auto > 0) {
        const share = left / @as(f64, @floatFromInt(auto));
        for (widths[0..count], sized[0..count]) |*w, s| {
            if (s == false) w.* = share;
        }
    } else if (used > 0) {
        for (widths[0..count]) |*w| {
            w.* += left * w.* / used;
        }
    }
    var own: ?f64 = null;
    var cells: TableCells = .init(table, owner);
    while (cells.next()) |c| {
        var width: f64 = 0;
        for (widths[@min(c.column, count)..@min(c.column + c.span, count)]) |w| {
            width += w;
        }
        width = snapWidth(width);
        if (c.el == cell) {
            own = width;
        } else {
            style_manager.layout_memo.setCacheLayout(c.el, .box_width, width);
        }
    }
    return own;
}

fn sum(values: []const f64) f64 {
    var total: f64 = 0;
    for (values) |value| {
        total += value;
    }
    return total;
}

// A table's cells, row by row, with the column each starts at
const TableCells = struct {
    const columns = 64;

    owner: *Frame,
    rows: TreeWalker.FlatChildren,
    group: ?TreeWalker.FlatChildren = null,
    cells: ?TreeWalker.FlatChildren = null,
    column: usize = 0,
    // In a run of cells straight in the table
    in_run: bool = false,

    fn init(table: *Element, owner: *Frame) TableCells {
        return .{ .owner = owner, .rows = .init(table.asNode(), .{ .frame = owner }) };
    }

    const Cell = struct { el: *Element, column: usize, span: usize };

    fn next(self: *TableCells) ?Cell {
        const style_manager = &self.owner._style_manager;
        while (true) {
            if (self.cells) |*cells| {
                while (cells.next()) |node| {
                    const el = node.is(Element) orelse continue;
                    if (style_manager.tablePart(el) != .cell) continue;
                    return self.place(el);
                }
                self.cells = null;
            }
            switch (self.nextPart() orelse return null) {
                .row => |row| {
                    self.cells = .init(row.asNode(), .{ .frame = self.owner });
                    self.column = 0;
                    self.in_run = false;
                },
                // Cells straight in the table: a row of their own, up to
                // the next row
                .cell => |el| {
                    if (self.in_run == false) {
                        self.column = 0;
                        self.in_run = true;
                    }
                    return self.place(el);
                },
            }
        }
    }

    fn place(self: *TableCells, el: *Element) Cell {
        const span = colSpan(el);
        const column = self.column;
        self.column += span;
        return .{ .el = el, .column = column, .span = span };
    }

    const Part = union(enum) { row: *Element, cell: *Element };

    fn nextPart(self: *TableCells) ?Part {
        const style_manager = &self.owner._style_manager;
        while (true) {
            if (self.group) |*group| {
                while (group.next()) |node| {
                    const el = node.is(Element) orelse continue;
                    if (style_manager.tablePart(el) == .row) return .{ .row = el };
                }
                self.group = null;
            }
            const node = self.rows.next() orelse return null;
            const el = node.is(Element) orelse continue;
            switch (style_manager.tablePart(el)) {
                .row => return .{ .row = el },
                .cell => return .{ .cell = el },
                .group => self.group = .init(el.asNode(), .{ .frame = self.owner }),
                else => {},
            }
        }
    }

    fn colSpan(el: *Element) usize {
        const attr = el.getAttributeSafe(comptime .wrap("colspan")) orelse return 1;
        const span = std.fmt.parseInt(usize, std.mem.trim(u8, attr, &std.ascii.whitespace), 10) catch return 1;
        return std.math.clamp(span, 1, columns);
    }
};

// widthContribution for a child of a row. A flex item's px basis limits it on
// the side it can't flex to (CSS Flexbox §9.9.1); a percentage one is of the
// row this sizes, so it doesn't count.
fn rowContribution(self: *Element, comptime mode: ContentMode, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    const basis = style_manager.flexBasis(self);
    const counts = switch (basis) {
        .auto => false,
        .px => |px| px > 0,
        .content, .percent => mode == .scrollable,
    };
    if (counts == false or style_manager.isFlexRowItem(self) == false) {
        return widthContribution(self, mode, owner);
    }
    if (comptime mode == .scrollable) {
        // What overflows is the boxes as the row sized them
        return boxWidth(self, owner) + style_manager.inlineMargins(self, null);
    }
    const margins = style_manager.inlineMargins(self, null);
    const edges: Edges = .of(self, .width, false, owner);
    var width = widthContribution(self, mode, owner) - margins;
    // No less than its automatic minimum
    const start = @max(edges.outer(basis.px), flexMinWidth(self, width, edges.total, owner));
    if (style_manager.itemGrows(self) == false) {
        width = @min(width, start);
    }
    if (style_manager.flexShrinks(self) == false) {
        width = @max(width, start);
    }
    return clampWidth(self, width, .contribution, edges, owner) + margins;
}

const FlexBase = struct {
    base: f64, // The width before the row shrinks it
    floor: f64, // The least it shrinks to; base when it doesn't shrink
    grow_base: f64, // What a growing item's share of the free space goes on top of
};

// Get a flex row's item hypothetical width and how far it can shrink.
fn flexBase(self: *Element, row_width: f64, owner: *Frame) FlexBase {
    const style_manager = &owner._style_manager;
    // Its content decides how the row's other items shrink and grow
    style_manager.layout_memo.setSizesOthers(self);
    const own = self.getElementAxis(owner, .width);
    const sizing = style_manager.widthSizing(self);
    const edges: Edges = .of(self, .width, true, owner);
    const basis = style_manager.flexBasis(self);
    if (basis != .auto) {
        // It replaces the width, which only caps the automatic minimum
        // (CSS Flexbox §4.5, §9.2)
        const start = switch (basis) {
            .auto => unreachable,
            .content => contentWidth(self, .full, owner) + edges.total,
            .px => |px| edges.outer(px),
            .percent => |percent| edges.outer(percentWidth(percent, row_width)),
        };
        const limit = if (own.explicit) edges.outer(own.value) else switch (sizing) {
            .percent => |percent| edges.outer(percentWidth(percent, row_width)),
            .fixed => |width| edges.outer(width),
            else => if (self.getTag().isReplacedOrControl()) @max(own.value, edges.total) else std.math.inf(f64),
        };
        const min = flexMinWidth(self, limit, edges.total, owner);
        const base = clampWidth(self, @max(start, min), .box, edges, owner);
        return .{
            .base = base,
            .floor = if (style_manager.flexShrinks(self)) @min(base, clampWidth(self, min, .box, edges, owner)) else base,
            .grow_base = @min(start, base),
        };
    }
    const width = if (own.explicit) edges.outer(own.value) else switch (sizing) {
        .fixed => |width| edges.outer(width),
        .percent => |percent| edges.outer(percentWidth(percent, row_width)),
        .shrink, .grow, .intrinsic, .fill => @max(own.value, contentWidth(self, .full, owner) + edges.total),
        .contents => unreachable,
    };
    const base = clampWidth(self, width, .box, edges, owner);
    const grow_base = if (own.explicit == false and sizing == .grow) clampWidth(self, contentWidth(self, .full, owner) + edges.total, .box, edges, owner) else base;
    if (style_manager.flexShrinks(self) == false) {
        return .{ .base = base, .floor = base, .grow_base = grow_base };
    }
    return .{ .base = base, .floor = flexMinWidth(self, base, edges.total, owner), .grow_base = grow_base };
}

// A flex item's percentage of its row, snapped to Chrome's 1/64px layout unit.
// Down, unlike snapWidth: three of 33.3333% fit on a line.
fn percentWidth(percent: StyleManager.Percent, row_width: f64) f64 {
    return @floor(@max(0, percent.of(row_width)) * 64 + 1e-6) / 64;
}

// min-width: auto on a flex item: no narrower than its content, or than its
// width if that's narrower; 0 if it clips its overflow (CSS Flexbox §4.5).
// Content its descendants clip doesn't count. A declared min-width replaces
// it, and clampWidth applies that one. Its padding never shrinks.
fn flexMinWidth(self: *Element, base: f64, padding: f64, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    if (style_manager.widthLimits(self).min != null or style_manager.clipsOverflowX(self)) {
        return @min(base, padding);
    }
    if (self.getTag().isReplacedOrControl()) {
        // Its intrinsic width is unknown
        return base;
    }
    const own = self.getElementAxis(owner, .width);
    const content = contentWidth(self, .min, owner) + padding;
    // An auto width's fallback stands in for an empty box
    return @min(base, if (own.explicit) content else @max(own.value, content));
}

// The fraction of its base each shrinking item of an overflowing flex row
// gives up: the overflow, gaps included, split in proportion to the bases
// (a flex-shrink is 0 or 1 here). Items that would drop below their floor
// freeze there and the rest share what they couldn't give (CSS Flexbox §9.7).
// 0 for a wrapping row, whose items shrink on their line (see lineShrunk).
fn rowShrinkRatio(self: *Element, owner: *Frame) f64 {
    const fit = rowFit(self, owner);
    if (fit < 0 or fit > 1) {
        return 0;
    }
    // Stored as ratio / (1 + ratio): see shrinkRatio
    return if (fit == 1) std.math.inf(f64) else fit / (1 - fit);
}

// An item's base less its share of its row's overflow: its flex-shrink
// times its base, times the row's ratio (CSS Flexbox §9.7)
fn shrunkBase(self: *Element, item: FlexBase, ratio: f64, style_manager: *StyleManager) f64 {
    if (item.base <= item.floor) {
        return item.base;
    }
    const factor = style_manager.flexShrinkFactor(self);
    return if (factor == 0) item.base else @max(0, item.base * (1 - ratio * factor));
}

// An item's width before its row grows it, when no ratio shrinks the row. A
// wrapping row moves what doesn't fit to a new line, so only an item alone on
// its line can overflow it: that one gives up all of the overflow, whatever
// the others' widths.
fn lineShrunk(self: *Element, item: FlexBase, row: *Element, row_width: f64, owner: *Frame) f64 {
    if (item.base <= item.floor) {
        return item.base;
    }
    const style_manager = &owner._style_manager;
    const available = row_width - style_manager.inlineMargins(self, row_width);
    if (item.base <= available) {
        return item.base;
    }
    const flex = style_manager.flexRow(row) orelse return item.base;
    return if (flex.wraps) available else item.base;
}

// Whether a line's items don't fit it: by more than a float error, as those
// that grow add up to all of it
fn pastLine(width: f64, available: f64) bool {
    return width > available + 1e-6;
}

// An item's width when no ratio shrinks its row and it doesn't grow.
fn lineWidth(self: *Element, item: FlexBase, edges: Edges, row: *Element, row_width: f64, owner: *Frame) f64 {
    const width = @max(item.floor, snapWidth(lineShrunk(self, item, row, row_width, owner)));
    return clampWidth(self, width, .box, edges, owner);
}

/// Where a flex row's free space goes: before its first item, between each
/// two, and into each auto margin.
pub const RowSpace = struct {
    lead: f64 = 0,
    between: f64 = 0,
    auto: f64 = 0,
};

/// A row with room left over gives it to its items' auto margins, in equal
/// shares; without any, justify-content places it (CSS Flexbox §9.5). Null
/// when there's none to place, and for a parent that isn't a flex row. A
/// wrapping row places its free space per line (see wrappedLeft).
pub fn rowSpace(self: *Element, owner: *Frame) ?RowSpace {
    const style_manager = &owner._style_manager;
    const row = style_manager.flexRow(self) orelse return null;
    if (row.wraps and row.justify == .flex_start) {
        return null;
    }
    const fit = rowFit(self, owner);
    if (fit >= 0 and fit <= 1) {
        return null;
    }
    if (fit < 0) {
        return .{ .auto = -fit };
    }
    const space = fit - 1;
    return switch (row.justify) {
        .flex_start => null,
        .center, .flex_end => .{ .lead = space },
        .space_between => .{ .between = space },
        .space_around => .{ .lead = space / 2, .between = space },
        .space_evenly => .{ .lead = space, .between = space },
        .start, .end, .left, .right => unreachable, // see flexRow
    };
}

// How a flex row's items fit its width, as the one number its cache slot
// holds. They overflow: rowShrinkRatio's fraction, 0 to 1. They leave room
// (and none grows into it): below 0, the share of each auto margin, negated;
// above 1, 1 more than what justify-content puts before the first item
// (center, end) or between two (space-*). 0 when there's nothing to do.
fn rowFit(self: *Element, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    // Cached with the mark below, which goes with it (see dropWidths)
    if (style_manager.layout_memo.getCachedLayout(self, .row_fit)) |fit| {
        return fit;
    }
    const row = style_manager.flexRow(self) orelse return 0;
    const wraps = row.wraps;
    if (wraps and row.justify == .flex_start) {
        // Nothing to shrink, and measuring its items (often many) would
        // only find their auto margins: they don't size each other
        style_manager.layout_memo.setCacheLayout(self, .row_fit, 0);
        return 0;
    }
    // The row's items size each other
    style_manager.layout_memo.setSizesOthers(self);
    const fill = StyleManager.fill_check.enter(style_manager);
    defer StyleManager.fill_check.exit(fill);

    const row_width = innerWidth(self, owner);
    var total: f64 = 0;
    var count: f64 = 0;
    var autos: f64 = 0;
    var grows = false;
    var items: Items(.{ .through = true, .text = .width }) = .init(self, owner);
    while (items.next(owner)) |item| {
        switch (item) {
            .wrapper => continue,
            .text => |text| total += text.size,
            .el => |el| {
                total += flexBase(el, row_width, owner).base + style_manager.inlineMargins(el, row_width);
                if (style_manager.itemGrows(el)) {
                    grows = true;
                }
                autos += @floatFromInt(style_manager.autoMargins(el));
            },
            .generated, .other => comptime unreachable,
        }
        count += 1;
    }
    // The gaps between the items never shrink
    if (count > 1) {
        total += style_manager.gap(self, .width) * (count - 1);
    }

    const fit = blk: {
        const overflow = total - row_width;
        if (overflow > 0) {
            if (wraps) break :blk 0;
            // Into 0 to 1, where rowFit's shrink ratios go: a factor below 1
            // can take it past 1
            const ratio = shrinkRatio(self, overflow, row_width, owner);
            break :blk if (std.math.isInf(ratio)) 1 else ratio / (1 + ratio);
        }
        if (overflow == 0 or grows) {
            break :blk 0;
        }
        const free = -overflow;
        if (autos > 0) {
            break :blk -(free / autos);
        }
        const space = switch (row.justify) {
            .flex_start => break :blk 0,
            .center => free / 2,
            .flex_end => free,
            .space_between => if (count > 1) free / (count - 1) else break :blk 0,
            .space_around => free / count,
            .space_evenly => free / (count + 1),
            .start, .end, .left, .right => unreachable, // see flexRow
        };
        break :blk 1 + space;
    };
    style_manager.layout_memo.setCacheLayout(self, .row_fit, fit);
    return fit;
}

// What times an item's flex-shrink and base it gives up: the overflow over
// the unfrozen items' scaled factors, past what the frozen ones give. 0 and up,
// infinite when none is left to give.
fn shrinkRatio(self: *Element, overflow: f64, row_width: f64, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    var ratio: f64 = 0;
    // Freezing an item leaves more for the others to give, so the ratio
    // only grows between passes and a frozen item stays frozen: each pass
    // freezes at least one more item, or the count holds and it's settled.
    var frozen_before: ?usize = null;
    while (true) {
        var frozen: usize = 0;
        var given: f64 = 0;
        var shrinkable: f64 = 0;
        var factors: f64 = 0;
        var items: Items(.{ .through = true }) = .init(self, owner);
        while (items.next(owner)) |found| {
            const el = switch (found) {
                .el => |el| el,
                .wrapper => continue,
                .text, .generated, .other => comptime unreachable,
            };
            const item = flexBase(el, row_width, owner);
            if (item.base <= item.floor) {
                continue;
            }
            const factor = style_manager.flexShrinkFactor(el);
            if (factor == 0) {
                continue;
            }
            if (item.base * (1 - ratio * factor) < item.floor) {
                frozen += 1;
                given += item.base - item.floor;
            } else {
                shrinkable += item.base * factor;
                factors += factor;
            }
        }
        // Factors that add up to less than 1 take that much of the overflow
        const taken = (overflow - given) * @min(1, factors);
        ratio = if (shrinkable == 0) std.math.inf(f64) else @max(0, taken / shrinkable);
        if (frozen_before) |previous| {
            if (frozen <= previous) break;
        }
        frozen_before = frozen;
    }
    return ratio;
}

// Which of a container's items a walk sees. Each `false` is a gap: layout
// would size and place the same items everywhere.
const ItemsOptions = struct {
    // Goes into the display: contents children, whose children are items
    through: bool = false,
    // Each run of text is an anonymous item: its width in a row, its height
    // where items stack or in a grid, and what it asks of a grid's column
    text: enum { none, width, height, column } = .none,
    // The ::before and ::after of a flex column or a grid are its first and
    // last items
    generated: bool = false,
    // Also returns the children that aren't items
    others: bool = false,
    // In the order `order` gives them, not their source's
    order: bool = false,
};

// The items of a flex or grid container, in order: its rendered, in-flow
// children.
fn Items(comptime options: ItemsOptions) type {
    return struct {
        container: *Element,
        next_node: ?*Node,
        text: switch (options.text) {
            .none => void,
            .width => RowText,
            .height => StackedText,
            .column => ColumnText,
        },
        // The child after the run of text next() last returned
        held: if (options.text != .none) ?Item else void = if (options.text != .none) null else {},
        // Whether the walk can be in a display: contents child
        inside: if (options.through) bool else void = if (options.through) false else {},
        // Whether they have an `order`, and then the items left in that order,
        // null until next() sorts them
        ordered: if (options.order) bool else void,
        sorted: if (options.order) ?[]const Sorted else void = if (options.order) null else {},
        side: if (options.generated) enum { before, children, done } else void = if (options.generated) .before else {},

        const Self = @This();

        const Item = union(enum) {
            el: *Element,
            // A display: contents child: no box. Going through, its children
            // come next.
            wrapper: *Element,
            text: Text,
            generated: if (options.generated) StyleManager.GeneratedBox else noreturn,
            // Hidden, or out of the flow
            other: if (options.others) *Element else noreturn,
        };

        const Text = switch (options.text) {
            .none => noreturn,
            .width => struct {
                parent: *Element, // whose style it has
                size: f64, // never 0
            },
            .height => struct {
                size: f64, // never 0
            },
            .column => struct {
                min: f64,
                full: f64, // never 0
            },
        };

        fn init(container: *Element, owner: *Frame) Self {
            return .{
                .container = container,
                .next_node = container.asNode().flatFirstChild(owner),
                .ordered = if (options.order) hasOrder(container, owner) else {},
                .text = switch (options.text) {
                    .none => {},
                    .height => .{ .container = container },
                    .width, .column => .{},
                },
            };
        }

        fn next(self: *Self, owner: *Frame) ?Item {
            if (comptime options.order) {
                if (self.ordered) {
                    return self.nextInOrder(owner);
                }
            }
            return self.nextInSource(owner);
        }

        const Sorted = struct {
            item: Item,
            order: i32,

            fn before(_: void, a: Sorted, b: Sorted) bool {
                return a.order < b.order;
            }
        };

        // Order-modified document order (CSS Flexbox 1 §5.4): by order, then
        // the source's. Text, ::before and ::after have order 0.
        noinline fn nextInOrder(self: *Self, owner: *Frame) ?Item {
            const sorted = self.sorted orelse blk: {
                const style_manager = &owner._style_manager;
                var list: std.ArrayList(Sorted) = .empty;
                var source = self.*;
                while (source.nextInSource(owner)) |item| {
                    list.append(owner.local_arena, .{ .item = item, .order = if (item == .el) style_manager.itemOrder(item.el) else 0 }) catch {
                        // Without memory, they stay in their source's
                        self.ordered = false;
                        return self.nextInSource(owner);
                    };
                }
                std.mem.sort(Sorted, list.items, {}, Sorted.before);
                break :blk list.items;
            };
            if (sorted.len == 0) {
                self.sorted = sorted;
                return null;
            }
            self.sorted = sorted[1..];
            return sorted[0].item;
        }

        fn nextInSource(self: *Self, owner: *Frame) ?Item {
            const style_manager = &owner._style_manager;
            if (comptime options.generated) {
                if (self.side == .before) {
                    self.side = .children;
                    if (style_manager.generatedItem(self.container, .before)) |box| {
                        return .{ .generated = box };
                    }
                }
            }
            if (comptime options.text != .none) {
                if (self.held) |item| {
                    self.held = null;
                    return item;
                }
            }
            while (self.next_node) |node| {
                const el = node.is(Element) orelse {
                    if (comptime options.text != .none) {
                        if (node.is(Node.CData.Text)) |data| {
                            self.text.add(node, data.ownData(), owner);
                        }
                    }
                    self.next_node = self.after(node, false, owner);
                    continue;
                };
                const role = style_manager.flowRole(el);
                if (role == .none or role == .out_of_flow) {
                    self.next_node = self.after(node, false, owner);
                    if (comptime options.others) {
                        return .{ .other = el };
                    }
                    continue;
                }
                // An item is blockified, so few are asked
                const is_wrapper = role == .line and style_manager.flowsThrough(el);
                self.next_node = self.after(node, is_wrapper, owner);
                const item: Item = if (is_wrapper) .{ .wrapper = el } else .{ .el = el };
                // Text goes on into a display: contents child: only an item
                // ends it
                if (comptime options.text != .none) {
                    if (is_wrapper == false) {
                        if (self.textRun()) |run| {
                            self.held = item;
                            return run;
                        }
                    }
                }
                return item;
            }
            if (comptime options.text != .none) {
                if (self.textRun()) |run| {
                    return run;
                }
            }
            if (comptime options.generated) {
                if (self.side == .children) {
                    self.side = .done;
                    if (style_manager.generatedItem(self.container, .after)) |box| {
                        return .{ .generated = box };
                    }
                }
            }
            return null;
        }

        // The node after `node`; `into`: its first child, if it has one
        fn after(self: *Self, node: *Node, into: bool, owner: *Frame) ?*Node {
            if (comptime options.through) {
                if (into) {
                    self.inside = true;
                }
                if (self.inside) {
                    return self.afterInside(node, into, owner);
                }
            }
            return node.flatNextSibling(owner);
        }

        // noinline: few containers have a display: contents child, and the walk
        // of the others pays for a bigger next()
        noinline fn afterInside(self: *const Self, node: *Node, into: bool, owner: *Frame) ?*Node {
            return flowNext(node, self.container, into, owner);
        }

        // The text since the last item, as an item. Null for none.
        fn textRun(self: *Self) ?Item {
            switch (comptime options.text) {
                .none => comptime unreachable,
                .width => {
                    const line = self.text.line orelse return null;
                    const width = self.text.end();
                    return if (width <= 0) null else .{ .text = .{ .parent = line.parent, .size = width } };
                },
                .height => {
                    const height = self.text.end();
                    return if (height <= 0) null else .{ .text = .{ .size = height } };
                },
                .column => {
                    const min, const full = self.text.end();
                    return if (full <= 0) null else .{ .text = .{ .min = min, .full = full } };
                },
            }
        }
    };
}

/// Whether a container's items can't be placed one after the other, in their
/// source's order: a flex container's that have an `order`, and a grid's that
/// have one too, a row, or a column that isn't among those it declares. The
/// grid's are then placed together (see placeItems).
pub fn hasOrder(container: *Element, owner: *Frame) bool {
    const style_manager = &owner._style_manager;
    style_manager.rebuildIfDirty() catch return false;
    return style_manager.mayOrder() and findOrder(container, owner);
}

// noinline: most pages have no order
noinline fn findOrder(container: *Element, owner: *Frame) bool {
    const style_manager = &owner._style_manager;
    if (style_manager.layout_memo.itemsOrdered(container)) |ordered| {
        return ordered;
    }
    const ordered = if (style_manager.isGrid(container)) needsPlacing(container, owner) else style_manager.mayOrderFlex() and style_manager.hasItems(container) and blk: {
        var items: Items(.{ .through = true }) = .init(container, owner);
        while (items.next(owner)) |item| {
            if (item == .el and style_manager.itemOrder(item.el) != 0) {
                break :blk true;
            }
        }
        break :blk false;
    };
    style_manager.layout_memo.setItemsOrdered(container, ordered);
    return ordered;
}

fn needsPlacing(grid: *Element, owner: *Frame) bool {
    const style_manager = &owner._style_manager;
    const auto = style_manager.gridAuto(grid);
    if (auto.rows > 1 or auto.sized_rows) {
        return true;
    }
    var items: Items(.{ .through = true, .generated = true }) = .init(grid, owner);
    while (items.next(owner)) |item| {
        const needs = switch (item) {
            .el => |el| style_manager.needsPlacing(el, grid),
            .generated => |box| style_manager.generatedNeedsPlacing(&box, grid),
            .wrapper => false,
            .text, .other => comptime unreachable,
        };
        if (needs) {
            return true;
        }
    }
    return false;
}

/// Whether the items of `grid`, which weren't placed, have to be now that
/// `changed` came, left or has other styles: null when that's not known.
pub fn startsPlacing(grid: *Element, changed: ?*Node, owner: *Frame) bool {
    const style_manager = &owner._style_manager;
    if (style_manager.isGrid(grid) == false) {
        return false;
    }
    const node = changed orelse return needsPlacing(grid, owner);
    const el = node.is(Element) orelse return false;
    if (node.flatTreeParentElement(owner) != grid) {
        // It left, or it's in a display: contents child
        return node.isConnected() and needsPlacing(grid, owner);
    }
    return switch (style_manager.flowRole(el)) {
        .none, .out_of_flow => false,
        else => if (style_manager.flowsThrough(el)) needsPlacing(grid, owner) else style_manager.needsPlacing(el, grid),
    };
}

// Whether `grid` is one, and its items are placed
fn isPlaced(grid: *Element, owner: *Frame) bool {
    const style_manager = &owner._style_manager;
    if (style_manager.mayOrder() == false) {
        return false;
    }
    // A walk of its items asks again for each
    const memo = &style_manager.layout_memo;
    if (memo.isPlain(grid)) {
        return false;
    }
    if (findOrder(grid, owner) and style_manager.isGrid(grid)) {
        return true;
    }
    memo.setPlain(grid);
    return false;
}

// The grid that places el (see isPlaced), when it's one of its items
fn placedGridOf(el: *Element, owner: *Frame) ?*Element {
    const style_manager = &owner._style_manager;
    if (style_manager.mayOrder() == false) {
        return null;
    }
    const grid = style_manager.boxParent(el) orelse return null;
    if (isPlaced(grid, owner) == false) {
        return null;
    }
    return switch (style_manager.flowRole(el)) {
        .none, .out_of_flow => null,
        else => grid,
    };
}

const PlacedItems = struct {
    placement: GridPlacement,
    items: []const LayoutMemo.GridItem,
};

// The items of a placed grid (see hasOrder), by order, with their cells
fn placedItems(grid: *Element, owner: *Frame) PlacedItems {
    const memo = &owner._style_manager.layout_memo;
    if (memo.gridPlacement(grid)) |placement| {
        // A copy: measuring the items can place the grids in them
        if (owner.local_arena.dupe(LayoutMemo.GridItem, memo.gridItems(grid).?)) |items| {
            return .{ .placement = placement, .items = items };
        } else |_| {}
    }
    return placeItems(grid, owner) catch .{
        .placement = .{ .columns = 1, .rows = 0, .columns_before = 0, .rows_before = 0 },
        .items = &.{},
    };
}

fn placeItems(grid: *Element, owner: *Frame) !PlacedItems {
    const style_manager = &owner._style_manager;
    const arena = owner.local_arena;
    const auto = style_manager.gridAuto(grid);
    const columns = declaredColumns(grid, owner);

    const Unplaced = struct {
        item: LayoutMemo.GridItem,
        order: i32,
        place: GridPlacement.Item,

        fn before(_: void, a: @This(), b: @This()) bool {
            return a.order < b.order;
        }
    };
    var list: std.ArrayList(Unplaced) = .empty;
    var sorted = true;
    var items: Items(.{ .through = true, .text = .column, .generated = true }) = .init(grid, owner);
    while (items.next(owner)) |item| {
        var entry: Unplaced = .{ .item = .{ .item = undefined, .cell = .{} }, .order = 0, .place = .{} };
        switch (item) {
            .el => |el| {
                const place = style_manager.gridItemPlace(el, grid);
                entry.item.item = .{ .el = el };
                entry.order = place.order;
                entry.place = .{ .column = trackRange(place.column, columns), .row = trackRange(place.row, auto.rows) };
            },
            .text => |text| entry.item.item = .{ .text = .{ .first = items.text.first.?, .min = text.min, .full = text.full } },
            .generated => |box| {
                entry.item.item = .{ .generated = box };
                entry.place = .{ .column = trackRange(box.column, columns), .row = trackRange(box.row, auto.rows) };
            },
            .wrapper => continue,
            .other => comptime unreachable,
        }
        sorted = sorted and entry.order == 0;
        try list.append(arena, entry);
    }
    if (sorted == false) {
        // Text, ::before and ::after have order 0
        std.mem.sort(Unplaced, list.items, {}, Unplaced.before);
    }

    const places = try arena.alloc(GridPlacement.Item, list.items.len);
    for (list.items, places) |entry, *place| {
        place.* = entry.place;
    }
    const cells = try arena.alloc(GridPlacement.Cell, list.items.len);
    var placement: GridPlacement = try .place(arena, places, cells, .{
        .columns = columns,
        .rows = auto.rows,
        .by_column = auto.by_column,
        .dense = auto.dense,
    });
    const tracks = style_manager.gridTracks(grid);
    if (tracks.fits) {
        // As fittedColumns
        var used: u32 = placement.columns_before + @max(1, tracks.tracks);
        for (cells) |cell| {
            used = @max(used, cell.column + cell.columns);
        }
        placement.columns = @min(placement.columns, used);
    }
    const placed = try arena.alloc(LayoutMemo.GridItem, list.items.len);
    for (list.items, cells, placed) |entry, cell, *item| {
        item.* = .{ .item = entry.item.item, .cell = cell };
    }
    style_manager.layout_memo.setPlacedGrid(grid, placement, placed);
    return .{ .placement = placement, .items = placed };
}

// The tracks an item's lines put it on, in a grid that declares `tracks`
// (CSS Grid 1 §8.3)
fn trackRange(lines: StyleManager.GridLines, tracks: u32) GridPlacement.Range {
    const len: i32 = @max(1, lines.span);
    const start = trackLine(lines.start, lines.start_unknown, tracks);
    const end = trackLine(lines.end, lines.end_unknown, tracks);
    if (start) |s| {
        const e = end orelse return .{ .start = s, .len = @intCast(len) };
        // The wrong way round they're swapped, and one line is only a start
        return .{ .start = @min(s, e), .len = @max(1, @abs(e - s)) };
    }
    return .{ .start = if (end) |e| e - len else null, .len = @intCast(len) };
}

fn trackLine(line: i8, unknown: bool, tracks: u32) ?i32 {
    const last: i32 = @intCast(tracks);
    if (unknown) {
        return last + 1;
    }
    if (line == 0) {
        return null;
    }
    return if (line > 0) line - 1 else last + 1 + line;
}

// How many columns a grid declares, 0 for none
fn declaredColumns(grid: *Element, owner: *Frame) u32 {
    var tracks = owner._style_manager.gridTracks(grid);
    if (tracks.tracks == 0 and tracks.fills == false) {
        return 0;
    }
    tracks.flow_column = false;
    return trackCount(grid, tracks, owner);
}

fn placedCell(item: *Element, grid: *Element, owner: *Frame) GridPlacement.Cell {
    const memo = &owner._style_manager.layout_memo;
    if (memo.gridPlacement(grid) != null) {
        return memo.gridCell(grid, item) orelse .{};
    }
    for (placedItems(grid, owner).items) |placed| {
        if (placed.item == .el and placed.item.el == item) {
            return placed.cell;
        }
    }
    return .{};
}

// Whether a grid's rows can be taller than its items, or not start at its top:
// it has a height of its own, or its items are placed. In the others they
// follow each other, each as tall as its items (see Flow).
fn hasRows(grid: *Element, owner: *Frame) bool {
    const memo = &owner._style_manager.layout_memo;
    if (memo.rowless(grid)) {
        return false;
    }
    if (isPlaced(grid, owner) or definiteFor(grid, grid, .item, owner) or hasMinHeight(grid, owner)) {
        return true;
    }
    memo.setRowless(grid);
    return false;
}

// The rows of a grid (see hasRows) that `cell` takes
fn rowsOf(cell: GridPlacement.Cell, grid: *Element, owner: *Frame) ?LayoutMemo.GridRow {
    const memo = &owner._style_manager.layout_memo;
    if (memo.gridRow(grid, cell)) |row| {
        return row;
    }
    _ = gridRowsHeight(grid, owner);
    return memo.gridRow(grid, cell);
}

// The content height such rows give their grid
fn gridRowsHeight(grid: *Element, owner: *Frame) f64 {
    const memo = &owner._style_manager.layout_memo;
    if (memo.gridHeight(grid)) |height| {
        return height;
    }
    if (memo.sizingItems(grid) == false) {
        if (ownInnerHeight(grid, owner)) |space| {
            if (sizeGridItems(grid, space, owner)) |height| {
                return height;
            }
        }
    }
    const placed = placedItems(grid, owner);
    return measureRows(grid, &placed, null, owner) catch 0;
}

// Measures a grid's rows in its content height, `space` (null when it follows
// them), and remembers them: that content height, or theirs.
fn measureRows(grid: *Element, placed: *const PlacedItems, space: ?f64, owner: *Frame) !f64 {
    const style_manager = &owner._style_manager;
    const arena = owner.local_arena;
    const items = try arena.alloc(GridRows.Item, placed.items.len);
    for (placed.items, items) |*from, *item| {
        item.* = .{ .row = from.cell.row, .rows = from.cell.rows, .height = undefined, .least = undefined };
        switch (from.item) {
            .el => |el| {
                const above, const below = blockMargins(el, owner);
                // Not what its area makes of it
                item.height = above + naturalBoxHeight(el, owner) + below;
                item.least = item.height;
                if (el.getElementAxis(owner, .height).explicit) {
                    item.capped = false;
                } else if (hasMinHeight(el, owner) or style_manager.overflowClipAxes(el).y) {
                    const edges: Edges = .of(el, .height, true, owner);
                    item.least = above + clampHeight(el, edges.total, edges, owner) + below;
                }
                continue;
            },
            .text => |text| item.height = textHeight(grid, text.first, GridArea.ofCell(from.cell, grid, placed.placement.columns, owner).width, owner),
            .generated => |*box| item.height = outerOf(grid, box.*, owner),
        }
        item.least = item.height;
    }

    const before = placed.placement.rows_before;
    const tracks = try arena.alloc(StyleManager.GridTrack, placed.placement.rows);
    const gap = style_manager.gap(grid, .height);
    const alignment = style_manager.gridAlign(grid);
    const stretch = alignment == .flex_start;
    style_manager.gridRows(grid, before, space, tracks);
    var rows: GridRows = try .init(arena, tracks, items, gap);
    var heights = try rows.sizes(space, stretch);
    // What they're placed in, and what they take
    var room = space orelse rows.total(heights);
    var total = rows.total(heights);
    if (space == null) {
        // Now that they give the grid its height, percentages are of it, and the
        // fr rows fill it: its min-height, and no more than its max-height
        const limits = heightLimits(grid, owner);
        const edges: Edges = .of(grid, .height, true, owner);
        if (limits.max) |max| {
            room = @min(room, edges.inner(edges.outer(max)));
        }
        if (limits.min) |min| {
            room = @max(room, edges.inner(edges.outer(min)));
        }
        const has_percent = style_manager.gridRowsPercent(grid);
        if (has_percent) {
            style_manager.gridRows(grid, before, room, tracks);
            rows = try .init(arena, tracks, items, gap);
        }
        if (has_percent or room > total or rows.hasFractions()) {
            heights = try rows.sizes(room, stretch);
            total = if (room < total) @max(room, rows.total(heights)) else room;
        }
    }

    // align-content
    const free = room - rows.total(heights);
    const count: f64 = @floatFromInt(heights.len);
    var top: f64 = 0;
    var between = gap;
    switch (alignment) {
        .flex_start, .start => {},
        .center => top = free / 2,
        .end => top = free,
        .space_between => if (free > 0 and heights.len > 1) {
            between += free / (count - 1);
        },
        .space_around => if (free > 0) {
            top = free / count / 2;
            between += free / count;
        },
        .space_evenly => if (free > 0) {
            top = free / (count + 1);
            between += top;
        },
        .flex_end, .left, .right => unreachable, // see Justify.parseRows
    }
    const result = try arena.alloc(LayoutMemo.GridRow, heights.len);
    for (result, heights) |*row, height| {
        row.* = .{ .top = top, .height = height };
        top += height + between;
    }
    if (style_manager.layout_memo.gridPlacement(grid) == null) {
        // The grids in its items pushed it out
        style_manager.layout_memo.setPlacedGrid(grid, placed.placement, placed.items);
    }
    style_manager.layout_memo.setGridRows(grid, result, total);
    return total;
}

// Sizes the items of a grid whose content height is definite, `space`: those
// that take their area's are definite too, for a percentage in one. Its rows'
// height, null when that can't be remembered. As sizeColumn.
fn sizeGridItems(grid: *Element, space: f64, owner: *Frame) ?f64 {
    const memo = &owner._style_manager.layout_memo;
    // Measured again with nothing in it changed: its items have the heights it
    // gave them, not their own
    memo.forgetItemHeights(grid);
    if (memo.beginSizingItems(grid) == false) {
        return null;
    }
    const placed = placedItems(grid, owner);
    const height = blk: {
        defer memo.endSizingItems(grid);
        break :blk measureRows(grid, &placed, space, owner) catch return null;
    };
    for (placed.items) |item| {
        if (item.item != .el) {
            continue;
        }
        const el = item.item.el;
        if (flexOf(el, memo.getCachedHeights(el), owner).inCell()) {
            const row = memo.gridRow(grid, item.cell) orelse return null;
            memo.setCacheItemHeight(el, heightInArea(el, row.height, owner), true);
            memo.setHeightFrom(el, grid);
        }
    }
    return height;
}

// The height of a grid's item that takes its area's (see FlexHeight.cell)
fn heightInArea(el: *Element, area: f64, owner: *Frame) f64 {
    const edges: Edges = .of(el, .height, true, owner);
    const above, const below = blockMargins(el, owner);
    const height = if (owner._style_manager.heightPercent(el)) |percent| edges.outer(@max(0, percent.of(area))) else @max(edges.total, area - above - below);
    return clampHeight(el, height, edges, owner);
}

// A definite grid's item that takes its area's height: what sizeGridItems gives
// it. Null when the grid isn't definite, and while it's sizing them.
fn gridItemHeight(self: *Element, owner: *Frame) ?f64 {
    const memo = &owner._style_manager.layout_memo;
    const grid = owner._style_manager.boxParent(self) orelse return null;
    if (memo.sizingItems(grid)) {
        return null;
    }
    if (memo.rowless(grid)) {
        return null;
    }
    const space = definiteInnerHeight(self, grid, .item, owner) orelse return null;
    _ = sizeGridItems(grid, space, owner) orelse return null;
    return memo.getCachedHeights(self).box;
}

// The same in a grid whose height follows its items: `natural` is the item's
// without its area
noinline fn cellHeight(self: *Element, natural: f64, is_percent: bool, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    const area = style_manager.layout_memo.gridLineHeight(self) orelse blk: {
        const grid = style_manager.boxParent(self) orelse return natural;
        const has_rows = hasRows(grid, owner);
        if (has_rows and (style_manager.layout_memo.sizingItems(grid) or definiteFor(self, grid, .item, owner))) {
            return natural;
        }
        break :blk areaHeight(self, grid, has_rows, owner);
    };
    if (area == null and is_percent == false) {
        return natural;
    }
    const above, const below = blockMargins(self, owner);
    const taken = above + natural + below;
    if (area == taken and is_percent == false) {
        // The tallest on its row
        return natural;
    }
    // Without others on it, a percentage is still of the row
    return heightInArea(self, area orelse taken, owner);
}

// The height of a grid's item's area, null when it's what the item takes
fn areaHeight(item: *Element, grid: *Element, has_rows: bool, owner: *Frame) ?f64 {
    if (has_rows) {
        const row = rowsOf(placedCell(item, grid, owner), grid, owner) orelse return null;
        return row.height;
    }
    // In a single column each has its own row
    return if (owner._style_manager.childFlow(grid) == .grid) lineHeight(item, grid, owner) else null;
}

// Whether an item isn't at the top of its row (see crossShift): one that
// stretches is. `known`: what its entry says of its height.
fn crossesInGrid(el: *Element, known: StyleManager.FlexHeight, owner: *Frame) bool {
    const style_manager = &owner._style_manager;
    const flex = if (known != .unknown) known else flexOf(el, style_manager.layout_memo.getCachedHeights(el), owner);
    return flex != .cell and style_manager.crossPlace(el) != null;
}

// Caches where an item of a grid is, the next one to be placed: whether it
// crosses
fn cacheInGrid(el: *Element, position: u32, offset: f64, column: u16, placed: *u32, owner: *Frame) bool {
    const memo = &owner._style_manager.layout_memo;
    const known = memo.setGridOffset(el, position, offset, column) orelse return crossesInGrid(el, .unknown, owner);
    placed.* += 1;
    if (crossesInGrid(el, known, owner) == false) {
        return false;
    }
    _ = memo.setCacheOffset(el, position, offset, column | cross_shifted);
    return true;
}

// The height of the row an item is on, in a grid whose items follow each other
fn lineHeight(item: *Element, grid: *Element, owner: *Frame) ?f64 {
    const style_manager = &owner._style_manager;
    const memo = &style_manager.layout_memo;
    if (memo.gridLineHeight(item)) |height| {
        return height;
    }
    if (memo.getCachedPlacement(item, grid) == null) {
        _ = placeChild(item, grid, owner);
    }
    const placement = memo.getCachedPlacement(item, grid) orelse return null;

    // From the row's first item to the next one's, as placeChild goes
    var flow: Flow = .of(grid, owner);
    var items: Items(.{ .through = true, .text = .height, .others = true }) = .init(grid, owner);
    var position: u32 = 0;
    if (gridResumePoint(item, grid, owner)) |point| {
        flow.offset = 0;
        flow.line = 0;
        flow.column = 0;
        items.next_node = point.next;
        items.inside = true;
        position = point.position;
    }
    items.text.grid = &flow;
    // The items on the row, as many as are worth remembering
    var on_row_buf: [64]*Element = undefined;
    var on_row: std.ArrayList(*Element) = .initBuffer(&on_row_buf);
    var found = false;
    // The items after it on its row have the same top: placing them now spares
    // a walk for each
    const top = placement.offset - blockMargins(item, owner)[0];
    var placed = memo.getCachedPlaced(grid);
    defer memo.setCachePlaced(grid, placed);
    while (items.next(owner)) |next| {
        const cell = switch (next) {
            .el => |el| flow.gridCell(el, flow.mode.grid, owner),
            .text => flow.autoCell(1),
            .wrapper, .other => {
                position += 1;
                continue;
            },
            .generated => comptime unreachable,
        };
        if (cell.wraps) {
            if (found) {
                break;
            }
            on_row.clearRetainingCapacity();
        }
        switch (next) {
            .el => |el| {
                flow.advance(el, .block, owner);
                if (on_row.items.len < on_row_buf.len or el == item) {
                    if (on_row.items.len == on_row_buf.len) on_row.items.len -= 1;
                    on_row.appendAssumeCapacity(el);
                }
                if (found and placed == position) {
                    const column: u16 = @intCast(@min(cell.column, cross_shifted - 1));
                    _ = cacheInGrid(el, position, top + flow.marginsOf(el, owner)[0], column, &placed, owner);
                }
                position += 1;
                found = found or el == item;
            },
            .text => |text| flow.passText(text.size),
            else => unreachable,
        }
    } else if (generatedItem(grid, .after, owner)) |after| {
        if (flow.placedCell(after.box.column, flow.mode.grid).wraps == false) {
            flow.passGenerated(&after.box, after.outer());
        }
    }
    if (found == false) {
        return null;
    }
    memo.setGridLine(on_row.items, flow.line);
    return flow.line;
}

// A box's content height when it's definite, for its content to read: a change
// to it drops what that made of it (see LayoutMemo.dropReaders)
fn ownInnerHeight(self: *Element, owner: *Frame) ?f64 {
    return definiteInnerHeight(self, self, .item, owner);
}

// The height of a grid's run of text from `first`, in a column that wide
fn textHeight(grid: *Element, first: *Node, width: f64, owner: *Frame) f64 {
    var items: Items(.{ .through = true, .text = .height }) = .init(grid, owner);
    items.next_node = first;
    items.inside = true;
    items.text.width = width;
    while (items.next(owner)) |item| {
        if (item == .text) {
            return item.text.size;
        }
    }
    return 0;
}

// boxOffset in a grid whose rows are measured (see hasRows): caches the offsets
// of all its children, which go together
noinline fn placeInCells(self: *Element, grid: *Element, start: f64, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    const memo = &style_manager.layout_memo;
    memo.setOffsetsTogether(grid);
    var result: f64 = start;
    var count: u32 = 0;
    var children: Items(.{ .through = true, .others = true }) = .init(grid, owner);
    while (children.next(owner)) |child| {
        var column: u16 = 0;
        const el, const offset = switch (child) {
            .el => |el| blk: {
                const cell = placedCell(el, grid, owner);
                // Only gridItemColumn's: the offset is where it ends up
                column = @intCast(@min(cell.column, cross_shifted - 1));
                if (column == main_shifted) column -= 1;
                break :blk .{ el, start + offsetInArea(el, cell, grid, owner) };
            },
            // Those without a cell, at the grid's top
            .wrapper => |el| blk: {
                memo.setWalksThrough(grid);
                break :blk .{ el, start };
            },
            .other => |el| .{ el, if (style_manager.flowRole(el) == .out_of_flow) start + blockMargins(el, owner)[0] else start },
            .text, .generated => comptime unreachable,
        };
        if (memo.setCacheOffset(el, count, offset, column)) {
            count += 1;
        }
        if (el == self) {
            result = offset;
        }
    }
    memo.setCachePlaced(grid, count);
    return result;
}

// An item's top from its grid's content, where align-self puts it in its area
fn offsetInArea(el: *Element, cell: GridPlacement.Cell, grid: *Element, owner: *Frame) f64 {
    const row = rowsOf(cell, grid, owner) orelse return 0;
    const top = row.top + blockMargins(el, owner)[0];
    const place = owner._style_manager.crossPlace(el) orelse return top;
    return top + alignedIn(el, row.height, &place, owner);
}

// A run of text in a flex row, an item of its own, on one line
const RowText = struct {
    // Set up at the first text with content, whose style is the whole run's
    line: ?LineText(.full) = null,

    // `node` holds the text
    fn add(self: *RowText, node: *Node, data: []const u8, owner: *Frame) void {
        if (self.line == null) {
            if (isAllWhitespace(data)) {
                return;
            }
            self.line = .{ .parent = node.flatParent(owner).?.as(Element) };
        }
        self.line.?.add(data, owner);
    }

    // The run's width, snapped to Chrome's 1/64px layout unit like an element
    // item's. 0 for none; the next one starts afresh.
    fn end(self: *RowText) f64 {
        var line = self.line orelse return 0;
        self.line = null;
        return snapWidth(line.end());
    }
};

// A run of text in a flex column or a grid, an item of its own: its lines wrap
// at the container's width, or its column's. Only an item ends it: text in a
// display: contents child goes on with what's around that.
const StackedText = struct {
    container: *Element,
    // A wrapping grid's, past the items before the text
    grid: ?*const Flow = null,
    // A placed grid's column's
    width: ?f64 = null,
    // Set up at the first text with content: a run of white space is no item,
    // even where white-space keeps it (CSS Flexbox 1 §4)
    wrap: ?text_measure.LineWrap = null,

    // `node` holds the text
    fn add(self: *StackedText, node: *Node, data: []const u8, owner: *Frame) void {
        if (self.wrap == null) {
            if (isAllWhitespace(data)) {
                return;
            }
            const style_manager = &owner._style_manager;
            // The whole run's style is its first text's
            const parent = node.flatParent(owner).?.as(Element);
            style_manager.layout_memo.setHeightReadsWidth(self.container);
            self.wrap = .{
                .line_width = self.width orelse if (self.grid) |flow| flow.nextColumnWidth(self.container, owner) else innerWidth(self.container, owner),
                .font_size = style_manager.computedFontSize(parent),
                .white_space = style_manager.whiteSpace(parent),
            };
        }
        self.wrap.?.add(data);
    }

    // The run's height, 0 for none; the next one starts afresh
    fn end(self: *StackedText) f64 {
        const wrap = self.wrap orelse return 0;
        self.wrap = null;
        return wrap.wrappedHeight();
    }
};

// StackedText, for the widths its grid's columns are sized from
const ColumnText = struct {
    min: ?LineText(.min) = null,
    full: ?LineText(.full) = null,
    // The first text with content
    first: ?*Node = null,

    fn add(self: *ColumnText, node: *Node, data: []const u8, owner: *Frame) void {
        if (self.full == null) {
            if (isAllWhitespace(data)) {
                return;
            }
            const parent = node.flatParent(owner).?.as(Element);
            self.min = .{ .parent = parent };
            self.full = .{ .parent = parent };
            self.first = node;
        }
        self.min.?.add(data, owner);
        self.full.?.add(data, owner);
    }

    // The run's min-content and max-content widths, 0 for none
    fn end(self: *ColumnText) [2]f64 {
        if (self.full == null) {
            return .{ 0, 0 };
        }
        const widths: [2]f64 = .{ snapWidth(self.min.?.end()), snapWidth(self.full.?.end()) };
        self.* = .{ .first = self.first };
        return widths;
    }
};

// A wrapping flex row's items, put on lines in source order: an item that
// doesn't fit what's left of its line starts the next (CSS Flexbox §9.3). A
// run of text between items is an item of its own. boxOffset caches each
// child's top with whether it starts its line (the column slot: 0 for a line
// start), so a later walk resumes at the start of a line (wrapResumePoint).
// A display: contents child has no box: its children are the row's items, and
// take the positions after it (see LayoutMemo.nextInFlow).
const WrapWalk = struct {
    row: *Element,
    items: Items(.{ .through = true, .text = .width, .others = true, .order = true }),
    available: f64,
    gap: f64,
    row_gap: f64,
    // The current line's top, from the row's content top
    top: f64 = 0,
    line: Line = .{},
    // The line before the current one, once there's one
    ended: Line = .{},
    // What align-content adds to the lines (see initSpread)
    spread: Spread = .{},
    // The index among the row's element children of the next element
    position: u32 = 0,

    const Line = struct {
        // The index among the row's element children of its first element
        // child: from there on, those before the next line's are on it
        first: u32 = 0,
        width: f64 = 0, // its items' outer widths, and the gaps between them
        height: f64 = 0, // its tallest item's outer height
        count: f64 = 0,
        autos: f64 = 0, // its items' auto inline margins
    };

    // A child step() went past. el is null for a run of text.
    const Step = struct {
        el: ?*Element = null,
        position: u32 = 0, // el's index among the row's element children
        // false for a child that isn't one of the row's items: it sits at
        // the current line's top, and takes no room
        item: bool = true,
        starts_line: bool = false,
        top: f64, // its line's top
        left: f64 = 0, // from its line's start, before free space is placed
        index: f64 = 0, // among its line's items
        autos_before: f64 = 0, // the auto margins of its line's items before it
    };

    fn init(row: *Element, owner: *Frame) WrapWalk {
        const style_manager = &owner._style_manager;
        // Its items' widths don't size each other (rowFit, grownWidth say
        // when they do), but their lines and its height follow them
        const through = style_manager.layout_memo.setWrapsItems(row);
        var items: @FieldType(WrapWalk, "items") = .init(row, owner);
        // It can resume in a display: contents child
        items.inside = through;
        return .{
            .row = row,
            .items = items,
            .available = innerWidth(row, owner),
            .gap = style_manager.gap(row, .width),
            .row_gap = style_manager.gap(row, .height),
        };
    }

    // Its lines as placed, spread out by align-content. init's are as
    // tall as their items, for the content's height.
    fn initSpread(row: *Element, owner: *Frame) WrapWalk {
        var walk: WrapWalk = .init(row, owner);
        walk.spread = spreadOf(row, owner);
        walk.top = walk.spread.lead;
        return walk;
    }

    // A line's size as its items are placed in it: stretch grows it
    fn placedLine(self: *const WrapWalk, line: Line) Line {
        var placed = line;
        placed.height += self.spread.grow;
        return placed;
    }

    fn resumeAt(self: *WrapWalk, point: ResumePoint) void {
        self.items.next_node = point.next;
        self.position = point.position;
        self.top = point.offset;
        self.line.first = point.position;
    }

    fn step(self: *WrapWalk, owner: *Frame) ?Step {
        const item = self.items.next(owner) orelse return null;
        switch (item) {
            .el => |el| return self.placeElement(el, owner),
            .text => |text| return self.place(null, text.size, textLineHeight(text.parent, owner), 0),
            .wrapper => |el| {
                owner._style_manager.layout_memo.setWalksThrough(self.row);
                return self.pass(el);
            },
            .other => |el| return self.pass(el),
            .generated => comptime unreachable,
        }
    }

    // A child that takes no room
    fn pass(self: *WrapWalk, el: *Element) Step {
        self.position += 1;
        return .{ .el = el, .position = self.position - 1, .item = false, .top = self.top };
    }

    fn placeElement(self: *WrapWalk, el: *Element, owner: *Frame) Step {
        const style_manager = &owner._style_manager;
        const width = boxWidth(el, owner) + style_manager.inlineMargins(el, self.available);
        const above, const below = blockMargins(el, owner);
        // Not boxHeight: a stretched item takes its height from its line
        const outer_height = above + naturalBoxHeight(el, owner) + below;
        self.position += 1;
        var placed = self.place(el, width, outer_height, @floatFromInt(style_manager.autoMargins(el)));
        placed.position = self.position - 1;
        return placed;
    }

    fn place(self: *WrapWalk, el: ?*Element, width: f64, outer_height: f64, autos: f64) Step {
        // position is past el already: placeElement counted it
        const index = if (el != null) self.position - 1 else self.position;
        var starts_line = self.line.count == 0;
        // The same lines as GrowLine.add, from the widths after they grew:
        // that fills a line, and never past its end
        if (starts_line == false and pastLine(self.line.width + self.gap + width, self.available)) {
            self.top += self.line.height + self.row_gap + self.spread.between;
            self.ended = self.line;
            self.line = .{ .first = index };
            starts_line = true;
        }
        const left = if (starts_line) 0 else self.line.width + self.gap;
        const placed: Step = .{ .el = el, .starts_line = starts_line, .top = self.top, .left = left, .index = self.line.count, .autos_before = self.line.autos };
        self.line = .{
            .first = self.line.first,
            .width = left + width,
            .height = @max(self.line.height, outer_height),
            .count = self.line.count + 1,
            .autos = self.line.autos + autos,
        };
        return placed;
    }

    // The content's height: down to the last line's bottom
    fn contentHeight(self: *const WrapWalk) f64 {
        return self.top + self.line.height;
    }
};

/// What align-content adds to a wrapping flex row's lines, when its height
/// is definite and its lines leave some of it, or need more: before the
/// first, between each and the next, and to each (stretch). Fallbacks as
/// in CSS Box Alignment §4.3: space-between's start, the others' safe center.
pub const Spread = struct {
    lead: f64 = 0,
    between: f64 = 0,
    grow: f64 = 0,

    fn of(align_content: StyleManager.AlignContent, free: f64, lines: f64) Spread {
        if (lines == 0 or free == 0) {
            return .{};
        }
        return switch (align_content) {
            .flex_start => .{},
            .flex_end => .{ .lead = free },
            .center => .{ .lead = free / 2 },
            .stretch => if (free < 0) .{} else .{ .between = free / lines, .grow = free / lines },
            .space_between => if (free < 0 or lines == 1) .{} else .{ .between = free / (lines - 1) },
            .space_around => if (free < 0) .{} else .{ .lead = free / lines / 2, .between = free / lines },
            .space_evenly => if (free < 0) .{} else .{ .lead = free / (lines + 1), .between = free / (lines + 1) },
        };
    }
};

fn spreadOf(row: *Element, owner: *Frame) Spread {
    const style_manager = &owner._style_manager;
    const align_content = style_manager.alignContent(row);
    if (align_content == .flex_start) {
        return .{};
    }
    // Not while a column above sizes its items: not definite yet
    if ((knownDefinite(row, owner) orelse false) == false) {
        return .{};
    }
    if (style_manager.layout_memo.spreadOf(row)) |spread| {
        return spread;
    }
    var walk: WrapWalk = .init(row, owner);
    var lines: f64 = 0;
    while (walk.step(owner)) |s| {
        if (s.item and s.starts_line) {
            lines += 1;
        }
    }
    const spread: Spread = .of(align_content, innerHeight(row, owner) - walk.contentHeight(), lines);
    style_manager.layout_memo.setSpread(row, spread);
    return spread;
}

// Where an item of a wrapping row is, and the line it's on.
const WrappedItem = struct {
    offset: f64, // its top, as boxOffset gives it
    available: f64, // the row's inner width
    step: WrapWalk.Step,
    line: WrapWalk.Line,
    // The index among the row's element children of the first child after
    // the line (whole_line only)
    end: u32 = std.math.maxInt(u32),
};

// Walks a wrapping row's children up to `self`, caching the offsets it places,
// from the start of the nearest line before it whose offsets are cached.
// With whole_line, on to the end of self's line, for its size. Null when self
// isn't one of the row's children.
fn walkWrapped(self: *Element, row: *Element, comptime whole_line: bool, owner: *Frame) ?WrappedItem {
    const style_manager = &owner._style_manager;
    const start = contentStart(row, .height, owner);
    var walk: WrapWalk = .initSpread(row, owner);
    var placed: u32 = 0;
    // Its children's offsets are then all cached at once (see
    // LayoutMemo.Entry.ordered)
    const ordered = hasOrder(row, owner);
    const resume_point = if (ordered) null else wrapResumePoint(self, row, start, walk.items.inside, owner);
    if (resume_point) |point| {
        walk.resumeAt(point);
        // The children replayed up to there keep the offsets they have
        placed = style_manager.layout_memo.getCachedPlaced(row);
    }
    defer style_manager.layout_memo.setCachePlaced(row, placed);

    var found: ?WrappedItem = null;
    // Whether found's line is measured
    var ended = false;
    while (walk.step(owner)) |s| {
        if (found) |*f| {
            if (ended == false and s.item and s.starts_line) {
                f.line = walk.placedLine(walk.ended);
                // The next line's first child ends this one
                f.end = walk.line.first;
                if (ordered == false) {
                    return f.*;
                }
                ended = true;
            }
        }
        const el = s.el orelse continue;
        // An out-of-flow child is placed as if it were the row's only item: from
        // the row's top, not its line's (see crossShift)
        const offset = start + blockMargins(el, owner)[0] + if (s.item) s.top else 0;
        if (placed == s.position) {
            const column: u16 = if (s.item and s.starts_line) 0 else 1;
            const shifted: u16 = if (style_manager.crossPlace(el) != null) cross_shifted else 0;
            if (style_manager.layout_memo.setCacheOffset(el, s.position, offset, column | shifted)) {
                placed += 1;
            }
        }
        if (el == self) {
            found = .{ .offset = offset, .available = walk.available, .step = s, .line = .{} };
            if (whole_line == false and ordered == false) {
                return found;
            }
        }
    }
    if (found) |*f| {
        if (ended == false) {
            f.line = walk.placedLine(walk.line);
        }
        return f.*;
    }
    return null;
}

// Like gridResumePoint: the nearest child before self that starts a line and
// has its offset cached. A run of text starting a line isn't one: the walk
// then resumes at a line before.
fn wrapResumePoint(self: *Element, row: *Element, start: f64, through: bool, owner: *Frame) ?ResumePoint {
    const style_manager = &owner._style_manager;
    if (style_manager.layout_memo.getCachedPlaced(row) == 0) {
        return null;
    }
    const self_node = self.asNode();
    if (self_node._flags.assigned_slot or self_node.isOutsideFlatTree()) {
        // Slotted nodes aren't DOM siblings, the others aren't laid out
        return null;
    }
    if (through or self_node._parent != row.asNode()) {
        return wrapResumeWalk(true, self, row, start, owner);
    }
    return wrapResumeWalk(false, self, row, start, owner);
}

// `through`: see resumeWalk
fn wrapResumeWalk(comptime through: bool, self: *Element, row: *Element, start: f64, owner: *Frame) ?ResumePoint {
    const style_manager = &owner._style_manager;
    var cached = false;
    var previous = wrapPrevious(through, self.asNode(), row);
    while (previous) |step| {
        const node = step.node;
        previous = wrapPrevious(through, node, row);
        const el = node.is(Element) orelse continue;
        if (through and step.out == false and style_manager.flowsThrough(el)) {
            // On to its last child, where the DOM is the flat tree
            if (el._flags.shadow_host or node.is(Element.Html.Slot) != null) {
                return null;
            }
            if (node.lastChild()) |last| {
                previous = .{ .node = last, .out = false };
            }
        }
        const placement = style_manager.layout_memo.getCachedPlacement(el, row) orelse {
            if (cached) {
                // The cached prefix ends nowhere but at its start
                break;
            }
            continue;
        };
        cached = true;
        if (placement.column & ~cross_shifted == 0) {
            return .{ .next = node, .position = placement.position, .offset = placement.offset - start - blockMargins(el, owner)[0] };
        }
    }
    return null;
}

inline fn wrapPrevious(comptime through: bool, node: *Node, row: *Element) ?FlowStep {
    if (comptime through) {
        return flowPrevious(node, row);
    }
    return .{ .node = node.previousSibling() orelse return null, .out = false };
}

// The height of the line an item of a wrapping row is on. Its line's other
// items, read next, find it saved (LayoutMemo.WrapLine).
fn wrappedLineHeight(self: *Element, row: *Element, owner: *Frame) ?f64 {
    const style_manager = &owner._style_manager;
    if (hasOrder(row, owner)) {
        const child = orderedChild(self, row, owner) orelse return null;
        return child.line_height;
    }
    if (style_manager.layout_memo.getCachedPlacement(self, row)) |placement| {
        if (style_manager.layout_memo.wrapLineHeight(row, placement.position)) |height| {
            return height;
        }
    }
    const item = walkWrapped(self, row, true, owner) orelse return null;
    style_manager.layout_memo.setWrapLine(row, item.line.first, item.end, item.line.height);
    return item.line.height;
}

/// An item's left edge in a wrapping row, from the row's content left: on
/// its line, after the free space the line's auto margins or justify-content
/// place there. Null when el isn't one of the row's items. `row` is its box
/// parent: the ones between are display: contents.
pub fn wrappedLeft(el: *Element, row: *Element, owner: *Frame) ?f64 {
    if (hasOrder(row, owner)) {
        return orderedLeft(el.asNode(), row, owner);
    }
    const item = walkWrapped(el, row, true, owner) orelse return null;
    if (item.step.item == false) {
        // A display: contents child's children are placed from the row
        return if (owner._style_manager.flowsThrough(el)) 0 else null;
    }
    return lineLeft(el, row, &item.step, &item.line, item.available, owner);
}

fn lineLeft(el: *Element, row: *Element, s: *const WrapWalk.Step, line: *const WrapWalk.Line, available: f64, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    const free = @max(0, available - line.width);
    const row_style = style_manager.flexRow(row) orelse return s.left;
    const from_start = s.left + blk: {
        if (line.autos > 0) {
            const start_auto: f64 = @floatFromInt(@intFromBool(startMarginAuto(el, row_style.reversed, owner)));
            break :blk free * (s.autos_before + start_auto) / line.autos;
        }
        break :blk switch (row_style.justify) {
            .flex_start => @as(f64, 0),
            .center => free / 2,
            .flex_end => free,
            .space_between => if (line.count > 1) free * s.index / (line.count - 1) else 0,
            .space_evenly => free * (s.index + 1) / (line.count + 1),
            .space_around => free * (s.index + 0.5) / line.count,
            .start, .end, .left, .right => unreachable, // see flexRow
        };
    };
    if (row_style.reversed == false) {
        return from_start;
    }
    return available - from_start - boxWidth(el, owner) - style_manager.inlineMargins(el, available);
}

/// Whether the margin on the side a flex row's items start from is auto.
pub fn startMarginAuto(el: *Element, reversed: bool, owner: *Frame) bool {
    const style_manager = &owner._style_manager;
    const margin = if (reversed) style_manager.margin(el, .right) else style_manager.margin(el, .left);
    return margin == .auto and style_manager.takesMargins(el);
}

/// A child's left edge in a row whose items have an `order`, from the row's
/// content left: after the items before it in that order.
pub noinline fn orderedLeft(node: *Node, row: *Element, owner: *Frame) f64 {
    const child = orderedChild(node.is(Element) orelse return 0, row, owner) orelse return 0;
    return child.left;
}

// Where a child of such a row is. Places all of them, for the next reads.
fn orderedChild(self: *Element, row: *Element, owner: *Frame) ?LayoutMemo.RowChild {
    const style_manager = &owner._style_manager;
    if (style_manager.layout_memo.orderedChild(row, self)) |child| {
        return child;
    }
    var children: std.ArrayList(LayoutMemo.RowChild) = .empty;
    const placed = if (style_manager.flexWraps(row)) placeOrderedLines(row, &children, owner) else placeOrderedRow(row, &children, owner);
    if (placed) |_| {
        style_manager.layout_memo.setOrderedRow(row, children.items);
    } else |_| {
        // Without memory, those it got to
    }
    for (children.items) |child| {
        if (child.el == self) {
            return child;
        }
    }
    return null;
}

fn placeOrderedRow(row: *Element, children: *std.ArrayList(LayoutMemo.RowChild), owner: *Frame) !void {
    const style_manager = &owner._style_manager;
    const space = rowSpace(row, owner) orelse RowSpace{};
    const gap = style_manager.gap(row, .width);
    const reversed = if (style_manager.flexRow(row)) |r| r.reversed else false;
    var x: f64 = 0;
    var count: f64 = 0;
    var autos: f64 = 0;
    var items: Items(.{ .through = true, .text = .width, .others = true, .order = true }) = .init(row, owner);
    while (items.next(owner)) |item| {
        const el = switch (item) {
            .el, .wrapper, .other => |el| el,
            .text => |text| {
                x += text.size + gap;
                count += 1;
                continue;
            },
            .generated => comptime unreachable,
        };
        const own_auto: f64 = @floatFromInt(@intFromBool(startMarginAuto(el, reversed, owner)));
        const from_start = x + space.lead + space.between * count + space.auto * (autos + own_auto);
        try children.append(owner.local_arena, .{ .el = el, .left = if (reversed) reversedLeft(el, row, from_start, owner) else from_start });
        if (item == .el) {
            x += boxWidth(el, owner) + inlineMargins(el, owner) + gap;
            count += 1;
            autos += @floatFromInt(style_manager.autoMargins(el));
        }
    }
}

fn placeOrderedLines(row: *Element, children: *std.ArrayList(LayoutMemo.RowChild), owner: *Frame) !void {
    const Pending = struct { el: *Element, step: WrapWalk.Step };
    // The current line's: its free space isn't known before its end
    var pending: std.ArrayList(Pending) = .empty;
    var walk: WrapWalk = .initSpread(row, owner);
    while (true) {
        const step = walk.step(owner);
        const ends_line = if (step) |s| s.item and s.starts_line else true;
        if (ends_line) {
            const line = walk.placedLine(if (step == null) walk.line else walk.ended);
            for (pending.items) |p| {
                // An out-of-flow child is placed as if it were the only item
                const left = if (p.step.item) lineLeft(p.el, row, &p.step, &line, walk.available, owner) else 0;
                try children.append(owner.local_arena, .{ .el = p.el, .left = left, .line_height = line.height });
            }
            pending.clearRetainingCapacity();
        }
        const s = step orelse return;
        if (s.el) |el| {
            try pending.append(owner.local_arena, .{ .el = el, .step = s });
        }
    }
}

/// The left edge of an item of a flex row whose items start from the right,
/// `from_start` away from there.
pub noinline fn reversedLeft(el: *Element, row: *Element, from_start: f64, owner: *Frame) f64 {
    return innerWidth(row, owner) - from_start - boxWidth(el, owner) - inlineMargins(el, owner);
}

// max-width caps the width, min-width wins over both. Like the width, they
// limit the box `box-sizing` names.
fn clampWidth(self: *Element, width: f64, comptime of: enum { box, contribution }, edges: Edges, owner: *Frame) f64 {
    const limits = owner._style_manager.widthLimits(self);
    var clamped = width;
    if (limits.max) |max| {
        clamped = @min(clamped, resolveWidthLimit(self, max, of == .box, edges, owner) orelse clamped);
    }
    if (limits.min) |min| {
        clamped = @max(clamped, resolveWidthLimit(self, min, of == .box, edges, owner) orelse clamped);
    }
    return clamped;
}

fn resolveWidthLimit(self: *Element, limit: StyleManager.BoxLength, resolve_percent: bool, edges: Edges, owner: *Frame) ?f64 {
    return edges.outer(switch (limit) {
        // a calc() can go below 0, a limit can't
        .px => |px| @max(0, px),
        .percent => |percent| if (resolve_percent) @max(0, percent.of(containingBlockWidth(self, owner))) else return null,
    });
}

// A block in normal flow fills its containing block, less its margins; a
// positioned box pinned on both sides, less its offsets too.
fn fillWidth(self: *Element, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    const containing = containingBlockWidth(self, owner);
    return @max(0, containing - style_manager.inlineMargins(self, containing) - style_manager.inlineInsets(self, containing));
}

/// The width of the containing block; the viewport above the root.
pub fn containingBlockWidth(self: *Element, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    const parent = style_manager.containingBlock(self) orelse {
        return @floatFromInt(owner.getViewport().width);
    };
    if (style_manager.position(self) == .absolute) {
        return paddingBoxSize(parent, .width, owner);
    }
    return innerWidth(parent, owner);
}

// A growing flex item's width: its share of the space its line has left, on
// top of its base. Finds the width of all the row's growing items, and caches
// them: they size each other.
fn grownWidth(self: *Element, row: *Element, row_width: f64, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    style_manager.layout_memo.setSizesOthers(row);
    var line: GrowLine = .{
        .self = self,
        .row = row,
        .row_width = row_width,
        .gap = style_manager.gap(row, .width),
        .wraps = style_manager.flexWraps(row),
    };
    line.addItems(owner);
    line.end(owner);
    return line.self_width;
}

// A line of a flex row's items, for the width of those that grow (CSS Flexbox
// §9.7).
const GrowLine = struct {
    self: *Element,
    self_width: f64 = 0,
    row: *Element,
    row_width: f64,
    gap: f64,
    wraps: bool,

    // Its items' outer widths before any grows, and the gaps between them
    width: f64 = 0,
    count: usize = 0,
    growers: std.ArrayList(Grower) = .empty,

    const Grower = struct {
        el: *Element,
        item: FlexBase,
        max: f64,
        factor: f64,
        width: f64 = 0,
        frozen: bool = false,
    };

    fn addItems(self: *GrowLine, owner: *Frame) void {
        const style_manager = &owner._style_manager;
        var items: Items(.{ .through = true, .text = .width, .order = true }) = .init(self.row, owner);
        while (items.next(owner)) |found| {
            const el = switch (found) {
                .text => |text| {
                    self.add(text.size, owner);
                    continue;
                },
                .wrapper => continue,
                .el => |el| el,
                .generated, .other => comptime unreachable,
            };
            const item = flexBase(el, self.row_width, owner);
            self.add(item.base + style_manager.inlineMargins(el, self.row_width), owner);
            if (style_manager.itemGrows(el)) {
                const max = if (style_manager.widthLimits(el).max == null) std.math.inf(f64) else clampWidth(el, std.math.inf(f64), .box, .of(el, .width, true, owner), owner);
                self.growers.append(owner.local_arena, .{ .el = el, .item = item, .max = max, .factor = style_manager.flexGrowFactor(el) }) catch {
                    // It keeps its base
                    if (el == self.self) self.self_width = item.base;
                };
            }
        }
    }

    // Lines break on the widths before any grows
    fn add(self: *GrowLine, width: f64, owner: *Frame) void {
        if (self.count > 0) {
            if (self.wraps and pastLine(self.width + self.gap + width, self.row_width)) {
                self.end(owner);
            } else {
                self.width += self.gap;
            }
        }
        self.width += width;
        self.count += 1;
    }

    // Sizes the line's growing items, and starts the next one
    fn end(self: *GrowLine, owner: *Frame) void {
        const style_manager = &owner._style_manager;
        const growers = self.growers.items;
        if (growers.len > 0) {
            const free = self.row_width - self.width;
            if (free > 0) {
                share(growers, free);
            } else for (growers) |*grower| {
                grower.width = lineWidth(grower.el, grower.item, .of(grower.el, .width, true, owner), self.row, self.row_width, owner);
            }
            for (growers) |grower| {
                if (grower.el == self.self) {
                    self.self_width = grower.width;
                } else {
                    style_manager.layout_memo.setCacheLayout(grower.el, .box_width, grower.width);
                }
            }
            self.growers.clearRetainingCapacity();
        }
        self.width = 0;
        self.count = 0;
    }

    // Splits the free space by grow factor. Those their share would leave under
    // their minimum or put over their maximum stay there, and the others
    // share again what that takes or leaves.
    fn share(growers: []Grower, line_free: f64) void {
        var free = line_free;
        for (growers) |grower| {
            free += grower.item.base - grower.item.grow_base;
        }
        var left = growers.len;
        while (left > 0) {
            var factors: f64 = 0;
            for (growers) |grower| {
                if (grower.frozen == false) factors += grower.factor;
            }
            // Factors that add up to less than 1 take that much of it
            const each = free * @min(1, factors) / factors;
            var limited: f64 = 0;
            for (growers) |*grower| {
                if (grower.frozen == false) {
                    const width = grower.item.grow_base + each * grower.factor;
                    grower.width = std.math.clamp(width, grower.item.base, @max(grower.item.base, grower.max));
                    limited += grower.width - width;
                }
            }
            if (limited == 0) {
                // None is limited, or what some take the others leave
                return;
            }
            for (growers) |*grower| {
                if (grower.frozen == false) {
                    const width = grower.item.grow_base + each * grower.factor;
                    if (if (limited > 0) grower.width > width else grower.width < width) {
                        grower.frozen = true;
                        free -= grower.width - grower.item.grow_base;
                        left -= 1;
                    }
                }
            }
        }
    }
};

// The width the children would take unconstrained: the sum of their
// contributions. In a flex row or grid they sit side by side, a row's with
// its gaps between them; elsewhere
// block-level children stack, so the widest counts, and inline-level ones
// and text share one line. Boxes on a line never wrap (the dummy layout has
// no line breaking, which keeps the "append until the lane outgrows its
// shell" idiom terminating); only text does.
pub fn contentWidth(self: *Element, comptime mode: ContentMode, owner: *Frame) f64 {
    if (comptime lp.IS_DEBUG) {
        if (StyleManager.Oracle.top(owner)) |oracle| {
            return oracle.check("contentWidth", self, contentWidth, .{ self, mode, owner });
        }
    }
    const kind: LayoutMemo.LayoutKind = switch (mode) {
        .full => .full_content_width,
        .clipped => .content_width,
        .min => .min_content_width,
        .scrollable => .scrollable_content_width,
    };
    const style_manager = &owner._style_manager;
    if (style_manager.layout_memo.getCachedLayout(self, kind)) |width| {
        return width;
    }
    // Sized as if empty, so its descendants' container queries can't size it
    if (mode != .scrollable and style_manager.sizeContainment(self) != .normal) {
        style_manager.layout_memo.setCacheLayout(self, kind, 0);
        return 0;
    }
    const fill = StyleManager.fill_check.enter(style_manager);
    defer StyleManager.fill_check.exit(fill);

    if (mode != .scrollable) {
        if (self.is(Element.Html.Select)) |select| {
            const width = select.naturalSize(.width, style_manager.computedFontSize(self), owner);
            style_manager.layout_memo.setCacheLayout(self, kind, width);
            return width;
        }
    }

    const child_flow = style_manager.childFlow(self);
    if (mode != .scrollable and (child_flow == .grid or (child_flow == .block and isPlaced(self, owner)))) {
        if (sizedContentWidth(self, mode == .min, owner)) |width| {
            style_manager.layout_memo.setCacheLayout(self, kind, width);
            return width;
        }
    }
    const in_row = child_flow == .row or child_flow == .grid;
    // A display: contents box's children are its box parent's items
    const row_box = if (child_flow == .row) style_manager.boxElement(self) orelse self else self;
    // A wrapping grid's even columns aren't counted: its items are summed as
    // one line, already more than it takes. Those that flow by column are one.
    const gap = if (child_flow == .row or (child_flow == .grid and style_manager.gridTracks(self).flow_column)) style_manager.gap(row_box, .width) else 0;
    // At its least, a wrapping flex row has each item on its own line
    const item_per_line = if (comptime mode == .min) style_manager.flexWraps(row_box) else false;
    var widest: f64 = 0;
    // Its columns are as wide as their widest cells, in whichever rows those are
    const columns: ?TableColumns = if (mode != .scrollable and style_manager.tablePart(self) == .table) .measure(self, mode, owner) else null;
    if (columns) |*c| {
        widest = if (mode == .min) c.minWidth() else c.maxWidth();
        if (mode == .min and hasFixedColumns(self, owner)) {
            // Its cells' content overflows them instead of widening it
            if (FirstRow.measure(self, null, owner)) |row| {
                widest = sum(row.widths[0..row.count]);
            }
        }
    }
    var line: f64 = 0;
    var text: LineText(mode) = .{ .parent = self };
    var keeps_newlines: ?bool = null;
    var next = self.asNode().flatFirstChild(owner);
    // Whether next goes into the node (see flowNext), and whether it did
    var through = false;
    var inside = false;
    while (next) |node| : (next = if (inside) flowNext(node, self, through, owner) else node.flatNextSibling(owner)) {
        through = false;
        const el = node.is(Element) orelse {
            if (node.is(Node.CData.Text)) |t| {
                if (inside) {
                    if (wrappedText(mode, &text, node, self, owner)) |width| {
                        keeps_newlines = null;
                        if (mode == .min) {
                            widest = @max(widest, line + width);
                        } else {
                            line += width;
                        }
                    }
                }
                // A row's text is one item, whatever its newlines
                var lines: ForcedLines = if (in_row) .whole(t.ownData()) else .init(t.ownData(), text.parent, &keeps_newlines, owner);
                var first = true;
                while (lines.next()) |segment| : (first = false) {
                    if (first == false) {
                        widest = @max(widest, line + text.end());
                        line = 0;
                    }
                    text.add(segment, owner);
                }
            }
            continue;
        };
        const role = style_manager.flowRole(el);
        if (role == .none) {
            continue;
        }
        if (mode != .scrollable and role == .out_of_flow) {
            continue;
        }
        if (columns != null) {
            switch (style_manager.tablePart(el)) {
                .row, .group, .cell => continue,
                // A caption
                else => {},
            }
        }
        if (role == .line_break) {
            // Ends the line, adds nothing to it. Never in a row: an item
            // of one is blockified (see StyleManager.flowRole).
            widest = @max(widest, line + text.end());
            line = 0;
            continue;
        }
        if (role == .line and columns == null and style_manager.flowsThrough(el)) {
            // No box: its children are in this flow
            through = true;
            inside = true;
            continue;
        }
        const width = if (child_flow == .row) rowContribution(el, mode, owner) else widthContribution(el, mode, owner);
        if (item_per_line) {
            widest = @max(widest, addRowText(0, &text, 0), width);
            continue;
        }
        if (child_flow == .row) {
            // The text before an item is an item of its own, gaps included,
            // as rowFit counts it
            line = addRowText(line, &text, gap);
        }
        if (in_row or role != .block) {
            if (line > 0) {
                line += gap;
            }
            line += width;
        } else {
            widest = @max(widest, line + text.end(), width);
            line = 0;
        }
    }
    if (child_flow == .row) {
        line = addRowText(line, &text, gap);
    }
    const width = @max(widest, line + text.end());
    style_manager.layout_memo.setCacheLayout(self, kind, width);
    return width;
}

// Before contentWidth measures `node`, a text it went into a display: contents
// child to find, or one after it: takes the style of the element that's in. A
// text it goes on from keeps its own when the two measure alike; else its
// width, what's on the line so far, is returned and the text starts afresh.
noinline fn wrappedText(comptime mode: ContentMode, text: *LineText(mode), node: *Node, container: *Element, owner: *Frame) ?f64 {
    const parent = node.flatParent(owner).?.as(Element);
    if (parent == text.parent) {
        return null;
    }
    if (text.begun() == false) {
        text.* = .{ .parent = parent };
        return 0;
    }
    const wrap = text.wrap.?;
    const style_manager = &owner._style_manager;
    // An item's text is one run, in its first text's style
    const same = style_manager.hasItems(style_manager.boxElement(container) orelse container) or
        (wrap.font_size == style_manager.computedFontSize(parent) and std.meta.eql(wrap.white_space, style_manager.whiteSpace(parent)));
    if (same) {
        return null;
    }
    const width = if (mode == .min) text.end() else text.widthBefore();
    text.* = .{ .parent = parent };
    return width;
}

// Ends a flex row's text run and adds it to the line as an item, snapped as
// Items does
fn addRowText(line: f64, text: anytype, gap: f64) f64 {
    const width = snapWidth(text.end());
    if (width == 0) {
        return line;
    }
    return if (line > 0) line + gap + width else width;
}

// Where el's text wraps, for each mode: never for its full width, at the
// viewport to size a box by it (its containing block's width may be sized by
// this box), between every word for the least it takes, and at its block's
// width for what overflows.
fn textLineWidth(self: *Element, comptime mode: ContentMode, white_space: text_measure.WhiteSpace, owner: *Frame) f64 {
    if (white_space.wrap == false) {
        return std.math.inf(f64);
    }
    return switch (mode) {
        .full => std.math.inf(f64),
        .clipped => @floatFromInt(owner.getViewport().width),
        .min => 0,
        .scrollable => {
            const block = owner._style_manager.blockContainer(self) orelse {
                return @floatFromInt(owner.getViewport().width);
            };
            return innerWidth(block, owner);
        },
    };
}

/// A text node's data, split at the line breaks it forces: at each newline
/// when its parent keeps them (white-space: pre and the like), else whole.
/// `keeps` holds the parent's white-space for the walk: read at the first
/// newline, which most text has.
pub const ForcedLines = struct {
    rest: ?[]const u8,
    breaks: bool,

    pub fn init(data: []const u8, parent: *Element, keeps: *?bool, owner: *Frame) ForcedLines {
        const known = keeps.* orelse blk: {
            if (std.mem.findScalar(u8, data, '\n') == null) {
                return .whole(data);
            }
            const newlines = owner._style_manager.whiteSpace(parent).newlines;
            keeps.* = newlines;
            break :blk newlines;
        };
        // Once known, next() finds the newlines, if they break
        return .{ .rest = data, .breaks = known };
    }

    pub fn whole(data: []const u8) ForcedLines {
        return .{ .rest = data, .breaks = false };
    }

    /// The next line's text: each after the first starts a new line.
    pub fn next(self: *ForcedLines) ?[]const u8 {
        const rest = self.rest orelse return null;
        if (self.breaks) {
            if (std.mem.findScalar(u8, rest, '\n')) |i| {
                self.rest = rest[i + 1 ..];
                return rest[0..i];
            }
        }
        self.rest = null;
        return rest;
    }
};

/// A flex item's width, snapped to Chrome's 1/64px layout unit. Up, as Blink
/// snaps a text's width: an item as wide as its text holds it on one line.
/// Less a hair first, so float error doesn't take an exact width up a unit.
pub fn snapWidth(width: f64) f64 {
    return @ceil(width * 64 - 1e-6) / 64;
}

/// The text of parent's children on one line, measured as it's added.
pub fn LineText(comptime mode: ContentMode) type {
    return struct {
        parent: *Element,
        // Set up at the first text with content
        wrap: ?text_measure.LineWrap = null,

        const Self = @This();

        pub fn add(self: *Self, data: []const u8, owner: *Frame) void {
            if (self.wrap) |*w| {
                w.add(data);
                return;
            }
            if (isAllWhitespace(data)) {
                return;
            }
            const style_manager = &owner._style_manager;
            const white_space = style_manager.whiteSpace(self.parent);
            self.wrap = .{
                .line_width = textLineWidth(self.parent, mode, white_space, owner),
                .font_size = style_manager.computedFontSize(self.parent),
                .white_space = white_space,
            };
            self.wrap.?.add(data);
        }

        /// The text's width; the next line's text starts afresh.
        pub fn end(self: *Self) f64 {
            const w = self.wrap orelse return 0;
            self.wrap = .{ .line_width = w.line_width, .font_size = w.font_size, .white_space = w.white_space };
            return w.lines().width;
        }

        /// Whether a line has begun: end() keeps the style for the next one
        pub fn begun(self: *const Self) bool {
            const w = self.wrap orelse return false;
            return w.open or w.done.count != 0;
        }

        /// The text's width so far, with the space before what comes next.
        /// The line goes on: more text can follow.
        pub fn widthBefore(self: *const Self) f64 {
            const w = self.wrap orelse return 0;
            return w.lines().width + w.space;
        }
    };
}

/// Height flows up, top flows down. In the flow, a box is never above its
/// parent, nor above an earlier sibling. Offsets are cached from the parent's
/// top, so a height write moves only the siblings below it (see
/// LayoutMemo.heightWritten). A positioned box then moves from there (see
/// Anchor), along with its subtree.
pub fn boxTop(self: *Element, owner: *Frame) f64 {
    if (comptime lp.IS_DEBUG) {
        if (StyleManager.Oracle.top(owner)) |oracle| {
            return oracle.check("boxTop", self, boxTop, .{ self, owner });
        }
    }
    var top: f64 = 0;
    var el = self;
    while (true) {
        top += translateShift(el, .vertical, owner);
        if (Anchor.vertical(el, owner)) |anchor| {
            top += anchor.offset;
            el = anchor.base orelse return top;
            continue;
        }
        const parent = el.asNode().flatTreeParentElement(owner) orelse return top;
        top += boxOffset(el, parent, owner) + relativeShift(el, .vertical, owner);
        el = parent;
    }
}

/// Where the flow puts body in html: below the margins above it, its first
/// child's included when that one goes out of it
pub fn bodyOffset(body: *Element, owner: *Frame) f64 {
    const html = body.asNode().flatTreeParentElement(owner) orelse return 0;
    return boxOffset(body, html, owner);
}

/// The margin below body in html: its own, its last child's included when
/// that one goes out of it
pub fn bodyBottomMargin(body: *Element, owner: *Frame) f64 {
    return outerMargin(body, .bottom, owner).size();
}

/// The box's top, given its flat-tree parent and the parent's top (for walks
/// that already have them).
pub fn boxTopFrom(self: *Element, parent: ?*Element, parent_top: f64, owner: *Frame) f64 {
    const shift = translateShift(self, .vertical, owner);
    if (Anchor.vertical(self, owner)) |anchor| {
        const base = anchor.base orelse return anchor.offset + shift;
        return boxTop(base, owner) + anchor.offset + shift;
    }
    const p = parent orelse return shift;
    return parent_top + boxOffset(self, p, owner) + relativeShift(self, .vertical, owner) + shift;
}

/// boxTopFrom, for a walk that already read the box's position: one in the
/// flow has no anchor and no shift to look for.
pub fn boxTopAt(self: *Element, position: StyleManager.Position, parent: ?*Element, parent_top: f64, owner: *Frame) f64 {
    switch (position) {
        .static, .sticky => {
            const shift = translateShift(self, .vertical, owner);
            const p = parent orelse return shift;
            return parent_top + boxOffset(self, p, owner) + shift;
        },
        .relative, .absolute, .fixed => return boxTopFrom(self, parent, parent_top, owner),
    }
}

pub const Origin = struct {
    x: f64 = 0,
    y: f64 = 0,

    pub fn plus(self: Origin, other: Origin) Origin {
        return .{ .x = self.x + other.x, .y = self.y + other.y };
    }

    pub fn minus(self: Origin, other: Origin) Origin {
        return .{ .x = self.x - other.x, .y = self.y - other.y };
    }
};

/// How far a scroll container's scroll position moves the boxes it
/// contains. html and body scroll the viewport, which client coordinates
/// already account for.
pub fn ownScroll(self: *Element, owner: *Frame) Origin {
    const positions = &owner.page_group.element_scroll_positions;
    if (positions.count() == 0 or self.isRootContainer()) {
        return .{};
    }
    const position = positions.get(self) orelse return .{};
    return .{ .x = @floatFromInt(position.x), .y = @floatFromInt(position.y) };
}

/// How far the scroll containers `self` is in have moved its box from where
/// layout (boxOrigin) puts it. Layout, offsetTop and the scroll extents stay
/// unscrolled; client rects take this off. The rule is Document.hitTest's: a
/// box moves with the content of the box placing it, its parent, or its
/// containing block for an absolute box. A fixed box stays put.
pub fn scrollShift(self: *Element, owner: *Frame) Origin {
    if (owner.page_group.element_scroll_positions.count() == 0) {
        return .{};
    }
    const style_manager = &owner._style_manager;
    const first = placingBox(self, style_manager.position(self), owner) orelse return .{};
    // Kept for the last box read: reading every child of one walks once
    if (style_manager.layout_memo.shiftMemo(first)) |memo| {
        return .{ .x = memo.x, .y = memo.y };
    }
    var shift: Origin = .{};
    // Only the scroll of first or a box above it can move it, and most
    // boxes have none: a walk of pointers, where the placing walk reads
    // each box's style
    var buf: [max_scrollers]Scroller = undefined;
    if (scrollers(owner, &buf)) |list| {
        if (hasScrollerAt(first, list, owner) == false) {
            style_manager.layout_memo.setShiftMemo(first, 0, 0);
            return shift;
        }
    }
    var container: ?*Element = first;
    while (container) |el| {
        const by = ownScroll(el, owner);
        if ((by.x != 0 or by.y != 0) and style_manager.hasDisplayContents(el) == false) {
            shift = shift.plus(by);
        }
        container = placingBox(el, style_manager.position(el), owner);
    }
    style_manager.layout_memo.setShiftMemo(first, shift.x, shift.y);
    return shift;
}

// scrollWidth or scrollHeight of a box that isn't the root.
pub fn scrollSize(self: *Element, comptime axis: Element.Axis, owner: *Frame) f64 {
    if (comptime lp.IS_DEBUG) {
        if (StyleManager.Oracle.top(owner)) |oracle| {
            return oracle.check("scrollSize", self, scrollSize, .{ self, axis, owner });
        }
    }
    const padding = Edges.of(self, axis, true, owner).total - owner._style_manager.borderSum(self, axis);
    // From the padding box's corner, as the sizes are
    const reach = positionedReach(self, owner).minus(.{ .x = borderStart(self, .width, owner), .y = borderStart(self, .height, owner) });
    return switch (axis) {
        .width => @max(paddingBoxSize(self, .width, owner), contentWidth(self, .scrollable, owner) + padding, reach.x),
        .height => blk: {
            // A list box scrolls through its options, whatever its rows
            const select = self.is(Element.Html.Select);
            const content = if (select != null and select.?.isMenuList() == false) childrenHeight(self, owner) else contentHeight(self, owner);
            break :blk @max(paddingBoxSize(self, .height, owner), content + padding, reach.y);
        },
    };
}

// How far right and down from self's top-left the absolute boxes it holds
// reach. One that escapes to a containing block above self is in that box's
//  overflow.
fn positionedReach(self: *Element, owner: *Frame) Origin {
    const style_manager = &owner._style_manager;
    if (style_manager.layout_memo.reachMemo(self)) |memo| {
        return .{ .x = memo.x, .y = memo.y };
    }
    var reach: Origin = .{};
    var from: ?Origin = null;
    var walker: TreeWalker.FlatExcludeSelf = .init(self.asNode(), .{ .frame = owner });
    while (walker.next()) |node| {
        const el = node.is(Element) orelse continue;
        switch (style_manager.flowRole(el)) {
            .none => {
                walker.skipChildren();
                continue;
            },
            .out_of_flow => {},
            else => continue,
        }
        if (style_manager.hasDisplayContents(el)) {
            continue;
        }
        if (style_manager.position(el) == .fixed) {
            // it and what it holds are the viewport's
            walker.skipChildren();
            continue;
        }
        // Placed against its containing block on both axes: its offset from
        // that box is known without the walk to the document's origin
        const vertical = Anchor.vertical(el, owner);
        const horizontal = Anchor.horizontal(el, owner);
        if (vertical != null and horizontal != null and vertical.?.base != null and vertical.?.base == horizontal.?.base) {
            const block = vertical.?.base.?;
            const left = el.translateX(owner) + horizontal.?.offset;
            const top = translateShift(el, .vertical, owner) + vertical.?.offset;
            const far_x = left + boxWidth(el, owner);
            const far_y = top + boxHeight(el, owner);
            if (block == self) {
                reach.x = @max(reach.x, far_x);
                reach.y = @max(reach.y, far_y);
                continue;
            }
            // Inside its containing block, it reaches no further than that
            // box, which is in the flow or measured on its own
            if (left >= 0 and top >= 0 and far_x <= boxWidth(block, owner) and far_y <= boxHeight(block, owner)) {
                continue;
            }
        }
        const corner = boxOrigin(el, owner, owner);
        var right = corner.x + boxWidth(el, owner);
        var bottom = corner.y + boxHeight(el, owner);
        var block = style_manager.containingBlock(el);
        const inside = while (block) |box| : (block = style_manager.containingBlock(box)) {
            if (box == self) {
                break true;
            }
            const clips = style_manager.overflowClipAxes(box);
            if (clips.x or clips.y) {
                const clip = boxOrigin(box, owner, owner);
                if (clips.x) {
                    const start, const end = paddingSpan(box, .width, clip.x, owner);
                    right = std.math.clamp(right, start, end);
                }
                if (clips.y) {
                    const start, const end = paddingSpan(box, .height, clip.y, owner);
                    bottom = std.math.clamp(bottom, start, end);
                }
            }
        } else false;
        if (inside == false) {
            continue;
        }
        const start = from orelse boxOrigin(self, owner, owner);
        from = start;
        reach.x = @max(reach.x, right - start.x);
        reach.y = @max(reach.y, bottom - start.y);
    }
    style_manager.layout_memo.setReachMemo(self, reach.x, reach.y);
    return reach;
}

/// An element whose scroll position moves its content (see ownScroll).
pub const Scroller = struct {
    el: *Element,
    by: Origin,
};

pub const max_scrollers = 8;

/// The scrollers of `owner`'s page, into `buf`; null when there are more
/// than it holds. A page scrolls few elements: comparing a box with each is
/// cheaper than looking it up.
pub fn scrollers(owner: *Frame, buf: *[max_scrollers]Scroller) ?[]const Scroller {
    var len: usize = 0;
    var it = owner.page_group.element_scroll_positions.iterator();
    while (it.next()) |entry| {
        const position = entry.value_ptr;
        if ((position.x == 0 and position.y == 0) or entry.key_ptr.*.isRootContainer()) {
            continue;
        }
        if (len == buf.len) {
            return null;
        }
        buf[len] = .{ .el = entry.key_ptr.*, .by = .{ .x = @floatFromInt(position.x), .y = @floatFromInt(position.y) } };
        len += 1;
    }
    return buf[0..len];
}

/// `el`'s scroll in `list`, null when it has none
pub fn scrollerIn(list: []const Scroller, el: *Element) ?Origin {
    for (list) |scroller| {
        if (scroller.el == el) {
            return scroller.by;
        }
    }
    return null;
}

// Whether one of `list` is `el` or a flat-tree ancestor of it: every box
// that places it is (see placingBox)
fn hasScrollerAt(el: *Element, list: []const Scroller, owner: *Frame) bool {
    if (list.len == 0) {
        return false;
    }
    var at: ?*Element = el;
    while (at) |box| : (at = box.asNode().flatTreeParentElement(owner)) {
        if (scrollerIn(list, box) != null) {
            return true;
        }
    }
    return false;
}

/// The box whose content holds `el`, so whose scroll moves it (see
/// scrollShift). `position` is el's. Not StyleManager.hitFacts: another
/// caller of it would take it out of line in Document.hitTest.
pub fn placingBox(el: *Element, position: StyleManager.Position, owner: *Frame) ?*Element {
    return switch (position) {
        .fixed => null,
        .absolute => owner._style_manager.containingBlock(el),
        .static, .relative, .sticky => el.asNode().flatTreeParentElement(owner),
    };
}

/// The box's top-left in document coordinates: boxTop and
/// Element.horizontalPosition in one walk up, reading each box's style once.
/// Its parent's origin is kept (StyleManager.originMemo), so reading every
/// child of one parent walks the ancestors once.
pub fn boxOrigin(self: *Element, owner: *Frame, frame: *Frame) Origin {
    if (comptime lp.IS_DEBUG) {
        if (StyleManager.Oracle.top(owner)) |oracle| {
            return oracle.check("boxOrigin", self, boxOrigin, .{ self, owner, frame });
        }
    }
    return placedOrigin(self, owner, frame).origin;
}

/// boxOrigin without what transforms moved it by, its ancestors' included:
/// offsetTop and offsetLeft ignore them (CSSOM View §7).
pub fn untransformedOrigin(self: *Element, owner: *Frame, frame: *Frame) Origin {
    if (comptime lp.IS_DEBUG) {
        if (StyleManager.Oracle.top(owner)) |oracle| {
            return oracle.check("untransformedOrigin", self, untransformedOrigin, .{ self, owner, frame });
        }
    }
    const placed = placedOrigin(self, owner, frame);
    return placed.origin.minus(placed.moved);
}

const PlacedOrigin = struct {
    origin: Origin = .{},
    // How much of it transforms put in
    moved: Origin = .{},

    fn plus(self: PlacedOrigin, other: PlacedOrigin) PlacedOrigin {
        return .{ .origin = self.origin.plus(other.origin), .moved = self.moved.plus(other.moved) };
    }
};

fn placedOrigin(self: *Element, owner: *Frame, frame: *Frame) PlacedOrigin {
    const style_manager = &owner._style_manager;
    const own = originStep(self, self, owner, frame);
    var next = own.up orelse return own.delta;
    if (style_manager.layout_memo.originMemo(next)) |memo| {
        return own.delta.plus(.{ .origin = memo.origin, .moved = memo.moved });
    }
    const memo_el = next;
    var rest: PlacedOrigin = .{};
    while (true) {
        const step = originStep(next, self, owner, frame);
        rest = rest.plus(step.delta);
        next = step.up orelse break;
    }
    style_manager.layout_memo.setOriginMemo(memo_el, rest.origin, rest.moved);
    return own.delta.plus(rest);
}

const OriginStep = struct {
    delta: PlacedOrigin,
    // where the walk goes on, both axes; null when delta is the rest of it
    up: ?*Element,
};

// el's top-left from the box the walk goes on to: its parent's, or its
// containing block's for a box positioned on both axes. A box positioned on
// one axis only goes on to a different box on each: the rest of the walk is
// then each axis' own.
fn originStep(el: *Element, self: *Element, owner: *Frame, frame: *Frame) OriginStep {
    const style_manager = &owner._style_manager;
    var delta: Origin = .{};
    switch (style_manager.position(el)) {
        .static, .sticky => {},
        .relative => {
            delta.x = relativeShift(el, .horizontal, owner);
            delta.y = relativeShift(el, .vertical, owner);
        },
        .absolute, .fixed => {
            const vertical = Anchor.vertical(el, owner);
            const horizontal = Anchor.horizontal(el, owner);
            if (vertical != null and horizontal != null) {
                // Both against its containing block
                const moved: Origin = if (style_manager.mayTranslate(el)) translateShifts(el, owner) else .{};
                return .{
                    .delta = .{ .origin = moved.plus(.{ .x = horizontal.?.offset, .y = vertical.?.offset }), .moved = moved },
                    .up = vertical.?.base,
                };
            }
            if (vertical != null or horizontal != null) {
                return .{
                    .delta = .{
                        .origin = .{ .x = el.horizontalPosition(frame), .y = boxTop(el, owner) },
                        .moved = .{ .x = movedBy(el, .horizontal, owner), .y = movedBy(el, .vertical, owner) },
                    },
                    .up = null,
                };
            }
        },
    }
    const moved: Origin = if (style_manager.mayTranslate(el)) translateShifts(el, owner) else .{};
    delta = delta.plus(moved);
    delta.x += marginOn(el, .left, owner);

    const place = style_manager.placeOf(el);
    const parent = place.parent orelse return .{ .delta = .{ .origin = delta, .moved = moved }, .up = null };
    delta.y += boxOffset(el, parent, owner);
    delta.x += contentStart(parent, .width, owner);
    if (place.alongside == .grid) {
        delta.x += gridItemLeft(el, parent, owner);
    } else if (place.alongside == .float) {
        delta.x += floatLeft(el, parent, owner);
    } else if (Element.LineCursor.Mode.from(place.alongside)) |mode| {
        if (el == self) {
            // Its own line is the one a caller reads child after child; an
            // ancestor's would take the one slot from it
            delta.x += Element.LineCursor.resumed(parent.asNode(), mode, el.asNode(), owner, frame);
        } else {
            var cursor: Element.LineCursor = .init(parent.asNode(), mode, frame);
            delta.x += cursor.offsetOf(el.asNode(), owner);
        }
    }
    return .{ .delta = .{ .origin = delta, .moved = moved }, .up = parent };
}

// How far the transforms of el and of the boxes that place it on the axis
// (see boxTop) move it
fn movedBy(self: *Element, comptime axis: Axis, owner: *Frame) f64 {
    var moved: f64 = 0;
    var current: ?*Element = self;
    while (current) |el| {
        moved += translateShift(el, axis, owner);
        const anchor = switch (axis) {
            .vertical => Anchor.vertical(el, owner),
            .horizontal => Anchor.horizontal(el, owner),
        };
        current = if (anchor) |a| a.base else el.asNode().flatTreeParentElement(owner);
    }
    return moved;
}

pub const Axis = enum { vertical, horizontal };

/// Where an absolutely positioned or fixed box with an inset on the axis
/// sits: offset from its containing block's edge (base), or from the
/// document's when base is null. It takes no room in the flow, so nothing
/// else moves with it but its subtree. Without an inset it stays where the
/// flow put it.
pub const Anchor = struct {
    offset: f64,
    base: ?*Element,

    pub fn vertical(el: *Element, owner: *Frame) ?Anchor {
        return anchor(el, .vertical, owner);
    }

    pub fn horizontal(el: *Element, owner: *Frame) ?Anchor {
        return anchor(el, .horizontal, owner);
    }

    fn anchor(el: *Element, comptime axis: Axis, owner: *Frame) ?Anchor {
        const style_manager = &owner._style_manager;
        const position = style_manager.boxPosition(el);
        if (position != .absolute and position != .fixed) {
            return null;
        }
        const start, const end = switch (axis) {
            .vertical => style_manager.insets(el, .top, .bottom),
            .horizontal => style_manager.insets(el, .left, .right),
        };
        if (start == null and end == null) {
            return null;
        }

        const base = style_manager.containingBlock(el);
        var offset = if (start) |s|
            resolveInset(s, base, axis, owner)
        else
            containingSize(base, axis, owner) - resolveInset(end.?, base, axis, owner) - boxSize(el, axis, owner);
        if (axis == .vertical) {
            // Its margin box is what the inset places
            const top, const bottom = blockMargins(el, owner);
            if (start == null) {
                offset -= bottom;
            } else if (end != null and style_manager.margin(el, .top) == .auto) {
                // Pinned on both sides: an auto margin takes what its height
                // leaves between them, below 0 when it's taller (unlike the
                // horizontal axis, CSS 2 §10.6.4)
                const free = containingSize(base, axis, owner) - offset - resolveInset(end.?, base, axis, owner) - boxSize(el, axis, owner);
                offset += if (style_manager.margin(el, .bottom) == .auto) free / 2 else free - bottom;
            } else {
                offset += top;
            }
        } else {
            // Its margin box is what the inset places
            if (start == null) {
                offset -= marginOn(el, .right, owner);
            } else if (end != null and style_manager.margin(el, .left) == .auto) {
                // Pinned on both sides: an auto margin takes what its width
                // leaves between them
                const containing = containingSize(base, axis, owner);
                const free = containing - offset - resolveInset(end.?, base, axis, owner) - boxSize(el, axis, owner);
                offset += autoMarginShare(el, free, containing, owner);
            } else {
                offset += marginOn(el, .left, owner);
            }
        }

        if (base) |b| {
            // The insets are from its padding box
            offset += borderStart(b, if (axis == .vertical) .height else .width, owner);
        }

        if (position == .fixed) {
            // against the viewport, wherever it's scrolled to
            const window = owner.window;
            offset += @floatFromInt(if (axis == .vertical) window.getScrollY() else window.getScrollX());
        }
        return .{ .offset = offset, .base = base };
    }
};

/// How far a transform's translations or the translate property move el on
/// the axis: a percentage is of its own border box. Like a relative shift,
/// it moves the box and its subtree, never the boxes around it.
pub inline fn translateShift(el: *Element, comptime axis: Axis, owner: *Frame) f64 {
    if (owner._style_manager.mayTranslate(el) == false) {
        return 0;
    }
    const shift = translateShifts(el, owner);
    return switch (axis) {
        .horizontal => shift.x,
        .vertical => shift.y,
    };
}

// translateShift on both axes, from one read
noinline fn translateShifts(el: *Element, owner: *Frame) Origin {
    const shift = owner._style_manager.translation(el) orelse return .{};
    if (owner._style_manager.flowsThrough(el)) {
        return .{};
    }
    return .{
        .x = if (shift[0].fraction == 0) shift[0].px else shift[0].of(boxSize(el, .horizontal, owner)),
        .y = if (shift[1].fraction == 0) shift[1].px else shift[1].of(boxSize(el, .vertical, owner)),
    };
}

/// How far a relatively positioned box moves from where the flow put it
pub fn relativeShift(el: *Element, comptime axis: Axis, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    if (style_manager.boxPosition(el) != .relative) {
        return 0;
    }
    const start, const end = switch (axis) {
        .vertical => style_manager.insets(el, .top, .bottom),
        .horizontal => style_manager.insets(el, .left, .right),
    };
    if (relativeInset(el, start, axis, owner)) |s| {
        return s;
    }
    if (relativeInset(el, end, axis, owner)) |e| {
        return -e;
    }
    return 0;
}

// A relatively positioned box's inset in px.
fn relativeInset(el: *Element, length: ?StyleManager.BoxLength, comptime axis: Axis, owner: *Frame) ?f64 {
    return switch (length orelse return null) {
        .px => |px| px,
        .percent => |percent| percent.of(insetBase(el, axis, owner) orelse return null),
    };
}

/// A positioned box's percentage inset for a given axis.
pub fn insetBase(el: *Element, comptime axis: Axis, owner: *Frame) ?f64 {
    const style_manager = &owner._style_manager;
    switch (style_manager.position(el)) {
        .static => return null,
        .sticky, .fixed => return containingSize(null, axis, owner),
        .absolute => return containingSize(style_manager.containingBlock(el), axis, owner),
        .relative => {
            if (axis == .horizontal) {
                return containingBlockWidth(el, owner);
            }
            const base = style_manager.containingBlock(el) orelse return containingSize(null, axis, owner);
            return definiteInnerHeight(el, base, .percent, owner);
        },
    }
}

/// Where an absolutely positioned or fixed box's margin box sits on the
/// axis, as the start and end insets that place it there: from its
/// containing block's padding box, the viewport's for a fixed one.
pub fn placedInsets(el: *Element, comptime axis: Axis, owner: *Frame) [2]f64 {
    const style_manager = &owner._style_manager;
    const base = style_manager.containingBlock(el);
    var start = switch (axis) {
        .vertical => boxTop(el, owner) - translateShift(el, .vertical, owner) - if (base) |b| boxTop(b, owner) else 0,
        .horizontal => el.horizontalPositionIn(base, owner) - translateShift(el, .horizontal, owner),
    };
    if (base) |b| {
        start -= borderStart(b, if (axis == .vertical) .height else .width, owner);
    }
    if (style_manager.position(el) == .fixed) {
        // the viewport, wherever it's scrolled to
        const window = owner.window;
        start -= @floatFromInt(if (axis == .vertical) window.getScrollY() else window.getScrollX());
    }
    const size = switch (axis) {
        .vertical => blk: {
            const top, const bottom = blockMargins(el, owner);
            start -= top;
            break :blk top + boxHeight(el, owner) + bottom;
        },
        .horizontal => blk: {
            const left = marginOn(el, .left, owner);
            start -= left;
            break :blk left + boxWidth(el, owner) + marginOn(el, .right, owner);
        },
    };
    return .{ start, containingSize(base, axis, owner) - start - size };
}

fn resolveInset(length: StyleManager.BoxLength, base: ?*Element, comptime axis: Axis, owner: *Frame) f64 {
    return switch (length) {
        .px => |px| px,
        .percent => |percent| percent.of(containingSize(base, axis, owner)),
    };
}

// The containing block's padding box's size on the axis; the viewport's for null
fn containingSize(base: ?*Element, comptime axis: Axis, owner: *Frame) f64 {
    if (base) |b| {
        return paddingBoxSize(b, if (axis == .vertical) .height else .width, owner);
    }
    const viewport = owner.getViewport();
    return @floatFromInt(if (axis == .vertical) viewport.height else viewport.width);
}

fn boxSize(el: *Element, comptime axis: Axis, owner: *Frame) f64 {
    return switch (axis) {
        .vertical => boxHeight(el, owner),
        .horizontal => boxWidth(el, owner),
    };
}

// The box's top, from its parent's top: inside the parent's padding, where
// the flow puts it. Caches every sibling's up to it: an offset needs only the
// heights before it, and going on would measure self's subtree and everything
// after it (for body, the whole document). What's cached includes the
// padding, which a padding change drops along with the offsets.
fn boxOffset(self: *Element, parent: *Element, owner: *Frame) f64 {
    if (owner._style_manager.layout_memo.getCachedPlacement(self, parent)) |placement| {
        if (placement.column & cross_shifted != 0 and placement.column != Flow.beside_floats) {
            return placement.offset + crossShift(self, owner);
        }
        if (placement.column == main_shifted) {
            return placement.offset + mainShift(self, parent, owner);
        }
        return placement.offset;
    }
    return placeOffset(self, parent, owner);
}

// The column of a flex column's item that its free space moves from its
// cached offset, by mainShift: that follows the heights of the items after
// it too, which an offset doesn't (see LayoutMemo.heightWritten).
const main_shifted: u16 = 1 << 13;

// Whether a flex column's free space moves el, an item placed in its flow:
// justify-content moves them all, an auto margin the items below it.
// `auto_above` is whether one is above el, then above the item after it.
fn columnShifts(el: *Element, role: StyleManager.FlowRole, justify: StyleManager.Justify, auto_above: *bool, style_manager: *StyleManager) bool {
    switch (role) {
        .none => return false,
        // Placed as if it were the column's only item (see mainShift)
        .out_of_flow => return justify != .start,
        else => {},
    }
    const autos = style_manager.autoBlockMargins(el);
    const shifts = justify != .flex_start or auto_above.* or autos.top;
    auto_above.* = auto_above.* or autos.top or autos.bottom;
    return shifts;
}

fn generatedAutoMargins(column: *Element, comptime side: @EnumLiteral(), style_manager: *StyleManager) f64 {
    const box = style_manager.generatedItem(column, side) orelse return 0;
    return box.auto_margins.count();
}

// How far down a flex column's free space moves an item from where its flow
// stacks it: its items' auto margins take it in equal shares, else
// justify-content places it (CSS Flexbox 1 §8.1, §8.2). An out-of-flow
// child is placed as if it were the column's only item (§4.1).
noinline fn mainShift(self: *Element, column: *Element, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    const justify = style_manager.flexColumnJustify(column) orelse return 0;
    const inner = innerHeight(column, owner);
    if (style_manager.isOutOfFlow(self)) {
        const above, const below = blockMargins(self, owner);
        const free = inner - above - boxHeight(self, owner) - below;
        return switch (justify) {
            .flex_start, .space_between => 0,
            .center, .space_around, .space_evenly => free / 2,
            .flex_end => free,
            .start, .end, .left, .right => unreachable, // see flexColumnJustify
        };
    }
    const free = inner - contentHeight(column, owner);
    if (free <= 0) {
        // Auto margins take none of an overflow, and the space-* values fall
        // back to the start
        return switch (justify) {
            .center => free / 2,
            .flex_end => free,
            else => 0,
        };
    }
    var count: f64 = 0;
    var before: f64 = 0;
    var autos: f64 = 0;
    var autos_above: f64 = 0;
    // Every item asks: those before self in their order are counted, not sorted
    const order = style_manager.itemOrder(self);
    var past = false;
    var items: Items(.{ .through = true, .text = .height, .generated = true }) = .init(column, owner);
    while (items.next(owner)) |item| {
        const margins: StyleManager.AutoBlockMargins, const item_order: i32 = switch (item) {
            .wrapper => continue,
            .generated => |box| .{ box.auto_margins, 0 },
            .el => |el| .{ style_manager.autoBlockMargins(el), style_manager.itemOrder(el) },
            .text => .{ .{}, 0 },
            .other => comptime unreachable,
        };
        count += 1;
        autos += margins.count();
        if (item == .el and item.el == self) {
            past = true;
            autos_above += @floatFromInt(@intFromBool(margins.top));
        } else if (item_order < order or (item_order == order and past == false)) {
            before += 1;
            autos_above += margins.count();
        }
    }
    if (autos > 0) {
        return free * autos_above / autos;
    }
    return switch (justify) {
        .flex_start => 0,
        .center => free / 2,
        .flex_end => free,
        .space_between => if (count > 1) free * before / (count - 1) else 0,
        .space_around => free * (before + 0.5) / count,
        .space_evenly => free * (before + 1) / (count + 1),
        .start, .end, .left, .right => unreachable, // see flexColumnJustify
    };
}

// The column of a wrapping row's item (see walkWrapped) that its line's
// alignment moves from its cached offset, by crossShift: that follows the
// heights of the items after it too, which an offset doesn't (see
// LayoutMemo.heightWritten).
const cross_shifted: u16 = 1 << 14;

// How far down a flex row's alignment, or its own auto margins, move an item
// from the top of the row, or of its line. Up, when it's the larger.
noinline fn crossShift(self: *Element, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    const place = style_manager.crossPlace(self) orelse return 0;
    // An out-of-flow child is placed as if it were the row's only item
    const space = if (style_manager.isGrid(place.row))
        areaHeight(self, place.row, hasRows(place.row, owner), owner) orelse return 0
    else if (place.wraps and style_manager.isOutOfFlow(self) == false)
        wrappedLineHeight(self, place.row, owner) orelse return 0
    else
        innerHeight(place.row, owner);
    return alignedIn(self, space, &place, owner);
}

// How far below the top of `space` an item goes
fn alignedIn(self: *Element, space: f64, place: *const StyleManager.CrossPlace, owner: *Frame) f64 {
    const above, const below = blockMargins(self, owner);
    const free = space - above - boxHeight(self, owner) - below;
    if (free < 0 and place.safe) {
        return 0;
    }
    return free * place.above;
}

// noinline: we want boxOffset to be inlined where possible
noinline fn placeOffset(self: *Element, parent: *Element, owner: *Frame) f64 {
    if (throughBox(parent, owner)) |box| {
        // The box's flow places it
        return boxOffset(self, box, owner) - boxOffset(parent, box, owner);
    }
    const placed = placeChild(self, parent, owner);
    return if (placed.crosses) placed.offset + crossShift(self, owner) else placed.offset;
}

// The box in whose block flow or grid, or on whose lines (a wrapping flex row), a
// "display: contents" element's children go, in its place.
fn throughBox(el: *Element, owner: *Frame) ?*Element {
    const style_manager = &owner._style_manager;
    if (style_manager.flowsThrough(el) == false) {
        return null;
    }
    const box = style_manager.boxParent(el) orelse return null;
    return if (style_manager.childFlow(box) != .row or style_manager.flexWraps(box)) box else null;
}

/// The node after `node` in `parent`'s block flow: into a display: contents
/// element (`through`), and back out past its last child
pub fn flowNext(node: *Node, parent: *Element, through: bool, owner: *Frame) ?*Node {
    if (through) {
        if (node.flatFirstChild(owner)) |child| {
            return child;
        }
    }
    var current = node;
    while (true) {
        if (current.flatNextSibling(owner)) |next| {
            return next;
        }
        const up = current.flatParent(owner) orelse return null;
        if (up == parent.asNode()) {
            return null;
        }
        current = up;
    }
}

const FlowStep = struct {
    out: bool,
    node: *Node,
};

fn flowPrevious(node: *Node, parent: *Element) ?FlowStep {
    if (node.previousSibling()) |previous| {
        return .{ .node = previous, .out = false };
    }
    const up = node._parent orelse return null;
    if (up == parent.asNode() or up.is(Element) == null) {
        return null;
    }
    return .{ .node = up, .out = true };
}

/// A float's left edge, its margin's, from its parent's content left (see
/// Floats). Not cached: the walk to it places the floats before it. parent
/// is the one whose flow it's in (see StyleManager.Place).
pub fn floatLeft(self: *Element, parent: *Element, owner: *Frame) f64 {
    return placeChild(self, parent, owner).left;
}

const Placed = struct {
    offset: f64,
    // A float's, see floatLeft
    left: f64 = 0,
    // Whether crossShift is still to add, for a grid's item
    crosses: bool = false,
};

// boxOffset, by the walk: caches the offsets it places on the way
fn placeChild(self: *Element, parent: *Element, owner: *Frame) Placed {
    const style_manager = &owner._style_manager;
    const fill = StyleManager.fill_check.enter(style_manager);
    defer StyleManager.fill_check.exit(fill);

    const start = contentStart(parent, .height, owner);
    var flow: Flow = .of(parent, owner);
    if (flow.ofGrid(owner) and hasRows(parent, owner)) {
        return .{ .offset = placeInCells(self, parent, start, owner) };
    }
    if (flow.mode == .row) {
        if (style_manager.flexWraps(parent)) {
            if (walkWrapped(self, parent, false, owner)) |item| {
                return .{ .offset = item.offset + crossShift(self, owner) };
            }
            return .{ .offset = start };
        }
        // A row's children are all placed from its content's top, below their
        // own top margin (see Flow.at): nothing to stack, so nothing to cache.
        return .{ .offset = start + blockMargins(self, owner)[0] + crossShift(self, owner) };
    }
    if (flow.ordered) {
        return placeOrdered(self, parent, &flow, start, owner);
    }

    var next = parent.asNode().flatFirstChild(owner);
    // How many children, from the first, have their offset cached. A failed
    // cache ends it, so a cached prefix never has a hole.
    var position: u32 = 0;
    var placed: u32 = 0;
    // A flex column's justify-content (a block flow whose margins don't
    // collapse), and whether an item's auto margin is above the next one
    // (see columnShifts)
    const justify = if (flow.mode == .block and flow.collapses == false) style_manager.flexColumnJustify(parent) else null;
    var auto_above = if (justify != null) generatedAutoMargins(parent, .before, style_manager) != 0 else false;
    // Whether the walk started within a line: it doesn't know its height
    var within_line = false;
    const resume_point = switch (flow.mode) {
        .grid => gridResumePoint(self, parent, owner),
        else => resumePoint(self, parent, flow.gap, owner),
    };
    if (resume_point) |point| {
        // From cached offsets, which include the padding
        flow.offset = point.offset - start;
        flow.line = 0;
        flow.column = 0;
        flow.margin = .{};
        flow.pend(point.margin);
        next = point.next;
        position = point.position;
        within_line = point.within_line;
        // The siblings replayed up to there keep the offsets they have
        placed = style_manager.layout_memo.getCachedPlaced(parent);
        if (justify != null) {
            if (point.below) |below| {
                const marked = if (style_manager.layout_memo.getCachedPlacement(below, parent)) |p| p.column == main_shifted else false;
                auto_above = marked or style_manager.autoBlockMargins(below).bottom;
            }
        }
    }
    if (style_manager.layout_memo.flowResume(parent)) |saved| {
        if (saved.position > position and saved.reaches(self, parent, owner)) {
            within_line = false;
            flow = saved.flow;
            next = saved.el.asNode();
            position = saved.position;
            placed = style_manager.layout_memo.getCachedPlaced(parent);
        }
    }
    defer style_manager.layout_memo.setCachePlaced(parent, placed);

    var keeps_newlines: ?bool = null;
    var line_height: ?f64 = null;
    // Whether next goes into the node (see flowNext)
    var through = false;
    // The text before the next item, in a flex column or a grid
    const has_items = flow.mode != .block or flow.collapses == false;
    var item_text: StackedText = .{ .container = parent, .grid = if (flow.mode == .grid) &flow else null };
    while (next) |node| : (next = flowNext(node, parent, through, owner)) {
        through = false;
        const el = node.is(Element) orelse {
            if (node.is(Node.CData.Text)) |text| {
                if (has_items) {
                    item_text.add(node, text.ownData(), owner);
                    continue;
                }
                var lines: ForcedLines = .init(text.ownData(), parent, &keeps_newlines, owner);
                _ = lines.next();
                while (lines.next()) |_| {
                    const h = line_height orelse textLineHeight(parent, owner);
                    line_height = h;
                    flow.breakLine(h);
                }
            }
            continue;
        };
        if (comptime lp.IS_TEST) {
            style_manager.offset_steps += 1;
        }
        const role = style_manager.flowRole(el);
        // A display: contents element's role is .line
        if (role == .line and style_manager.flowsThrough(el)) {
            // No box: its children go on in this flow. Its offset is where
            // they start, which theirs are kept from (see boxOffset).
            through = true;
            style_manager.layout_memo.setWalksThrough(parent);
            const offset = start + flow.offset;
            if (placed == position and style_manager.layout_memo.setCacheOffset(el, position, offset, 0)) {
                placed += 1;
            }
            position += 1;
            if (el == self) {
                return .{ .offset = offset };
            }
            continue;
        }
        if (has_items and item_text.wrap != null and role != .none and role != .out_of_flow) {
            flow.passText(item_text.end());
        }
        if (el == self and position <= placed and within_line == false and flow.floats.len != 0 and flow.floats.bottom() > flow.offset) {
            // Reading the siblings after it goes on from here, once its
            // offset is cached (see StyleManager.flowResume)
            style_manager.layout_memo.setFlowResume(.{ .parent = parent, .el = el, .position = position, .flow = flow });
        }
        const at = flow.at(el, role, owner);
        // A flex column's out-of-flow child is placed as if it were the only
        // item (CSS Flexbox 1 §4.1): from the top, not below the items before
        const offset = start + if (justify != null and role == .out_of_flow) blockMargins(el, owner)[0] else at;
        const shifts = if (justify) |j| columnShifts(el, role, j, &auto_above, style_manager) else false;
        var crosses = false;
        if (flow.mode == .grid and role != .none and role != .out_of_flow) {
            crosses = if (placed == position) cacheInGrid(el, position, offset, flow.columnOf(el), &placed, owner) else crossesInGrid(el, .unknown, owner);
        } else if (placed == position) {
            const cached = style_manager.layout_memo.setCacheOffset(el, position, offset, if (shifts) main_shifted else flow.columnOf(el));
            if (cached) {
                placed += 1;
            }
        }
        position += 1;
        if (el == self) {
            if (shifts) {
                return .{ .offset = offset + mainShift(el, parent, owner) };
            }
            if (crosses) {
                // By its caller: its row's height is found from what's placed
                // here, which isn't remembered until this returns
                return .{ .offset = offset, .crosses = true };
            }
            const float = flow.float orelse return .{ .offset = offset };
            if (float.el != el) {
                return .{ .offset = offset };
            }
            return .{ .offset = offset, .left = float.rect.left - flow.containing(owner).origin };
        }
        flow.advance(el, role, owner);
    }
    return .{ .offset = 0 };
}

// placeChild in a flex column whose items have an `order`: caches the
// offsets of all its children (see LayoutMemo.Entry.ordered).
noinline fn placeOrdered(self: *Element, parent: *Element, flow: *Flow, start: f64, owner: *Frame) Placed {
    const style_manager = &owner._style_manager;
    const justify = style_manager.flexColumnJustify(parent);
    var auto_above = false;
    var result: Placed = .{ .offset = 0 };
    var shifted = false;
    var placed: u32 = 0;
    var items: Items(.{ .through = true, .text = .height, .generated = true, .others = true, .order = true }) = .init(parent, owner);
    while (items.next(owner)) |item| {
        const el = switch (item) {
            .text => |text| {
                flow.passText(text.size);
                continue;
            },
            .el, .wrapper, .other => |el| el,
            .generated => |box| {
                flow.passGenerated(&box, outerOf(parent, box, owner));
                auto_above = auto_above or box.auto_margins.count() != 0;
                continue;
            },
        };
        const role = style_manager.flowRole(el);
        var shifts = false;
        const offset = start + if (item == .wrapper) blk: {
            style_manager.layout_memo.setWalksThrough(parent);
            break :blk flow.offset;
        } else blk: {
            if (justify) |j| {
                shifts = columnShifts(el, role, j, &auto_above, style_manager);
                if (role == .out_of_flow) {
                    break :blk blockMargins(el, owner)[0];
                }
            }
            break :blk flow.at(el, role, owner);
        };
        if (style_manager.layout_memo.setCacheOffset(el, placed, offset, if (shifts) main_shifted else flow.columnOf(el))) {
            placed += 1;
        }
        if (el == self) {
            result.offset = offset;
            shifted = shifts;
        }
        if (item == .el) {
            flow.advance(el, role, owner);
        }
    }
    style_manager.layout_memo.setCachePlaced(parent, placed);
    if (shifted) {
        result.offset += mainShift(self, parent, owner);
    }
    return result;
}

/// Where a walk of a block flow stopped, a float beside it: no offset there is
/// a ResumePoint (see Flow.beside_floats), so reading the siblings after it
/// would otherwise replay every float from the first. Kept by StyleManager,
/// one parent only.
pub const FlowResume = struct {
    parent: *Element,
    el: *Element, // the first sibling to place
    position: u32, // its index among the parent's element children
    flow: Flow, // the flow's state before it

    // Whether `el` is `next` or a sibling after it: its offset, cached, has
    // a position at or past it; one not cached is past every cached one
    fn reaches(self: *const FlowResume, el: *Element, parent: *Element, owner: *Frame) bool {
        const placement = owner._style_manager.layout_memo.getCachedPlacement(el, parent) orelse return true;
        return placement.position >= self.position;
    }
};

// Where boxOffset's walk can start instead of at the parent's first child.
const ResumePoint = struct {
    next: ?*Node, // the first sibling to place
    position: u32, // its index among the parent's element children
    offset: f64, // Flow.offset there, the line empty
    margin: Collapsed = .{}, // the bottom margin of the block it's below (see Flow.pend)
    below: ?*Element = null, // that block
    within_line: bool = false, // after a box of the line `next` is on
};

// The nearest sibling before self whose cached offset gives the flow's state
// after it, so reading a parent's children in order, or one just appended,
// doesn't stack them all again. Null to start from the first child. `gap` is
// the flow's (see Flow.gap).
fn resumePoint(self: *Element, parent: *Element, gap: f64, owner: *Frame) ?ResumePoint {
    const style_manager = &owner._style_manager;
    if (style_manager.layout_memo.getCachedPlaced(parent) == 0) {
        return null;
    }

    const self_node = self.asNode();
    if (self_node._flags.assigned_slot or self_node.isOutsideFlatTree()) {
        // Slotted nodes aren't DOM siblings, the others aren't laid out
        return null;
    }

    const in_wrapper = if (self_node._parent) |up| up != parent.asNode() and up.is(Element) != null else false;
    if (in_wrapper or style_manager.layout_memo.walksThrough(parent)) {
        return resumeWalk(true, self, parent, gap, owner);
    }

    return resumeWalk(false, self, parent, gap, owner);
}

fn resumeWalk(comptime through: bool, self: *Element, parent: *Element, gap: f64, owner: *Frame) ?ResumePoint {
    const style_manager = &owner._style_manager;
    const self_node = self.asNode();

    // A line-level box sits at its line's top whatever the line's height, so
    // the line-level sibling right before it is enough: Flow.at puts that one
    // at the line's top too, below its top margin. One the flow doesn't place
    // isn't: it sits above the margin the block before it left (Flow.at).
    // A preserved newline between them puts them on different lines.
    var adjacent = style_manager.flowRole(self) != .block;
    // A <br> ends the line before self's (or one further up): its cached
    // offset is that line's top, which a walk from the line's first box
    // starts at. That box comes after the break before it, so self's line
    // isn't measured again by every read along it.
    var line_top: ?f64 = null;
    var keeps_newlines: ?bool = null;
    // The node before, and (through) whether the walk came out of it (see
    // flowPrevious), for the one after it
    var previous: ?*Node = null;
    var out = false;
    var next_previous: ?*Node = null;
    var next_out = false;
    if (through) {
        const step = flowPrevious(self_node, parent);
        previous = if (step) |st| st.node else null;
        out = if (step) |st| st.out else false;
    } else {
        previous = self_node.previousSibling();
    }
    while (previous) |node| : ({
        previous = if (through) next_previous else node.previousSibling();
        out = next_out;
    }) {
        if (through) {
            const step = flowPrevious(node, parent);
            next_previous = if (step) |st| st.node else null;
            next_out = if (step) |st| st.out else false;
        }
        const el = node.is(Element) orelse {
            if (adjacent or line_top != null) {
                if (node.is(Node.CData.Text)) |text| {
                    var lines: ForcedLines = .init(text.ownData(), parent, &keeps_newlines, owner);
                    _ = lines.next();
                    if (lines.next() != null) {
                        // The line the break ends doesn't start after it
                        adjacent = false;
                        line_top = null;
                    }
                }
            }
            continue;
        };
        const role = style_manager.flowRole(el);
        if (through and role == .line and style_manager.flowsThrough(el)) {
            // No box: its children are the flow's. From after it, on to its
            // last child, where the DOM is the flat tree; from its first
            // child, on before it.
            if (out == false) {
                if (el._flags.shadow_host or node.is(Element.Html.Slot) != null) {
                    return null;
                }
                if (node.lastChild()) |last| {
                    next_previous = last;
                    next_out = false;
                }
            }
            continue;
        }
        switch (role) {
            // A float is replayed: the flow after it holds it
            .none, .out_of_flow, .float => continue,
            .line_break => {
                adjacent = false;
                const placement = style_manager.layout_memo.getCachedPlacement(el, parent) orelse {
                    line_top = null;
                    continue;
                };
                if (line_top) |top| {
                    // The line between the two starts after this break,
                    // which no float reaches below
                    if (placement.column != Flow.beside_floats) {
                        return .{ .next = if (through) flowNext(node, parent, false, owner) else node.nextSibling(), .position = placement.position + 1, .offset = top };
                    }
                }
                line_top = placement.offset - blockMargins(el, owner)[0];
                continue;
            },
            .line => {
                if (adjacent) {
                    if (style_manager.layout_memo.getCachedPlacement(el, parent)) |placement| {
                        if (placement.column != Flow.beside_floats) {
                            return .{ .next = if (through) flowNext(node, parent, false, owner) else node.nextSibling(), .position = placement.position + 1, .offset = placement.offset - blockMargins(el, owner)[0], .within_line = true };
                        }
                    }
                    adjacent = false;
                }
                continue;
            },
            .block => {},
        }
        adjacent = false;
        // A block ends its line: the next box goes right below it, and its
        // bottom margin
        const placement = style_manager.layout_memo.getCachedPlacement(el, parent) orelse continue;
        if (placement.column == Flow.beside_floats) {
            continue;
        }
        return .{ .next = if (through) flowNext(node, parent, false, owner) else node.nextSibling(), .position = placement.position + 1, .offset = placement.offset + (if (style_manager.collapsesMargins(parent)) boxHeight(el, owner) else naturalBoxHeight(el, owner)) + gap, .margin = if (style_manager.collapsesMargins(parent)) outerMargin(el, .bottom, owner) else .of(blockMargins(el, owner)[1]), .below = el };
    }
    return null;
}

// A grid's items share their row's top, whatever their heights: the walk
// resumes at the first item of the row the nearest placed sibling before self
// is on, with the row empty (see Flow.grid). An item starts a row when the
// placed item before it has another top, or there's none.
fn gridResumePoint(self: *Element, parent: *Element, owner: *Frame) ?ResumePoint {
    const style_manager = &owner._style_manager;
    if (style_manager.layout_memo.getCachedPlaced(parent) == 0) {
        return null;
    }
    const self_node = self.asNode();
    if (self_node._flags.assigned_slot or self_node.isOutsideFlatTree()) {
        // Slotted nodes aren't DOM siblings, the others aren't laid out
        return null;
    }

    if (self_node._parent != parent.asNode() or style_manager.layout_memo.walksThrough(parent)) {
        return gridResumeWalk(true, self, parent, owner);
    }
    return gridResumeWalk(false, self, parent, owner);
}

// `through`: see resumeWalk
fn gridResumeWalk(comptime through: bool, self: *Element, parent: *Element, owner: *Frame) ?ResumePoint {
    const style_manager = &owner._style_manager;
    var row_start: ?ResumePoint = null;
    // Whether there's a run of text, an item with no offset, between row_start
    // and the element before it: that one can be the row's first item
    var text = false;
    var previous = wrapPrevious(through, self.asNode(), parent);
    while (previous) |step| {
        const node = step.node;
        previous = wrapPrevious(through, node, parent);
        const el = node.is(Element) orelse {
            if (row_start != null and text == false) {
                if (node.is(Node.CData.Text)) |data| {
                    text = isAllWhitespace(data.ownData()) == false;
                }
            }
            continue;
        };
        // Only an item says what row it's on: the others are placed before the
        // text that precedes them is
        const role = style_manager.flowRole(el);
        if (role == .none or role == .out_of_flow) {
            continue;
        }
        if (through and role == .line and style_manager.flowsThrough(el)) {
            if (step.out == false) {
                // On to its last child, where the DOM is the flat tree
                if (el._flags.shadow_host or node.is(Element.Html.Slot) != null) {
                    return null;
                }
                if (node.lastChild()) |last| {
                    previous = .{ .node = last, .out = false };
                }
            }
            continue;
        }
        const placement = style_manager.layout_memo.getCachedPlacement(el, parent) orelse {
            if (row_start != null) {
                // The cached prefix ends nowhere but at its start
                break;
            }
            continue;
        };
        // The row's top, which the item is its margin below
        const top = placement.offset - blockMargins(el, owner)[0];
        if (row_start) |start| {
            if (@abs(top - start.offset) > 1e-6 and text == false) {
                return start;
            }
        }
        text = false;
        row_start = .{ .next = node, .position = placement.position, .offset = top };
    }
    // On the first row, what's before its first element is on it too
    if (text or style_manager.generatedItem(parent, .before) != null) {
        return null;
    }
    return row_start;
}

/// The declared height, else one from around the box (a percentage of a
/// definite containing block, a stretch to a definite flex row, a definite
/// flex column's sizing), else the content's (within min-height and
/// max-height). A wrapping row's item stretches to its line's.
pub fn boxHeight(self: *Element, owner: *Frame) f64 {
    if (comptime lp.IS_DEBUG) {
        if (StyleManager.Oracle.top(owner)) |oracle| {
            return oracle.check("boxHeight", self, boxHeight, .{ self, owner });
        }
    }
    const style_manager = &owner._style_manager;
    const cached = style_manager.layout_memo.getCachedHeights(self);
    const flex = flexOf(self, cached, owner);
    const natural = naturalHeight(self, cached, flex, owner);
    if (flex.isNatural()) {
        return natural;
    }
    if (flex == .table_cell) {
        return rowHeight(self, natural, owner);
    }
    if (flex.inCell()) {
        return cellHeight(self, natural, flex == .cell_percent, owner);
    }
    // A wrapping row's item stretches to its line's height (align-self)
    const row = style_manager.boxParent(self) orelse return natural;
    if (self.getElementAxis(owner, .height).explicit) {
        return natural;
    }
    const above, const below = blockMargins(self, owner);
    const line = wrappedLineHeight(self, row, owner) orelse return natural;
    return clampHeight(self, @max(natural, line - above - below), Edges.of(self, .height, true, owner), owner);
}

// A table cell is as tall as its row: its tallest cell's, or the row's own
// height if that's more (CSS 2 §17.5.3; no row spans). Its own height is
// only a least one.
fn rowHeight(cell: *Element, natural: f64, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    const row = style_manager.boxParent(cell) orelse return natural;
    if (style_manager.tablePart(row) == .row) {
        // Its content's height is its tallest cell's (see Flow.advance)
        const height = @max(natural, contentHeight(row, owner));
        const own = row.getElementAxis(owner, .height);
        return if (own.explicit) @max(height, own.value) else height;
    }
    var height = natural;
    var children: TreeWalker.FlatChildren = .init(row.asNode(), .{ .frame = owner });
    var passed = false;
    while (children.next()) |node| {
        const el = node.is(Element) orelse continue;
        if (el == cell) {
            passed = true;
        } else if (style_manager.isTableCell(el)) {
            height = @max(height, naturalBoxHeight(el, owner));
        } else if (style_manager.isBlockLevel(el)) {
            // Without a row, only the cells beside it are in its row
            if (passed) break;
            height = natural;
        }
    }
    return height;
}

// What el's box parent makes of its height (StyleManager.flexHeight), as
// its entry keeps it: `cached` is getCachedHeights' read
fn flexOf(self: *Element, cached: LayoutMemo.CachedHeights, owner: *Frame) StyleManager.FlexHeight {
    if (cached.flex != .unknown) {
        return cached.flex;
    }
    const style_manager = &owner._style_manager;
    const flex = style_manager.flexHeight(self);
    style_manager.layout_memo.setFlexHeight(self, flex);
    return flex;
}

// inline: the walks of wrapping rows and grids read one for every item
inline fn naturalBoxHeight(self: *Element, owner: *Frame) f64 {
    // Both in one read: a box without its height usually lacks its content's
    const cached = owner._style_manager.layout_memo.getCachedHeights(self);
    return naturalHeight(self, cached, flexOf(self, cached, owner), owner);
}

// How many naturalHeights run one inside the other: Chrome's parser nests
// elements no deeper
const max_height_depth = 512;

// boxHeight, unstretched to a wrapping row's line: `cached` is
// getCachedHeights' read
fn naturalHeight(self: *Element, cached: LayoutMemo.CachedHeights, flex: StyleManager.FlexHeight, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    if (cached.box) |height| {
        return height;
    }
    // A height that reads itself, by whatever path, would go down until the
    // stack ends. Past the depth a document's boxes nest to, every height
    // not cached is 0 until the read that started it returns.
    if (style_manager.height_cut or style_manager.height_depth == max_height_depth) {
        if (style_manager.height_cut == false) {
            style_manager.height_cut = true;
            if (comptime lp.IS_DEBUG) {
                style_manager.oracle.cut = true;
            }
            log.warn(.browser, "layout height depth", .{ .depth = max_height_depth });
        }
        return 0;
    }
    style_manager.height_depth += 1;
    defer {
        style_manager.height_depth -= 1;
        if (style_manager.height_depth == 0) {
            style_manager.height_cut = false;
        }
    }
    const fill = StyleManager.fill_check.enter(style_manager);
    defer StyleManager.fill_check.exit(fill);

    if (self.isRootContainer()) {
        const own = self.getElementAxis(owner, .height);
        style_manager.layout_memo.setCacheBoxHeight(self, own.value, false);
        return own.value;
    }
    if (flex == .column) {
        if (columnItemHeight(self, owner)) |height| {
            return height;
        }
    } else if (flex.inCell()) {
        if (gridItemHeight(self, owner)) |height| {
            return height;
        }
    }
    const own = ownHeight(self, flex, cached.content, owner);
    if (style_manager.height_cut) {
        // Measured from heights that were cut: not one to keep
        return own.height;
    }
    if (style_manager.has_percent_height_limit and own.source != .insets and limitFollowsContent(self, owner)) {
        // Not cached, like a height from its insets
        if (own.source == .content) {
            style_manager.layout_memo.setCacheLayout(self, .content_height, own.source.content);
        }
        return own.height;
    }
    switch (own.source) {
        .fixed => style_manager.layout_memo.setCacheBoxHeight(self, own.height, true),
        // Not cached: it follows its containing block's height, which no
        // write to that block reaches
        .insets => {},
        .content => |content| style_manager.layout_memo.setCacheHeights(self, content, own.height),
    }
    return own.height;
}

const OwnHeight = struct {
    height: f64,
    source: union(enum) {
        // Not its content's: declared, a percentage, a stretch, a ratio
        fixed,
        insets,
        content: f64,
    },
};

// A box's height before a flex column sizes it: what naturalHeight gives
// any other box. Caches only the content height it measures.
fn ownHeight(self: *Element, flex: StyleManager.FlexHeight, cached_content: ?f64, owner: *Frame) OwnHeight {
    const style_manager = &owner._style_manager;
    const own = self.getElementAxis(owner, .height);
    const edges: Edges = .of(self, .height, true, owner);
    if (flex == .column) {
        // Of a column that doesn't size its items: a 0 or a percentage is
        // as good as auto there
        const basis = style_manager.flexBasis(self);
        if (basis == .px and basis.px > 0) {
            return basisHeight(self, edges.outer(basis.px), edges, cached_content, owner);
        }
    }
    // A replaced box's can be its natural size (an iframe's 150, a video's),
    // which a percentage below overrides
    if (own.explicit and self.getTag().isReplacedOrControl() == false) {
        return .{ .height = clampHeight(self, edges.outer(own.value), edges, owner), .source = .fixed };
    }
    // A grid's item's is of its area (see heightInArea)
    if (if (flex.inCell()) null else style_manager.heightPercent(self)) |percent| {
        if (percentHeight(self, percent, owner)) |height| {
            return .{ .height = clampHeight(self, edges.outer(height), edges, owner), .source = .fixed };
        }
        if (style_manager.isOutOfFlow(self)) {
            // Of a containing block whose height follows its content: an
            // absolutely positioned box's percentage still resolves (CSS 2
            // §10.5), not cached, as insetHeight's
            const space = containingSize(style_manager.containingBlock(self), .vertical, owner);
            return .{ .height = clampHeight(self, edges.outer(@max(0, percent.of(space))), edges, owner), .source = .insets };
        }
    }
    if (own.explicit) {
        return .{ .height = clampHeight(self, edges.outer(own.value), edges, owner), .source = .fixed };
    }
    if (insetHeight(self, edges, owner)) |height| {
        return .{ .height = height, .source = .insets };
    }
    if (flex == .row) {
        if (stretchedHeight(self, owner)) |height| {
            return .{ .height = clampHeight(self, @max(height, edges.total), edges, owner), .source = .fixed };
        }
    }
    if (style_manager.aspectRatio(self)) |aspect| {
        return ratioHeight(self, aspect, edges, cached_content, owner);
    }
    // A size container lands here when its height comes from around it and
    // that isn't definite: its content's stands in, as for any other box.
    // Its queries don't read it, see queryHeight.
    const content = cached_content orelse measureContentHeight(self, owner);
    // The fallback stands in for an empty box, padding included
    return .{ .height = clampHeight(self, @max(own.value, content + edges.total), edges, owner), .source = .{ .content = content } };
}

// A flex column's item that its flex-basis sizes, no shorter than its content
// unless it has a min-height or clips it (CSS Flexbox §4.5)
fn basisHeight(self: *Element, basis: f64, edges: Edges, cached_content: ?f64, owner: *Frame) OwnHeight {
    const style_manager = &owner._style_manager;
    if (hasMinHeight(self, owner) or style_manager.overflowClipAxes(self).y) {
        return .{ .height = clampHeight(self, basis, edges, owner), .source = .fixed };
    }
    const content = cached_content orelse measureContentHeight(self, owner);
    const own = self.getElementAxis(owner, .height);
    const min = @min(content + edges.total, if (own.explicit) edges.outer(own.value) else std.math.inf(f64));
    return .{ .height = clampHeight(self, @max(basis, min), edges, owner), .source = .{ .content = content } };
}

// The height its aspect ratio gives the box's used width. A box with
// content is no shorter than it (min-height: auto), unless it's a scroll
// container or has a min-height (CSS Sizing 4 §5.1); a replaced box has none.
fn ratioHeight(self: *Element, aspect: StyleManager.UsedAspectRatio, edges: Edges, cached_content: ?f64, owner: *Frame) OwnHeight {
    const style_manager = &owner._style_manager;
    style_manager.layout_memo.setHeightReadsWidth(self);
    const height = if (aspect.border_box)
        @max(edges.total, aspect.ratio.heightOf(boxWidth(self, owner)))
    else
        aspect.ratio.heightOf(innerWidth(self, owner)) + edges.total;
    if (self.getTag().isReplacedOrControl() or
        style_manager.sizeContainment(self) == .size or
        style_manager.isScrollContainer(self) or
        hasMinHeight(self, owner))
    {
        return .{ .height = clampHeight(self, height, edges, owner), .source = .fixed };
    }
    const content = cached_content orelse measureContentHeight(self, owner);
    return .{ .height = clampHeight(self, @max(height, content + edges.total), edges, owner), .source = .{ .content = content } };
}

// A percentage height of a containing block whose height is definite, as
// the size `box-sizing` names; null for any other (it's auto, CSS 2
// §10.5). An absolutely positioned box's is of the block's padding box.
fn percentHeight(self: *Element, percent: StyleManager.Percent, owner: *Frame) ?f64 {
    const style_manager = &owner._style_manager;
    const base = style_manager.containingBlock(self) orelse {
        return percent.of(@floatFromInt(owner.getViewport().height));
    };
    const space = if (style_manager.isOutOfFlow(self)) blk: {
        if (definiteFor(self, base, .percent, owner) == false) return null;
        break :blk paddingBoxSize(base, .height, owner);
    } else definiteInnerHeight(self, base, .percent, owner) orelse return null;
    return @max(0, percent.of(space));
}

// A flex row's item that stretches to the row's height (see
// StyleManager.flexHeight): the row's content height, less its margins.
// Only when the row's height is definite: otherwise it's the tallest item's,
// which the line height already is.
fn stretchedHeight(self: *Element, owner: *Frame) ?f64 {
    const row = owner._style_manager.boxParent(self) orelse return null;
    const space = definiteInnerHeight(self, row, .item, owner) orelse return null;
    const top, const bottom = blockMargins(self, owner);
    return space - top - bottom;
}

// A definite flex column's item: the height sizeColumn gives it with the
// others. Null when the column's isn't definite, and while it's sizing them.
fn columnItemHeight(self: *Element, owner: *Frame) ?f64 {
    const style_manager = &owner._style_manager;
    const column = style_manager.boxParent(self) orelse return null;
    if (style_manager.layout_memo.sizingItems(column)) {
        return null;
    }
    const space = definiteInnerHeight(self, column, .item, owner) orelse return null;
    if (sizeColumn(column, space, owner) == false) {
        return null;
    }
    return style_manager.layout_memo.getCachedHeights(self).box;
}

// Whether the box's height is known without laying out its content (CSS
// Sizing 3 "definite"): a percentage height of its content box resolves.
fn definiteHeight(self: *Element, owner: *Frame) bool {
    return knownDefinite(self, owner) orelse false;
}

// Null while a column above sizes its items: not definite yet, and not to be
// remembered, by this box nor by one whose definiteness follows it
fn knownDefinite(self: *Element, owner: *Frame) ?bool {
    const style_manager = &owner._style_manager;
    if (self.isRootContainer()) {
        return style_manager.rootHeight(self) != null;
    }
    if (style_manager.layout_memo.getCachedDefinite(self)) |definite| {
        return definite;
    }
    const definite = findDefinite(self, owner) orelse return null;
    style_manager.layout_memo.setCachedDefinite(self, definite);
    return definite;
}

fn findDefinite(self: *Element, owner: *Frame) ?bool {
    const style_manager = &owner._style_manager;
    if (self.getElementAxis(owner, .height).explicit) {
        return true;
    }
    if (style_manager.isOutOfFlow(self)) {
        // Its percentage resolves whatever its containing block's height
        // (see ownHeight)
        return style_manager.heightPercent(self) != null or style_manager.heightInsets(self) != null;
    }
    const flex = flexOf(self, style_manager.layout_memo.getCachedHeights(self), owner);
    // A grid's item's is of its area
    if (flex.inCell() == false and style_manager.heightPercent(self) != null) {
        const base = style_manager.containingBlock(self) orelse return true;
        if (knownDefiniteFor(self, base, .percent, owner) orelse return null) {
            return true;
        }
    }
    switch (flex) {
        .row => return knownDefiniteFor(self, style_manager.boxParent(self) orelse return false, .item, owner),
        .column => {
            // A definite column's items are, once it sized them
            const column = style_manager.boxParent(self) orelse return false;
            if (style_manager.layout_memo.sizingItems(column)) {
                return null;
            }
            return knownDefiniteFor(self, column, .item, owner);
        },
        .cell, .cell_percent => {
            const grid = style_manager.boxParent(self) orelse return false;
            if (style_manager.layout_memo.sizingItems(grid)) {
                return null;
            }
            return knownDefiniteFor(self, grid, .item, owner);
        },
        .unknown, .none, .line, .table_cell => return false,
    }
}

// How a box reads the height of one above it: a percentage of its
// containing block's, or a flex item its container's
const Reader = enum { percent, item };

// definiteHeight of `container`, a box above `reader` whose height (or
// whether it has one) follows: so a change there drops reader's (see
// LayoutMemo.heightWritten). A flex item takes nothing from a container
// that isn't definite: one getting a height drops its items without a mark,
// which most rows, never definite, are spared.
fn definiteFor(reader: *Element, container: *Element, comptime how: Reader, owner: *Frame) bool {
    return knownDefiniteFor(reader, container, how, owner) orelse false;
}

// definiteFor, null while a column above sizes its items (see knownDefinite)
fn knownDefiniteFor(reader: *Element, container: *Element, comptime how: Reader, owner: *Frame) ?bool {
    const definite = knownDefinite(container, owner);
    if (how == .percent or definite == true) {
        owner._style_manager.layout_memo.setHeightFrom(reader, container);
    }
    return definite;
}

// The content box's height of `container`, when it's definite: what a
// percentage height of reader's is of (see definiteFor).
fn definiteInnerHeight(reader: *Element, container: *Element, comptime how: Reader, owner: *Frame) ?f64 {
    if (definiteFor(reader, container, how, owner) == false) {
        return null;
    }
    if (container.isRootContainer()) {
        const height = owner._style_manager.rootHeight(container) orelse return null;
        return Edges.of(container, .height, true, owner).inner(height);
    }
    const height = innerHeight(container, owner);
    // Finding it can size a flex column's items, which drops the marks of
    // what read them before (see StyleManager.setCacheItemHeight)
    owner._style_manager.layout_memo.setHeightFrom(reader, container);
    return height;
}

// Sizes a flex column's items from its definite content height (CSS
// Flexbox 1 §9.7, with every grow and shrink factor 1: only whether one is
// 0 is known): they grow into the free space, or shrink out of the
// overflow in proportion to their bases, no further than their min-height.
// Caches each item's height. False when that can't be remembered.
fn sizeColumn(column: *Element, space: f64, owner: *Frame) bool {
    const style_manager = &owner._style_manager;
    const Item = struct {
        el: *Element,
        base: f64,
        min: f64,
        max: f64,
        // Its base or minimum is its content's height
        content: bool,
        size: f64 = 0,
        // Its flex-grow or flex-shrink, as the column grows or shrinks
        factor: f64 = 0,
        frozen: bool = false,
    };
    var items: std.ArrayList(Item) = .empty;
    var taken: f64 = 0;
    {
        if (style_manager.layout_memo.beginSizingItems(column) == false) {
            return false;
        }
        defer style_manager.layout_memo.endSizingItems(column);
        var item_count: usize = 0;
        var children: Items(.{ .through = true, .text = .height, .generated = true }) = .init(column, owner);
        while (children.next(owner)) |found| {
            const el = switch (found) {
                .el => |el| el,
                .wrapper => continue,
                .generated => |box| {
                    taken += outerOf(column, box, owner);
                    item_count += 1;
                    continue;
                },
                // As tall as its lines: it doesn't grow, nor shrink under them
                .text => |text| {
                    taken += text.size;
                    item_count += 1;
                    continue;
                },
                .other => comptime unreachable,
            };
            item_count += 1;
            const edges: Edges = .of(el, .height, true, owner);
            var reads_content = false;
            // What its height is before it flexes, and the declared one
            // (a percentage, a ratio) within it, for its minimum
            var base = edges.total;
            var specified = std.math.inf(f64);
            const basis = style_manager.flexBasis(el);
            if (basis == .auto) {
                const own = ownHeight(el, .column, null, owner);
                base = own.height;
                switch (own.source) {
                    .fixed => specified = own.height,
                    .content => reads_content = true,
                    .insets => {},
                }
            } else {
                switch (basis) {
                    .auto => unreachable,
                    .content => {
                        reads_content = true;
                        base = contentHeight(el, owner) + edges.total;
                    },
                    .px => |px| base = edges.outer(px),
                    .percent => |percent| base = edges.outer(@max(0, percent.of(space))),
                }
                const own = el.getElementAxis(owner, .height);
                if (own.explicit) {
                    specified = edges.outer(own.value);
                }
            }
            const limits = heightLimits(el, owner);
            // min-height: auto is the content's height, unless the box
            // clips its overflow (CSS Flexbox 1 §4.5)
            const min = if (limits.min) |m| edges.outer(m) else if (style_manager.overflowClipAxes(el).y) edges.total else blk: {
                reads_content = true;
                break :blk @min(contentHeight(el, owner) + edges.total, specified);
            };
            const top, const bottom = blockMargins(el, owner);
            items.append(owner.local_arena, .{
                .el = el,
                .base = base,
                .min = min,
                .max = if (limits.max) |m| edges.outer(m) else std.math.inf(f64),
                .content = reads_content,
            }) catch return false;
            taken += top + bottom;
        }

        if (item_count > 1) {
            taken += style_manager.gap(column, .height) * @as(f64, @floatFromInt(item_count - 1));
        }
        // Within their limits, which decide whether there's room to grow
        var limited_bases: f64 = 0;
        for (items.items) |*item| {
            item.size = std.math.clamp(item.base, item.min, @max(item.min, item.max));
            limited_bases += item.size;
        }
        const grows = space - taken - limited_bases >= 0;
        for (items.items) |*item| {
            item.factor = if (grows) style_manager.flexGrowFactor(item.el) else style_manager.flexShrinkFactor(item.el);
            const flexes = item.factor > 0 and if (grows) style_manager.itemGrows(item.el) else style_manager.flexShrinks(item.el) and item.base > 0;
            // One its limit already moved the other way stays there
            const settled = if (grows) item.base > item.size else item.base < item.size;
            item.frozen = flexes == false or settled;
        }
        // Each round freezes the items the min or max limits, until none does
        var rounds = items.items.len;
        while (rounds > 0) : (rounds -= 1) {
            var free = space - taken;
            var count: f64 = 0;
            var weights: f64 = 0;
            var factors: f64 = 0;
            for (items.items) |item| {
                if (item.frozen) {
                    free -= item.size;
                } else {
                    free -= item.base;
                    count += 1;
                    weights += if (grows) item.factor else item.base * item.factor;
                    factors += item.factor;
                }
            }
            if (count == 0) {
                break;
            }
            // Factors that add up to less than 1 take that much of it
            free *= @min(1, factors);
            var clamped = false;
            for (items.items) |*item| {
                if (item.frozen) {
                    continue;
                }
                const weight = if (grows) item.factor else item.base * item.factor;
                const share = if (weights > 0) free * weight / weights else 0;
                const size = item.base + share;
                const limited = std.math.clamp(size, item.min, @max(item.min, item.max));
                item.size = limited;
                if (limited != size) {
                    item.frozen = true;
                    clamped = true;
                }
            }
            if (clamped == false) {
                break;
            }
        }
    }
    // A column whose own height follows its content measured all of theirs
    const follows = style_manager.layout_memo.heightIsFixed(column) == false;
    for (items.items) |item| {
        style_manager.layout_memo.setCacheItemHeight(item.el, @max(0, item.size), item.content or follows);
        // All of them, not only the one whose read sized the column
        style_manager.layout_memo.setHeightFrom(item.el, column);
    }
    return true;
}

// The height of a box that spans between its vertical insets (see
// StyleManager.heightInsets): what they leave of its containing block.
// Its margins are taken out: Anchor places its margin box.
fn insetHeight(self: *Element, edges: Edges, owner: *Frame) ?f64 {
    const style_manager = &owner._style_manager;
    const top, const bottom = style_manager.heightInsets(self) orelse return null;
    const base = style_manager.containingBlock(self);
    const margin_top, const margin_bottom = blockMargins(self, owner);
    const spanned = containingSize(base, .vertical, owner) - resolveInset(top, base, .vertical, owner) - resolveInset(bottom, base, .vertical, owner) - margin_top - margin_bottom;
    return clampHeight(self, @max(spanned, edges.total), edges, owner);
}

/// min-height and max-height in px; null for none. A percentage is of the
/// containing block's height, and none when that isn't definite, unless the
/// box is absolutely positioned (CSS 2 §10.7).
fn heightLimits(self: *Element, owner: *Frame) HeightLimits {
    const style_manager = &owner._style_manager;
    const limits = style_manager.heightLimits(self);
    // Read first: it fills the entry that sets the flag
    if (style_manager.has_percent_height_limit) {
        return percentHeightLimits(self, .{ .min = limits.min, .max = limits.max }, owner);
    }
    return .{ .min = limits.min, .max = limits.max };
}

const HeightLimits = struct { min: ?f64, max: ?f64 };

// Out of line, as limitFollowsContent: heights are hot, and few pages have one
noinline fn percentHeightLimits(self: *Element, px: HeightLimits, owner: *Frame) HeightLimits {
    const percents = owner._style_manager.heightLimitPercents(self);
    return .{
        .min = if (percents.min) |percent| percentHeightLimit(self, percent, owner) else px.min,
        .max = if (percents.max) |percent| percentHeightLimit(self, percent, owner) else px.max,
    };
}

fn percentHeightLimit(self: *Element, percent: StyleManager.Percent, owner: *Frame) ?f64 {
    if (percentHeight(self, percent, owner)) |height| {
        return height;
    }
    const style_manager = &owner._style_manager;
    if (style_manager.isOutOfFlow(self) == false) {
        return null;
    }
    return @max(0, percent.of(containingSize(style_manager.containingBlock(self), .vertical, owner)));
}

// Whether a min-height is declared: a percentage is one even when it doesn't
// resolve
fn hasMinHeight(self: *Element, owner: *Frame) bool {
    const style_manager = &owner._style_manager;
    if (style_manager.heightLimits(self).min != null) {
        return true;
    }
    return style_manager.has_percent_height_limit and style_manager.heightLimitPercents(self).min != null;
}

// Whether a min-height or max-height is a percentage of a height that
// follows its content (see percentHeightLimit)
noinline fn limitFollowsContent(self: *Element, owner: *Frame) bool {
    const style_manager = &owner._style_manager;
    const percents = style_manager.heightLimitPercents(self);
    if (percents.min == null and percents.max == null) {
        return false;
    }
    if (style_manager.isOutOfFlow(self) == false) {
        return false;
    }
    const base = style_manager.containingBlock(self) orelse return false;
    return definiteFor(self, base, .percent, owner) == false;
}

// Like the height, the limits are of the box `box-sizing` names
fn clampHeight(self: *Element, height: f64, edges: Edges, owner: *Frame) f64 {
    const limits = heightLimits(self, owner);
    var clamped = height;
    if (limits.max) |max| {
        // max-height clamps the height
        clamped = @min(clamped, edges.outer(max));
    }
    if (limits.min) |min| {
        // min-height has the final say
        clamped = @max(clamped, edges.outer(min));
    }
    return clamped;
}

/// The height the children take, or a select's own: its options don't size it
pub fn contentHeight(self: *Element, owner: *Frame) f64 {
    if (comptime lp.IS_DEBUG) {
        if (StyleManager.Oracle.top(owner)) |oracle| {
            return oracle.check("contentHeight", self, contentHeight, .{ self, owner });
        }
    }
    const style_manager = &owner._style_manager;
    if (style_manager.layout_memo.getCachedLayout(self, .content_height)) |height| {
        return height;
    }
    const fill = StyleManager.fill_check.enter(style_manager);
    defer StyleManager.fill_check.exit(fill);

    const height = measureContentHeight(self, owner);
    style_manager.layout_memo.setCacheLayout(self, .content_height, height);
    return height;
}

// contentHeight, without the memo: the caller caches it
fn measureContentHeight(self: *Element, owner: *Frame) f64 {
    if (self.is(Element.Html.Select)) |select| {
        return select.naturalSize(.height, owner._style_manager.computedFontSize(self), owner);
    }
    return childrenHeight(self, owner);
}

fn childrenHeight(self: *Element, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;

    if (style_manager.flexRow(self)) |row| {
        if (row.wraps) {
            style_manager.layout_memo.setHeightReadsWidth(self);
            var walk: WrapWalk = .init(self, owner);
            while (walk.step(owner)) |_| {}
            return walk.contentHeight();
        }
    }

    // Text wraps at a declared width. An inline box's text wraps with its
    // line's, which isn't modelled: each text node with content is one line
    // tall, placed like an inline box. Any other box's text wraps at the
    // width layout gives it. All read at the first text: a box without text
    // needs no width.
    var wrap: ?text_measure.LineWrap = null;
    var declared_read = false;
    var wraps_at_box: ?bool = null;
    var line_height: ?f64 = null;
    var keeps_newlines: ?bool = null;

    var flow: Flow = .of(self, owner);
    if (flow.ofGrid(owner) and hasRows(self, owner)) {
        return gridRowsHeight(self, owner);
    }
    if (flow.mode == .row and style_manager.wrappingRow(self) != null) {
        // display: contents: its children are on the lines of its box parent,
        // whose height they can take
        return 0;
    }
    if (flow.in_grid) {
        // The same, in a grid's rows
        return 0;
    }
    if (flow.mode == .grid or (flow.mode == .block and flow.collapses == false)) {
        return if (flow.ordered) itemsHeight(true, self, &flow, owner) else itemsHeight(false, self, &flow, owner);
    }
    var next = self.asNode().flatFirstChild(owner);
    // Whether next goes into the node (see flowNext)
    var through = false;
    while (next) |node| : (next = if (flow.mode == .block) flowNext(node, self, through, owner) else node.flatNextSibling(owner)) {
        through = false;
        if (node.is(Element)) |el| {
            const role = style_manager.flowRole(el);
            if (flow.mode == .block and role == .line and style_manager.flowsThrough(el)) {
                // No box: its children go on in this flow (its role is .line)
                through = true;
                continue;
            }
            if (wrap) |*w| {
                // The text so far is the lines above a block, or the
                // lines a <br> ends
                if (flow.mode == .block and (role == .block or role == .line_break)) {
                    flow.line = @max(flow.line, w.wrappedHeight());
                    w.* = .{ .line_width = w.line_width, .font_size = w.font_size, .white_space = w.white_space };
                }
            }
            flow.advance(el, role, owner);
            continue;
        }
        const text = node.is(Node.CData.Text) orelse continue;
        if (declared_read == false) {
            declared_read = true;
            const width = self.getElementAxis(owner, .width);
            if (width.explicit) {
                // A percentage padding isn't read: the height would follow
                // the containing block's width
                const edges: Edges = .of(self, .width, false, owner);
                wrap = .{
                    .line_width = if (edges.border_box) edges.inner(width.value) else width.value,
                    .font_size = style_manager.computedFontSize(self),
                    .white_space = style_manager.whiteSpace(self),
                };
            }
        }
        var lines: ForcedLines = if (flow.mode == .block) .init(text.ownData(), self, &keeps_newlines, owner) else .whole(text.ownData());
        var first = true;
        while (lines.next()) |data| : (first = false) {
            if (first == false) {
                if (wrap) |*w| {
                    flow.line = @max(flow.line, w.wrappedHeight());
                    w.* = .{ .line_width = w.line_width, .font_size = w.font_size, .white_space = w.white_space };
                }
                const h = line_height orelse textLineHeight(self, owner);
                line_height = h;
                flow.breakLine(h);
            }
            if (wrap) |*w| {
                if (flow.margin.size() != 0 and isAllWhitespace(data) == false) {
                    // A line below a block: past its bottom margin
                    flow.settle();
                }
                w.add(data);
                continue;
            }
            if (wraps_at_box == false) {
                // Skip the scan once the line is already this tall
                if (line_height) |h| {
                    if (flow.line >= h) continue;
                }
            }
            if (isAllWhitespace(data)) {
                continue;
            }
            flow.settle();
            if (wraps_at_box == null) {
                wraps_at_box = false;
                if (style_manager.wrapsOwnText(self)) {
                    style_manager.layout_memo.setHeightReadsWidth(self);
                    const line_width = innerWidth(self, owner);
                    // Its content on one line, which a flex item's base has
                    // measured: no wider than the box, no line wraps
                    const fits = if (style_manager.layout_memo.getCachedLayout(self, .full_content_width)) |full| full <= line_width else false;
                    if (fits == false) {
                        wraps_at_box = true;
                        wrap = .{
                            .line_width = line_width,
                            .font_size = style_manager.computedFontSize(self),
                            .white_space = style_manager.whiteSpace(self),
                        };
                        wrap.?.add(data);
                        continue;
                    }
                }
            }
            const h = line_height orelse textLineHeight(self, owner);
            line_height = h;
            flow.line = @max(flow.line, h);
        }
    }

    if (wrap) |w| {
        // Its lines share the last line's height with the inline boxes there
        flow.line = @max(flow.line, w.wrappedHeight());
    }
    return flow.height(owner);
}

// childrenHeight of a flex column or a grid
fn itemsHeight(comptime ordered: bool, self: *Element, flow: *Flow, owner: *Frame) f64 {
    // Not in order, the flow has the ::before and ::after
    var items: Items(.{ .through = true, .text = .height, .generated = ordered, .order = ordered }) = .init(self, owner);
    if (flow.mode == .grid) {
        items.text.grid = flow;
    }
    while (items.next(owner)) |item| {
        switch (item) {
            .el => |el| flow.advance(el, .block, owner),
            .text => |text| flow.passText(text.size),
            .wrapper => {},
            .generated => |box| if (comptime ordered) flow.passGenerated(&box, outerOf(self, box, owner)) else comptime unreachable,
            .other => comptime unreachable,
        }
    }
    return flow.height(owner);
}

// A line of el's own text: whole pixels, like the wrapped height
pub fn textLineHeight(el: *Element, owner: *Frame) f64 {
    return @ceil(owner._style_manager.computedFontSize(el) * text_measure.LINE_HEIGHT);
}

// The floats a block flow placed, from its parent's content box: each one
// as far up and to its side as it fits, beside or below those before it
// (CSS 2 §9.5.1). Blocks ignore them unless they clear them. Line content
// doesn't flow around them.
const Floats = struct {
    // The ones a float placed later can still meet: no float goes above the
    // one before it, so those ending above it go (see add)
    active: [capacity]Rect = undefined,
    len: u8 = 0,
    // Each side's lowest bottom, for clear and the parent's height
    left_bottom: f64 = 0,
    right_bottom: f64 = 0,
    // The last float's top: the next goes no higher (rule 5)
    top: f64 = 0,

    // Past this many beside one another, the one ending first is dropped.
    // Few: a Flow is on the stack for each level a height walk goes down.
    const capacity = 8;

    // A float's margin box
    const Rect = struct {
        side: StyleManager.Float,
        left: f64,
        right: f64,
        top: f64,
        bottom: f64,
    };

    fn bottom(self: *const Floats) f64 {
        return @max(self.left_bottom, self.right_bottom);
    }

    // Where a box that clears `clear` starts, at the least
    fn clearance(self: *const Floats, clear: StyleManager.Clear) f64 {
        return switch (clear) {
            .none => 0,
            .left => self.left_bottom,
            .right => self.right_bottom,
            .both => self.bottom(),
        };
    }

    // A float `width` wide goes on its side, at `y` or below: at the first
    // height where the floats beside it leave it room, or where none are
    // left beside it (it then overflows `containing`). Its own height isn't
    // needed: a float beside any part of it is beside its top, none being
    // below it. The rect's bottom is its top, for the caller to set.
    fn place(self: *const Floats, side: StyleManager.Float, width: f64, y: f64, containing: f64) Rect {
        var top = @max(y, self.top);
        while (true) {
            var left: f64 = 0;
            var right = containing;
            // The first of those beside it to end, where it tries next
            var next: ?f64 = null;
            // None starts below top: they went in order, each at or below
            // the one before (see add)
            for (self.active[0..self.len]) |r| {
                if (r.bottom <= top) {
                    continue;
                }
                switch (r.side) {
                    .left => left = @max(left, r.right),
                    .right => right = @min(right, r.left),
                    .none => unreachable,
                }
                next = if (next) |n| @min(n, r.bottom) else r.bottom;
            }
            // A hair of slack: percentage widths that add up to the whole
            if (next == null or width <= right - left + 0.01) {
                const x = if (side == .right) right - width else left;
                return .{ .side = side, .left = x, .right = x + width, .top = top, .bottom = top };
            }
            top = next.?;
        }
    }

    fn add(self: *Floats, rect: Rect) void {
        self.top = rect.top;
        switch (rect.side) {
            .left => self.left_bottom = @max(self.left_bottom, rect.bottom),
            .right => self.right_bottom = @max(self.right_bottom, rect.bottom),
            .none => unreachable,
        }
        // Those ending above it are past
        var kept: u8 = 0;
        for (self.active[0..self.len]) |r| {
            if (r.bottom > rect.top) {
                self.active[kept] = r;
                kept += 1;
            }
        }
        if (kept == capacity) {
            var first: usize = 0;
            for (self.active[1..kept], 1..) |r, i| {
                if (r.bottom < self.active[first].bottom) {
                    first = i;
                }
            }
            self.active[first] = self.active[kept - 1];
            kept -= 1;
        }
        self.active[kept] = rect;
        self.len = kept + 1;
    }
};

const GeneratedHeight = struct {
    box: StyleManager.GeneratedBox,
    height: f64,

    fn outer(self: *const GeneratedHeight) f64 {
        return self.box.margin_top + self.height + self.box.margin_bottom;
    }
};

// self's ::before or ::after in its block flow. Null for none, and for one
// that takes no space and that margins collapse through.
fn generatedHeight(self: *Element, comptime side: @EnumLiteral(), owner: *Frame) ?GeneratedHeight {
    const style_manager = &owner._style_manager;
    const box = style_manager.generatedBox(self, side) orelse return null;
    if (box.stopsMargins() == false) {
        return null;
    }
    return .{ .box = box, .height = generatedBoxHeight(self, &box, owner) };
}

// A flex column's ::before or ::after, an item even when it takes no space. It
// keeps its own height: its flex-grow and flex-shrink aren't modelled.
fn generatedItem(column: *Element, comptime side: @EnumLiteral(), owner: *Frame) ?GeneratedHeight {
    const box = owner._style_manager.generatedItem(column, side) orelse return null;
    return .{ .box = box, .height = generatedBoxHeight(column, &box, owner) };
}

// The height a ::before or ::after of self takes, with its margins
fn outerOf(self: *Element, box: StyleManager.GeneratedBox, owner: *Frame) f64 {
    const generated: GeneratedHeight = .{ .box = box, .height = generatedBoxHeight(self, &box, owner) };
    return generated.outer();
}

fn generatedBoxHeight(self: *Element, box: *const StyleManager.GeneratedBox, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    var edges = box.edges.px;
    if (box.edges.fraction != 0) {
        style_manager.layout_memo.setHeightReadsWidth(self);
        edges = @max(0, box.edges.of(innerWidth(self, owner)));
    }
    const content = if (box.text) textLineHeight(self, owner) else 0;
    const least = if (box.border_box) @max(box.min_height, edges) else box.min_height + edges;
    const height = if (box.height) |height| (if (box.border_box) @max(height, edges) else height + edges) else content + edges;
    return @max(least, height);
}

// A parent's children, laid out top to bottom.
const Flow = struct {
    mode: Mode,
    line: f64 = 0, // The current line's height
    offset: f64 = 0, // The current line's top, from the parent's
    column: u32 = 0, // A grid's next free column on the current row
    // A flex column's or a grid's gap between its rows. A stacked block
    // leaves it below itself for the next one: offset is past it.
    gap: f64 = 0,
    // Whether the last box stacked left its gap, with nothing after it yet
    trailing_gap: bool = false,
    // The bottom margin of the block stacked last, not yet below it: it
    // collapses with the margin that meets it next. Always empty while the
    // line has something on it.
    margin: Collapsed = .{},
    // Whether stacked boxes' margins collapse: not in a flex column or a grid
    collapses: bool = true,
    // A display: contents child of a grid, which has no flow of its own
    in_grid: bool = false,
    // Whether its items have an `order`: the ::before and ::after are then among
    // them, not where the flow starts and ends
    ordered: bool = false,
    // The grid cell at() found, for advance() past the same item
    cell: ?struct { el: *Element, cell: GridCell } = null,
    // The margins at() read, for advance() past the same box
    margins: ?struct { el: *Element, top: f64, bottom: f64 } = null,
    // The first box, when its top margin is outside the parent: it sits at
    // the content's top
    top_child: ?*Element = null,
    // The parent, whose block container's width is where right floats go
    // and floats wrap
    parent: ?*Element = null,
    // That container, read at the first float (see containing)
    block: ?Containing = null,
    floats: Floats = .{},
    // Where at() put a float, for advance() past it
    float: ?struct { el: *Element, rect: Floats.Rect } = null,
    // A line of the parent's text, read at the first <br>: 0 until then
    text_height: f64 = 0,

    // Where the floats go across: a plain inline parent's are its block
    // container's, so Floats places them there, `origin` being the parent's
    // content left in that container's content box
    const Containing = struct { width: f64, origin: f64 };

    // A cached offset's column in a block flow with a float beside it: the
    // walk can't resume after it (see resumePoint), it would lose the float
    const beside_floats = std.math.maxInt(u16);

    // StyleManager.ChildFlow, with a wrapping grid's column count
    const Mode = union(enum) {
        block,
        row,
        grid: u32,
    };

    fn ofGrid(self: *const Flow, owner: *Frame) bool {
        return switch (self.mode) {
            .grid => true,
            .row => false,
            // One column
            .block => self.collapses == false and owner._style_manager.isGrid(self.parent.?),
        };
    }

    fn of(parent: *Element, owner: *Frame) Flow {
        const style_manager = &owner._style_manager;
        return switch (style_manager.childFlow(parent)) {
            .block => blk: {
                const collapses = style_manager.collapsesMargins(parent);
                // Only a flex column's: a grid whose items are placed has no Flow
                const ordered = collapses == false and hasOrder(parent, owner);
                var flow: Flow = .{
                    .mode = .block,
                    .gap = style_manager.gap(parent, .height),
                    .collapses = collapses,
                    .ordered = ordered,
                    .parent = parent,
                    .top_child = if (collapses) escapingChild(parent, .top, owner) else null,
                };
                if (collapses) {
                    if (generatedHeight(parent, .before, owner)) |before| {
                        flow.offset = @max(0, before.box.margin_top + before.height);
                        flow.margin = .of(before.box.margin_bottom);
                    }
                } else if (ordered == false) {
                    if (generatedItem(parent, .before, owner)) |before| {
                        flow.passText(before.outer());
                    }
                }
                break :blk flow;
            },
            .row => .{ .mode = .row },
            .in_grid => .{ .mode = .block, .in_grid = true, .parent = parent },
            .grid => blk: {
                var flow: Flow = .{ .mode = .{ .grid = gridTrackCount(parent, owner) }, .gap = style_manager.gap(parent, .height), .parent = parent };
                if (generatedItem(parent, .before, owner)) |before| {
                    flow.passGenerated(&before.box, before.outer());
                }
                break :blk flow;
            },
        };
    }

    // The content's height so far: the last box's gap has nothing below it,
    // its margin does, unless it's outside the parent. It holds its floats,
    // as a parent that clears them (a clearfix) or makes a block formatting
    // context does: without one they'd hang out of it into what follows,
    // which isn't modelled.
    fn height(self: *const Flow, owner: *Frame) f64 {
        var total = self.offset + self.line;
        if (self.collapses and self.mode == .block) {
            if (self.parent) |parent| {
                if (generatedHeight(parent, .after, owner)) |after| {
                    total += self.margin.with(.of(after.box.margin_top)).size();
                    total = @max(total, self.floats.clearance(after.box.clear));
                    return @max(0, total + after.height + after.box.margin_bottom, self.floats.bottom());
                }
            }
        } else if (self.mode == .block and self.ordered == false) {
            if (self.parent) |parent| {
                if (generatedItem(parent, .after, owner)) |after| {
                    // What's above it left its gap
                    return @max(0, total + after.outer());
                }
            }
        } else if (self.mode == .grid and self.ordered == false) {
            if (self.parent) |parent| {
                if (generatedItem(parent, .after, owner)) |after| {
                    var past = self.*;
                    past.passGenerated(&after.box, after.outer());
                    return past.offset + past.line;
                }
            }
        }
        if (self.margin.isNone() == false and self.lastMarginEscapes(owner) == false) {
            total += self.margin.size();
        }
        const content = if (self.trailing_gap and self.line == 0) total - self.gap else total;
        return @max(0, content, self.floats.bottom());
    }

    fn lastMarginEscapes(self: *const Flow, owner: *Frame) bool {
        if (self.collapses == false) {
            return false;
        }
        return escapingChild(self.parent orelse return false, .bottom, owner) != null;
    }

    // A bottom margin left below a box the walk resumes after (see
    // ResumePoint)
    fn pend(self: *Flow, margin: Collapsed) void {
        if (self.collapses) {
            self.margin = self.margin.with(margin);
        } else {
            self.offset += margin.size();
        }
    }

    // Something on a line: the margin left above it no longer collapses
    fn settle(self: *Flow) void {
        self.offset += self.margin.size();
        self.margin = .{};
    }

    // A preserved newline ends the line: the next starts below it. A line
    // is at least a line of text tall, even an empty one.
    fn breakLine(self: *Flow, text_height: f64) void {
        self.settle();
        self.offset += @max(self.line, text_height);
        self.line = 0;
        self.trailing_gap = false;
    }

    // A run of text among items is one too (see StackedText)
    fn passText(self: *Flow, text_height: f64) void {
        if (self.mode == .grid) {
            return self.passOther(self.autoCell(1), text_height);
        }
        self.offset += text_height + self.gap;
        self.trailing_gap = true;
    }

    fn marginsOf(self: *Flow, el: *Element, owner: *Frame) [2]f64 {
        if (self.margins) |m| {
            if (m.el == el) {
                return .{ m.top, m.bottom };
            }
        }
        const top, const bottom = blockMargins(el, owner);
        self.margins = .{ .el = el, .top = top, .bottom = bottom };
        return .{ top, bottom };
    }

    // A block's top: below the line and the margin left above it,
    // collapsed with its own, and below the floats it clears
    fn blockTop(self: *Flow, el: *Element, owner: *Frame) f64 {
        const top: Collapsed = if (self.top_child == el)
            .{}
        else if (self.collapses)
            withEscaping(el, .top, self.marginsOf(el, owner)[0], owner)
        else
            .of(self.marginsOf(el, owner)[0]);
        const y = self.offset + self.line + self.margin.with(top).size();
        // Read for every block: kept to the arithmetic until a float is in
        if (self.floats.len == 0) {
            return y;
        }
        return self.cleared(el, y, owner);
    }

    fn cleared(self: *const Flow, el: *Element, y: f64, owner: *Frame) f64 {
        if (self.floats.bottom() <= y) {
            return y;
        }
        const clear = owner._style_manager.floatPlacement(el).clear;
        return @max(y, self.floats.clearance(clear));
    }

    // Where a float's margin box goes: at the current line's top, beside
    // the floats already there when it fits (CSS 2 §9.5.1). Its bottom is
    // advance()'s to set: reading its height measures its subtree.
    fn placeFloat(self: *Flow, el: *Element, owner: *Frame) Floats.Rect {
        const placement = owner._style_manager.floatPlacement(el);
        // .none: its style couldn't be read
        const side: StyleManager.Float = if (placement.side == .right) .right else .left;
        const outer_width = boxWidth(el, owner) + inlineMargins(el, owner);
        const y = @max(self.offset + self.margin.size(), self.floats.clearance(placement.clear));
        return self.floats.place(side, outer_width, y, self.containing(owner).width);
    }

    fn containing(self: *Flow, owner: *Frame) Containing {
        if (self.block) |block| {
            return block;
        }
        const block = containingOf(self.parent orelse return .{ .width = 0, .origin = 0 }, owner);
        self.block = block;
        return block;
    }

    fn containingOf(parent: *Element, owner: *Frame) Containing {
        const style_manager = &owner._style_manager;
        var block = parent;
        while (style_manager.isPlainInline(block)) {
            block = style_manager.boxParent(block) orelse break;
        }
        if (block == parent) {
            return .{ .width = innerWidth(parent, owner), .origin = 0 };
        }
        // Not two horizontalPositions: block's own reads the line it sits on,
        // which a wrapping flex row lays out from its items' heights, and this
        // runs while measuring one of them
        var parent_left = parent.horizontalPositionIn(block, owner) + contentStart(parent, .width, owner);
        var inline_el = parent;
        while (inline_el != block) {
            parent_left -= relativeShift(inline_el, .horizontal, owner);
            inline_el = inline_el.asNode().flatTreeParentElement(owner) orelse break;
        }
        return .{ .width = innerWidth(block, owner), .origin = parent_left - contentStart(block, .width, owner) };
    }

    // Where el goes, from the parent's top: below its top margin. Its own
    // height only moves what comes after it.
    fn at(self: *Flow, el: *Element, role: StyleManager.FlowRole, owner: *Frame) f64 {
        if (role == .none) {
            return self.offset;
        }
        switch (self.mode) {
            .row => return self.offset + self.marginsOf(el, owner)[0],
            .block => switch (role) {
                .none => unreachable,
                // Where it would be, without moving anything
                .out_of_flow => return self.offset + self.margin.with(.of(self.marginsOf(el, owner)[0])).size(),
                .line, .line_break => {
                    self.settle();
                    return self.offset + self.marginsOf(el, owner)[0];
                },
                // A block ends the line and starts below it, its top margin
                // collapsed with the one left above it
                .block => return self.blockTop(el, owner),
                .float => {
                    const rect = self.placeFloat(el, owner);
                    self.float = .{ .el = el, .rect = rect };
                    return rect.top + self.marginsOf(el, owner)[0];
                },
            },
            .grid => |tracks| {
                const top = self.marginsOf(el, owner)[0];
                if (role == .out_of_flow) {
                    return self.offset + top;
                }
                const cell = self.gridCell(el, tracks, owner);
                self.cell = .{ .el = el, .cell = cell };
                return top + if (cell.wraps) self.offset + self.line + self.gap else self.offset;
            },
        }
    }

    // Moves past el, to where the next box goes
    fn advance(self: *Flow, el: *Element, role: StyleManager.FlowRole, owner: *Frame) void {
        if (role == .none or role == .out_of_flow) {
            return;
        }
        if (role == .line_break) {
            // Its line is at least a line of text tall, the next starts
            // below it and below the floats it clears. Its own box isn't
            // read: its font is its parent's (but where a rule sets it).
            if (self.text_height == 0) {
                self.text_height = textLineHeight(self.parent orelse el, owner);
            }
            self.breakLine(self.text_height);
            if (self.floats.len != 0) {
                self.offset = self.cleared(el, self.offset, owner);
            }
            return;
        }
        // A grid's rows are as tall as their items without them, and a
        // table's as their cells: a cell's boxHeight reads its row's
        const box_height = if (self.collapses == false or self.mode == .grid or role == .line) naturalBoxHeight(el, owner) else boxHeight(el, owner);
        switch (self.mode) {
            .row => {
                const top, const bottom = self.marginsOf(el, owner);
                self.line = @max(self.line, top + box_height + bottom);
                return;
            },
            .block => {
                if (role == .block) {
                    self.offset = self.blockTop(el, owner) + box_height + self.gap;
                    self.margin = .{};
                    const bottom = self.marginsOf(el, owner)[1];
                    self.pend(if (self.collapses) withEscaping(el, .bottom, bottom, owner) else .of(bottom));
                    self.line = 0;
                    self.trailing_gap = true;
                    return;
                }
                const top, const bottom = self.marginsOf(el, owner);
                if (role == .float) {
                    // A height's walk only advances
                    var rect = if (self.float) |f| (if (f.el == el) f.rect else self.placeFloat(el, owner)) else self.placeFloat(el, owner);
                    rect.bottom = rect.top + top + box_height + bottom;
                    self.floats.add(rect);
                    return;
                }
                self.settle();
                self.line = @max(self.line, top + box_height + bottom);
                return;
            },
            .grid => |tracks| {
                const cell = if (self.cell) |c| (if (c.el == el) c.cell else self.gridCell(el, tracks, owner)) else self.gridCell(el, tracks, owner);
                if (cell.wraps) {
                    self.offset += self.line + self.gap;
                    self.line = 0;
                }
                self.pass(cell);
                const top, const bottom = self.marginsOf(el, owner);
                self.line = @max(self.line, top + box_height + bottom);
            },
        }
    }

    // The column at() put el at, in a grid; in a block flow, beside_floats
    // when a float reaches below the line el is on; 0 otherwise
    fn columnOf(self: *const Flow, el: *Element) u16 {
        if (self.mode == .block) {
            return if (self.floats.len != 0 and self.floats.bottom() > self.offset) beside_floats else 0;
        }
        const c = self.cell orelse return 0;
        return if (c.el == el) @intCast(@min(c.cell.column, std.math.maxInt(u16))) else 0;
    }

    const GridCell = struct {
        wraps: bool, // it starts the next row
        column: u32,
        span: u32,
    };

    // Where a grid item goes on the current row, or whether it wraps
    fn gridCell(self: *const Flow, el: *Element, tracks: u32, owner: *Frame) GridCell {
        return self.placedCell(owner._style_manager.gridColumn(el), tracks);
    }

    // Auto-placed items fill the columns in order, an item with a start line
    // goes at it, on the next row if the row is past it. Sparse, as
    // grid-auto-flow: row is. An item with a row is placed elsewhere
    // (see hasOrder).
    fn placedCell(self: *const Flow, placement: StyleManager.GridLines, tracks: u32) GridCell {
        // Lines are 1 to tracks + 1, negative ones counted from the end
        const start = gridLine(placement.start, tracks);
        const end = gridLine(placement.end, tracks);
        const span = gridSpan(placement, tracks);
        const column = if (start) |s| s else if (end) |e| (if (e >= span) e - span else 0) else null;
        if (column) |c| {
            const at_column = @min(c, tracks - 1);
            return .{ .wraps = at_column < self.column, .column = at_column, .span = span };
        }
        return self.autoCell(span);
    }

    // Where an item that isn't an element goes: in the next column
    fn autoCell(self: *const Flow, span: u32) GridCell {
        if (self.column > 0 and self.column + span > self.mode.grid) {
            return .{ .wraps = true, .column = 0, .span = span };
        }
        return .{ .wraps = false, .column = self.column, .span = span };
    }

    // Moves past an item that isn't an element
    fn passOther(self: *Flow, cell: GridCell, item_height: f64) void {
        if (cell.wraps) {
            self.offset += self.line + self.gap;
            self.line = 0;
        }
        self.pass(cell);
        self.line = @max(self.line, item_height);
    }

    // Moves past a ::before or ::after among items: `outer` is its height
    fn passGenerated(self: *Flow, box: *const StyleManager.GeneratedBox, outer: f64) void {
        switch (self.mode) {
            .grid => |tracks| self.passOther(self.placedCell(box.column, tracks), outer),
            else => self.passText(outer),
        }
    }

    // The width of the column a grid's text goes in
    fn nextColumnWidth(self: *const Flow, grid: *Element, owner: *Frame) f64 {
        const tracks = self.mode.grid;
        const gap = owner._style_manager.gap(grid, .width);
        const columns = sizedColumns(grid, tracks, gap, owner) orelse return gridTrackWidth(grid, tracks, gap, owner);
        return columns.widths[self.autoCell(1).column];
    }

    // Moves past an item of the row
    fn pass(self: *Flow, cell: GridCell) void {
        self.column = cell.column + cell.span;
    }

    // How many columns an item takes
    fn gridSpan(placement: StyleManager.GridLines, tracks: u32) u32 {
        const span: u32 = if (placement.span != 0) placement.span else blk: {
            const s = gridLine(placement.start, tracks) orelse break :blk 1;
            const e = gridLine(placement.end, tracks) orelse break :blk 1;
            break :blk if (e > s) e - s else 1;
        };
        return std.math.clamp(span, 1, tracks);
    }

    // A line's column index, null for auto
    fn gridLine(line: i8, tracks: u32) ?u32 {
        if (line > 0) {
            return @as(u32, @intCast(line)) - 1;
        }
        if (line < 0) {
            const from_end: u32 = @intCast(-@as(i32, line));
            return (tracks + 1) -| from_end;
        }
        return null;
    }
};

// A grid's item is as wide as the columns it spans and the gaps
// between them, less its margins; one that doesn't stretch fits in that.
fn gridItemWidth(item: *Element, grid: *Element, sizing: StyleManager.WidthSizing, edges: Edges, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    const tracks = gridTrackCount(grid, owner);
    const gap = style_manager.gap(grid, .width);
    const is_placed = isPlaced(grid, owner);
    if (is_placed or style_manager.gridTracks(grid).flow_column) {
        // An item added or gone is a column more or less
        style_manager.layout_memo.setSizesOthers(grid);
    }
    const placed = style_manager.gridItem(item, grid);
    const span: f64 = @floatFromInt(if (is_placed) placedCell(item, grid, owner).columns else Flow.gridSpan(placed.column, tracks));
    const area = gridTrackWidth(grid, tracks, gap, owner) * span + gap * (span - 1);
    return widthInArea(item, area, sizing, placed.fits, edges, owner);
}

// The width of a grid's item without a declared length, in an area that wide
fn widthInArea(item: *Element, area: f64, sizing: StyleManager.WidthSizing, fits: bool, edges: Edges, owner: *Frame) f64 {
    if (sizing == .percent) {
        return edges.outer(@max(0, sizing.percent.of(area)));
    }
    const room = @max(0, area - owner._style_manager.inlineMargins(item, area));
    return if (fits) fitContent(item, room, edges, owner) else room;
}

// Its content's width, its text unwrapped.
fn intrinsicWidth(self: *Element, edges: Edges, owner: *Frame) f64 {
    // The boxes inside it take their width from its content's
    owner._style_manager.layout_memo.setSizesOthers(self);
    return contentWidth(self, .clipped, owner) + edges.total;
}

// fit-content (CSS Sizing §5.1): its content's width, but no wider than
// `available` unless its longest word needs it.
fn fitContent(self: *Element, available: f64, edges: Edges, owner: *Frame) f64 {
    const width = intrinsicWidth(self, edges, owner);
    if (width <= available) {
        return width;
    }
    return @max(available, contentWidth(self, .min, owner) + edges.total);
}

// The columns share the grid's width, less the gaps between them, evenly: those
// of a grid sizedColumns doesn't size.
fn gridTrackWidth(grid: *Element, tracks: u32, gap: f64, owner: *Frame) f64 {
    const count: f64 = @floatFromInt(tracks);
    return @max(0, innerWidth(grid, owner) - gap * (count - 1)) / count;
}

/// A grid's item: its left from the grid's, where justify-self puts it in its
/// area (CSS Grid 1 §10.3). Its own left margin isn't in it (see marginOn).
pub fn gridItemLeft(item: *Element, grid: *Element, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    const place = style_manager.inlinePlace(item, grid);
    if (place.before == 0 and place.rtl == false) {
        // Most items
        return gridItemStart(item, grid, &place, owner);
    }
    const area: GridArea = .of(item, grid, owner);
    const left = if (place.rtl) innerWidth(grid, owner) - area.start - area.width else area.start;
    const free = area.width - boxWidth(item, owner) - style_manager.inlineMargins(item, area.width);
    const autos = style_manager.autoMargins(item) != 0;
    if (free > 0 and autos) {
        // They take it (see autoMarginLeft)
        return left;
    }
    if (free < 0 and (place.safe or autos or area.sized == false)) {
        // At the start. A column that isn't sized would have grown to hold
        // the item.
        return if (place.rtl) left + free else left;
    }
    return left + free * place.before;
}

// The columns a grid's item spans and the gaps between them
const GridArea = struct {
    start: f64, // see gridItemStart
    width: f64,
    // Whether its columns declare sizes (see sizedColumns)
    sized: bool,

    fn of(item: *Element, grid: *Element, owner: *Frame) GridArea {
        const style_manager = &owner._style_manager;
        if (isPlaced(grid, owner)) {
            return ofCell(placedCell(item, grid, owner), grid, gridTrackCount(grid, owner), owner);
        }
        const wraps = style_manager.childFlow(grid) == .grid;
        if (wraps == false and style_manager.gridTracks(grid).sized == false) {
            return .{ .start = 0, .width = innerWidth(grid, owner), .sized = false };
        }
        const tracks = gridTrackCount(grid, owner);
        return ofCell(.{
            .column = if (wraps) gridItemColumn(item, grid, tracks, owner) else 0,
            .columns = Flow.gridSpan(style_manager.gridColumn(item), tracks),
        }, grid, tracks, owner);
    }

    // `tracks`: how many the grid has
    fn ofCell(cell: GridPlacement.Cell, grid: *Element, tracks: u32, owner: *Frame) GridArea {
        const gap = owner._style_manager.gap(grid, .width);
        const column = cell.column;
        const span = cell.columns;
        const start = columnStart(grid, column, tracks, gap, owner);
        if (sizedColumns(grid, tracks, gap, owner)) |columns| {
            const first = @min(column, tracks);
            const end = @min(first + span, tracks);
            return .{
                .start = start,
                .width = sum(columns.widths[first..end]) + columns.gap * @as(f64, @floatFromInt((end - first) -| 1)),
                .sized = true,
            };
        }
        const track = gridTrackWidth(grid, tracks, gap, owner);
        return .{
            .start = start,
            .width = track * @as(f64, @floatFromInt(span)) + gap * @as(f64, @floatFromInt(span - 1)),
            .sized = false,
        };
    }
};

// How far an item's first column is from the edge the grid's first one is at
fn gridItemStart(item: *Element, grid: *Element, place: *const StyleManager.InlinePlace, owner: *Frame) f64 {
    if (isPlaced(grid, owner)) {
        return GridArea.of(item, grid, owner).start;
    }
    if (place.wraps == false and place.tracks.sized == false) {
        return 0;
    }
    const tracks = if (place.tracks.fits) gridTrackCount(grid, owner) else trackCount(grid, place.tracks, owner);
    const column = if (place.wraps) gridItemColumn(item, grid, tracks, owner) else 0;
    return columnStart(grid, column, tracks, owner._style_manager.gap(grid, .width), owner);
}

fn columnStart(grid: *Element, column: u32, tracks: u32, gap: f64, owner: *Frame) f64 {
    if (sizedColumns(grid, tracks, gap, owner)) |columns| {
        const before = @min(column, tracks);
        return columns.lead + sum(columns.widths[0..before]) + columns.gap * @as(f64, @floatFromInt(before));
    }
    return (gridTrackWidth(grid, tracks, gap, owner) + gap) * @as(f64, @floatFromInt(column));
}

// A wrapping grid's item's column, which boxOffset caches with its offset
fn gridItemColumn(item: *Element, grid: *Element, tracks: u32, owner: *Frame) u32 {
    _ = boxOffset(item, grid, owner);
    const placement = owner._style_manager.layout_memo.getCachedPlacement(item, grid) orelse return gridColumnByWalk(item, grid, tracks, owner);
    return placement.column & ~cross_shifted;
}

// gridItemWidth in a grid whose columns declare sizes, null in another. All of
// the grid's items are cached at once: each one's column comes from the walk.
fn sizedItemWidth(item: *Element, grid: *Element, owner: *Frame) ?f64 {
    const style_manager = &owner._style_manager;
    // Most grids' don't: before anything gridItemWidth reads again
    if (style_manager.gridTracks(grid).sized == false and isPlaced(grid, owner) == false) {
        return null;
    }
    const tracks = gridTrackCount(grid, owner);
    const gap = style_manager.gap(grid, .width);
    var columns = sizedColumns(grid, tracks, gap, owner) orelse return null;
    // The grids in its items can take their place
    columns.widths = owner.local_arena.dupe(f64, columns.widths) catch return null;
    const memo = &style_manager.layout_memo;
    // An item added or gone moves the ones after it to columns of other widths
    memo.setSizesOthers(grid);

    var own: ?f64 = null;
    var cells: GridCells = .init(grid, tracks, owner);
    while (cells.next()) |cell| {
        const el = switch (cell.item) {
            .el => |el| el,
            else => continue,
        };
        if (el != item and (memo.getCachedLayout(el, .box_width) != null or el.getElementAxis(owner, .width).explicit)) {
            continue;
        }
        const end = @min(cell.column + cell.span, tracks);
        const area = sum(columns.widths[cell.column..end]) + columns.gap * @as(f64, @floatFromInt(end - cell.column - 1));
        const edges: Edges = .of(el, .width, true, owner);
        const fits = style_manager.gridItem(el, grid).fits;
        const width = clampWidth(el, widthInArea(el, area, style_manager.widthSizing(el), fits, edges, owner), .box, edges, owner);
        if (el == item) {
            own = width;
        } else {
            memo.setCacheLayout(el, .box_width, width);
        }
    }
    return own;
}

// A grid's items, with their columns
const GridCells = struct {
    owner: *Frame,
    tracks: u32,
    flow: Flow,
    items: GridItems,
    // Those of a grid whose items are placed
    placed: ?[]const LayoutMemo.GridItem,

    const GridItems = Items(.{ .through = true, .text = .column, .generated = true });

    fn init(grid: *Element, tracks: u32, owner: *Frame) GridCells {
        return .{
            .owner = owner,
            .tracks = tracks,
            .flow = .{ .mode = .{ .grid = tracks } },
            .items = .init(grid, owner),
            .placed = if (isPlaced(grid, owner)) placedItems(grid, owner).items else null,
        };
    }

    const Cell = struct { item: GridItems.Item, column: u32, span: u32 };

    fn next(self: *GridCells) ?Cell {
        if (self.placed) |placed| {
            if (placed.len == 0) {
                return null;
            }
            self.placed = placed[1..];
            const item: GridItems.Item = switch (placed[0].item) {
                .el => |el| .{ .el = el },
                .text => |text| .{ .text = .{ .min = text.min, .full = text.full } },
                .generated => |box| .{ .generated = box },
            };
            return .{ .item = item, .column = placed[0].cell.column, .span = placed[0].cell.columns };
        }
        while (self.items.next(self.owner)) |item| {
            const cell = switch (item) {
                .el => |el| self.flow.gridCell(el, self.tracks, self.owner),
                .text => self.flow.autoCell(1),
                .generated => |box| self.flow.placedCell(box.column, self.tracks),
                .wrapper => continue,
                .other => comptime unreachable,
            };
            self.flow.pass(cell);
            return .{ .item = item, .column = cell.column, .span = cell.span };
        }
        return null;
    }
};

// A grid's columns, when they declare sizes: null when they share the grid's
// width evenly (see gridTrackWidth)
fn sizedColumns(grid: *Element, tracks: u32, gap: f64, owner: *Frame) ?LayoutMemo.SizedColumns.Columns {
    const style_manager = &owner._style_manager;
    if (tracks > max_sized_columns or (style_manager.gridTracks(grid).sized == false and isPlaced(grid, owner) == false)) {
        return null;
    }
    if (style_manager.layout_memo.getSizedColumns(grid)) |columns| {
        return columns;
    }
    const inner = innerWidth(grid, owner);
    const declared = owner.local_arena.alloc(StyleManager.GridTrack, tracks) catch return null;
    const fill = if (style_manager.gridTracks(grid).fills) style_manager.gridFill(grid, inner, gap) else 0;
    style_manager.gridColumns(grid, columnsBefore(grid, owner), fill, inner, declared);
    const measured = GridColumns.measure(grid, declared, false, owner) catch return null;
    const count: f64 = @floatFromInt(tracks);
    const room = inner - gap * (count - 1);
    const justify = style_manager.gridJustify(grid);
    var columns: LayoutMemo.SizedColumns.Columns = .{ .widths = measured.widths(room, justify == .flex_start, owner) catch return null, .lead = 0, .gap = gap };
    // Below 0 when they overflow, which center and end do on the other side
    const free = room - sum(columns.widths);
    switch (justify) {
        .flex_start, .start => {},
        .center => columns.lead = free / 2,
        .end => columns.lead = free,
        .space_between => if (free > 0 and tracks > 1) {
            columns.gap += free / (count - 1);
        },
        .space_around => if (free > 0) {
            columns.lead = free / count / 2;
            columns.gap += free / count;
        },
        .space_evenly => if (free > 0) {
            columns.lead = free / (count + 1);
            columns.gap += columns.lead;
        },
        .flex_end, .left, .right => unreachable, // see gridJustify
    }
    style_manager.layout_memo.setSizedColumns(grid, columns);
    return columns;
}

// Past this many, columns share the width evenly
const max_sized_columns = 10_000;

// How many implicit columns a grid has before the first it declares
fn columnsBefore(grid: *Element, owner: *Frame) u32 {
    return if (isPlaced(grid, owner)) gridPlacement(grid, owner).columns_before else 0;
}

// contentWidth of a grid, from its columns; null when those follow its width
noinline fn sizedContentWidth(grid: *Element, least: bool, owner: *Frame) ?f64 {
    const style_manager = &owner._style_manager;
    const declared = style_manager.gridTracks(grid);
    const is_placed = isPlaced(grid, owner);
    if (is_placed and declared.fills) {
        // Where those are placed follows the grid's width
        return null;
    }
    // A repeat(auto-fill) is there once
    const fill = if (declared.fills) style_manager.gridFill(grid, 0, 0) else 0;
    const count = @max(1, if (is_placed) gridPlacement(grid, owner).columns else if (declared.flow_column) flowColumnCount(grid, owner) else declared.tracks + fill);
    if (count > max_sized_columns) {
        return null;
    }
    const tracks = owner.local_arena.alloc(StyleManager.GridTrack, count) catch return null;
    style_manager.gridColumns(grid, columnsBefore(grid, owner), fill, null, tracks);
    const columns = GridColumns.measure(grid, tracks, true, owner) catch return null;
    const gaps = style_manager.gap(grid, .width) * @as(f64, @floatFromInt(count - 1));
    return (columns.contentWidth(least, owner) catch return null) + gaps;
}

// A grid's columns, sized as CSS Grid §12 does. An fr column holds its
// content only when another one is sized by its own: measuring every item for
// a `200px 1fr` isn't worth it.
const GridColumns = struct {
    tracks: []const StyleManager.GridTrack,
    // What each column's items ask of it: an auto one's least (their
    // automatic minimum), their min-content and their max-content widths
    least: []f64,
    min: []f64,
    full: []f64,

    // `fractions`: whether the fr ones' content is needed too
    fn measure(grid: *Element, tracks: []const StyleManager.GridTrack, fractions: bool, owner: *Frame) !GridColumns {
        const arena = owner.local_arena;
        const self: GridColumns = .{
            .tracks = tracks,
            .least = try arena.alloc(f64, tracks.len),
            .min = try arena.alloc(f64, tracks.len),
            .full = try arena.alloc(f64, tracks.len),
        };
        for ([_][]f64{ self.least, self.min, self.full }) |sizes| {
            @memset(sizes, 0);
        }
        const by_content = for (tracks) |track| {
            if (byContent(track) or (fractions and track.max == .fr)) break true;
        } else false;
        if (by_content == false) {
            return self;
        }
        const gap = owner._style_manager.gap(grid, .width);
        // One column's items first, then what those spanning more need past them
        for ([_]bool{ false, true }) |spanning| {
            var cells: GridCells = .init(grid, @intCast(tracks.len), owner);
            while (cells.next()) |cell| {
                if ((cell.span > 1) != spanning) {
                    continue;
                }
                const start = cell.column;
                const end = @min(start + cell.span, tracks.len);
                if (needsContent(tracks[start..end]) == false) {
                    continue;
                }
                const min, const full, const least = switch (cell.item) {
                    .el => |el| blk: {
                        const min = widthContribution(el, .min, owner);
                        break :blk .{ min, @max(min, widthContribution(el, .full, owner)), automaticMinimum(el, min, owner) };
                    },
                    .text => |text| .{ text.min, text.full, text.min },
                    // Its width isn't tracked
                    .generated => continue,
                    .wrapper, .other => unreachable,
                };
                if (spanning == false) {
                    self.least[start] = @max(self.least[start], least);
                    self.min[start] = @max(self.min[start], min);
                    self.full[start] = @max(self.full[start], full);
                    continue;
                }
                const gaps = gap * @as(f64, @floatFromInt(end - start - 1));
                self.span(self.least, start, end, least - gaps);
                self.span(self.min, start, end, min - gaps);
                self.span(self.full, start, end, full - gaps);
            }
        }
        return self;
    }

    fn byContent(track: StyleManager.GridTrack) bool {
        return switch (track.max) {
            .auto, .min_content, .max_content, .fit_content => true,
            .fr => track.min == .min_content or track.min == .max_content,
            .px => track.min != .px,
        };
    }

    fn needsContent(tracks: []const StyleManager.GridTrack) bool {
        for (tracks) |track| {
            if (track.min != .px or track.max != .px) return true;
        }
        return false;
    }

    // Shares what an item needs past the columns it spans between those its
    // content can size: the fr ones if it spans any
    fn span(self: *const GridColumns, sizes: []f64, start: usize, end: usize, needed: f64) void {
        var missing = needed;
        var flexible = false;
        for (self.tracks[start..end], sizes[start..end]) |track, size| {
            missing -= if (track.max == .px and track.min == .px) track.min.px else size;
            flexible = flexible or track.max == .fr;
        }
        if (missing <= 0) {
            return;
        }
        var count: f64 = 0;
        for (self.tracks[start..end]) |track| {
            if (takes(track, flexible)) count += 1;
        }
        for (self.tracks[start..end], sizes[start..end]) |track, *size| {
            if (takes(track, flexible)) size.* += missing / count;
        }
    }

    fn takes(track: StyleManager.GridTrack, flexible: bool) bool {
        return if (flexible) track.max == .fr else track.max != .px or track.min != .px;
    }

    // The grid's content width, when that's what sizes it
    fn contentWidth(self: *const GridColumns, least: bool, owner: *Frame) !f64 {
        const bases, const limits = try self.bounds(owner);
        var total: f64 = 0;
        // Wide enough for each fr column's content at its share
        var fraction: f64 = 0;
        var factors: f64 = 0;
        for (self.tracks, 0..) |track, i| {
            if (least) {
                total += bases[i];
            } else if (track.max == .fr) {
                factors += track.max.fr;
                fraction = @max(fraction, @max(bases[i], self.full[i]) / @max(1, track.max.fr));
            } else {
                total += limits[i];
            }
        }
        return total + fraction * factors;
    }

    // Each column's least width, and what it grows to
    fn bounds(self: *const GridColumns, owner: *Frame) !struct { []f64, []f64 } {
        const bases = try owner.local_arena.alloc(f64, self.tracks.len);
        const limits = try owner.local_arena.alloc(f64, self.tracks.len);
        for (self.tracks, 0..) |track, i| {
            const base = switch (track.min) {
                .px => |px| px,
                .auto => switch (track.max) {
                    .px => |px| @min(self.least[i], px),
                    .fit_content => |px| @min(self.least[i], px),
                    else => self.least[i],
                },
                .min_content => self.min[i],
                .max_content => self.full[i],
                .fr, .fit_content => unreachable,
            };
            const limit = switch (track.max) {
                .px => |px| px,
                .auto, .max_content => self.full[i],
                .min_content => self.min[i],
                .fit_content => |px| @min(self.full[i], px),
                .fr => base,
            };
            bases[i] = base;
            limits[i] = @max(base, limit);
        }
        return .{ bases, limits };
    }

    // The columns' widths in `room`, the grid's less its gaps. `stretch`:
    // whether the auto ones take what's left of it.
    fn widths(self: *const GridColumns, room: f64, stretch: bool, owner: *Frame) ![]f64 {
        const count = self.tracks.len;
        const result, const limits = try self.bounds(owner);

        // Up to their limits, by equal shares
        var free = room - sum(result[0..count]);
        while (free > 1e-6) {
            var growing: f64 = 0;
            for (result[0..count], limits[0..count]) |width, limit| {
                if (width < limit) growing += 1;
            }
            if (growing == 0) {
                break;
            }
            const share = free / growing;
            for (result[0..count], limits[0..count]) |*width, limit| {
                if (width.* < limit) {
                    const more = @min(share, limit - width.*);
                    // Not by adding: a rounding error would leave it growing
                    width.* = if (more < share) limit else width.* + more;
                    free -= more;
                }
            }
        }

        if (try self.shareFractions(room, result, owner)) {
            return result;
        }
        if (stretch == false) {
            return result;
        }
        // Without an fr column, the auto ones stretch
        var autos: f64 = 0;
        for (self.tracks) |track| {
            if (track.max == .auto) autos += 1;
        }
        if (free > 0 and autos > 0) {
            for (self.tracks, result[0..count]) |track, *width| {
                if (track.max == .auto) width.* += free / autos;
            }
        }
        return result;
    }

    // Shares what the other columns leave between the fr ones. One whose
    // content is wider than its share keeps that. False without an fr column.
    fn shareFractions(self: *const GridColumns, room: f64, result: []f64, owner: *Frame) !bool {
        const frozen = try owner.local_arena.alloc(bool, result.len);
        @memset(frozen, false);
        while (true) {
            var left = room;
            var factors: f64 = 0;
            var any = false;
            for (self.tracks, 0..) |track, i| {
                if (track.max == .fr) {
                    any = true;
                    if (frozen[i] == false) {
                        factors += track.max.fr;
                        continue;
                    }
                }
                left -= result[i];
            }
            if (any == false) {
                return false;
            }
            // Factors under 1 in all don't take the whole
            const share = @max(0, left) / @max(1, factors);
            var again = false;
            for (self.tracks, 0..) |track, i| {
                if (track.max == .fr and frozen[i] == false and result[i] > share * track.max.fr) {
                    frozen[i] = true;
                    again = true;
                }
            }
            if (again) {
                continue;
            }
            for (self.tracks, 0..) |track, i| {
                if (track.max == .fr and frozen[i] == false) {
                    result[i] = share * track.max.fr;
                }
            }
            return true;
        }
    }
};

// What an auto column gives an item at least: its min-content, `min`, unless it
// scrolls or its min-width says otherwise (CSS Grid §6.6)
fn automaticMinimum(self: *Element, min: f64, owner: *Frame) f64 {
    const style_manager = &owner._style_manager;
    if (style_manager.widthLimits(self).min == null and style_manager.clipsOverflowX(self) == false) {
        return min;
    }
    if (self.getElementAxis(owner, .width).explicit) {
        return min;
    }
    const edges: Edges = .of(self, .width, false, owner);
    return clampWidth(self, edges.total, .contribution, edges, owner) + style_manager.inlineMargins(self, null);
}

// The item's column without the cache
fn gridColumnByWalk(item: *Element, grid: *Element, tracks: u32, owner: *Frame) u32 {
    var cells: GridCells = .init(grid, tracks, owner);
    while (cells.next()) |cell| {
        if (cell.item == .el and cell.item.el == item) {
            return cell.column;
        }
    }
    return 0;
}

fn gridPlacement(grid: *Element, owner: *Frame) GridPlacement {
    return owner._style_manager.layout_memo.gridPlacement(grid) orelse placedItems(grid, owner).placement;
}

// A wrapping grid's columns: its fixed tracks, and as many repeat(auto-fill)
// ones as its width holds with a gap between each.
fn gridTrackCount(grid: *Element, owner: *Frame) u32 {
    if (isPlaced(grid, owner)) {
        return gridPlacement(grid, owner).columns;
    }
    const tracks = owner._style_manager.gridTracks(grid);
    if (tracks.fits and tracks.flow_column == false) {
        const memo = &owner._style_manager.layout_memo;
        if (memo.getColumnCount(grid)) |count| {
            return count;
        }
        const count = fittedColumns(grid, owner);
        memo.setColumnCount(grid, count);
        memo.setFitted(grid, count);
        return count;
    }
    return trackCount(grid, tracks, owner);
}

/// How many columns a grid with a repeat(auto-fit) keeps: not the empty ones at
/// its end (CSS Grid 1 §7.2.3.2). Its items follow each other, so those are
/// past the ones on its first row. TODO: one between two of them goes too.
pub fn fittedColumns(grid: *Element, owner: *Frame) u32 {
    const tracks = owner._style_manager.gridTracks(grid);
    const declared = trackCount(grid, tracks, owner);
    var count: u32 = @max(1, tracks.tracks);
    var cells: GridCells = .init(grid, declared, owner);
    while (cells.next()) |cell| {
        count = @max(count, cell.column + cell.span);
        if (count >= declared) {
            return declared;
        }
    }
    return count;
}

fn trackCount(grid: *Element, tracks: StyleManager.GridTracks, owner: *Frame) u32 {
    const style_manager = &owner._style_manager;
    var count: u32 = tracks.tracks;
    if (tracks.fills) {
        count += style_manager.gridFill(grid, innerWidth(grid, owner), style_manager.gap(grid, .width));
    }
    if (tracks.flow_column) {
        count = @max(count, flowColumnCount(grid, owner));
    }
    return @max(count, 1);
}

// How many columns the items of a grid-auto-flow: column one take on their row,
// and at least those it declares
fn flowColumnCount(grid: *Element, owner: *Frame) u32 {
    const style_manager = &owner._style_manager;
    if (style_manager.layout_memo.getColumnCount(grid)) |count| {
        return count;
    }
    const declared: u32 = @max(style_manager.gridTracks(grid).tracks, 1);
    var count = declared;
    var column: u32 = 0;
    // Not in `order`: it doesn't change how many there are, and a grid with
    // areas is put in order by its columns
    var items: Items(.{ .through = true, .text = .column, .generated = true }) = .init(grid, owner);
    while (items.next(owner)) |item| {
        const placement: StyleManager.GridLines = switch (item) {
            .el => |el| style_manager.gridColumn(el),
            .text => .{},
            .generated => |box| box.column,
            .wrapper => continue,
            .other => comptime unreachable,
        };
        const start = Flow.gridLine(placement.start, declared) orelse 0;
        const end = Flow.gridLine(placement.end, declared) orelse 0;
        const span = if (placement.span != 0) placement.span else if (placement.start != 0 and end > start) end - start else 1;
        column = @max(column, start) + span;
        count = @max(count, column);
    }
    style_manager.layout_memo.setColumnCount(grid, count);
    return count;
}
