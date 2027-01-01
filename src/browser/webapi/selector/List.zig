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

const PageGroup = @import("../../PageGroup.zig");
const Frame = @import("../../Frame.zig");

const Node = @import("../Node.zig");
const ShadowRoot = @import("../ShadowRoot.zig");
const CustomElementRegistry = @import("../CustomElementRegistry.zig");
const ValidityState = @import("../element/html/ValidityState.zig");
const Part = @import("Selector.zig").Part;
const Selector = @import("Selector.zig");
const TreeWalker = @import("../TreeWalker.zig").Full;
const GenericIterator = @import("../collections/iterator.zig").Entry;

const List = @This();

_nodes: []const *Node,
_arena: *lp.Arena,
// For the [somewhat common] case where we just have an #id selector
// we can avoid allocating a slice and just use this.
_single_node: [1]*Node = undefined,

pub const EntryIterator = GenericIterator(Iterator, null);
pub const KeyIterator = GenericIterator(Iterator, "0");
pub const ValueIterator = GenericIterator(Iterator, "1");

pub fn deinit(self: *const List, _: *PageGroup) void {
    self._arena.release();
}

pub fn collect(
    allocator: std.mem.Allocator,
    root: *Node,
    selector: Selector.Selector,
    nodes: *std.ArrayList(*Node),
    nth: *NthCache,
    frame: *Frame,
) !void {
    switch (optimizeSelector(root, &selector, nth, frame)) {
        .none => {},
        .one => |node| try nodes.append(allocator, node),
        .walk => |walk| {
            var tw = TreeWalker.init(walk.root, .{});
            if (walk.exclude_root) {
                _ = tw.next();
            }

            while (tw.next()) |node| {
                if (matches(node, walk.selector, root, nth, frame)) {
                    try nodes.append(allocator, node);
                }
            }
        },
    }
}

// A selector list is matched in one walk so results come out in document
// order. The #id shortcut narrows a single selector, so it isn't used here.
pub fn collectAny(
    allocator: std.mem.Allocator,
    root: *Node,
    selectors: []const Selector.Selector,
    nodes: *std.ArrayList(*Node),
    nth: *NthCache,
    frame: *Frame,
) !void {
    var tw = TreeWalker.init(root, .{});
    _ = tw.next(); // only descendants match
    while (tw.next()) |node| {
        if (matchesAny(node, selectors, .{ .scope = root }, nth, frame)) {
            try nodes.append(allocator, node);
        }
    }
}

pub fn initOneAny(root: *Node, selectors: []const Selector.Selector, nth: *NthCache, frame: *Frame) ?*Node {
    var tw = TreeWalker.init(root, .{});
    _ = tw.next(); // only descendants match
    while (tw.next()) |node| {
        if (matchesAny(node, selectors, .{ .scope = root }, nth, frame)) {
            return node;
        }
    }
    return null;
}

// used internally to find the first match
pub fn initOne(root: *Node, selector: Selector.Selector, nth: *NthCache, frame: *Frame) ?*Node {
    const walk = switch (optimizeSelector(root, &selector, nth, frame)) {
        .none => return null,
        .one => |node| return node,
        .walk => |walk| walk,
    };

    var tw = TreeWalker.init(walk.root, .{});
    if (walk.exclude_root) {
        _ = tw.next();
    }
    while (tw.next()) |node| {
        if (matches(node, walk.selector, root, nth, frame)) {
            return node;
        }
    }
    return null;
}

const OptimizeResult = union(enum) {
    // nothing can match
    none,
    // the only candidate, already matched against the full selector
    one: *Node,
    walk: struct {
        root: *Node,
        exclude_root: bool,
        selector: Selector.Selector,
    },
};

fn optimizeSelector(root: *Node, selector: *const Selector.Selector, nth: *NthCache, frame: *Frame) OptimizeResult {
    const anchor = findIdSelector(selector) orelse return .{
        .walk = .{
            .root = root,
            .selector = selector.*,
            // Always exclude root - querySelector only returns descendants
            .exclude_root = true,
        },
    };

    // If we have a selector with an #id, we can make a pretty easy and
    // powerful optimization. We can use the node for that id as the new
    // root, and only match the selectors after it. However, we'll need to
    // make sure that node matches the selectors before it (the prefix).
    const id = anchor.id;
    const segment_index = anchor.segment_index;

    // id fast-path (O(1) hash map lookup). That's the common case, but
    // if the id actually isn't unique (it happens) or isn't under the root,
    // we need to walk
    const id_element = switch (Frame.getUniqueElementByIdFromNode(root, id)) {
        .none => return .none,
        .one => |el| el,
        .many => {
            // multiple elements with the same id, can't be optimized
            return .{ .walk = .{
                .root = root,
                .selector = selector.*,
                .exclude_root = true,
            } };
        },
    };
    const id_node = id_element.asNode();

    const id_is_subject = if (segment_index) |i| i + 1 == selector.segments().len else selector.segments().len == 0;
    if (id_node == root or !root.contains(id_node)) {
        if (id_is_subject) return .none;
        // Otherwise matches can still be below root (`#outer p` with #outer
        // an ancestor of root), so walk it.
        return .{ .walk = .{
            .root = root,
            .selector = selector.*,
            .exclude_root = true,
        } };
    }

    // A unique ID on the subject leaves one candidate. Check the full
    // selector with the original query root as :scope.
    if (id_is_subject) {
        if (!matches(id_node, selector.*, root, nth, frame)) return .none;
        return .{ .one = id_node };
    }

    if (segment_index == null) {
        // Check the combinator of the first segment
        const first_combinator = selector.segments()[0].combinator;
        if (first_combinator == .next_sibling or first_combinator == .subsequent_sibling) {
            // Cannot optimize: matches are siblings, not descendants of the ID node
            // Fall back to searching the entire tree
            return .{ .walk = .{
                .root = root,
                .selector = selector.*,
                .exclude_root = true,
            } };
        }

        // Safe to optimize for descendant/child combinators
        return .{ .walk = .{
            .root = id_node,
            .selector = selector.*,
            .exclude_root = true,
        } };
    }

    // ID is in one of the segments
    const seg_idx = segment_index.?;

    // Check if there are segments after the ID
    if (seg_idx + 1 < selector.segments().len) {
        // Check the combinator of the segment after the ID
        const next_combinator = selector.segments()[seg_idx + 1].combinator;
        if (next_combinator == .next_sibling or next_combinator == .subsequent_sibling) {
            // Cannot optimize: matches are siblings, not descendants
            return .{ .walk = .{
                .root = root,
                .selector = selector.*,
                .exclude_root = true,
            } };
        }
    }

    // If there's a prefix selector, we need to verify that the id_node's
    // ancestors match it. We construct a selector up to and including the ID segment.
    const prefix_selector: Selector.Selector = .init(selector.first(), selector.segments()[0 .. seg_idx + 1]);

    if (!matches(id_node, prefix_selector, root, nth, frame)) {
        return .none;
    }

    // Return a selector starting from the segments after the ID
    return .{ .walk = .{
        .root = id_node,
        .selector = .init(selector.segments()[seg_idx].compound(), selector.segments()[seg_idx + 1 ..]),
        .exclude_root = false,
    } };
}

