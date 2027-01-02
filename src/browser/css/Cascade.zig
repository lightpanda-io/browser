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
const Frame = @import("../Frame.zig");
const StyleManager = @import("../StyleManager.zig");

const Element = @import("../webapi/Element.zig");
const CSSStyleSheet = @import("../webapi/css/CSSStyleSheet.zig");
const Selector = @import("../webapi/selector/Selector.zig");
const SelectorList = @import("../webapi/selector/List.zig");
const SelectorParser = @import("../webapi/selector/Parser.zig");

const color = @import("../color.zig");
const grammar = @import("grammar.zig");
const CssParser = @import("Parser.zig");
const properties = @import("properties.zig");
const shorthands = @import("shorthands.zig");
const DeclarationBlock = @import("DeclarationBlock.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;

// The cascade of every property the sheets declare, for getComputedStyle
const Cascade = @This();

// The rules as the rebuild met them, i.e. in document order
sources: std.ArrayList(Source) = .empty,

// Whether `kept` has caught up with `sources`: false after every rebuild,
// until the next read.
synced: bool = false,

winners_version: usize = 0,
winners: std.AutoHashMapUnmanaged(WinnerKey, Winner) = .empty,

// Kept across rebuilds, unlike the rest: StyleManager.rebuild carries it over.
kept: Kept = .{},

// The index, and the rules it files, from one rebuild to the next. A rebuild
// reads every rule again, most of them unchanged: catching up stamps their new
// order and rank, and only indexes the new ones (the style perf scenario's
// insertRule + read went +27% instructions when every rebuild re-indexed every
// rule, and +8% re-indexing them without parsing their selectors again).
const Kept = struct {
    // Acquired on the first read: most pages never read the cascade
    arena: ?*lp.Arena = null,
    known: std.ArrayList(Known) = .empty,
    // A rule by its block's declarations, which stay put while the rule lives
    by_block: std.AutoHashMapUnmanaged(usize, u32) = .empty,
    index: Index = .{},
    // Rules gone from the sheets: still filed in the index, skipped
    dead: u32 = 0,
    // Of the last catch-up, which stamps every rule it finds
    generation: u32 = 0,

    pub fn deinit(self: *Kept) void {
        if (self.arena) |arena| {
            arena.release();
        }
    }

    fn reset(self: *Kept) void {
        const arena = self.arena orelse return;
        arena.resetRetain();
        self.* = .{ .arena = arena };
    }
};

// A rule as the index knows it.
const Known = struct {
    // A copy: a rule removed and another added can share an address
    selector_text: []const u8,
    declarations: []const DeclarationBlock.Entry,
    // idBit of every id `declarations` has, gives lookup a quick skip path
    declared: u64,
    container: u16,
    // StyleManager.sheet_bases index + 1, 0 for the document's
    base: u16,
    tree: u16,
    rank: u16,
    // Document order, from 1. 0 for a rule gone from the sheets, whose
    // declarations are then empty: lookups skip it without asking.
    order: u32,
    generation: u32,

    fn kill(self: *Known) void {
        self.order = 0;
        self.declarations = &.{};
        self.declared = 0;
    }

    fn priority(self: *const Known, specificity: u32) u64 {
        return (@as(u64, self.rank) << RANK_SHIFT) | (@as(u64, specificity) << SPEC_SHIFT) | self.order;
    }
};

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
    // StyleManager.sheet_bases index + 1, 0 for the document's
    base: u16,
    // See StyleManager.trees
    tree: u16,
    // Whose rule it is, for StyleManager.placeSources and dropSheet
    sheet: ?*const CSSStyleSheet,
};

const Rule = struct {
    selector: Selector.Selector,
    // Into Kept.known
    known: u32,
    specificity: u32,
    // StyleManager.subjectIsHost, for the context bit
    host: bool,
};

const RuleIds = std.ArrayList(u32);

const WinnerKey = struct {
    el: *Element,
    id: properties.Id,
    // Follows the element's direction, which an inline style can change
    // without moving a version
    alias: ?properties.Id,
};

const Winner = struct {
    declared: ?Declared,
    priority: u64,
};

pub const Declared = struct {
    value: []const u8,
    // The shorthand `value` is a declaration of, when it uses var() (its
    // longhand is known once that's substituted) or is layered.
    shorthand: ?properties.Id = null,
    // The url its sheet resolves a relative url() against: an index + 1 in
    // StyleManager.sheet_bases, 0 for the document's.
    base: u16 = 0,
    // The property it was declared as, when that's the other name of the same
    // side (padding-inline-start for padding-left)
    as: ?properties.Id = null,
};

