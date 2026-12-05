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

const Page = @import("../Page.zig");
const StyleManager = @import("../StyleManager.zig");

const Element = @import("../webapi/Element.zig");
const Selector = @import("../webapi/selector/Selector.zig");
const SelectorList = @import("../webapi/selector/List.zig");
const SelectorParser = @import("../webapi/selector/Parser.zig");

const properties = @import("properties.zig");
const DeclarationBlock = @import("DeclarationBlock.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;

// The cascade of every property the sheets declare, for getComputedStyle
// (`--experimental-features computedstyle`).
const Cascade = @This();

// The rules as the rebuild met them, i.e. in document order
sources: std.ArrayList(Source) = .empty,

// Built on the first read. Uses StyleManager's arena. Both the arena and cascade
// are reset in every StyleManager rebuild.
index: ?Index = null,

winners_version: usize = 0,
winners: std.AutoHashMapUnmanaged(WinnerKey, Winner) = .empty,

pub const Source = struct {
    selector_text: []const u8,
    // The rule's block, as stored: a write to it rebuilds the StyleManager
    // before the next read.
    declarations: []const DeclarationBlock.Entry,
    // The StyleManager's id for the rule's layer, which stamps `rank` once it
    // has ordered them.
    layer: ?u16,
    rank: u16 = UNLAYERED_RANK,
    // StyleManager.container_rules index + 1, 0 for none
    container: u16,
};

const Rule = struct {
    selector: Selector.Selector,
    source: u32,
    // Of the rule's normal declarations, see importantPriority
    priority: u64,
};

const RuleIds = std.ArrayList(u32);

const WinnerKey = struct {
    el: *Element,
    id: properties.Id,
};

const Winner = struct {
    value: ?[]const u8,
    priority: u64,
};

// Rules by the id, class or tag their subject must have: an element only
// checks the ones filed under its own.
const Index = struct {
    rules: std.ArrayList(Rule) = .empty,
    id: std.StringHashMapUnmanaged(RuleIds) = .empty,
    class: std.StringHashMapUnmanaged(RuleIds) = .empty,
    tag: std.AutoHashMapUnmanaged(Element.Tag, RuleIds) = .empty,
    other: RuleIds = .empty,
    // The attributes the rules' selectors read, besides class and id
    attribute_names: std.HashMapUnmanaged([]const u8, void, StyleManager.AttributeNameContext, std.hash_map.default_max_load_percentage) = .empty,
};

// Packed like the StyleManager's: important:1 | layer rank:11 |
// specificity:30 | document order:22.
const UNLAYERED_RANK: u16 = std.math.maxInt(u11);
const SPEC_SHIFT: u6 = 22;
const RANK_SHIFT: u6 = 52;
const RANK_MASK: u64 = @as(u64, UNLAYERED_RANK) << RANK_SHIFT;
const IMPORTANT_BIT: u64 = 1 << 63;
const MAX_ORDER: u32 = std.math.maxInt(u22);
// The style attribute beats every rule, and an !important rule beats it
const INLINE_PRIORITY: u64 = IMPORTANT_BIT - 1;
const INLINE_IMPORTANT_PRIORITY: u64 = std.math.maxInt(u64);

pub fn addRule(self: *Cascade, arena: Allocator, selector_text: []const u8, block: *const DeclarationBlock, layer: ?u16, container: u16) !void {
    if (block.length() == 0) {
        return;
    }
    try self.sources.append(arena, .{
        .selector_text = selector_text,
        .declarations = block.entries(),
        .layer = layer,
        .container = container,
    });
    if (self.index) |*index| {
        // A rule appended without a rebuild, which moves no version when it
        // declares nothing the StyleManager tracks.
        try self.indexSource(arena, index, self.sources.items.len - 1);
        self.winners.clearRetainingCapacity();
    }
}

/// Whether writing attribute `name` can change what a rule's selector matches.
pub fn readsAttribute(self: *const Cascade, name: []const u8) bool {
    const index = &(self.index orelse return false);
    if (std.ascii.eqlIgnoreCase(name, "class")) {
        return true;
    }
    if (std.ascii.eqlIgnoreCase(name, "id")) {
        return true;
    }
    if (std.ascii.eqlIgnoreCase(name, "type")) {
        // `type` decides what the form pseudo-classes (:checked, :valid) read
        return true;
    }
    return index.attribute_names.contains(name);
}

/// The value of the declaration of `id` that wins on `el` itself, as written:
/// no inheritance, no var() substitution. Null when nothing declares it.
/// Callers have run the StyleManager's rebuildIfDirty.
pub fn declared(self: *Cascade, el: *Element, id: properties.Id, style_manager: *StyleManager) ?[]const u8 {
    const frame = style_manager.frame;
    if (self.index == null) {
        const arena = style_manager.arena.allocator();
        var index: Index = .{};
        for (0..self.sources.items.len) |i| {
            self.indexSource(arena, &index, i) catch |err| {
                log.err(.browser, "Cascade index", .{ .err = err });
                return null;
            };
        }
        self.index = index;
    }
    const winner = self.sheetWinner(el, id, style_manager);
    if (el.inlineStyle(frame)) |style| {
        const declaration = style.asCSSStyleDeclaration();
        const declared_value: ?DeclarationBlock.BackgroundColor = if (id == .@"background-color")
            declaration.computedBackgroundColor(frame.local_arena)
        else if (declaration.storedDeclaration(id)) |stored|
            .{ .value = stored.value, .important = stored.important }
        else
            null;
        if (declared_value) |inline_declaration| {
            const priority = if (inline_declaration.important) INLINE_IMPORTANT_PRIORITY else INLINE_PRIORITY;
            if (priority > winner.priority) {
                return inline_declaration.value;
            }
        }
    }
    return winner.value;
}

// The inline style apart: a write to it moves no version.
fn sheetWinner(self: *Cascade, el: *Element, id: properties.Id, style_manager: *StyleManager) Winner {
    const version = matchVersion(style_manager.frame.page);
    if (self.winners_version != version) {
        self.winners_version = version;
        self.winners.clearRetainingCapacity();
    }
    const key: WinnerKey = .{ .el = el, .id = id };
    if (self.winners.get(key)) |winner| {
        return winner;
    }

    var lookup: Lookup = .{
        .cascade = self,
        .style_manager = style_manager,
        .el = el,
        .id = id,
        .nth = style_manager.nthCache(),
    };
    const index = &self.index.?;
    lookup.check(index.other.items);
    if (el.getId()) |el_id| {
        if (index.id.get(el_id)) |rules| {
            lookup.check(rules.items);
        }
    }
    if (el.getClassName()) |class_attr| {
        var it = std.mem.tokenizeAny(u8, class_attr, &std.ascii.whitespace);
        while (it.next()) |class| {
            if (index.class.get(class)) |rules| {
                lookup.check(rules.items);
            }
        }
    }
    if (index.tag.get(el.getTag())) |rules| {
        lookup.check(rules.items);
    }

    const winner: Winner = .{ .value = lookup.value, .priority = lookup.priority };
    if (lookup.read_container == false) {
        // The StyleManager's arena: reset with the cascade, and a version
        // change keeps the capacity. Unmemoized on failure, still right.
        self.winners.put(style_manager.arena.allocator(), key, winner) catch {};
    }
    return winner;
}

// Currently, quite broad. Covers anything that could change what a selector
// maches. The tree changing (dom_version, parser_inserts). What the StyleManager
// reads (style_version) and our own cascade-specific version.
fn matchVersion(page: *const Page) usize {
    return page.dom_version +% page.parser_inserts +% page.style_version +% page.cascade_version;
}

const Lookup = struct {
    cascade: *const Cascade,
    style_manager: *StyleManager,
    el: *Element,
    id: properties.Id,
    nth: *SelectorList.NthCache,
    value: ?[]const u8 = null,
    priority: u64 = 0,
    // A container's size moves no version, so the answer isn't memoized
    read_container: bool = false,

    fn check(self: *Lookup, rule_ids: []const u32) void {
        const frame = self.style_manager.frame;
        const rules = self.cascade.index.?.rules.items;
        for (rule_ids) |rule_id| {
            const rule = &rules[rule_id];
            const source = &self.cascade.sources.items[rule.source];
            // Before the selector: few of an element's rules declare the one
            // property asked for.
            const declaration: DeclarationBlock.BackgroundColor = if (self.id == .@"background-color")
                DeclarationBlock.backgroundColor(source.declarations, frame.local_arena) orelse continue
            else for (source.declarations) |*entry| {
                if (entry._id == self.id) {
                    break .{ .value = entry.value(), .important = entry._important };
                }
            } else continue;
            const priority = if (declaration.important) importantPriority(rule.priority, source.rank) else rule.priority;
            if (priority <= self.priority) {
                continue;
            }
            // Outside @scope, a stylesheet's :scope is the root element.
            if (SelectorList.matches(self.el.asNode(), rule.selector, frame.document.asNode(), self.nth, frame) == false) {
                continue;
            }
            if (source.container != 0) {
                self.read_container = true;
                if (self.style_manager.containerRuleMatches(self.el, source.container) == false) {
                    continue;
                }
            }
            self.value = declaration.value;
            self.priority = priority;
        }
    }
};

// Files one rule per selector of the source's list, each with its own
// specificity.
fn indexSource(self: *const Cascade, arena: Allocator, index: *Index, source_index: usize) !void {
    const source = &self.sources.items[source_index];
    const selectors = SelectorParser.parseList(arena, source.selector_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return, // a rule whose selector doesn't parse is none
    };
    const order: u64 = @min(source_index + 1, MAX_ORDER);
    for (selectors) |selector| {
        try collectAttributeNames(arena, index, selector);
        const matched = StyleManager.unwrapWhere(selector);
        // Null for what never matches here: a pseudo-element, :focus
        const key = StyleManager.getBucketKey(matched.rightmost()) orelse continue;
        const rule_id: u32 = @intCast(index.rules.items.len);
        try index.rules.append(arena, .{
            .selector = matched,
            .source = @intCast(source_index),
            .priority = (@as(u64, source.rank) << RANK_SHIFT) | (@as(u64, StyleManager.computeSpecificity(selector)) << SPEC_SHIFT) | order,
        });
        const list = switch (key) {
            .id => |id| (try index.id.getOrPutValue(arena, id, .empty)).value_ptr,
            .class => |class| (try index.class.getOrPutValue(arena, class, .empty)).value_ptr,
            .tag => |tag| (try index.tag.getOrPutValue(arena, tag, .empty)).value_ptr,
            .other => &index.other,
        };
        try list.append(arena, rule_id);
    }
}

// Like StyleManager.collectAttributeNames, into our own set.
fn collectAttributeNames(arena: Allocator, index: *Index, selector: Selector.Selector) Allocator.Error!void {
    try collectCompoundAttributeNames(arena, index, selector.first());
    for (selector.segments()) |segment| {
        try collectCompoundAttributeNames(arena, index, segment.compound());
    }
}

fn collectCompoundAttributeNames(arena: Allocator, index: *Index, compound: Selector.Compound) Allocator.Error!void {
    // By pointer, as StyleManager's does: a short name's str() points into
    // its String.
    for (compound.parts) |*part| {
        const arguments: []const Selector.Selector = switch (part.*) {
            .attribute => |attr| {
                try index.attribute_names.put(arena, attr.name.str(), {});
                continue;
            },
            .pseudo_class => |pseudo| switch (pseudo) {
                .not, .is, .where, .has => |selectors| selectors,
                .nth_child_of, .nth_last_child_of => |of| of.selectors,
                else => {
                    for (StyleManager.pseudoClassAttributes(pseudo)) |name| {
                        try index.attribute_names.put(arena, name, {});
                    }
                    continue;
                },
            },
            else => continue,
        };
        for (arguments) |argument| {
            try collectAttributeNames(arena, index, argument);
        }
    }
}

// Important declarations win over every normal one, and cascade their layers
// in reverse: the unlayered ones lose to any layer's.
fn importantPriority(priority: u64, rank: u16) u64 {
    return IMPORTANT_BIT | (priority & ~RANK_MASK) | (@as(u64, UNLAYERED_RANK - rank) << RANK_SHIFT);
}

const testing = @import("../../testing.zig");

test "Cascade: getComputedStyle reads the sheets" {
    try testing.htmlRunner("css/computed_cascade.html", .{ .experimental_features = .{ .computedstyle = true } });
}