pub fn getLength(self: *const List) usize {
    return self._nodes.len;
}

pub fn keys(self: *List, frame: *Frame) !*KeyIterator {
    return .init(.{ .list = self }, frame);
}

pub fn values(self: *List, frame: *Frame) !*ValueIterator {
    return .init(.{ .list = self }, frame);
}

pub fn entries(self: *List, frame: *Frame) !*EntryIterator {
    return .init(.{ .list = self }, frame);
}

pub fn getAtIndex(self: *const List, index: usize) ?*Node {
    if (index >= self._nodes.len) {
        return null;
    }
    return self._nodes[index];
}

const NodeList = @import("../collections/NodeList.zig");
pub fn runtimeGenericWrap(self: *List, _: *const Frame) !*NodeList {
    const nl = try self._arena.create(NodeList);
    nl.* = .{
        ._data = .{ .selector_list = self },
    };
    return nl;
}

const IdAnchor = struct {
    id: []const u8,
    segment_index: ?usize, // null if ID is in first compound
};

// Rightmost (last) is best because it minimizes the subtree we need to search
fn findIdSelector(selector: *const Selector.Selector) ?IdAnchor {
    // Check segments from right to left
    var i = selector.segments().len;
    while (i > 0) {
        i -= 1;
        const compound = selector.segments()[i].compound().parts;
        if (compound.len != 1) {
            continue;
        }
        const part = compound[0];
        if (part == .id) {
            return .{ .id = part.id, .segment_index = i };
        }
    }

    // A single compound can include other tests alongside the ID.
    if (selector.segments().len == 0 or selector.first().parts.len == 1) {
        for (selector.first().parts) |part| {
            if (part == .id) return .{ .id = part.id, .segment_index = null };
        }
    }

    return null;
}

// Where a selector is matched. `scope` is what :scope matches: a query's root,
// or the document for a sheet. `tree` is the shadow root or document (when null)
// whose sheet holds the selector.
pub const Context = struct {
    scope: *Node,
    tree: ?*ShadowRoot = null,
};

pub fn matches(node: *Node, selector: Selector.Selector, scope: *Node, nth: ?*NthCache, frame: *Frame) bool {
    return matchesIn(node, selector, .{ .scope = scope }, nth, frame);
}

pub fn matchesIn(node: *Node, selector: Selector.Selector, ctx: Context, nth: ?*NthCache, frame: *Frame) bool {
    const el = node.is(Node.Element) orelse return false;
    return matchSides(el, selector, ctx, nth, frame) == .both;
}

/// `matches`, telling where it failed: the rightmost compound, or what's
/// left of it, which depends on the element alone and not on that compound.
pub const Sides = enum { both, subject_failed, left_failed };

pub fn matchSides(el: *Node.Element, selector: Selector.Selector, ctx: Context, nth: ?*NthCache, frame: *Frame) Sides {
    if (!matchesCompound(el, selector.rightmost(), ctx, nth, frame)) {
        return .subject_failed;
    }
    if (selector.segments().len == 0) {
        return .both;
    }
    if (matchSegments(el.asNode(), selector, selector.segments().len - 1, null, ctx, nth, frame)) {
        return .both;
    }
    return .left_failed;
}

// Match segments backward, with support for backtracking on subsequent_sibling
fn matchSegments(node: *Node, selector: Selector.Selector, segment_index: usize, root: ?*Node, ctx: Context, nth: ?*NthCache, frame: *Frame) bool {
    const segment = selector.segments()[segment_index];
    const target_compound = if (segment_index == 0)
        selector.first()
    else
        selector.segments()[segment_index - 1].compound();

    const matched: ?*Node = switch (segment.combinator) {
        .descendant => matchDescendant(node, target_compound, root, ctx, nth, frame),
        .child => matchChild(node, target_compound, root, ctx, nth, frame),
        .next_sibling => matchNextSibling(node, target_compound, ctx, nth, frame),
        .subsequent_sibling => {
            // For subsequent_sibling, try all matching siblings with backtracking.
            const first_decides = blk: {
                // Given #c > .a ~ .b
                // We don't have to visit each of .b's siblings if the parent
                // of the first matching .a sibling isn't `#c`..because every
                // sibling shares the same parent, so if it isn't true for one
                // it isn't true for any of them. Only a `+`, checking each
                // candidate's own neighbour, needs every candidate tried.
                if (segment_index == 0) {
                    break :blk true;
                }
                break :blk selector.segments()[segment_index - 1].combinator != .next_sibling;
            };
            var sibling = node.previousSibling();
            while (sibling) |s| {
                const sibling_el = s.is(Node.Element) orelse {
                    sibling = s.previousSibling();
                    continue;
                };

                if (matchesCompound(sibling_el, target_compound, ctx, nth, frame)) {
                    // If we're at the first segment, we found a match
                    if (segment_index == 0) {
                        return true;
                    }
                    // Try to match remaining segments from this sibling
                    if (matchSegments(s, selector, segment_index - 1, root, ctx, nth, frame)) {
                        return true;
                    }
                    if (first_decides) {
                        return false;
                    }
                    // This sibling didn't work, try the next one
                }
                sibling = s.previousSibling();
            }
            return false;
        },
    };

    // For non-subsequent_sibling combinators, matched is either the node or null
    if (segment.combinator != .subsequent_sibling) {
        const current = matched orelse return false;
        if (segment_index == 0) {
            return true;
        }
        return matchSegments(current, selector, segment_index - 1, root, ctx, nth, frame);
    }

    // subsequent_sibling already handled its recursion above
    return false;
}

// Find an ancestor that matches the compound (any distance up the tree)
fn matchDescendant(node: *Node, compound: Selector.Compound, root: ?*Node, ctx: Context, nth: ?*NthCache, frame: *Frame) ?*Node {
    var current = parentIn(node, ctx);

    while (current) |ancestor| {
        if (ancestor.is(Node.Element)) |ancestor_el| {
            if (matchesCompound(ancestor_el, compound, ctx, nth, frame)) {
                return ancestor;
            }
        }

        // Stop if we've reached the boundary
        if (root) |boundary| {
            if (ancestor == boundary) {
                return null;
            }
        }

        current = parentIn(ancestor, ctx);
    }

    return null;
}