// Rules by the id, class, tag or attribute their subject must have: an
// element only checks the ones filed under its own.
const Index = struct {
    rules: std.ArrayList(Rule) = .empty,
    id: std.StringHashMapUnmanaged(RuleIds) = .empty,
    class: std.StringHashMapUnmanaged(RuleIds) = .empty,
    tag: std.AutoHashMapUnmanaged(Element.Tag, RuleIds) = .empty,
    other: RuleIds = .empty,
    // By attribute name (see attributeKey). Without case, as a foreign
    // element's names are stored as written.
    attribute: std.HashMapUnmanaged([]const u8, RuleIds, StyleManager.AttributeNameContext, std.hash_map.default_max_load_percentage) = .empty,
    // The attributes the rules' selectors read, besides class and id
    attribute_names: std.HashMapUnmanaged([]const u8, void, StyleManager.AttributeNameContext, std.hash_map.default_max_load_percentage) = .empty,
};

// Packed like the StyleManager's: important:1 | context:1 | layer rank:11 |
// specificity:30 | document order:21.
const UNLAYERED_RANK: u16 = std.math.maxInt(u11);
const SPEC_SHIFT: u6 = 21;
const RANK_SHIFT: u6 = 51;
const RANK_MASK: u64 = @as(u64, UNLAYERED_RANK) << RANK_SHIFT;
const IMPORTANT_BIT: u64 = 1 << 63;
// StyleManager.CONTEXT_BIT
const CONTEXT_BIT: u64 = 1 << 62;
const MAX_ORDER: u32 = std.math.maxInt(u21);
// The style attribute beats every rule, and an !important rule beats it
const INLINE_PRIORITY: u64 = IMPORTANT_BIT - 1;
const INLINE_IMPORTANT_PRIORITY: u64 = std.math.maxInt(u64);

pub fn addRule(self: *Cascade, style_manager: *StyleManager, selector_text: []const u8, block: *const DeclarationBlock, layer: ?u16, container: u16, base: u16, tree: u16, sheet: ?*const CSSStyleSheet) !void {
    if (block.length() == 0) {
        return;
    }
    try self.sources.append(style_manager.arena.allocator(), .{
        .selector_text = selector_text,
        .declarations = block.entries(),
        .layer = layer,
        .container = container,
        .base = base,
        .tree = tree,
        .sheet = sheet,
    });
    if (self.synced) {
        // A rule appended without a rebuild, which moves no version when it
        // declares nothing the StyleManager tracks.
        const order: u32 = @intCast(@min(self.sources.items.len, MAX_ORDER));
        try self.keep(&self.sources.items[self.sources.items.len - 1], order);
        self.winners.clearRetainingCapacity();
    }
}

pub fn sourceCount(self: *const Cascade) u32 {
    return @intCast(self.sources.items.len);
}

/// Drops `sheet`'s sources in the document, whose rules
/// StyleManager.sheetReplacing has it add again. The ones after them move up.
pub fn dropSheet(self: *Cascade, sheet: *const CSSStyleSheet) void {
    const kept = &self.kept;
    var len: usize = 0;
    for (self.sources.items, 0..) |source, i| {
        if (source.tree != 0 or source.sheet != sheet) {
            if (len != i) {
                self.sources.items[len] = source;
                self.renumber(&source, i, len);
            }
            len += 1;
            continue;
        }
        if (self.synced == false) {
            // the next sync drops what it doesn't meet
            continue;
        }
        const key = @intFromPtr(source.declarations.ptr);
        const known_id = kept.by_block.get(key) orelse continue;
        const known = &kept.known.items[known_id];
        if (known.order != orderAt(i)) {
            // its block is in the cascade again after this
            continue;
        }
        _ = kept.by_block.remove(key);
        known.kill();
        kept.dead += 1;
    }
    self.sources.shrinkRetainingCapacity(len);
    self.winners.clearRetainingCapacity();
}