// Find the direct parent if it matches the compound
fn matchChild(node: *Node, compound: Selector.Compound, root: ?*Node, ctx: Context, nth: ?*NthCache, frame: *Frame) ?*Node {
    const parent = parentIn(node, ctx) orelse return null;

    // Don't match beyond the root boundary
    // If there's a boundary, check if parent is outside (an ancestor of) the boundary
    if (root) |boundary| {
        if (!boundary.contains(parent)) {
            return null;
        }
    }

    const parent_el = parent.is(Node.Element) orelse return null;

    if (matchesCompound(parent_el, compound, ctx, nth, frame)) {
        return parent;
    }

    return null;
}

// Find the immediately preceding sibling if it matches the compound
fn matchNextSibling(node: *Node, compound: Selector.Compound, ctx: Context, nth: ?*NthCache, frame: *Frame) ?*Node {
    var sibling = node.previousSibling();

    // For next_sibling (+), we need the immediately preceding element sibling
    while (sibling) |s| {
        const sibling_el = s.is(Node.Element) orelse {
            // Skip non-element nodes
            sibling = s.previousSibling();
            continue;
        };

        // Found an element - check if it matches
        if (matchesCompound(sibling_el, compound, ctx, nth, frame)) {
            return s;
        }
        // we found an element, it wasn't a match, we're done
        return null;
    }

    return null;
}

// The parent for a combinator: past a shadow tree's top, its host when the
// selector is that tree's, and nothing past the host: its ancestors are in
// another tree.
fn parentIn(node: *Node, ctx: Context) ?*Node {
    if (ctx.tree) |tree| {
        if (node == tree._host.asNode()) {
            return null;
        }
        const parent = node._parent orelse return null;
        return if (parent == tree.asNode()) tree._host.asNode() else parent;
    }
    return node._parent;
}

fn matchesCompound(el: *Node.Element, compound: Selector.Compound, ctx: Context, nth: ?*NthCache, frame: *Frame) bool {
    if (ctx.tree) |tree| {
        if (el == tree._host) {
            return matchesFeaturelessHost(el, compound, ctx, nth, frame);
        }
    }
    // For compound selectors, ALL parts must match
    for (compound.parts) |*part| {
        if (!matchesPart(el, part, ctx, nth, frame)) {
            return false;
        }
    }
    return true;
}

// Seen from its shadow tree, the host has no tag, class or attribute: only
// :host and :host(<compound>) match it, the latter when the host, seen as
// any element, matches the compound.
fn matchesFeaturelessHost(el: *Node.Element, compound: Selector.Compound, ctx: Context, nth: ?*NthCache, frame: *Frame) bool {
    var host = false;
    for (compound.parts) |part| {
        switch (part) {
            .universal => {},
            .pseudo_class => |pseudo| switch (pseudo) {
                .host => host = true,
                .host_matching => |argument| {
                    if (matchesCompound(el, argument, .{ .scope = ctx.scope }, nth, frame) == false) {
                        return false;
                    }
                    host = true;
                },
                else => return false,
            },
            else => return false,
        }
    }
    return host;
}

/// As this changes, we need to review Parser.neverMatches to make sure it's still in sync.
pub fn matchesPart(el: *Node.Element, part: *const Part, ctx: Context, nth: ?*NthCache, frame: *Frame) bool {
    switch (part.*) {
        .id => |id| {
            const element_id = el.getAttributeInterned("id") orelse return false;
            return std.mem.eql(u8, element_id, id);
        },
        .class => |cls| {
            const class_attr = el.getAttributeInterned("class") orelse return false;
            return Selector.classAttributeContains(class_attr, cls);
        },
        .tag => |tag| {
            // Optimized: compare enum directly
            const element_tag = el.getTag();
            if (element_tag == tag) {
                return true;
            }
            // Elements without a dedicated Tag (XML, other namespaces) match by name
            return element_tag == .unknown and std.ascii.eqlIgnoreCase(el.getLocalName(), @tagName(tag));
        },
        .tag_name => |tag_name| {
            if (el._namespace == .html) {
                return std.mem.eql(u8, el.getTagNameLower(), tag_name);
            }
            return std.ascii.eqlIgnoreCase(el.getLocalName(), tag_name);
        },
        .universal => return true,
        .pseudo_class => |pseudo| return matchesPseudoClass(el, pseudo, ctx, nth, frame),
        .attribute => |attr| return matchesAttribute(el, attr),
        .pseudo_element, .never => return false,
    }
}

// `lower` is the lowercased selector name. Foreign element names keep their
// case (foreignObject, pubDate), so those compare case-insensitively.
fn matchesTagName(el: *Node.Element, lower: []const u8) bool {
    if (el._namespace == .html) {
        return std.mem.eql(u8, el.getTagNameLower(), lower);
    }
    return std.ascii.eqlIgnoreCase(el.getLocalName(), lower);
}

fn matchesAttribute(el: *Node.Element, attr: *const Selector.Attribute) bool {
    // Attribute names match ASCII case-insensitively on HTML elements (both
    // sides lowercased) and case-sensitively on foreign elements, whose
    // attributes are stored as written.
    const name = if (el._namespace == .html) attr.name else attr.original_name;
    const value = el.getAttributeSafe(name) orelse {
        return false;
    };
    return matchesAttributeValue(value, attr, el._namespace == .html);
}

// std.mem.find compares the needle at every position. Attribute values and
// needles are short, and most values hold no byte the needle starts with.
fn contains(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) {
        return true;
    }
    if (needle.len > haystack.len) {
        return false;
    }
    const starts = haystack[0 .. haystack.len - needle.len + 1];
    var from: usize = 0;
    while (std.mem.findScalarPos(u8, starts, from, needle[0])) |at| : (from = at + 1) {
        if (std.mem.eql(u8, haystack[at + 1 ..][0 .. needle.len - 1], needle[1..])) {
            return true;
        }
    }
    return false;
}

/// Whether an attribute holding `value` matches `attr`, on an HTML element
/// or a foreign one.
pub fn matchesAttributeValue(value: []const u8, attr: *const Selector.Attribute, html: bool) bool {
    const case_insensitive = switch (attr.value_case) {
        .sensitive => false,
        .insensitive => true,
        .html_legacy => html,
    };

    switch (attr.matcher) {
        .presence => return true,
        .exact => |expected| {
            return if (case_insensitive)
                std.ascii.eqlIgnoreCase(value, expected)
            else
                std.mem.eql(u8, value, expected);
        },
        .substring => |expected| {
            return if (case_insensitive)
                std.ascii.findIgnoreCase(value, expected) != null
            else
                contains(value, expected);
        },
        .starts_with => |expected| {
            return if (case_insensitive)
                std.ascii.startsWithIgnoreCase(value, expected)
            else
                std.mem.startsWith(u8, value, expected);
        },
        .ends_with => |expected| {
            return if (case_insensitive)
                std.ascii.endsWithIgnoreCase(value, expected)
            else
                std.mem.endsWith(u8, value, expected);
        },
        .word => |expected| {
            // Space-separated word match (like class names)
            var it = std.mem.tokenizeAny(u8, value, &std.ascii.whitespace);
            while (it.next()) |word| {
                const same = if (case_insensitive)
                    std.ascii.eqlIgnoreCase(word, expected)
                else
                    std.mem.eql(u8, word, expected);

                if (same) return true;
            }
            return false;
        },
        .prefix_dash => |expected| {
            // Matches value or value- prefix (for language codes like en, en-US)
            if (case_insensitive) {
                if (std.ascii.eqlIgnoreCase(value, expected)) return true;
                if (value.len > expected.len and value[expected.len] == '-') {
                    return std.ascii.eqlIgnoreCase(value[0..expected.len], expected);
                }
            } else {
                if (std.mem.eql(u8, value, expected)) return true;
                if (value.len > expected.len and value[expected.len] == '-') {
                    return std.mem.eql(u8, value[0..expected.len], expected);
                }
            }
            return false;
        },
    }
}

fn attributeContainsWord(value: []const u8, word: []const u8) bool {
    var remaining = value;
    while (remaining.len > 0) {
        const trimmed = std.mem.trimStart(u8, remaining, &std.ascii.whitespace);
        if (trimmed.len == 0) return false;

        const end = std.mem.findAny(u8, trimmed, &std.ascii.whitespace) orelse trimmed.len;
        const current_word = trimmed[0..end];

        if (std.mem.eql(u8, current_word, word)) {
            return true;
        }

        if (end >= trimmed.len) break;
        remaining = trimmed[end..];
    }
    return false;
}

// What Chrome shows a focus ring on even after a mouse press: a text or date
// field, a select, a textarea, an editing host.
fn showsMouseFocus(el: *Node.Element) bool {
    if (el.is(Node.Element.Html.Input)) |input| {
        return switch (input._input_type) {
            .text, .password, .email, .url, .tel, .search, .number => true,
            .date, .time, .@"datetime-local", .month, .week => true,
            else => false,
        };
    }
    return el.is(Node.Element.Html.TextArea) != null or el.is(Node.Element.Html.Select) != null or el.isEditable();
}

// https://html.spec.whatwg.org/multipage/semantics-other.html#selector-read-write
fn isReadWrite(el: *Node.Element) bool {
    if (el.is(Node.Element.Html.Input)) |input| {
        return input.readonlyApplies() and !el.hasAttributeInterned("readonly") and !el.isDisabled();
    }
    if (el.is(Node.Element.Html.TextArea) != null) {
        return !el.hasAttributeInterned("readonly") and !el.isDisabled();
    }
    return el.isEditable();
}

// Only input, select and textarea can be required, and an input only for the
// types the required attribute applies to.
fn isRequired(el: *Node.Element) bool {
    if (el.hasAttributeInterned("required") == false) {
        return false;
    }
    if (el.is(Node.Element.Html.Input)) |input| {
        return input.requiredApplies();
    }
    return el.is(Node.Element.Html.Select) != null or el.is(Node.Element.Html.TextArea) != null;
}

// An input or textarea with a placeholder, empty: the hint shows
fn isPlaceholderShown(el: *Node.Element) bool {
    // An empty placeholder too, as Chrome has it
    if (el.hasAttributeInterned("placeholder") == false) {
        return false;
    }
    if (el.is(Node.Element.Html.Input)) |input| {
        return input.placeholderApplies() and input.getValue().len == 0;
    }
    if (el.is(Node.Element.Html.TextArea)) |textarea| {
        return textarea.valueIsEmpty();
    }
    return false;
}

fn isOptional(el: *Node.Element) bool {
    if (el.is(Node.Element.Html.Input) == null and
        el.is(Node.Element.Html.Select) == null and
        el.is(Node.Element.Html.TextArea) == null and
        el.is(Node.Element.Html.Button) == null)
    {
        return false;
    }
    return isRequired(el) == false;
}

// Null when :in-range and :out-of-range both don't apply: not an input
// candidate for constraint validation, or no range limitations.
fn isInRange(el: *Node.Element) ?bool {
    const input = el.is(Node.Element.Html.Input) orelse return null;
    if (!input.getWillValidate()) {
        return null;
    }
    return input.isInRange();
}

// https://html.spec.whatwg.org/multipage/semantics-other.html#selector-default
fn isDefault(el: *Node.Element, frame: *Frame) bool {
    if (el.is(Node.Element.Html.Option) != null) {
        return el.hasAttributeInterned("selected");
    }
    if (el.is(Node.Element.Html.Input)) |input| {
        if (input._input_type == .checkbox or input._input_type == .radio) {
            return el.hasAttributeInterned("checked");
        }
    }
    if (Node.Element.Html.Form.isSubmitButton(el) == false) {
        return false;
    }
    const form = Node.Element.Html.Form.ownerOf(el) orelse return false;
    return form.getDefaultButton(frame) == el;
}

// A pointer inside a subframe also designates its containing iframe in the
// parent document. Within each document, :hover follows flat-tree ancestry.
fn isHovered(node: *Node, frame: *Frame) bool {
    // Even a negative match can now be part of a cached style.
    frame.page.hover_selector_observed = true;
    var target = frame.page.input_hover_target orelse return false;
    const document = node.ownerDocument(frame) orelse return false;
    var owner = target.ownerFrame(frame) orelse return false;
    while (owner.document != document) {
        const iframe = owner.iframe orelse return false;
        target = iframe.asElement();
        owner = owner.parent orelse return false;
    }
    var current: ?*Node = target.asNode();
    while (current) |ancestor| : (current = ancestor.flatTreeParent(owner)) {
        if (ancestor == node) return true;
    }
    return false;
}