/// Moves the sources from `start` on, just added, to `at`: the ones in
/// between come after them.
pub fn moveTail(self: *Cascade, start: u32, at: u32) void {
    const items = self.sources.items;
    const moved = items.len - start;
    std.mem.rotate(Source, items[at..], start - at);
    for (items[at..], at..) |*source, i| {
        const from = if (i < at + moved) start + (i - at) else i - moved;
        self.renumber(source, from, i);
    }
    self.winners.clearRetainingCapacity();
}

// A source moved from index `from` to `to`: the order its rule has, when that
// one is its last (a block twice in the cascade has the later one's)
fn renumber(self: *Cascade, source: *const Source, from: usize, to: usize) void {
    if (self.synced == false) {
        // the next sync numbers every rule
        return;
    }
    const known_id = self.kept.by_block.get(@intFromPtr(source.declarations.ptr)) orelse return;
    const known = &self.kept.known.items[known_id];
    if (known.order == orderAt(from)) {
        known.order = orderAt(to);
    }
}

fn orderAt(index: usize) u32 {
    return @intCast(@min(index + 1, MAX_ORDER));
}

/// Whether writing attribute `name` can change what a rule's selector matches.
pub fn readsAttribute(self: *const Cascade, name: []const u8) bool {
    if (self.kept.arena == null) {
        return false;
    }
    const index = &self.kept.index;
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

/// The declaration of `id` that wins on `el` itself, as written: no
/// inheritance, no var() substitution. A shorthand that sets `id` competes as
/// if it declared it, and an invalid declaration doesn't compete. Null when
/// nothing declares it. Callers have run the StyleManager's rebuildIfDirty.
pub fn declared(self: *Cascade, el: *Element, id: properties.Id, style_manager: *StyleManager) ?Declared {
    const frame = style_manager.frame;
    if (self.synced == false) {
        self.sync(style_manager) catch |err| {
            log.err(.browser, "Cascade index", .{ .err = err });
            // Half caught up: start over next time
            self.kept.reset();
            return null;
        };
    }
    const alias = sideAlias(el, id, style_manager);
    const winner = self.sheetWinner(el, id, alias, style_manager);
    if (el.inlineStyle(frame)) |style| {
        const entries = style.asCSSStyleDeclaration().declarationBlock().entries();
        const wanted: Wanted = .init(id, alias, frame);
        if (wanted.find(entries)) |first| {
            if (pick(entries[first..], wanted, INLINE_PRIORITY, INLINE_IMPORTANT_PRIORITY, winner.priority)) |inline_winner| {
                return inline_winner.declared;
            }
        }
    }
    return winner.declared;
}

// The inline style apart: a write to it moves no version.
fn sheetWinner(self: *Cascade, el: *Element, id: properties.Id, alias: ?properties.Id, style_manager: *StyleManager) Winner {
    const version = matchVersion(style_manager.frame.page);
    if (self.winners_version != version) {
        self.winners_version = version;
        self.winners.clearRetainingCapacity();
    }
    const key: WinnerKey = .{ .el = el, .id = id, .alias = alias };
    if (self.winners.get(key)) |winner| {
        return winner;
    }

    var lookup: Lookup = .{
        .cascade = self,
        .style_manager = style_manager,
        .el = el,
        .wanted = .init(id, alias, style_manager.frame),
        .nth = style_manager.nthCache(),
        .trees = style_manager.elementTrees(el),
    };
    const index = &self.kept.index;
    lookup.check(index.other.items);
    if (index.attribute.count() != 0) {
        for (el.attributeEntries()) |*entry| {
            if (index.attribute.get(entry.name())) |rules| {
                lookup.check(rules.items);
            }
        }
    }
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
    if (StyleManager.selectorTag(el)) |tag| {
        if (index.tag.get(tag)) |rules| {
            lookup.check(rules.items);
        }
    }

    const winner = lookup.winner;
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
    return page.group.dom_version +% page.group.parser_inserts +% page.group.style_version +% page.group.cascade_version;
}

const Lookup = struct {
    cascade: *const Cascade,
    style_manager: *StyleManager,
    el: *Element,
    wanted: Wanted,
    nth: *SelectorList.NthCache,
    trees: ?StyleManager.Trees,
    winner: Winner = .{ .declared = null, .priority = 0 },
    // A container's size moves no version, so the answer isn't memoized
    read_container: bool = false,

    fn check(self: *Lookup, rule_ids: []const u32) void {
        // A loop per id count: it runs for every candidate rule
        switch (self.wanted.len) {
            inline 1...self.wanted.ids.len => |n| self.checkAmong(n, rule_ids),
            else => unreachable,
        }
    }

    fn checkAmong(self: *Lookup, comptime n: usize, rule_ids: []const u32) void {
        const frame = self.style_manager.frame;
        const kept = &self.cascade.kept;
        const rules = kept.index.rules.items;
        for (rule_ids) |rule_id| {
            const rule = &rules[rule_id];
            const known = &kept.known.items[rule.known];
            // Before the selector: few of an element's rules declare the one
            // property asked for. None for a rule that's gone.
            if (known.declared & self.wanted.bits == 0) {
                continue;
            }
            if (self.trees) |trees| {
                if (trees.has(known.tree) == false) {
                    continue;
                }
            }
            const first = self.wanted.findAmong(n, known.declarations) orelse continue;
            const normal = known.priority(rule.specificity) | if (rule.host) 0 else CONTEXT_BIT;
            // Before the selector too: matching after would mean a second scan
            // of the block (computed perf scenario +1%), and a shorthand's
            // parse is memoized with the winner.
            var candidate = pick(known.declarations[first..], self.wanted, normal, importantPriority(normal, known.rank, rule.host), self.winner.priority) orelse continue;
            // Outside @scope, a stylesheet's :scope is the root element.
            const document = frame.document.asNode();
            const ctx: SelectorList.Context = if (self.trees) |trees| trees.context(known.tree, rule.selector, document) else .{ .scope = document };
            if (SelectorList.matchesIn(self.el.asNode(), rule.selector, ctx, self.nth, frame) == false) {
                continue;
            }
            if (known.container != 0) {
                self.read_container = true;
                if (self.style_manager.containerRuleMatches(self.el, known.container) == false) {
                    continue;
                }
            }
            candidate.declared.?.base = known.base;
            self.winner = candidate;
        }
    }
};

// The property read, then the shorthands that set it.
const Wanted = struct {
    // The property and the shorthands that set it, then its alias and the
    // alias's shorthands
    ids: [2 * (1 + shorthands.max_covering)]properties.Id,
    len: u8,
    // Where the alias's ids start; len without one
    alias_at: u8,
    bits: u64, // idBit of each
    mode: grammar.Mode,

    fn init(id: properties.Id, alias: ?properties.Id, frame: *Frame) Wanted {
        var ids: [2 * (1 + shorthands.max_covering)]properties.Id = @splat(id);
        var len: u8 = 0;
        var bits: u64 = 0;
        var alias_at: u8 = 0;
        for ([_]?properties.Id{ id, alias }) |maybe| {
            const named = maybe orelse break;
            alias_at = len;
            ids[len] = named;
            len += 1;
            bits |= idBit(named);
            for (shorthands.covering(named)) |shorthand| {
                ids[len] = shorthand;
                len += 1;
                bits |= idBit(shorthand);
            }
            if (properties.resetByAll(named)) {
                ids[len] = .all;
                len += 1;
                bits |= idBit(.all);
            }
        }
        if (alias == null) {
            alias_at = len;
        }
        return .{ .ids = ids, .len = len, .alias_at = alias_at, .bits = bits, .mode = grammarMode(id, frame) };
    }

    // The id a declaration of entry_id reads as: the property's, or its
    // alias's. Null when it sets neither.
    fn readAs(self: Wanted, entry_id: properties.Id) ?properties.Id {
        const at = std.mem.findScalar(properties.Id, self.ids[0..self.len], entry_id) orelse return null;
        return if (at < self.alias_at) self.ids[0] else self.ids[self.alias_at];
    }

    // Of the first declaration it wants
    fn find(self: Wanted, entries: []const DeclarationBlock.Entry) ?usize {
        return switch (self.len) {
            inline 1...self.ids.len => |n| self.findAmong(n, entries),
            else => unreachable,
        };
    }

    // Most rules have none, so this scans every declaration of every
    // candidate rule: the ids compared unrolled.
    fn findAmong(self: Wanted, comptime n: usize, entries: []const DeclarationBlock.Entry) ?usize {
        for (entries, 0..) |*entry, i| {
            inline for (self.ids[0..n]) |id| {
                if (entry._id == id) {
                    return i;
                }
            }
        }
        return null;
    }
};

/// The other name of the side `id` sets, in a horizontal writing mode: the
/// logical padding-inline-start for padding-left (padding-inline-end right
/// to left), and back. Whichever of the two comes last in the cascade wins.
fn sideAlias(el: *Element, id: properties.Id, style_manager: *StyleManager) ?properties.Id {
    const P = properties.Id;
    const inline_sides = [_][3]P{
        .{ .@"padding-left", .@"padding-inline-start", .@"padding-inline-end" },
        .{ .@"padding-right", .@"padding-inline-end", .@"padding-inline-start" },
        .{ .@"margin-left", .@"margin-inline-start", .@"margin-inline-end" },
        .{ .@"margin-right", .@"margin-inline-end", .@"margin-inline-start" },
    };
    switch (id) {
        .@"padding-top" => return .@"padding-block-start",
        .@"padding-bottom" => return .@"padding-block-end",
        .@"margin-top" => return .@"margin-block-start",
        .@"margin-bottom" => return .@"margin-block-end",
        .@"padding-block-start" => return .@"padding-top",
        .@"padding-block-end" => return .@"padding-bottom",
        .@"margin-block-start" => return .@"margin-top",
        .@"margin-block-end" => return .@"margin-bottom",
        .@"padding-left", .@"padding-right", .@"margin-left", .@"margin-right" => {
            const rtl = style_manager.isRtl(el);
            for (inline_sides) |side| {
                if (side[0] == id) return if (rtl) side[2] else side[1];
            }
            unreachable;
        },
        .@"padding-inline-start", .@"padding-inline-end", .@"margin-inline-start", .@"margin-inline-end" => {
            const rtl = style_manager.isRtl(el);
            for (inline_sides) |side| {
                if ((if (rtl) side[2] else side[1]) == id) return side[0];
            }
            unreachable;
        },
        else => return null,
    }
}

/// The mode `id`'s grammar is checked in.
pub fn grammarMode(id: properties.Id, frame: *const Frame) grammar.Mode {
    // The document's walk only for the few the quirk changes
    return if (grammar.isQuirky(id) and frame.document.isQuirksMode()) .quirks else .standards;
}

/// Whether a declaration of `id` is kept, as far as lengths go: an invalid one
/// is dropped, and an earlier one still holds. True for any other property.
pub fn acceptsLength(id: properties.Id, value: []const u8, frame: *const Frame) bool {
    if (grammar.isPlainLength(value) or grammar.isLengthProperty(id) == false) {
        return true;
    }
    // The document's mode is a walk: only for what the quirk could save
    return grammar.accepts(id, value, .standards) or
        color.usesSubstitution(value) or
        (grammar.accepts(id, value, .quirks) and grammarMode(id, frame) == .quirks);
}

/// Whether CSSStyleDeclaration would keep a declaration, as far as its shorthands
/// and lengths go
pub fn keepsDeclaration(id: properties.Id, value: []const u8, frame: *const Frame) bool {
    if (value.len == 0) {
        return true;
    }
    if (properties.boxShorthand(id)) |shorthand| {
        return keepsSides(shorthand, value, frame) or color.usesSubstitution(value);
    }
    if (shorthands.isShorthand(id)) {
        return shorthands.accepts(id, value) or color.usesSubstitution(value);
    }
    return acceptsLength(id, value, frame);
}

fn keepsSides(shorthand: properties.BoxShorthand, value: []const u8, frame: *const Frame) bool {
    const values = CssParser.splitBoxSides(value) orelse return false;
    for (shorthand.sides, values) |side, side_value| {
        if (acceptsLength(side, side_value, frame) == false) {
            return false;
        }
    }
    return true;
}

// A rule declares a few of hundreds of ids: one bit each, shared mod 64, tells
// most rules apart from those declaring what a read wants.
fn idBit(id: properties.Id) u64 {
    return @as(u64, 1) << @intCast(@backingInt(id) % 64);
}

fn declaredBits(entries: []const DeclarationBlock.Entry) u64 {
    var bits: u64 = 0;
    for (entries) |*entry| {
        bits |= idBit(entry._id);
    }
    return bits;
}

// The declaration of what `wanted` reads that wins in one block, `entries`
// starting at the first one it wants: the last of the most important valid
// ones, if it beats `floor`. `normal` and `important` are the block's
// priorities.
fn pick(entries: []const DeclarationBlock.Entry, wanted: Wanted, normal: u64, important: u64, floor: u64) ?Winner {
    const id = wanted.ids[0];
    if (wanted.len == 1) {
        // A block declares a property once: the first is the only one
        const entry = &entries[0];
        const priority = if (entry._important) important else normal;
        if (priority <= floor) {
            return null;
        }
        return .{ .declared = readable(id, null, entry.value(), wanted.mode) orelse return null, .priority = priority };
    }
    var best: ?Winner = null;
    for (entries) |*entry| {
        const as = wanted.readAs(entry._id) orelse continue;
        const shorthand: ?properties.Id = if (entry._id == as) null else entry._id;
        const priority = if (entry._important) important else normal;
        if (priority <= floor) {
            continue;
        }
        if (best) |b| {
            if (priority < b.priority) {
                continue;
            }
        }
        var value = readable(as, shorthand, entry.value(), wanted.mode) orelse continue;
        if (as != id) {
            value.as = as;
        }
        best = .{ .declared = value, .priority = priority };
    }
    return best;
}

// What a declaration as written gives `id`, null when it's invalid. A value
// using var() is checked once substituted.
fn readable(id: properties.Id, shorthand: ?properties.Id, value: []const u8, mode: grammar.Mode) ?Declared {
    if (shorthand) |s| {
        // What a var() stands for can be any part of the shorthand. Other
        // substitutions stand for one, which the grammar leaves unchecked.
        if (grammar.usesVar(value)) {
            return .{ .value = value, .shorthand = s };
        }
        if (shorthands.isLayered(s)) {
            if (shorthands.accepts(s, value) == false) {
                // layers are only joined on read
                return null;
            }
            return .{ .value = value, .shorthand = s };
        }
        return .{ .value = shorthands.longhand(s, id, value) orelse return null };
    }
    if (grammar.accepts(id, value, mode) or color.usesSubstitution(value)) {
        return .{ .value = value };
    }
    return null;
}

// Catches `kept` up with the rebuild's sources.
fn sync(self: *Cascade, style_manager: *StyleManager) !void {
    const kept = &self.kept;
    if (kept.arena == null) {
        kept.arena = try style_manager.frame.getArena("Cascade");
    }
    const live = kept.known.items.len - kept.dead;
    if (kept.dead > live + 64) {
        // The dead ones outnumber the rest: index again from scratch
        kept.reset();
    }
    kept.generation +%= 1;
    for (self.sources.items, 0..) |*source, i| {
        try self.keep(source, @intCast(@min(i + 1, MAX_ORDER)));
    }
    // What the rebuild didn't meet is gone
    for (kept.known.items, 0..) |*known, i| {
        if (known.order == 0 or known.generation == kept.generation) {
            continue;
        }
        const key = @intFromPtr(known.declarations.ptr);
        if (kept.by_block.get(key) == @as(u32, @intCast(i))) {
            _ = kept.by_block.remove(key);
        }
        known.kill();
        kept.dead += 1;
    }
    self.synced = true;
}

// Stamps the rule `source` is with its order, or indexes it if it's new: one
// rule per selector of its list, each with its own specificity.
fn keep(self: *Cascade, source: *const Source, order: u32) !void {
    const kept = &self.kept;
    const arena = kept.arena.?.allocator();
    const gop = try kept.by_block.getOrPut(arena, @intFromPtr(source.declarations.ptr));
    if (gop.found_existing) {
        const known = &kept.known.items[gop.value_ptr.*];
        if (known.order != 0 and known.generation == kept.generation and known.rank == source.rank and known.container == source.container and known.tree == source.tree and std.mem.eql(u8, known.selector_text, source.selector_text)) {
            // The same block twice in one rebuild (a sheet adopted twice): the
            // later one wins whatever the earlier does
            known.order = order;
            return;
        }
        if (known.order != 0 and known.generation != kept.generation) {
            if (known.container == source.container and known.tree == source.tree and std.mem.eql(u8, known.selector_text, source.selector_text)) {
                known.order = order;
                known.rank = source.rank;
                known.base = source.base;
                known.declarations = source.declarations;
                known.declared = declaredBits(source.declarations);
                known.generation = kept.generation;
                return;
            }
            // Another rule where a removed one was
            known.kill();
            kept.dead += 1;
        }
    }
    const known_id: u32 = @intCast(kept.known.items.len);
    gop.value_ptr.* = known_id;
    const selector_text = try arena.dupe(u8, source.selector_text);
    try kept.known.append(arena, .{
        .selector_text = selector_text,
        .declarations = source.declarations,
        .declared = declaredBits(source.declarations),
        .container = source.container,
        .base = source.base,
        .tree = source.tree,
        .rank = source.rank,
        .order = order,
        .generation = kept.generation,
    });

    const index = &kept.index;
    const selectors = SelectorParser.parseList(arena, selector_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return, // a rule whose selector doesn't parse is none
    };
    for (selectors) |selector| {
        try collectAttributeNames(arena, index, selector);
        const matched = StyleManager.unwrapWhere(selector);
        // Null for what never matches here: a pseudo-element
        const key = StyleManager.getBucketKey(matched.rightmost()) orelse continue;
        const rule_id: u32 = @intCast(index.rules.items.len);
        try index.rules.append(arena, .{
            .selector = matched,
            .known = known_id,
            .specificity = StyleManager.computeSpecificity(selector),
            .host = StyleManager.subjectIsHost(selector),
        });
        const list = switch (key) {
            .id => |id| (try index.id.getOrPutValue(arena, id, .empty)).value_ptr,
            .class => |class| (try index.class.getOrPutValue(arena, class, .empty)).value_ptr,
            .tag, .other => if (attributeKey(matched.rightmost(), key == .tag)) |name|
                (try index.attribute.getOrPutValue(arena, name, .empty)).value_ptr
            else switch (key) {
                .tag => |tag| (try index.tag.getOrPutValue(arena, tag, .empty)).value_ptr,
                else => &index.other,
            },
        };
        try list.append(arena, rule_id);
    }
}

// The lowercased name of an attribute the compound's subject must have. Most
// elements have a class, so the tag is the better key than one of those.
fn attributeKey(compound: Selector.Compound, has_tag: bool) ?[]const u8 {
    var common: ?[]const u8 = null;
    for (compound.parts) |*part| {
        switch (part.*) {
            .attribute => |attr| {
                const name = attr.name.str();
                if (common_attributes.has(name) == false) {
                    return name;
                }
                common = name;
            },
            else => {},
        }
    }
    return if (has_tag) null else common;
}

const common_attributes = std.StaticStringMap(void).initComptime(.{
    .{ "class", {} },
    .{ "id", {} },
    .{ "style", {} },
});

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
                .host_matching => |argument| {
                    try collectCompoundAttributeNames(arena, index, argument);
                    continue;
                },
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
// The context bit too: a :host rule wins an important declaration.
fn importantPriority(priority: u64, rank: u16, host: bool) u64 {
    const context: u64 = if (host) CONTEXT_BIT else 0;
    return IMPORTANT_BIT | (priority & ~(RANK_MASK | CONTEXT_BIT)) | context | (@as(u64, UNLAYERED_RANK - rank) << RANK_SHIFT);
}

const testing = @import("../../testing.zig");

test "Cascade: getComputedStyle reads the sheets" {
    try testing.htmlRunner("css/computed_cascade.html", .{
        // a sheet with a url, for the url()s in its rules
        .load_resources = .{ .worker = true, .iframe = true, .stylesheet = true },
    });
}

test "Cascade: list-style-type from the UA sheet, the type attribute and the list-style shorthand" {
    try testing.htmlRunner("css/list_style.html", .{});
}

test "Cascade: a quirks mode document's unitless lengths" {
    try testing.htmlRunner("css/computed_quirks.html", .{});
}

test "Cascade: a sheet's transform translations move the box" {
    try testing.htmlRunner("css/transform_translate.html", .{});
}

test "Cascade: a transform's scales, rotations and skews take the box's corners round its origin" {
    try testing.htmlRunner("css/transform_linear.html", .{});
}

test "Cascade: width, height, hspace and vspace attributes map to the properties" {
    try testing.htmlRunner("css/dimension_attributes.html", .{});
}

test "Cascade: numbers past a float's range" {
    try testing.htmlRunner("css/out_of_range_numbers.html", .{});
}

test "Cascade: shadow tree scoping" {
    try testing.htmlRunner("shadowroot/style_scoping.html", .{});
}

test "Cascade: adopted style sheets" {
    try testing.htmlRunner("css/adopted_style_sheets.html", .{});
}

test "Cascade: shadow trees with the same rules at other urls" {
    try testing.htmlRunner("css/shadow_sheet_url.html", .{
        .load_resources = .{ .stylesheet = true },
    });
}