fn matchesPseudoClass(el: *Node.Element, pseudo: Selector.PseudoClass, ctx: Context, nth: ?*NthCache, frame: *Frame) bool {
    const node = el.asNode();
    switch (pseudo) {
        // State pseudo-classes
        .modal => {
            const dialog = el.is(Node.Element.Html.Dialog) orelse return false;
            return dialog.isModal(frame);
        },
        .popover_open => return @import("../element/popover.zig").isOpen(el, frame),
        .checked => {
            if (el.is(Node.Element.Html.Input)) |input| {
                return input.getChecked();
            }
            if (el.is(Node.Element.Html.Option)) |option| {
                return option.getSelected();
            }
            return false;
        },
        .disabled => {
            return el.isDisabled();
        },
        .enabled => {
            return el.hasDisabledConcept() and !el.isDisabled();
        },
        .indeterminate => {
            const input = el.is(Node.Element.Html.Input) orelse return false;
            return switch (input._input_type) {
                .checkbox => input.getIndeterminate(),
                else => false,
            };
        },

        // Form validation
        .valid => {
            if (el.is(Node.Element.Html.Form)) |form| {
                return !formHasInvalidControl(form, frame);
            }
            if (el.is(Node.Element.Html.FieldSet) != null) {
                return !hasInvalidDescendant(node, frame);
            }
            return ValidityState.isValid(el, frame) orelse false;
        },
        .invalid => {
            if (el.is(Node.Element.Html.Form)) |form| {
                return formHasInvalidControl(form, frame);
            }
            if (el.is(Node.Element.Html.FieldSet) != null) {
                return hasInvalidDescendant(node, frame);
            }
            return ValidityState.isValid(el, frame) == false;
        },
        .required => return isRequired(el),
        .optional => return isOptional(el),
        .in_range => return isInRange(el) == true,
        .out_of_range => return isInRange(el) == false,
        .placeholder_shown => return isPlaceholderShown(el),
        .read_only => return !isReadWrite(el),
        .read_write => return isReadWrite(el),
        .default => return isDefault(el, frame),

        // User interaction
        .hover => return isHovered(node, frame),
        .active => return false,
        .focus => {
            const doc = node.ownerDocument(frame) orelse return false;
            const active = doc._active_element orelse return false;
            return active == el;
        },
        .focus_within => {
            const doc = node.ownerDocument(frame) orelse return false;
            const active = doc._active_element orelse return false;
            return node.contains(active.asNode());
        },
        .focus_visible => {
            const doc = node.ownerDocument(frame) orelse return false;
            const active = doc._active_element orelse return false;
            return active == el and (doc._mouse_focus == false or showsMouseFocus(el));
        },

        // Link states. In a headless browser no link is ever visited, so
        // :link matches every hyperlink (a or area with an href attribute)
        // and :visited matches nothing.
        .link, .any_link => {
            const tag = el.getTag();
            if (tag != .a and tag != .area) return false;
            return el.hasAttributeInterned("href");
        },
        .visited => return false,
        // Only the host matches them, featureless (matchesFeaturelessHost)
        .host, .host_matching => return false,
        .target => {
            const element_id = el.getAttributeInterned("id") orelse return false;
            const doc = node.ownerDocument(frame) orelse return false;
            const location = doc.getLocation() orelse return false;
            const hash = location.getHash();
            if (hash.len <= 1) return false;
            return std.mem.eql(u8, element_id, hash[1..]);
        },

        // Tree structural
        .root => {
            const parent = node.parentNode() orelse return false;
            return parent._type == .document;
        },
        .scope => {
            // :scope matches the reference element (querySelector root);
            // for a document that is its root element
            const scope = ctx.scope;
            if (scope._type == .document) {
                const parent = node.parentNode() orelse return false;
                return parent == scope;
            }
            return node == scope;
        },
        .empty => {
            // Only element and content (non-empty text/cdata) children affect
            // emptiness; comments and processing instructions are ignored.
            var it = node.childrenIterator();
            while (it.next()) |child| {
                switch (child._type) {
                    .cdata => {
                        const cdata = child.subtype(Node.CData);
                        switch (cdata._type) {
                            .comment, .processing_instruction => {},
                            else => if (cdata.getLength() > 0) return false,
                        }
                    },
                    else => return false,
                }
            }
            return true;
        },
        .first_child => return isFirstChild(el),
        .last_child => return isLastChild(el),
        .only_child => return isFirstChild(el) and isLastChild(el),
        .first_of_type => return isFirstOfType(el),
        .last_of_type => return isLastOfType(el),
        .only_of_type => return isFirstOfType(el) and isLastOfType(el),
        .nth_child => |pattern| return matchesNthChild(el, pattern, nth),
        .nth_last_child => |pattern| return matchesNthLastChild(el, pattern, nth),
        .nth_child_of => |nth_of| return matchesNthChildOf(el, nth_of, false, ctx, nth, frame),
        .nth_last_child_of => |nth_of| return matchesNthChildOf(el, nth_of, true, ctx, nth, frame),
        .nth_of_type => |pattern| return matchesNthOfType(el, pattern, nth),
        .nth_last_of_type => |pattern| return matchesNthLastOfType(el, pattern, nth),

        // Custom elements
        // https://dom.spec.whatwg.org/#concept-element-defined
        .defined => {
            if (el._flags.builtin_undefined) return false;
            const custom = el.is(Node.Element.Html.Custom) orelse return true;
            if (custom._definition != null) return !custom._upgrade_in_progress;
            return !CustomElementRegistry.isValidName(custom._tag_name.str());
        },

        // Functional
        .lang => |expected| {
            if (expected.len == 0) return false;
            // The element's language is the nearest ancestor-or-self lang attribute.
            const lang = blk: {
                var current: ?*Node = node;
                while (current) |cur| : (current = cur.parentNode()) {
                    switch (cur._type) {
                        .element => {
                            if (cur.subtype(Node.Element).getAttributeInterned("lang")) |value| {
                                break :blk value;
                            }
                        },
                        else => {},
                    }
                }
                return false;
            };
            if (lang.len < expected.len) {
                return false;
            }
            // Match the exact language or a `-` separated sub-tag prefix
            // (:lang(en) matches lang="en-AU"), ASCII case-insensitively.
            if (!std.ascii.eqlIgnoreCase(lang[0..expected.len], expected)) {
                return false;
            }
            return lang.len == expected.len or lang[expected.len] == '-';
        },
        .dir => |expected| {
            const rtl = std.ascii.eqlIgnoreCase(expected, "rtl");
            if (!rtl and !std.ascii.eqlIgnoreCase(expected, "ltr")) return false;
            return directionIsRtl(el) == rtl;
        },
        .not => |selectors| {
            for (selectors) |selector| {
                if (matchesIn(node, selector, ctx, nth, frame)) {
                    return false;
                }
            }
            return true;
        },
        .is => |selectors| {
            for (selectors) |selector| {
                if (matchesIn(node, selector, ctx, nth, frame)) {
                    return true;
                }
            }
            return false;
        },
        .where => |selectors| {
            for (selectors) |selector| {
                if (matchesIn(node, selector, ctx, nth, frame)) {
                    return true;
                }
            }
            return false;
        },
        .has => |selectors| {
            // Arguments were absolutized at parse time (":has(~ .a)" is stored
            // as ":scope ~ .a"), so candidates are matched with :scope bound to
            // this element. The leading combinator decides where candidates can
            // live: sibling combinators anchor them in the parent's subtree,
            // descendant/child in this element's own subtree.
            for (selectors) |selector| {
                const search_root = switch (selector.segments()[0].combinator) {
                    .next_sibling, .subsequent_sibling => node.parentNode() orelse continue,
                    .descendant, .child => node,
                };

                var tw = TreeWalker.init(search_root, .{});
                _ = tw.next(); // the search root itself is never a candidate
                while (tw.next()) |candidate| {
                    if (matchesIn(candidate, selector, .{ .scope = node, .tree = ctx.tree }, nth, frame)) {
                        return true;
                    }
                }
            }
            return false;
        },
    }
}

// A form owns its controls anywhere in the document - an element with a
// form=<id> attribute belongs to the form even outside the form's subtree -
// so :valid/:invalid on a form must walk its control iterator, not its
// descendants. This also skips descendants owned by a *different* form.
fn formHasInvalidControl(form: *Node.Element.Html.Form, frame: *Frame) bool {
    var it = form.iterator(.{}, frame);
    while (it.next()) |control| {
        if (ValidityState.isValid(control, frame) == false) return true;
    }
    return false;
}

fn hasInvalidDescendant(parent: *Node, frame: *Frame) bool {
    var child = parent.firstChild();
    while (child) |c| {
        if (c.is(Node.Element)) |child_el| {
            if (ValidityState.isValid(child_el, frame) == false) return true;
        }
        if (hasInvalidDescendant(c, frame)) return true;
        child = c.nextSibling();
    }
    return false;
}

fn isFirstChild(el: *Node.Element) bool {
    const node = el.asNode();
    var sibling = node.previousSibling();

    // Check if there are any element siblings before this one
    while (sibling) |s| {
        if (s.is(Node.Element)) |_| {
            return false;
        }
        sibling = s.previousSibling();
    }

    return true;
}

fn isLastChild(el: *Node.Element) bool {
    const node = el.asNode();
    var sibling = node.nextSibling();

    // Check if there are any element siblings after this one
    while (sibling) |s| {
        if (s.is(Node.Element)) |_| {
            return false;
        }
        sibling = s.nextSibling();
    }

    return true;
}

// Custom and unknown elements share a Tag, so those compare by name.
fn isSameType(a: *Node.Element, b: *Node.Element) bool {
    const tag = a.getTag();
    if (b.getTag() != tag) return false;
    return switch (tag) {
        .custom, .unknown => std.mem.eql(u8, a.getTagNameLower(), b.getTagNameLower()),
        else => true,
    };
}

fn isFirstOfType(el: *Node.Element) bool {
    const node = el.asNode();
    var sibling = node.previousSibling();

    // Check if there are any element siblings of the same type before this one
    while (sibling) |s| {
        const sibling_el = s.is(Node.Element) orelse {
            sibling = s.previousSibling();
            continue;
        };

        if (isSameType(sibling_el, el)) {
            return false;
        }

        sibling = s.previousSibling();
    }

    return true;
}

fn isLastOfType(el: *Node.Element) bool {
    const node = el.asNode();
    var sibling = node.nextSibling();

    // Check if there are any element siblings of the same type after this one
    while (sibling) |s| {
        const sibling_el = s.is(Node.Element) orelse {
            sibling = s.nextSibling();
            continue;
        };

        if (isSameType(sibling_el, el)) {
            return false;
        }

        sibling = s.nextSibling();
    }

    return true;
}

fn matchesNthChild(el: *Node.Element, pattern: Selector.NthPattern, nth: ?*NthCache) bool {
    return matchesNthPattern(getChildIndex(el, nth), pattern);
}

fn matchesNthLastChild(el: *Node.Element, pattern: Selector.NthPattern, nth: ?*NthCache) bool {
    return matchesNthPattern(getChildIndexFromEnd(el, nth), pattern);
}

fn matchesNthChildOf(el: *Node.Element, nth_of: Selector.NthOf, from_end: bool, ctx: Context, nth: ?*NthCache, frame: *Frame) bool {
    // With a <= 0 (":nth-child(2 of .y)", "-n+3 of .y") only indexes up to b
    // can match, so stop counting once past it.
    const max_index: usize = if (nth_of.pattern.a > 0) std.math.maxInt(usize) else blk: {
        if (nth_of.pattern.b < 1) return false;
        break :blk @intCast(nth_of.pattern.b);
    };

    const node = el.asNode();
    if (!matchesAny(node, nth_of.selectors, ctx, nth, frame)) {
        return false;
    }

    var index: usize = 1;
    var sibling = if (from_end) node.nextSibling() else node.previousSibling();
    while (sibling) |s| {
        if (s.is(Node.Element) != null and matchesAny(s, nth_of.selectors, ctx, nth, frame)) {
            index += 1;
            if (index > max_index) return false;
        }
        sibling = if (from_end) s.nextSibling() else s.previousSibling();
    }
    return matchesNthPattern(index, nth_of.pattern);
}

fn matchesAny(node: *Node, selectors: []const Selector.Selector, ctx: Context, nth: ?*NthCache, frame: *Frame) bool {
    for (selectors) |selector| {
        if (matchesIn(node, selector, ctx, nth, frame)) {
            return true;
        }
    }
    return false;
}

fn matchesNthOfType(el: *Node.Element, pattern: Selector.NthPattern, nth: ?*NthCache) bool {
    return matchesNthPattern(getTypeIndex(el, nth), pattern);
}

fn matchesNthLastOfType(el: *Node.Element, pattern: Selector.NthPattern, nth: ?*NthCache) bool {
    return matchesNthPattern(getTypeIndexFromEnd(el, nth), pattern);
}

fn cachedOrdinals(el: *Node.Element, nth: ?*NthCache) ?NthCache.Ordinals {
    const cache = nth orelse return null;
    return cache.lookup(el);
}

fn indexedOrdinals(el: *Node.Element, nth: ?*NthCache) ?NthCache.Ordinals {
    const cache = nth orelse return null;
    return cache.indexAndLookup(el);
}

fn getChildIndex(el: *Node.Element, nth: ?*NthCache) usize {
    if (nth) |cache| {
        if (cache.walkedIndex(el, .child)) |index| {
            return index;
        }
    }
    if (cachedOrdinals(el, nth)) |o| {
        return o.child;
    }

    const node = el.asNode();
    var index: usize = 1;
    var sibling = node.previousSibling();

    while (sibling) |s| {
        if (s.is(Node.Element)) |_| {
            index += 1;
            if (index == NthCache.WALK_LIMIT) {
                if (indexedOrdinals(el, nth)) |o| {
                    return o.child;
                }
            }
        }
        sibling = s.previousSibling();
    }

    if (nth) |cache| {
        cache.setWalked(el, .child, index);
    }
    return index;
}

fn getChildIndexFromEnd(el: *Node.Element, nth: ?*NthCache) usize {
    if (nth) |cache| {
        if (cache.walkedIndex(el, .child_from_end)) |index| {
            return index;
        }
    }
    if (cachedOrdinals(el, nth)) |o| {
        return o.child_from_end;
    }

    const node = el.asNode();
    var index: usize = 1;
    var sibling = node.nextSibling();

    while (sibling) |s| {
        if (s.is(Node.Element)) |_| {
            index += 1;
            if (index == NthCache.WALK_LIMIT) {
                if (indexedOrdinals(el, nth)) |o| {
                    return o.child_from_end;
                }
            }
        }
        sibling = s.nextSibling();
    }

    if (nth) |cache| {
        cache.setWalked(el, .child_from_end, index);
    }
    return index;
}

fn getTypeIndex(el: *Node.Element, nth: ?*NthCache) usize {
    if (nth) |cache| {
        if (cache.walkedIndex(el, .of_type)) |index| {
            return index;
        }
    }
    if (cachedOrdinals(el, nth)) |o| {
        return o.of_type;
    }

    const node = el.asNode();

    var index: usize = 1;
    // The group is as wide as the siblings walked, not as the ones that share
    // the tag: a tag used once among thousands still has to switch over.
    var visited: usize = 0;
    var sibling = node.previousSibling();

    while (sibling) |s| {
        const sibling_el = s.is(Node.Element) orelse {
            sibling = s.previousSibling();
            continue;
        };

        if (isSameType(sibling_el, el)) {
            index += 1;
        }

        visited += 1;
        if (visited == NthCache.WALK_LIMIT) {
            if (indexedOrdinals(el, nth)) |o| {
                return o.of_type;
            }
        }

        sibling = s.previousSibling();
    }

    if (nth) |cache| {
        cache.setWalked(el, .of_type, index);
    }
    return index;
}

fn getTypeIndexFromEnd(el: *Node.Element, nth: ?*NthCache) usize {
    if (nth) |cache| {
        if (cache.walkedIndex(el, .of_type_from_end)) |index| {
            return index;
        }
    }
    if (cachedOrdinals(el, nth)) |o| {
        return o.of_type_from_end;
    }

    const node = el.asNode();

    var index: usize = 1;
    // The group is as wide as the siblings walked, not as the ones that share
    // the tag: a tag used once among thousands still has to switch over.
    var visited: usize = 0;
    var sibling = node.nextSibling();

    while (sibling) |s| {
        const sibling_el = s.is(Node.Element) orelse {
            sibling = s.nextSibling();
            continue;
        };

        if (isSameType(sibling_el, el)) {
            index += 1;
        }

        visited += 1;
        if (visited == NthCache.WALK_LIMIT) {
            if (indexedOrdinals(el, nth)) |o| {
                return o.of_type_from_end;
            }
        }

        sibling = s.nextSibling();
    }

    if (nth) |cache| {
        cache.setWalked(el, .of_type_from_end, index);
    }
    return index;
}

fn matchesNthPattern(index: usize, pattern: Selector.NthPattern) bool {
    // An index or a coefficient beyond half the i32 range never matches.
    const max = std.math.maxInt(i32) / 2;
    const min = @divTrunc(std.math.minInt(i32), 2);
    if (index > max or pattern.a > max or pattern.a < min or pattern.b > max or pattern.b < min) {
        return false;
    }

    // Enlarge to make sure subtraction below won't overflow.
    const a: i64 = pattern.a;
    const b: i64 = pattern.b;
    const index_i: i64 = @intCast(index);

    // Special case: a=0 means we're matching a specific index
    if (a == 0) {
        return index_i == b;
    }

    // For an+b pattern, we need to find if there's an integer n >= 0
    // such that an + b = index
    // Rearranging: n = (index - b) / a
    const diff = index_i - b;

    // Check if (index - b) is divisible by a
    if (@rem(diff, a) != 0) {
        return false;
    }

    const n = @divTrunc(diff, a);

    // n must be non-negative
    return n >= 0;
}

const Iterator = struct {
    index: u32 = 0,
    list: *List,

    const Entry = struct { u32, *Node };

    pub fn next(self: *Iterator, _: *const Frame) ?Entry {
        const index = self.index;
        if (index >= self.list._nodes.len) {
            return null;
        }
        self.index = index + 1;
        return .{ index, self.list._nodes[index] };
    }
};

// nth-child matches can be expensive when a node has many children. Whenever
// we encounter a parent with many children (>= WALK_LIMIT) we cache their
// ordinal position. (The cache entry has overhead, so if we don't have that
// many children, it's faster and more memory efficient to just walk).
pub const NthCache = struct {
    allocator: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(*const Node, Ordinals) = .empty,

    // The last element counted by walking its siblings, under WALK_LIMIT: a
    // cascade asks for the same element's index once per rule. 0: not counted.
    walked_el: ?*const Node.Element = null,
    walked: std.EnumArray(Ordinal, u32) = .initFill(0),

    // Never index a parent's children: for a cache that's cleared too often
    // (every tree change, for the cascade's) to get that work back.
    walk_only: bool = false,

    const Ordinal = enum { child, child_from_end, of_type, of_type_from_end };

    const WALK_LIMIT = 32;
    const Ordinals = struct {
        child: u32,
        child_from_end: u32,
        of_type: u32,
        of_type_from_end: u32,
    };

    const TypeCounts = struct {
        tags: [@typeInfo(Node.Element.Tag).@"enum".field_names.len]u32 = @splat(0),
        // Custom and unknown elements share a Tag, so those count by name.
        names: std.StringHashMapUnmanaged(u32) = .empty,

        fn get(self: *TypeCounts, allocator: std.mem.Allocator, el: *Node.Element) !*u32 {
            const tag = el.getTag();
            return switch (tag) {
                .custom, .unknown => (try self.names.getOrPutValue(allocator, el.getTagNameLower(), 0)).value_ptr,
                else => &self.tags[@backingInt(tag)],
            };
        }
    };

    pub fn deinit(self: *NthCache) void {
        self.entries.deinit(self.allocator);
    }

    /// The tree changed: nothing counted holds
    pub fn clear(self: *NthCache) void {
        if (self.walk_only == false) {
            self.entries.clearRetainingCapacity();
        }
        self.walked_el = null;
    }

    fn walkedIndex(self: *const NthCache, el: *const Node.Element, ordinal: Ordinal) ?usize {
        if (self.walked_el != el) {
            return null;
        }
        const count = self.walked.get(ordinal);
        return if (count == 0) null else count;
    }

    fn setWalked(self: *NthCache, el: *const Node.Element, ordinal: Ordinal, count: usize) void {
        if (self.walked_el != el) {
            self.walked_el = el;
            self.walked = .initFill(0);
        }
        self.walked.set(ordinal, std.math.lossyCast(u32, count));
    }

    fn lookup(self: *NthCache, el: *Node.Element) ?Ordinals {
        if (self.walk_only) {
            return null;
        }
        return self.entries.get(el.asNode());
    }

    fn indexAndLookup(self: *NthCache, el: *Node.Element) ?Ordinals {
        if (self.walk_only) {
            return null;
        }
        const node = el.asNode();
        const parent = node._parent orelse return null;
        self.index(parent) catch return null; // OOM, it'll just fallback to walk
        return self.entries.get(node);
    }

    fn index(self: *NthCache, parent: *Node) !void {
        var child_count: u32 = 0;
        var type_counts: TypeCounts = .{};
        defer type_counts.names.deinit(self.allocator);

        var it = parent.childrenIterator();
        while (it.next()) |child| {
            const el = child.is(Node.Element) orelse continue;
            child_count += 1;
            const of_type = try type_counts.get(self.allocator, el);
            of_type.* += 1;
            try self.entries.put(self.allocator, child, .{
                .child = child_count,
                .of_type = of_type.*,
                .child_from_end = undefined,
                .of_type_from_end = undefined,
            });
        }

        // The totals are only known once the forward pass is done.
        var seen_count: u32 = 0;
        it = parent.childrenIterator();
        while (it.next()) |child| {
            const el = child.is(Node.Element) orelse continue;
            seen_count += 1;
            const ordinals = self.entries.getPtr(child).?;
            ordinals.child_from_end = child_count - seen_count + 1;
            ordinals.of_type_from_end = (try type_counts.get(self.allocator, el)).* - ordinals.of_type + 1;
        }
    }
};

const testing = @import("../../../testing.zig");
test "Selector.List: contains" {
    try testing.expectEqual(true, contains("item c12", "c1"));
    try testing.expectEqual(true, contains("c1", "c1"));
    try testing.expectEqual(true, contains("ccc1", "cc1"));
    try testing.expectEqual(true, contains("abc", "c"));
    try testing.expectEqual(true, contains("abc", ""));
    try testing.expectEqual(false, contains("item c", "c1"));
    try testing.expectEqual(false, contains("c", "c1"));
    try testing.expectEqual(false, contains("", "c"));
    try testing.expectEqual(false, contains("scrolled", "c1"));
}

test "Selector.List: matchesNthPattern" {
    try testing.expectEqual(true, matchesNthPattern(3, .{ .a = 2, .b = 1 }));
    try testing.expectEqual(false, matchesNthPattern(4, .{ .a = 2, .b = 1 }));
    try testing.expectEqual(true, matchesNthPattern(2, .{ .a = -1, .b = 3 }));
    try testing.expectEqual(false, matchesNthPattern(4, .{ .a = -1, .b = 3 }));
    try testing.expectEqual(true, matchesNthPattern(5, .{ .a = 0, .b = 5 }));
    try testing.expectEqual(true, matchesNthPattern(1, .{ .a = 1, .b = -5 }));

    // The edges of the i32 range, and of the half of it that can match
    const max = std.math.maxInt(i32);
    const min = std.math.minInt(i32);
    const half_max = max / 2;
    const half_min = @divTrunc(min, 2);
    const coefficients = [_]i32{ min, min + 1, half_min - 1, half_min, half_min + 1, -3, -2, -1, 0, 1, 2, 3, half_max - 1, half_max, half_max + 1, max - 1, max };
    const indexes = [_]usize{ 0, 1, 2, 3, half_max - 1, half_max, half_max + 1, max, @as(usize, max) + 1, std.math.maxInt(usize) };

    for (coefficients) |a| {
        for (coefficients) |b| {
            for (indexes) |index| {
                const in_range = index <= half_max and a >= half_min and a <= half_max and b >= half_min and b <= half_max;
                // Is there an n >= 0 with a*n + b == index?
                const expected = in_range and blk: {
                    const offset = @as(i128, index) - b;
                    if (a == 0) {
                        break :blk offset == 0;
                    }
                    const n = @divFloor(offset, a);
                    break :blk n >= 0 and n * a == offset;
                };
                try testing.expectEqual(expected, matchesNthPattern(index, .{ .a = a, .b = b }));
            }
        }
    }
}

test "Selector.List: matching in a shadow tree's context" {
    const Frame_ = @import("../../Frame.zig");
    const SelectorParser = @import("Parser.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const doc = frame.document;
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try doc.asNode().appendChild(body, frame);
    const host = try doc.createElement("div", null, frame);
    try host.setAttributeSafe(comptime .wrap("class"), .wrap("open"), frame);
    _ = try body.appendChild(host.asNode(), frame);
    const shadow = try host.attachShadow(.{ .mode = .open }, frame);
    try Frame_.parse.htmlAsChildren(frame, shadow.asNode(), "<p class=\"top\"><b>x</b></p>");
    const top = shadow.asNode().firstChild().?;
    const b = top.firstChild().?;

    const in_tree: Context = .{ .scope = doc.asNode(), .tree = shadow };
    const in_document: Context = .{ .scope = doc.asNode() };
    const cases = [_]struct { []const u8, *Node, bool, bool }{
        // selector, element, in its tree, in the document's
        .{ ":host", host.asNode(), true, false },
        .{ ":host(.open)", host.asNode(), true, false },
        .{ ":host(.closed)", host.asNode(), false, false },
        .{ ":host(div)", host.asNode(), true, false },
        // featureless: nothing but :host matches the host
        .{ "div", host.asNode(), false, true },
        .{ ".open", host.asNode(), false, true },
        .{ ":host.open", host.asNode(), false, false },
        .{ "*", host.asNode(), false, true },
        // the walk goes past the tree's top to its host
        .{ ":host > .top", top, true, false },
        .{ ":host(.open) b", b, true, false },
        .{ ":host .top > b", b, true, false },
        .{ "div > .top", top, false, false },
        .{ "div b", b, false, false },
        .{ ".top b", b, true, true },
        // not past the host: its ancestors are the document's
        .{ "body .top", top, false, false },
        .{ "body :host", host.asNode(), false, false },
        .{ "body > :host", host.asNode(), false, false },
    };
    for (cases) |case| {
        const selector = (try SelectorParser.parseAll(testing.arena_allocator, case[0]))[0];
        try testing.expectEqual(case[2], matchesIn(case[1], selector, in_tree, null, frame));
        try testing.expectEqual(case[3], matchesIn(case[1], selector, in_document, null, frame));
    }
}

/// An element's directionality: the nearest ancestor-or-self HTML element
/// with dir="ltr" or dir="rtl", a shadow tree's host included, else left to
/// right. An <input type=tel> is left to right. dir=auto and <bdi> would take
/// the direction of their first strong character; like the direction property's
/// mapping of dir, they inherit instead.
/// https://html.spec.whatwg.org/multipage/dom.html#the-directionality
fn directionIsRtl(el: *Node.Element) bool {
    var current: ?*Node = el.asNode();
    while (current) |node| {
        if (node.is(ShadowRoot)) |root| {
            current = root.getHost().asNode();
            continue;
        }
        current = node.parentNode();
        const cur = node.is(Node.Element) orelse continue;
        if (cur._type != .html) continue;
        if (cur.getDir()) |dir| {
            if (std.ascii.eqlIgnoreCase(dir, "rtl")) return true;
            if (std.ascii.eqlIgnoreCase(dir, "ltr")) return false;
        } else if (cur.is(Node.Element.Html.Input)) |input| {
            if (input._input_type == .tel) return false;
        }
    }
    return false;
}
