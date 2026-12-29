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

const Frame = @import("Frame.zig");
const LayoutMemo = @import("LayoutMemo.zig");
const text_measure = @import("text_measure.zig");

const image = @import("css/image.zig");
const units = @import("css/units.zig");
const Cascade = @import("css/Cascade.zig");
const CssParser = @import("css/Parser.zig");
const Tokenizer = @import("css/Tokenizer.zig");
const MediaQuery = @import("css/MediaQuery.zig");
const Viewport = @import("Viewport.zig");
const ContainerQuery = @import("css/ContainerQuery.zig");
const supports = @import("css/supports.zig");
const Animation = @import("css/Animation.zig");
const grammar = @import("css/grammar.zig");
const reflection = @import("webapi/element/reflection.zig");
const properties = @import("css/properties.zig");
const shorthands = @import("css/shorthands.zig");
const DeclarationBlock = @import("css/DeclarationBlock.zig");
const Node = @import("webapi/Node.zig");
const ShadowRoot = @import("webapi/ShadowRoot.zig");
const Element = @import("webapi/Element.zig");
const TreeWalker = @import("webapi/TreeWalker.zig");
const popover = @import("webapi/element/popover.zig");

const Selector = @import("webapi/selector/Selector.zig");
const SelectorParser = @import("webapi/selector/Parser.zig");
const SelectorList = @import("webapi/selector/List.zig");

const RuleStore = @import("css/RuleStore.zig");
const SelectorCache = @import("css/SelectorCache.zig");
const CSSStyleSheet = @import("webapi/css/CSSStyleSheet.zig");

const log = lp.log;
const String = lp.String;
const Allocator = std.mem.Allocator;
const isAllWhitespace = @import("../string.zig").isAllWhitespace;

// Tracks the CSS properties the renderless layout acts on (display, visibility,
// opacity, pointer-events, overflow, width, height) and text-transform, which
// innerText applies, from author stylesheets.
// Rules are bucketed by their rightmost selector part for fast lookup.
const StyleManager = @This();

const Tag = Element.Tag;
const Input = Element.Html.Input;

frame: *Frame,

arena: *lp.Arena,

visibility: Group(Visibility) = .{},
geometry: Group(Geometry) = .{},
touch_action: Group(TouchAction) = .{},
text: Group(Text) = .{},
text_wrap: Group(TextWrap) = .{},
grid: Group(Grid) = .{},
grid_template: Group(GridTemplate) = .{},
container: Group(Container) = .{},
transform: Group(Transform) = .{},
enclosure: Group(Enclosure) = .{},
border: Group(Border) = .{},
generated: Group(Generated) = .{},
// The elements read since the rebuild that have a block for a ::before or
// ::after, or are a flex column: a rule that doesn't make a block only matters
// to them. Null once they couldn't be kept.
generated_blocks: ?std.AutoArrayHashMapUnmanaged(*Element, void) = .empty,
// Whether a rule gives a ::before or ::after a content: without one, flex
// columns aren't looked at for theirs
generated_content: bool = false,
// Whether a flex column was read while there was no such rule: they aren't in
// generated_blocks
unlisted_columns: bool = false,

layout_memo: LayoutMemo = .{},

// Inline writes of a property the layout memos read, and tree changes whose
// cascade entries treeChanged dropped itself: boxes move either way.
layout_bumps: usize = 0,

// Inline height writes that reached the root, see extentVersion.
extent_bumps: usize = 0,

// The sibling count :nth-child() and the like last walked for, kept from one
// rule to the next (see nthCache).
nth: SelectorList.NthCache,
nth_version: usize = 0,

// Document.hitTest's prune, see HitBands
hit_bands: HitBands = .{},

// Checks what the memos answer against an answer from none, see Oracle
oracle: if (lp.IS_DEBUG) Oracle else void = if (lp.IS_DEBUG) .{} else {},

// Skips rules whose ancestor classes, ids or tags el's ancestors lack, see AncestorFilter
ancestors: AncestorFilter = .{},

// Inline writes the memos take without a bump: a top only drops the
// element's geometry, a height can stop at a declared one (see
// LayoutMemo.heightWritten).
inline_bumps: usize = 0,

// Inline writes that move a box no memo holds, like a transform (see
// geometryVersion).
origin_bumps: usize = 0,

// Element scrolls: they move the boxes inside, not the layout (see
// layout.scrollShift), so they only reach what a hit reads.
scroll_bumps: usize = 0,

// The rules declaring each custom property and `content`, by property id,
// pruning to what is (hopefully) one or few rules. Nothing memoizes `content`:
// it only matters to scripts reading it back, often from a probe element.
// @ant-design/cssinjs reads which styles a static CSS file already ships from a
// `content` rule.
lazy_rules: std.HashMapUnmanaged(properties.Id, LazyRules, IdContext, std.hash_map.default_max_load_percentage) = .empty,

// The memos each custom property reaches, by its index among the custom names:
// those of the properties whose var() read it since the rebuild. Empty for
// most: a colour variable is only read by properties nothing here tracks.
var_reach: std.ArrayList(Memos) = .empty,

// The rule blocks kept as written, see Var. A rule's `unresolved` is an index
// in here, plus one.
var_blocks: std.ArrayList([]const Var.Declaration) = .empty,

// The rules declaring each animation property, the shorthand apart from the
// longhands. frame/css_animations.zig reads them to fire the animation events.
animation_rules: std.enums.EnumArray(Animation.Property, LazyRules) = .initFill(.{}),

// Every rule's declarations
cascade: Cascade = .{},

// The tracked and lazy rules' selectors. Kept across rebuilds, unlike `arena`.
selectors: SelectorCache,

// The @keyframes names. An animation-name without keyframes runs nothing.
keyframes: std.StringHashMapUnmanaged(void) = .empty,

// A rule's `container` is an index + 1 here, 0 for none
container_rules: std.ArrayList(ContainerRule) = .empty,

current_container: u16 = 0,

// The urls of the sheets that have one (a <link>'s), which a relative url() in
// their rules resolves against. A rule's `base` is an index + 1, 0 for the
// document's.
sheet_bases: std.ArrayList([]const u8) = .empty,
current_base: u16 = 0,

// The sheet whose rules are being added, for the full cascade's sources
current_sheet: ?*const CSSStyleSheet = null,

// The rulesets of the shadow trees whose sheets are in the cascade: trees
// with the same rules share one. A rule's `tree` is an index + 1 here, 0 for
// the document's: it only matches in a tree of that ruleset, or the tree's
// host for a :host rule. Each holds the tree whose sheets it was built from.
trees: std.ArrayList(*ShadowRoot) = .empty,
// Each tree's ruleset
tree_ids: std.AutoHashMapUnmanaged(*ShadowRoot, u16) = .empty,
current_tree: u16 = 0,

// Containers whose query is being evaluated: reaching one again is a cycle
querying: std.ArrayList(*Element) = .empty,

// Each container's answer to each query, which the memos of this
// style_version were cascaded with
query_results: std.AutoArrayHashMapUnmanaged(struct { *Element, *const ContainerQuery.Query }, bool) = .empty,
query_results_version: usize = 0,
// A scoped invalidation or layout bump kept memos a container's new size can change
queries_stale: bool = false,
// With queries_stale: only containers under it can have changed size (see
// markQueriesStaleUnder). Null: any of them
stale_under: ?*Element = null,
// dirty or queries_stale: the one check a read makes (see rebuildIfDirty).
// Never cleared in an iframe, whose viewport a read has to check too.
unsynced: bool = true,
// Whether an invalidation is going on (see endApply)
applying: bool = false,

// In an iframe: its viewport, and the parent's geometryVersion it was read at
// (see syncViewport)
iframe_viewport: Viewport = .{ .width = 0, .height = 0 },
iframe_viewport_version: ?usize = null,

// Last (flat-tree parent, container rule) match result, valid while
// style_version matches and cleared on any container-affecting mutation
last_container_match: ?struct { parent: *Element, rule: u16, version: usize, holds: bool } = null,

// Whether a sheet's text says "keyframes", until the next sheetModified().
keyframes_mentioned: ?bool = null,

/// The thing to remember about layers is that we can't determine priority's
/// layer_rank until everything is parsed. So we need to build up meta data when
/// rebuilding and do one final pass to apply the resulting layering rank.

// Layer registry rebuilt with the rules. Append-only.
layers: std.ArrayList(Layer) = .empty,
// layer full name -> layers index
layer_ids: std.StringHashMapUnmanaged(u16) = .empty,
// rule -> layers index, e.g. for rule at index N, rule_layers[N] is its layer
rule_layers: std.ArrayList(u16) = .empty,

next_anon_layer: u32 = 0,

// Document order counter for tie-breaking equal specificity. Starts at 1;
// a priority of 0 means no author rule applied (see compute).
next_doc_order: u32 = 1,

// When true, rules need to be rebuilt
dirty: bool = false,

// The media queries the rules were built with (@media preludes, a sheet's
// owner's media attribute), and whether each matched: a viewport change that
// flips one rebuilds them (see viewportChanged).
media_results: std.StringHashMapUnmanaged(bool) = .empty,

// The compounds reading the style attribute: an inline style write can change
// what they match.
style_readers: StyleReaders = .{},

// The attribute names the tracked selectors read. Nested selectors (:is,
// :not, :has, ...) and pseudo-classes included.
attribute_names: std.HashMapUnmanaged([]const u8, void, AttributeNameContext, std.hash_map.default_max_load_percentage) = .empty,

// Can any tracked selector read a form, or depends on :empty or uses :has
// pseudo-selector. All of these are mechanisms that break normal selector
// hierachy (e.g. selectors don't match up, or into their sibling trees), and
// thus having any selector like this disables some optimizations. TODO: make
// this more selective than a global boolean.
reads_form: bool = false,
reads_default: bool = false,
reads_empty: bool = false,
siblings: SiblingReads = .{},

// given a class name, what, if anything, does it reach. Best class: a class
// that no selector we track uses is a noop.
class_reach: std.HashMapUnmanaged([]const u8, ClassUse, AttributeNameContext, std.hash_map.default_max_load_percentage) = .empty,

// The subjects of the rules a class is an ancestor's or a sibling's in, for
// the classes that are never a subject's own (see ClassUse.subjects).
class_subjects: std.ArrayList(Compounds) = .empty,

// The widest reach of a compound reading the class attribute as a string
// ([class*=x]): any change to it can change what that matches. Null: none.
class_attribute: ?ClassUse = null,

// Those compounds' attribute selectors, each match once: a class change that
// matches each one as before changes none of them. Past the limit, any
// change counts.
class_attribute_selectors: std.ArrayList(Selector.Attribute) = .empty,
class_attribute_unlisted: bool = false,
has: HasKeys = .{},

// What a focus move reaches from the elements whose :focus match flips (the
// old and new active elements), and from those whose :focus-within match does
// (their ancestors, up to the first one holding both). Null: nothing reads it.
// A rule declares a z-index other than auto. Without one, zIndex skips the
// geometry memo for boxes without an inline style.
z_index_rules: bool = false,
// Whether a rule declares `order` (see mayOrder)
order_rules: bool = false,
// Whether a rule can put a grid's items elsewhere than one after the other (see
// layout.hasOrder)
place_rules: bool = false,

focus_reach: ?ClassReach = null,
focus_sizing: Compounds = .{},
focus_within_sizing: Compounds = .{},
focus_within_reach: ?ClassReach = null,
hover: HoverReads = .{},

// Short dudupe list of roots that had treeChanged call since the memos last
// filled. They don't need to be dropped again. Useful for common pattern of
// appending in a loop.
dropped: [4]*Node = undefined,
dropped_len: u8 = 0,
dropped_fills: usize = 0,

// Parser inserts treeChanged has taken since the memos last filled (see
// parserInserted)
parser_inserts: usize = 0,
parser_fills: usize = 0,

// treeChanged's visited elements, our tests want to count work, not time
walked: if (lp.IS_TEST) usize else void = if (lp.IS_TEST) 0 else {},

// LayoutMemo.setCacheOffset calls, likewise
offsets_placed: if (lp.IS_TEST) usize else void = if (lp.IS_TEST) 0 else {},
// Document.hitTest calls that walked the tree
hit_walks: if (lp.IS_TEST) usize else void = if (lp.IS_TEST) 0 else {},
// Siblings layout.boxOffset's walk placed, cached or not
offset_steps: if (lp.IS_TEST) usize else void = if (lp.IS_TEST) 0 else {},
// Siblings Element.LineCursor measured
line_steps: if (lp.IS_TEST) usize else void = if (lp.IS_TEST) 0 else {},

// layout.naturalHeight calls in progress, one inside the other, and whether
// they reached layout.max_height_depth
height_depth: u16 = 0,
height_cut: bool = false,

// Whether an element read so far has a percentage min-height or max-height
// (see heightLimitPercents): most pages have none
has_percent_height_limit: bool = false,

// The sheet that emitted the highest document order. A rule appended to it,
// or to a later sheet, stays last in cascade order.
last_rule_sheet: ?*CSSStyleSheet = null,

// New sheets after last_rule_sheet, in cascade order, whose rules the next
// sync adds without a rebuild (see sheetAdded)
pending_sheets: std.ArrayList(*CSSStyleSheet) = .empty,

// A rebuild ran: until then sheetAdded has nothing to add on top of
rebuilt: bool = false,

// The doc order last_rule_sheet's rules start at. Rules of the document's
// trees at or past it are all its own (see sheetReplacing).
last_rule_start: u32 = 0,

// Set by sheetReplacing: the next sync drops the rules from this doc order on,
// then adds the sheet's again from pending_sheets
truncate_from: ?u32 = null,

// Set by sheetReplacing: the next sync drops its rules from the full cascade,
// which has them wherever the sheet is (see Cascade.dropSheet)
replaced_sheet: ?*const CSSStyleSheet = null,

// The rules sheetReplacing truncates since the last rebuild
reindexes: u8 = 0,

// Rules a sheet replaced but the index can still point into: selectors borrow
// their text. Freed at the next rebuild, which resets all that.
retired: std.ArrayList(RuleStore.Entry) = .empty,

pub fn init(frame: *Frame) !StyleManager {
    const arena = try frame.getArena("StyleManager");
    errdefer arena.release();
    var self: StyleManager = .{
        .frame = frame,
        .arena = arena,
        .selectors = .init(try frame.getArena("StyleManager.selectors")),
        .nth = .{ .allocator = arena.allocator(), .walk_only = true },
    };
    if (comptime lp.IS_DEBUG) {
        self.oracle.enabled = std.c.getenv("LIGHTPANDA_LAYOUT_ORACLE") != null;
    }
    return self;
}

// el's index into every StyleManager's records
pub fn claimSlot(self: *StyleManager, el: *Element) ?u32 {
    if (el._style_slot != 0) {
        return el._style_slot;
    }
    const page = self.frame.page;
    if (page.group.free_style_slots.pop()) |index| {
        el._style_slot = index;
        return index;
    }
    if (page.group.next_style_slot == std.math.maxInt(u32)) {
        // Unlikely, but doesn't break anything. Just gets slower: el isn't memoized
        return null;
    }
    const index = page.group.next_style_slot;
    el._style_slot = index;
    page.group.next_style_slot = index + 1;
    return index;
}

/// el left its document: its slot goes to the next element that needs one.
/// Without this, a page that keeps replacing its elements (a virtualized
/// list, a view swap) grows every record by one entry per element ever read.
pub fn releaseSlot(self: *StyleManager, el: *Element) void {
    if (el._style_slot == 0) {
        return;
    }
    // Usually dropped already (see treeChanged), but the slot's next element
    // must find nothing of el's
    inline for (memo_fields) |field| {
        _ = @field(self, field).memo.remove(el);
    }
    if (self.generated_blocks) |*blocks| {
        _ = blocks.swapRemove(el);
    }
    self.layout_memo.remove(el);
    _ = self.hit_bands.map.remove(el);
    _ = self.ancestors.memo.remove(el);

    const page = self.frame.page;
    const index = el._style_slot;
    el._style_slot = 0;
    // On failure the slot just isn't reused
    page.group.free_style_slots.append(page.arena, index) catch {};
}

fn ancestorFilter(self: *StyleManager, el: *Element) AncestorFilter.Bits {
    return self.ancestors.of(self, el);
}

/// `node` was inserted (see AncestorFilter.moved)
pub fn ancestorsMoved(self: *StyleManager, node: *Node) void {
    self.ancestors.moved(node);
}

/// el's class or id attribute changed (see AncestorFilter.tokensAdded)
pub fn ancestorTokensChanged(self: *StyleManager, el: *Element, name: String, old: ?[]const u8, new: ?[]const u8) void {
    if (name.eql(comptime .wrap("class"))) {
        self.ancestors.tokensAdded(el, .class, old, new);
    } else if (name.eql(comptime .wrap("id"))) {
        self.ancestors.tokensAdded(el, .id, old, new);
    }
}

/// The values for one group, by Element._style_slot. Chunked in groups of 256
/// so we can grow without copying into the arena.
pub fn Records(comptime T: type) type {
    return struct {
        generation: u32 = 1, // An entry is valid so long as its stamp == generation
        len: u32 = 0, // valid entries
        chunks: std.ArrayList(?*Chunk) = .empty,

        const Self = @This();
        const chunk_shift = 8;
        const chunk_len = 1 << chunk_shift;
        const Entry = struct { stamp: u32, value: T };
        const Chunk = [chunk_len]Entry;

        fn entry(self: *const Self, el: *const Element) ?*Entry {
            const slot = el._style_slot;
            if (slot == 0) {
                return null;
            }
            const i = slot >> chunk_shift;
            if (i >= self.chunks.items.len) {
                return null;
            }
            const chunk = self.chunks.items[i] orelse return null;
            return &chunk[slot & (chunk_len - 1)];
        }

        pub fn get(self: *const Self, el: *const Element) ?T {
            const e = self.entry(el) orelse return null;
            return if (e.stamp == self.generation) e.value else null;
        }

        pub fn getPtr(self: *const Self, el: *const Element) ?*T {
            const e = self.entry(el) orelse return null;
            return if (e.stamp == self.generation) &e.value else null;
        }

        pub fn contains(self: *const Self, el: *const Element) bool {
            return self.get(el) != null;
        }

        pub fn count(self: *const Self) u32 {
            return self.len;
        }

        // Whether it held a valid entry
        pub fn remove(self: *Self, el: *const Element) bool {
            const e = self.entry(el) orelse return false;
            if (e.stamp != self.generation) {
                return false;
            }
            e.stamp = 0;
            self.len -= 1;
            return true;
        }

        // Puts back el's entry, which remove took: its chunk is there
        fn restore(self: *Self, el: *const Element, value: T) void {
            const e = self.entry(el).?;
            std.debug.assert(e.stamp != self.generation);
            self.len += 1;
            e.* = .{ .stamp = self.generation, .value = value };
        }

        // `index` is el's, from claimSlot
        pub fn put(self: *Self, allocator: Allocator, index: u32, value: T) !void {
            const i = index >> chunk_shift;
            if (i >= self.chunks.items.len) {
                try self.chunks.appendNTimes(allocator, null, i + 1 - self.chunks.items.len);
            }
            const chunk = self.chunks.items[i] orelse blk: {
                const chunk = try allocator.create(Chunk);
                for (chunk) |*e| {
                    e.stamp = 0;
                }
                self.chunks.items[i] = chunk;
                break :blk chunk;
            };
            const e = &chunk[index & (chunk_len - 1)];
            // callers put what they missed
            std.debug.assert(e.stamp != self.generation);
            self.len += 1;
            e.* = .{ .stamp = self.generation, .value = value };
        }

        pub fn clear(self: *Self) void {
            self.len = 0;
            self.generation +%= 1;
            if (self.generation == 0) {
                // Wrapped: a stamp from 2^32 clears ago would come back valid
                for (self.chunks.items) |chunk_| {
                    const chunk = chunk_ orelse continue;
                    for (chunk) |*e| {
                        e.stamp = 0;
                    }
                }
                self.generation = 1;
            }
        }
    };
}

pub fn deinit(self: *StyleManager) void {
    self.cascade.kept.deinit();
    self.freeRetired();
    self.retired.deinit(self.frame.page_group.recycling);
    self.selectors.deinit();
    self.arena.release();
}

fn freeRetired(self: *StyleManager) void {
    const allocator = self.frame.page_group.recycling;
    for (self.retired.items) |*entry| {
        entry.deinitAll(allocator);
    }
    self.retired.clearRetainingCapacity();
}

// StyleManager methods should always be invoked on the StyleManager of the
// Frame associated with an Element's document.
fn assertOwns(self: *const StyleManager, el_: ?*const Element) void {
    if (comptime lp.IS_DEBUG == false) {
        return;
    }
    const el = el_ orelse return;
    std.debug.assert(el.ownerFrame(self.frame) == self.frame);
}

/// Hard cap on rule nesting depth: `@media` / `@layer` blocks and nested
/// style rules. CSS allows arbitrarily-deep nesting; without a cap a hostile
/// stylesheet could blow the Zig stack via the recursive parse and
/// `addStoredRules`. 32 is well past anything seen in the wild.
pub const MAX_AT_RULE_NESTING: u8 = 32;

fn parseSheet(self: *StyleManager, build_arena: Allocator, sheet: *CSSStyleSheet) !void {
    // A <style> is parsed into its store on first use
    try sheet.ensureParsed(self.frame);
    self.current_base = try self.sheetBase(sheet);
    self.current_sheet = sheet;
    try self.addStoredRules(build_arena, &sheet._store, 0, NO_LAYER, null);
}

// `sheet`'s url as a rule's `base`
fn sheetBase(self: *StyleManager, sheet: *const CSSStyleSheet) !u16 {
    const href = sheet._href orelse return 0;
    for (self.sheet_bases.items, 1..) |base, i| {
        if (base.ptr == href.ptr) {
            return @intCast(i);
        }
    }
    if (self.sheet_bases.items.len == std.math.maxInt(u16)) {
        // Past what a rule can number: the document's (wrong, and unseen)
        return 0;
    }
    try self.sheet_bases.append(self.arena.allocator(), href);
    return @intCast(self.sheet_bases.items.len);
}

/// Adds a store's rules in cascade order.
fn addStoredRules(self: *StyleManager, build_arena: Allocator, store: *const RuleStore, depth: u8, layer: u16, nest: ?[]const u8) Allocator.Error!void {
    if (depth >= MAX_AT_RULE_NESTING) {
        return;
    }
    for (store.entries()) |*entry| {
        switch (entry._kind) {
            .style => {
                const selector = if (nest) |parent|
                    // The arena, not build_arena: a custom property's rule
                    // keeps its selector text past the rebuild.
                    try CssParser.resolveNestedSelector(self.arena.allocator(), parent, entry.text()) orelse continue
                else
                    entry.text();
                if (selector.len == 0) {
                    // An invalid rule: its nested rules go with it
                    continue;
                }
                _ = try self.addStoredRule(entry, selector, layer);
                if (entry._children) |children| {
                    try self.addStoredRules(build_arena, children, depth + 1, layer, selector);
                }
            },
            .media => try self.applyMediaRule(build_arena, entry, depth, layer, nest),
            .supports => try self.applySupportsRule(build_arena, entry, depth, layer, nest),
            .layer => try self.applyLayerRule(build_arena, entry, depth, layer, nest),
            .container => try self.applyContainerRule(build_arena, entry, depth, layer, nest),
            .keyframes => try self.addKeyframes(entry.text()),
            // The others (`@font-face`, …) hold nothing the cascade reads.
            else => {},
        }
    }
}

/// Apply an `@media` rule: when its query matches the current viewport, its
/// rules as if they lived where the rule does. A non-matching one drops them.
fn applyMediaRule(self: *StyleManager, build_arena: Allocator, entry: *const RuleStore.Entry, depth: u8, layer: u16, nest: ?[]const u8) Allocator.Error!void {
    // Without a block, it's nothing
    const children = entry._children orelse return;
    if (try self.mediaMatches(CssParser.atRulePrelude(entry.text())) == false) {
        return;
    }
    try self.applyGroupRules(build_arena, entry, children, depth + 1, layer, nest);
}

/// Apply an `@supports` rule: when its condition holds, its rules as if they
/// lived where the rule does. A false or invalid condition drops them. The
/// condition is answered as CSS.supports() answers it.
fn applySupportsRule(self: *StyleManager, build_arena: Allocator, entry: *const RuleStore.Entry, depth: u8, layer: u16, nest: ?[]const u8) Allocator.Error!void {
    const children = entry._children orelse return;
    if (supports.rule(build_arena, CssParser.atRulePrelude(entry.text())) == false) {
        return;
    }
    try self.applyGroupRules(build_arena, entry, children, depth + 1, layer, nest);
}

/// Apply an `@layer` rule (css-cascade-5). Layers have two forms:
/// 1 - Block form which may or may not have a name. We register the layer and
//      add its rules.
/// 2 - Statement form only registes the name for ordering.
///
/// The layer parameter is the enclosing layer, or NO_LAYER at the top level.
/// Priority is not assigned here, we need all the layers parsed to do that
/// (since a layer statement can alter the ordering). So we'll do one final pass
// in finalizerLayerRanks. `nest` is as for addStoredRules.
fn applyLayerRule(self: *StyleManager, build_arena: Allocator, entry: *const RuleStore.Entry, depth: u8, layer: u16, nest: ?[]const u8) Allocator.Error!void {
    const prelude = CssParser.atRulePrelude(entry.text());
    const children = entry._children orelse {
        // Statement form: `@layer <name>, <name>;`. One invalid name
        // invalidates the whole statement. Validate everything before
        // registering anything.
        var names = prelude;
        if (std.mem.findScalar(u8, names, ';')) |semi| {
            names = names[0..semi];
        }

        var check = std.mem.splitScalar(u8, names, ',');
        while (check.next()) |raw| {
            if (isValidLayerName(std.mem.trim(u8, raw, &std.ascii.whitespace)) == false) {
                return;
            }
        }

        var it = std.mem.splitScalar(u8, names, ',');
        while (it.next()) |raw| {
            _ = try self.registerLayerPath(build_arena, layer, std.mem.trim(u8, raw, &std.ascii.whitespace));
        }
        return;
    };

    if (prelude.len != 0 and isValidLayerName(prelude) == false) {
        // An invalid layer name invalidates the whole rule.
        return;
    }

    const id = if (prelude.len == 0)
        try self.internAnonymousLayer(build_arena, layer)
    else
        try self.registerLayerPath(build_arena, layer, prelude);

    try self.applyGroupRules(build_arena, entry, children, depth + 1, id, nest);
}

/// An invalid prelude drops its rules.
fn applyContainerRule(self: *StyleManager, build_arena: Allocator, entry: *const RuleStore.Entry, depth: u8, layer: u16, nest: ?[]const u8) Allocator.Error!void {
    const children = entry._children orelse return;
    if (nest == null and children.length() == 0) {
        return;
    }
    const arena = self.arena.allocator();
    const queries = try ContainerQuery.parseList(arena, CssParser.atRulePrelude(entry.text())) orelse return;
    if (self.container_rules.items.len >= std.math.maxInt(u16)) {
        return;
    }
    try self.container_rules.append(arena, .{ .parent = self.current_container, .queries = queries });
    const outer = self.current_container;
    self.current_container = @intCast(self.container_rules.items.len);
    defer self.current_container = outer;
    try self.applyGroupRules(build_arena, entry, children, depth + 1, layer, nest);
}

/// The rules of a grouping rule that applies. One nested in a style rule
/// first adds its own declarations, which are that rule's: `.a { @media (…) {
/// color: red } }` is `@media (…) { .a { color: red } }`.
fn applyGroupRules(self: *StyleManager, build_arena: Allocator, entry: *const RuleStore.Entry, children: *const RuleStore, depth: u8, layer: u16, nest: ?[]const u8) Allocator.Error!void {
    if (nest) |selector| {
        _ = try self.addStoredRule(entry, selector, layer);
    }
    try self.addStoredRules(build_arena, children, depth, layer, nest);
}

/// `text` is the whole `@keyframes <name> { … }` rule; the name can be a string.
fn addKeyframes(self: *StyleManager, text: []const u8) Allocator.Error!void {
    if (self.animationsEnabled() == false) {
        return;
    }
    const open = std.mem.findScalar(u8, text, '{') orelse return;
    const keyword_end = std.mem.findAny(u8, text[0..open], &std.ascii.whitespace) orelse return;
    const name = std.mem.trim(u8, text[keyword_end..open], " \t\r\n\x0c\"'");
    if (name.len == 0) {
        return;
    }
    const arena = self.arena.allocator();
    const gop = try self.keyframes.getOrPut(arena, name);
    if (gop.found_existing == false) {
        // A CSSOM rule's text goes with the rule
        gop.key_ptr.* = try arena.dupe(u8, name);
    }
}

/// Register a (possibly dotted) layer name declared inside `parent`,
/// creating any missing ancestors, and return the layer's id. The name must
/// already have passed isValidLayerName — per css-cascade-5 an invalid name
/// invalidates the containing rule, which callers handle before registering.
fn registerLayerPath(self: *StyleManager, build_arena: Allocator, parent: u16, dotted: []const u8) Allocator.Error!u16 {
    var current = parent;
    var it = std.mem.splitScalar(u8, dotted, '.');
    while (it.next()) |component| {
        // should have been verified by the caller, via isValidLayerName
        if (comptime lp.IS_DEBUG) {
            std.debug.assert(CssParser.isValidLayerComponent(component));
        }

        // Components past the depth cap collapse into their ancestor;
        // MAX_AT_RULE_NESTING also bounds finalizeLayerRanks' path buffers.
        if (current != NO_LAYER and self.layers.items[current].depth >= MAX_AT_RULE_NESTING) {
            break;
        }
        current = try self.internLayer(build_arena, current, component);
    }
    return current;
}

/// Each anonymous `@layer { … }` block is its own distinct layer
fn internAnonymousLayer(self: *StyleManager, build_arena: Allocator, parent: u16) Allocator.Error!u16 {
    const id = self.next_anon_layer;
    // \x00{d} isn't a valid layer name, so this can't conflict
    const name = try build_arena.print("\x00{d}", .{id});
    self.next_anon_layer = id + 1;
    return self.internLayer(build_arena, parent, name);
}

fn internLayer(self: *StyleManager, build_arena: Allocator, parent: u16, name: []const u8) Allocator.Error!u16 {
    // Layer names are a tree's own: a shadow tree's `base` isn't the
    // document's. \x01 isn't in a valid name either. Between trees, the
    // context bit decides before layers do.
    const path = if (parent == NO_LAYER and self.current_tree != 0)
        try build_arena.print("\x01{d}.{s}", .{ self.current_tree, name })
    else if (parent == NO_LAYER)
        try build_arena.dupe(u8, name)
    else
        try build_arena.print("{s}.{s}", .{ self.layers.items[parent].path, name });

    const gop = try self.layer_ids.getOrPut(build_arena, path);
    if (gop.found_existing) {
        return gop.value_ptr.*;
    }

    if (self.layers.items.len >= MAX_LAYERS) {
        _ = self.layer_ids.remove(path);
        return parent;
    }

    const id: u16 = @intCast(self.layers.items.len);
    gop.value_ptr.* = id;
    const depth = if (parent == NO_LAYER) 1 else self.layers.items[parent].depth + 1;
    try self.layers.append(build_arena, .{ .path = path, .parent = parent, .depth = depth });
    return id;
}

fn isValidLayerName(dotted: []const u8) bool {
    var it = std.mem.splitScalar(u8, dotted, '.');
    while (it.next()) |component| {
        if (CssParser.isValidLayerComponent(component) == false) {
            return false;
        }
    }
    return true;
}

/// Compute every layer's rank and apply it to every group Rule we have.
/// We can only do this now that we've parsed every parsed every sheet since
/// @layer statement can change the ordering/
fn finalizeLayerRanks(self: *StyleManager, build_arena: Allocator) Allocator.Error!void {
    const layers = self.layers.items;

    if (layers.len == 0) {
        // No layers. Every group Rule already has the correct layerless
        // priority, and with no layers, there's nothing to adjust.
        return;
    }

    {
        // If we have three layers:
        //   @layer a.x { ... }
        //   @layer b   { ... }
        //   @layer a.y { ... }
        // If we prioritize them by the order they are defined, we'd get:
        //    a.x => 1  (lowest priority),  b => 2  and  a.y => 3 (highest priority)
        //
        // But it should really be:
        //     a.x => 1, a.y => 2, b => 3
        //
        // because a.y "inherits" the lower priority of the "a" from "a.x" having
        // been declared first.
        //
        // So we need to create something:
        //  a.x => [0, 1],  b => [2], a.y => [0, 3]
        //
        // And now when we sort them, we'll get the correct order because[2] > [0, 3]

        const paths = try build_arena.alloc([]const u16, layers.len);
        for (layers, 0..) |layer, i| {
            const path = try build_arena.alloc(u16, layer.depth);
            var id: u16 = @intCast(i);
            var d = layer.depth;
            while (d > 0) {
                d -= 1;
                path[d] = id;
                id = layers[id].parent;
            }
            paths[i] = path;
        }

        const order = try build_arena.alloc(u16, layers.len);
        for (order, 0..) |*slot, i| {
            slot.* = @intCast(i);
        }

        std.mem.sort(u16, order, paths, struct {
            fn lessThan(ctx: []const []const u16, a: u16, b: u16) bool {
                const pa = ctx[a];
                const pb = ctx[b];
                const common = @min(pa.len, pb.len);
                for (pa[0..common], pb[0..common]) |ca, cb| {
                    if (ca != cb) {
                        return ca < cb;
                    }
                }
                return pa.len > pb.len;
            }
        }.lessThan);

        for (order, 0..) |id, rank| {
            layers[id].rank = @intCast(rank);
        }
    }

    inline for (memo_fields) |field| {
        @field(self, field).stampRules(self);
    }

    for (self.cascade.sources.items) |*source| {
        if (source.layer) |id| {
            source.rank = @intCast(layers[id].rank);
        }
    }

    // Lazy rules parse their selectors on first lookup, but the layer ranks
    // are only known now that every sheet has been read
    var lazy_it = self.lazy_rules.valueIterator();
    while (lazy_it.next()) |property| {
        property.stampRules(self);
    }
    for (&self.animation_rules.values) |*rules| {
        rules.stampRules(self);
    }
}

/// The rank finalizeLayerRanks still has to stamp for a packed priority, via
/// its doc_order: 0 for an unlayered rule, which packed its rank at creation.
fn layerRank(self: *const StyleManager, priority: u64) u64 {
    const layer = self.rule_layers.items[docOrder(priority) - 1];
    if (layer == NO_LAYER) {
        return 0;
    }
    const rank = self.layers.items[layer].rank;
    // Important declarations cascade their layers in reverse
    if (priority & IMPORTANT_BIT != 0) {
        return UNLAYERED_RANK - rank;
    }
    return rank;
}

// Tracked rules get one group Rule per selector (not per selector list)
// so each has correct specificity, bucketed by their rightmost selector part.
// Custom properties and `content` are lazy rules instead, keyed by id: they
// parse the selector on first lookup. Returns whether the rule set a tracked or
// a custom property: nothing memoizes `content`.
fn addSelectorRules(
    self: *StyleManager,
    selector_text: []const u8,
    // By pointer: inlined, by value would copy them for every rule
    props: *const Declarations,
    important: *const Declarations,
    // Null for most rules: no declaration uses var()
    unresolved: ?*const Var.Blocks,
    declared: LazyDeclarations,
    layer: u16,
) !bool {
    var lazy = declared;
    if (self.animationsEnabled() == false) {
        lazy.animation = .{};
    }
    const content: GeneratedContent = .of(&lazy, selector_text);
    if ((lazy.declares(.content) or lazy.animation.isEmpty() == false) and selectsOnlyPseudoElements(selector_text)) {
        // Icon fonts declare `content` on hundreds of `::before` rules, spinners
        // an animation, and no element matches one.
        lazy.dropContent();
        lazy.animation = .{};
    }

    const relevant_to_elements = props.isRelevant() or important.isRelevant() or unresolved != null;
    const relevant = relevant_to_elements or content.isEmpty() == false;
    if (relevant == false and lazy.isEmpty()) {
        return false;
    }

    const arena = self.arena.allocator();
    // A custom property no var() has read changes no memo. During a rebuild
    // that's all of them, and the memos are reset anyway.
    var changed = false;
    for (lazy.declared) |declaration| {
        const reach = self.varReach(declaration.id);
        if (reach.count() != 0) {
            changed = true;
            for (try self.selectors.parse(selector_text)) |selector| {
                try self.trackVarSelector(selector, reach);
            }
        }
    }

    if (lazy.isEmpty() == false) {
        const priority = try self.nextPriority(layer);
        const important_priority = IMPORTANT_BIT | (priority & ~RANK_MASK);
        for (lazy.declared) |declaration| {
            const gop = try self.lazy_rules.getOrPut(arena, declaration.id);
            if (gop.found_existing == false) {
                gop.value_ptr.* = .{};
            }
            try gop.value_ptr.append(arena, selector_text, declaration.value, if (declaration.important) important_priority else priority, self.current_container, self.current_tree);
        }
        for (std.enums.values(Animation.Property)) |property| {
            const rules = self.animation_rules.getPtr(property);
            if (lazy.animation.normal.get(property)) |value| {
                try rules.append(arena, selector_text, value, priority, self.current_container, self.current_tree);
            }
            if (lazy.animation.important.get(property)) |value| {
                try rules.append(arena, selector_text, value, important_priority, self.current_container, self.current_tree);
            }
        }
    }

    if (relevant) {
        for (try self.selectors.parse(selector_text)) |selector| {
            const parts = selector.rightmost().parts;
            switch (parts[parts.len - 1]) {
                .pseudo_element => |pseudo| changed = switch (pseudo) {
                    .before => try self.addGeneratedRule("before", selector, props, important, content, layer),
                    .after => try self.addGeneratedRule("after", selector, props, important, content, layer),
                    .other => false,
                } or changed,
                // An element's `content` is only a lazy rule
                else => if (relevant_to_elements) {
                    const before = self.next_doc_order;
                    try self.addTrackedRule(selector, props, important, unresolved, layer);
                    changed = changed or self.next_doc_order != before;
                },
            }
        }
    }
    return changed;
}

// One priority per selector, shared by every group it lands in: doc_order
// indexes rule_layers. The !important declarations become a second rule in
// the tier above every normal one, where an unlayered rule packs rank 0.
fn addTrackedRule(self: *StyleManager, selector: Selector.Selector, props: *const Declarations, important: *const Declarations, unresolved: ?*const Var.Blocks, layer: u16) !void {
    const matched = unwrapWhere(selector);
    // Before anything is collected: a rule no bucket holds reads nothing
    const placement = placeSelector(matched) orelse return;
    const deep = siblingsReachDescendants(selector);
    var boxes = BoxReach.of(props).widest(.of(important));
    var groups = declaredGroups(props).unionWith(declaredGroups(important));
    if (unresolved) |blocks| {
        for (blocks) |by_group| {
            for (by_group, 0..) |block, i| {
                if (block.len != 0) {
                    groups = groups.unionWith(groupMemos(group_memos[i]));
                }
                for (block) |declaration| {
                    // What it resolves to isn't known: any z-index, any box
                    boxes = boxes.widest(.ofMemos(propertyReach(declaration.id)));
                    if (declaration.id == .@"z-index") {
                        self.z_index_rules = true;
                    } else if (reorders(declaration.id)) {
                        self.order_rules = true;
                        self.place_rules = true;
                    }
                }
            }
        }
    }
    try self.collectAttributeNames(selector, false, deep, boxes != .none);
    self.siblings.addNext(nextReach(selector), deep);
    try self.collectClassReach(selector, .subtree, true, matched.rightmost(), .{ .boxes = boxes, .groups = groups, .values = true });
    for ([_]?ZIndex{ props.geometry.z_index, important.geometry.z_index }) |z| {
        if ((z orelse .auto) != .auto) {
            self.z_index_rules = true;
        }
    }
    for ([_]*const Grid.Declared{ &props.grid, &important.grid }) |grid| {
        self.order_rules = self.order_rules or grid.order != null;
        self.place_rules = self.place_rules or (groups.contains(.grid) and grid.places());
    }
    const rank_and_order = try self.nextPriority(layer);
    const rank_order_spec = rank_and_order | (@as(u64, computeSpecificity(selector)) << SPEC_SHIFT);
    const priority = rank_order_spec | contextBit(selector, false);
    const important_priority = IMPORTANT_BIT | (rank_order_spec & ~RANK_MASK) | contextBit(selector, true);
    const parent_needs = if (parentCompound(matched)) |compound| KeyBits.needed(compound) else 0;
    const ancestor_needs = try self.ancestors.needed(self.arena.allocator(), matched);
    inline for (group_fields, 0..) |field, group| {
        inline for (.{ props, important }, .{ priority, important_priority }, 0..) |source, p, importance| {
            const declared = &@field(source, field);
            // A group's block is parsed whole, in order: it holds what the
            // group declares without var() too
            const in_block = if (unresolved) |blocks| blocks[importance][group].len != 0 else false;
            if (in_block == false and source.declaresGroup(group)) {
                try @field(self, field).bucket(self.arena.allocator(), self.current_tree, placement, .{
                    .props = .init(declared),
                    .selector = matched,
                    .priority = p,
                    .parent_needs = parent_needs,
                    .ancestor_needs = ancestor_needs,
                    .container = self.current_container,
                });
            }
        }
    }
    const blocks = unresolved orelse return;
    inline for (group_fields, 0..) |field, group| {
        inline for (.{ priority, important_priority }, 0..) |p, importance| {
            const block = blocks[importance][group];
            if (block.len != 0) {
                try self.var_blocks.append(self.arena.allocator(), block);
                try @field(self, field).bucket(self.arena.allocator(), self.current_tree, placement, .{
                    .props = .{ .set = .full, .unresolved = @intCast(self.var_blocks.items.len) },
                    .selector = matched,
                    .priority = p,
                    .parent_needs = parent_needs,
                    .ancestor_needs = ancestor_needs,
                    .container = self.current_container,
                });
            }
        }
    }
}

// A rule for an element's ::before or ::after, filed under the element.
// Whether it can change what was read: CSS-in-JS inserts many that only set a
// `content`, which matters to an element with a block for one (see
// Generated.isReset), and to a flex column.
fn addGeneratedRule(self: *StyleManager, comptime side: []const u8, selector: Selector.Selector, props: *const Declarations, important: *const Declarations, content: GeneratedContent, layer: u16) !bool {
    const arena = self.arena.allocator();
    const normal_declared: Generated.Declared = .of(side, props, content.normal);
    // Few rules have one
    const important_declared: Generated.Declared = if (important == &no_declarations and content.important == null) .{} else .of(side, important, content.important);
    if (declaresAny(&normal_declared) == false and declaresAny(&important_declared) == false) {
        return false;
    }
    const matched = try withoutPseudoElement(arena, selector);
    const placement = placeSelector(matched) orelse return false;
    self.place_rules = self.place_rules or props.grid.places() or important.grid.places();
    const deep = siblingsReachDescendants(matched);
    try self.collectAttributeNames(matched, false, deep, true);
    self.siblings.addNext(nextReach(matched), deep);
    try self.collectClassReach(matched, .subtree, true, matched.rightmost(), .{ .boxes = .layout, .groups = .initOne(.generated), .values = true });
    const rank_and_order = try self.nextPriority(layer);
    const rank_order_spec = rank_and_order | (@as(u64, computeSpecificity(selector)) << SPEC_SHIFT);
    const parent_needs = if (parentCompound(matched)) |compound| KeyBits.needed(compound) else 0;
    const ancestor_needs = try self.ancestors.needed(arena, matched);
    inline for (.{ &normal_declared, &important_declared }, .{
        rank_order_spec | contextBit(matched, false),
        IMPORTANT_BIT | (rank_order_spec & ~RANK_MASK) | contextBit(matched, true),
    }) |declared, priority| {
        if (declaresAny(declared)) {
            try self.generated.bucket(arena, self.current_tree, placement, .{
                .props = .init(declared),
                .selector = matched,
                .priority = priority,
                .parent_needs = parent_needs,
                .ancestor_needs = ancestor_needs,
                .container = self.current_container,
            });
        }
    }
    self.generated_content = self.generated_content or content.makesBox();
    if (self.generated_content and self.unlisted_columns) {
        self.unlisted_columns = false;
        return true;
    }
    const makes_block = (@field(normal_declared, side ++ "_block") orelse false) or (@field(important_declared, side ++ "_block") orelse false);
    return makes_block or self.matchesGeneratedBlock(matched);
}

// Whether a rule just added matches an element that was read with a block for a
// ::before or ::after, or a flex column that was. During a rebuild none was.
fn matchesGeneratedBlock(self: *StyleManager, selector: Selector.Selector) bool {
    const blocks = self.generated_blocks orelse return true;
    if (blocks.count() == 0) {
        return false;
    }
    if (self.current_tree != 0) {
        // Its context isn't the document's
        return true;
    }
    const nth = self.nthCache();
    for (blocks.keys()) |el| {
        if (matchesSelector(el, selector, .{ .scope = self.frame.document.asNode() }, nth, self.frame)) {
            return true;
        }
    }
    return false;
}

// The element's part of `a > b::before`: `a > b`
fn withoutPseudoElement(arena: Allocator, selector: Selector.Selector) !Selector.Selector {
    const parts = selector.rightmost().parts;
    const subject: Selector.Compound = .{ .parts = if (parts.len == 1) &.{.universal} else parts[0 .. parts.len - 1] };
    const segments = selector.segments();
    if (segments.len == 0) {
        return .init(subject, &.{});
    }
    const copy = try arena.dupe(Selector.Segment, segments);
    copy[copy.len - 1] = .init(copy[copy.len - 1].combinator, subject);
    return .init(selector.first(), copy);
}

/// What a rule for a ::before or ::after says of its `content`.
const GeneratedContent = struct {
    normal: ?Kind = null,
    important: ?Kind = null,

    const Kind = enum(u2) {
        none, // no box
        empty, // a box with nothing in it
        text,

        fn of(value: []const u8) Kind {
            const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
            if (std.ascii.eqlIgnoreCase(trimmed, "none") or std.ascii.eqlIgnoreCase(trimmed, "normal")) {
                return .none;
            }
            // Only a string's text is known; Tailwind's `var(--tw-content)`
            // is mostly ''
            if (trimmed.len < 2 or (trimmed[0] != '"' and trimmed[0] != '\'')) {
                return .empty;
            }
            return if (isAllWhitespace(trimmed[1 .. trimmed.len - 1])) .empty else .text;
        }
    };

    fn isEmpty(self: GeneratedContent) bool {
        return self.normal == null and self.important == null;
    }

    fn makesBox(self: GeneratedContent) bool {
        return (self.normal orelse .none) != .none or (self.important orelse .none) != .none;
    }

    fn of(lazy: *const LazyDeclarations, selector_text: []const u8) GeneratedContent {
        var self: GeneratedContent = .{};
        for (lazy.declared) |declaration| {
            if (declaration.id != .content) {
                continue;
            }
            // Cheaper than parsing the selector of every rule with a content
            if (std.ascii.findIgnoreCase(selector_text, "before") == null and std.ascii.findIgnoreCase(selector_text, "after") == null) {
                break;
            }
            if (declaration.important) {
                self.important = .of(declaration.value);
            } else {
                self.normal = .of(declaration.value);
            }
        }
        return self;
    }
};

// `nested`: an argument of :not(), :is()..., not a rule's own selector.
// `deep`: the rule's siblingsReachDescendants.
fn collectAttributeNames(self: *StyleManager, selector: Selector.Selector, nested: bool, deep: bool, sizes: bool) Allocator.Error!void {
    try self.collectCompoundAttributeNames(selector.first(), nested, deep, .{ .sizes = sizes, .following = if (nested) null else selector.segments() });
    for (selector.segments(), 0..) |segment, i| {
        switch (segment.combinator) {
            .subsequent_sibling => {
                // `a ~ b`: an element entering or leaving changes b's match
                // when it can be a. Unless a's own match reads its siblings
                // (`x + a ~ b`, `a:first-child ~ b`): then anything moving
                // before it can.
                const left = if (i == 0) selector.first() else selector.segments()[i - 1].compound();
                const reads = nested or readsSiblings(left) or (i != 0 and selector.segments()[i - 1].combinator == .next_sibling);
                try self.siblings.following.add(self.arena.allocator(), if (reads) null else left);
            },
            // counted by nextReach
            .next_sibling, .descendant, .child => {},
        }
        try self.collectCompoundAttributeNames(segment.compound(), nested, deep, .{ .sizes = sizes, .following = if (nested) null else selector.segments()[i + 1 ..] });
    }
}

fn collectCompoundAttributeNames(self: *StyleManager, compound: Selector.Compound, nested: bool, deep: bool, hover: HoverPosition) Allocator.Error!void {
    // By pointer: a short name's str() points into its String, which would be
    // an issue, except these are all in self.selectors, which keeps them until
    // the next rebuild, so we can copy the pointer.
    const allocator = self.arena.allocator();
    for (compound.parts) |*part| {
        const arguments: []const Selector.Selector = switch (part.*) {
            .attribute => |attr| {
                if (attr.name.eql(comptime .wrap("style"))) {
                    try self.style_readers.add(allocator, compound, hover.enclosing);
                }
                try self.attribute_names.put(allocator, attr.name.str(), {});
                continue;
            },
            .pseudo_class => |pseudo| switch (pseudo) {
                .hover => {
                    try self.hover.add(allocator, compound, hover);
                    continue;
                },
                .not, .is, .where => |selectors| {
                    for (selectors) |argument| {
                        if (argument.segments().len == 0) {
                            // The argument tests the same element as this compound.
                            try self.collectCompoundAttributeNames(argument.first(), true, deep, .{ .sizes = hover.sizes, .following = hover.following, .enclosing = compound });
                        } else {
                            try self.collectAttributeNames(argument, true, deep, hover.sizes);
                        }
                    }
                    continue;
                },
                .has => |selectors| blk: {
                    for (selectors) |argument| {
                        try self.has.add(allocator, argument);
                    }
                    break :blk selectors;
                },
                .host_matching => |argument| {
                    // tests the host, the element this compound tests
                    try self.collectCompoundAttributeNames(argument, true, deep, .{ .sizes = hover.sizes, .following = hover.following, .enclosing = compound });
                    continue;
                },
                .nth_child_of => |of| blk: {
                    self.siblings.later.any = true;
                    break :blk of.selectors;
                },
                .nth_last_child_of => |of| blk: {
                    self.siblings.earlier.any = true;
                    break :blk of.selectors;
                },
                else => {
                    if (hover.sizes) switch (pseudo) {
                        .focus, .focus_visible => try self.focus_sizing.addStateKey(allocator, compound, hover.enclosing),
                        .focus_within => try self.focus_within_sizing.addStateKey(allocator, compound, hover.enclosing),
                        else => {},
                    };
                    try self.siblings.add(allocator, pseudo, if (nested) null else compound, deep);
                    if (readsOtherFormElements(pseudo)) {
                        self.reads_form = true;
                        self.reads_default = self.reads_default or pseudo == .default;
                    }
                    if (pseudo == .empty) {
                        self.reads_empty = true;
                    }
                    for (pseudoClassAttributes(pseudo)) |name| {
                        try self.attribute_names.put(allocator, name, {});
                    }
                    continue;
                },
            },
            else => continue,
        };
        for (arguments) |selector| {
            try self.collectAttributeNames(selector, true, deep, hover.sizes);
        }
    }
}

/// The attribute names that are read for a pseudo. For example, the :link
/// pseudo class requires that we read the "href" attribute, thus we need to
/// monitor changes to "href".
pub fn pseudoClassAttributes(pseudo: Selector.PseudoClass) []const []const u8 {
    return switch (pseudo) {
        .link, .any_link => &.{"href"},
        .lang => &.{"lang"},
        .dir => &.{ "dir", "type" },
        .disabled, .enabled => &.{"disabled"},
        .checked => &.{ "checked", "selected" },
        .default => &.{ "checked", "selected", "form", "command", "commandfor" },
        .required, .optional => &.{ "required", "readonly", "disabled" },
        // The value is element state (State.value)
        .placeholder_shown => &.{ "placeholder", "type", "value" },
        .read_only, .read_write => &.{ "readonly", "disabled", "contenteditable" },
        // Constraint validation (ValidityState); a form or fieldset checks
        // the controls under it, name groups radios. checked, selected and
        // value set a control's state while the user hasn't touched it.
        // command and commandfor make a button no submit button.
        .valid, .invalid, .in_range, .out_of_range => &.{ "required", "readonly", "disabled", "pattern", "min", "max", "step", "minlength", "maxlength", "multiple", "value", "checked", "selected", "form", "name", "command", "commandfor" },
        // Element state, the tree, or always_read (:target reads id)
        .modal, .popover_open, .indeterminate, .hover, .active, .focus, .focus_within, .focus_visible, .visited, .host, .target, .root, .scope, .empty, .first_child, .last_child, .only_child, .first_of_type, .last_of_type, .only_of_type, .nth_child, .nth_last_child, .nth_of_type, .nth_last_of_type, .defined => &.{},
        // Walked by collectCompoundAttributeNames
        .not, .is, .where, .has, .nth_child_of, .nth_last_child_of, .host_matching => unreachable,
    };
}

/// Attributes the engine reads whatever the rules: class and id selectors,
/// inline style, the UA hidden-element rules (matchesUaDisplayNoneRule),
/// img/iframe sizes (Element.getElementAxis), SVG's font-size presentation
/// attribute (computedFontSizeAt), a <br>'s clear (Geometry.finish), dir
/// (Direction.fromAttribute) and a cell's colspan (layout.TableCells).
const always_read = std.StaticStringMapWithEql(void, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
    .{"class"}, .{"id"},      .{"style"},  .{"hidden"}, .{"type"},
    .{"open"},  .{"popover"}, .{"width"},  .{"height"}, .{"font-size"},
    .{"clear"}, .{"hspace"},  .{"vspace"}, .{"dir"},
    .{"size"}, .{"cols"}, .{"rows"}, // all 3 are used for a control's natural size
    .{"multiple"}, // a select's: a menu list or a list box (inMenuList)
    .{"frameborder"}, .{"noshade"}, .{"color"}, // an iframe's and an hr's (uaBorder)
    .{"colspan"}, // the columns a table cell spans (layout.TableCells)
    .{"cellspacing"}, // a table's border-spacing (StyleManager.Text)
});

/// When an attribute changes, we only want to invalidate the caches if we care
/// about that attribute. Some attributes we care about because a selector is
/// using it (div[role=menu]), which is what the `attribute_names` field is
/// tracking. But we implicitly always care about some attributes, like "hidden"
/// or "open". But how do we make sure that `readsAttribute` is kept in sync?
/// What if someone adds el.isAccessible() which the StyleManager starts to use
/// and which accesses the "axs" attribute? This is what this debug-only code
/// is for. A thread-local variable is set by the StyleManager before it reads
/// anything, and then in Attribute.zig, when an attribute is read, and the
/// thread local is set, we can make sure that the attribute is a known one.
pub const fill_check = struct {
    threadlocal var current: ?*const StyleManager = null;

    pub fn enter(self: *const StyleManager) ?*const StyleManager {
        if (comptime lp.IS_DEBUG == false) {
            return null;
        }
        const previous = current;
        current = self;
        return previous;
    }

    pub fn exit(previous: ?*const StyleManager) void {
        if (comptime lp.IS_DEBUG) {
            current = previous;
        }
    }

    pub fn attributeRead(name: []const u8) void {
        if (comptime lp.IS_DEBUG == false) {
            return;
        }
        const self = current orelse return;
        if (self.readsAttribute(name) == false) {
            std.debug.panic("StyleManager memo read untracked attribute '{s}': add it to always_read or pseudoClassAttributes", .{name});
        }
    }
};

/// In a debug build run with LIGHTPANDA_LAYOUT_ORACLE set, we read from both
/// the memos and the recomputed value. The two must agree: a difference panics.
/// Memos tend to be layered, that's what makes it fast: a miss in one can
/// generally be rebuilt using other memos (e.g. a visibility on an element can
/// be answered by a memo hit on its ancestor). Here, the "recomputed value"
/// sets aside _all_ memos.
pub const Oracle = struct {
    enabled: bool = false,
    // A check is running: the reads under it are part of its two answers
    active: bool = false,
    // Rebuilds, which reset the arena every memo lives in
    epoch: usize = 0,
    // An answer was cut at layout's depth (see layout.naturalHeight)
    cut: bool = false,

    // What the answer from nothing fills, in their place
    layout_memo: LayoutMemo = .{},
    hit_bands: HitBands = .{},

    const Kept = struct {
        memo_versions: [memo_fields.len]usize,
        fills: [memo_fields.len]usize,
        detached: [memo_fields.len]bool,
        counters: if (lp.IS_TEST) Counters else void,
    };

    const Counters = struct {
        walked: usize,
        offsets_placed: usize,
        hit_walks: usize,
        offset_steps: usize,
        line_steps: usize,
        cascades: [memo_fields.len]usize,
        work: [memo_fields.len]Work,
    };

    /// The oracle, for a read that is no part of another: not one a check is
    /// answering, nor one a style read makes (a container query's).
    pub fn top(frame: *Frame) ?*Oracle {
        const sm = &frame._style_manager;
        const self = &sm.oracle;
        if (self.enabled == false or self.active or sm.querying.items.len != 0 or sm.height_depth != 0) {
            return null;
        }
        return self;
    }

    /// `f(args)`, as the memos answer it. `el`: the box read, for the report.
    pub fn check(self: *Oracle, comptime name: []const u8, el: ?*Element, comptime f: anytype, args: anytype) @TypeOf(@call(.auto, f, args)) {
        const sm: *StyleManager = @fieldParentPtr("oracle", self);
        self.active = true;
        defer self.active = false;

        self.cut = false;
        const got = @call(.auto, f, args);
        const got_cut = self.cut;

        self.cut = false;
        const epoch = self.epoch;
        const style_version = sm.frame.page_group.style_version;
        const kept = self.setAside(sm);
        const want = @call(.auto, f, args);
        if (self.epoch != epoch or sm.frame.page_group.style_version != style_version) {
            // The second answer reset every memo (a container query's answer
            // changed): there's nothing to put back, and nothing to compare
            return got;
        }
        self.putBack(sm, kept);

        if (self.cut != got_cut) {
            // Past layout's depth a height is 0 unless it's cached: a deep
            // tree read from the bottom up gets through with the memos, and
            // is cut without them. Neither answer is stale.
            return got;
        }
        if (std.meta.eql(got, want) == false) {
            std.debug.panic("layout oracle: {s} of <{s} id='{s}' class='{s}'> is {any} from the memos, {any} without them", .{
                name,
                if (el) |e| e.getTagNameLower() else "",
                if (el) |e| e.getId() orelse "" else "",
                if (el) |e| e.getClassName() orelse "" else "",
                got,
                want,
            });
        }
        return got;
    }

    fn setAside(self: *Oracle, sm: *StyleManager) Kept {
        var kept: Kept = .{
            .memo_versions = undefined,
            .fills = undefined,
            .detached = undefined,
            .counters = if (lp.IS_TEST) .{
                .walked = sm.walked,
                .offsets_placed = sm.offsets_placed,
                .hit_walks = sm.hit_walks,
                .offset_steps = sm.offset_steps,
                .line_steps = sm.line_steps,
                .cascades = undefined,
                .work = undefined,
            } else {},
        };
        inline for (memo_fields, 0..) |field, i| {
            const group = &@field(sm, field);
            kept.memo_versions[i] = group.memo_version;
            kept.fills[i] = group.fills;
            kept.detached[i] = group.detached;
            if (comptime lp.IS_TEST) {
                kept.counters.cascades[i] = group.cascades;
                kept.counters.work[i] = @TypeOf(group.*).work;
            }
            group.shadow.clear();
            std.mem.swap(@TypeOf(group.memo), &group.memo, &group.shadow);
            group.detached = false;
        }
        self.layout_memo.map.clear();
        self.layout_memo = .{ .map = self.layout_memo.map };
        std.mem.swap(LayoutMemo, &sm.layout_memo, &self.layout_memo);
        self.hit_bands.map.clear();
        self.hit_bands = .{ .map = self.hit_bands.map };
        std.mem.swap(HitBands, &sm.hit_bands, &self.hit_bands);
        return kept;
    }

    fn putBack(self: *Oracle, sm: *StyleManager, kept: Kept) void {
        inline for (memo_fields, 0..) |field, i| {
            const group = &@field(sm, field);
            std.mem.swap(@TypeOf(group.memo), &group.memo, &group.shadow);
            group.memo_version = kept.memo_versions[i];
            group.fills = kept.fills[i];
            group.detached = kept.detached[i];
            if (comptime lp.IS_TEST) {
                group.cascades = kept.counters.cascades[i];
                @TypeOf(group.*).work = kept.counters.work[i];
            }
        }
        std.mem.swap(LayoutMemo, &sm.layout_memo, &self.layout_memo);
        std.mem.swap(HitBands, &sm.hit_bands, &self.hit_bands);
        if (comptime lp.IS_TEST) {
            sm.walked = kept.counters.walked;
            sm.offsets_placed = kept.counters.offsets_placed;
            sm.hit_walks = kept.counters.hit_walks;
            sm.offset_steps = kept.counters.offset_steps;
            sm.line_steps = kept.counters.line_steps;
        }
    }

    // The rebuild reset the arena the memos lived in
    fn reset(self: *Oracle) void {
        self.layout_memo = .{};
        self.hit_bands = .{};
        self.epoch += 1;
    }
};

/// Whether writing attribute `name` can change what a memo holds
pub fn readsAttribute(self: *const StyleManager, name: []const u8) bool {
    if (self.rulesPending()) {
        // doesn't matter, we're rebuilding anyways.
        return true;
    }
    return always_read.has(name) or self.attribute_names.contains(name);
}

// Selector attribute names are lowercased, but a foreign element's attribute
// keeps its case (viewBox). Ignoring the case can only cost us perf, not
// correctness.
pub const AttributeNameContext = struct {
    pub fn hash(_: AttributeNameContext, name: []const u8) u64 {
        var buf: [32]u8 = undefined;
        var hasher: std.hash.Wyhash = .init(0);

        var rest = name;
        while (rest.len > 0) {
            const n = @min(rest.len, buf.len);
            hasher.update(std.ascii.lowerString(&buf, rest[0..n]));
            rest = rest[n..];
        }
        return hasher.final();
    }

    pub fn eql(_: AttributeNameContext, a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

/// Which siblings are impacted by a change.
const SiblingReads = struct {
    // A change reaches this many element siblings after it: one for `+` or
    // :first-child, one more for each `+` that follows (see nextReach)
    next: u8 = 0,
    // ... and the styles under this many of them, when a match under one can
    // change too (see siblingsReachDescendants). Past it, a sibling's own
    // styles change, and what inherits them.
    next_subtrees: u8 = 0,
    // ... every later one that can match a compound counting the siblings
    // before it: :nth-child(), :nth-of-type(), :first-of-type
    later: Compounds = .{},
    // ... every later one, when what moved can match the compound left of a `~`
    following: Compounds = .{},
    // ... the previous element sibling: :last-child
    previous: bool = false,
    // ... and the styles under it, like next_subtrees
    previous_subtree: bool = false,
    // ... every earlier one that can match a compound counting the siblings
    // after it: :nth-last-child(), :nth-last-of-type(), :last-of-type
    earlier: Compounds = .{},

    // Past this, walking the next siblings one by one costs more than the
    // parent's subtree, which batches.
    const max_next = 4;

    fn addNext(self: *SiblingReads, reach: usize, deep: bool) void {
        if (reach > max_next) {
            self.later.any = true;
            return;
        }
        self.next = @max(self.next, @as(u8, @intCast(reach)));
        if (deep) {
            self.next_subtrees = @max(self.next_subtrees, @as(u8, @intCast(reach)));
        }
    }

    // `compound` holds `pseudo`; null inside :not(), :is()..., where it
    // isn't the one the sibling has to match. `deep`: the rule's
    // siblingsReachDescendants.
    fn add(self: *SiblingReads, allocator: Allocator, pseudo: Selector.PseudoClass, compound: ?Selector.Compound, deep: bool) Allocator.Error!void {
        switch (pseudo) {
            // their next sibling is counted by nextReach
            .last_child, .only_child => {
                self.previous = true;
                self.previous_subtree = self.previous_subtree or deep;
            },
            .nth_child, .nth_of_type, .first_of_type => try self.later.add(allocator, compound),
            .nth_last_child, .nth_last_of_type, .last_of_type => try self.earlier.add(allocator, compound),
            .only_of_type => {
                try self.later.add(allocator, compound);
                try self.earlier.add(allocator, compound);
            },
            else => {},
        }
    }
};

// Whether `compound`'s match on an element depends on its siblings: then a
// sibling moving changes it, whatever that sibling is.
fn readsSiblings(compound: Selector.Compound) bool {
    for (compound.parts) |part| {
        const nested: []const Selector.Selector = switch (part) {
            .pseudo_class => |pseudo| switch (pseudo) {
                .first_child, .last_child, .only_child, .first_of_type, .last_of_type, .only_of_type, .nth_child, .nth_last_child, .nth_of_type, .nth_last_of_type, .nth_child_of, .nth_last_child_of => return true,
                .not, .is, .where, .has => |selectors| selectors,
                else => continue,
            },
            else => continue,
        };
        for (nested) |selector| {
            if (selectorReadsSiblings(selector)) {
                return true;
            }
        }
    }
    return false;
}

fn selectorReadsSiblings(selector: Selector.Selector) bool {
    if (readsSiblings(selector.first())) {
        return true;
    }
    for (selector.segments()) |segment| {
        if (segment.combinator == .next_sibling or segment.combinator == .subsequent_sibling or readsSiblings(segment.compound())) {
            return true;
        }
    }
    return false;
}

/// Whether a sibling whose match a tree change can change (SiblingReads.next,
/// .previous) can change a match under it too: a descendant or child
/// combinator right of a compound that reads its siblings, in the selector or
/// in an argument of one of its compounds. `.a:first-child` and `.a + .b`
/// don't: only the sibling's own styles change. `.a:first-child .b` does.
fn siblingsReachDescendants(selector: Selector.Selector) bool {
    var reads = false;
    const segments = selector.segments();
    for (0..segments.len + 1) |i| {
        const compound = if (i == 0) selector.first() else segments[i - 1].compound();
        if (i != 0) switch (segments[i - 1].combinator) {
            .descendant, .child => if (reads) return true,
            .next_sibling, .subsequent_sibling => reads = true,
        };
        for (compound.parts) |part| {
            switch (part) {
                .pseudo_class => |pseudo| switch (pseudo) {
                    .not, .is, .where => |arguments| for (arguments) |argument| {
                        if (siblingsReachDescendants(argument)) return true;
                    },
                    .nth_child_of, .nth_last_child_of => |of| for (of.selectors) |argument| {
                        if (siblingsReachDescendants(argument)) return true;
                    },
                    // what the argument matches is under the compound
                    .has => |arguments| for (arguments) |argument| {
                        if (selectorReadsSiblings(argument)) return true;
                    },
                    else => {},
                },
                else => {},
            }
        }
        reads = reads or readsSiblings(compound);
    }
    return false;
}

/// How many element siblings after a gap (an element inserted or removed) can
/// change what `selector` matches. A compound's match changes at the gap (the
/// moved element), one after it through :first-child, and each `+` reaches one
/// further: `:first-child + b + u` reaches u, 3 after. A descendant or child
/// combinator starts over in another sibling list, but whatever it reaches is
/// under a sibling that's dropped with its subtree. `~` is SiblingReads.later.
fn nextReach(selector: Selector.Selector) usize {
    var reach = compoundNextReach(selector.first());
    var deepest = reach;
    for (selector.segments()) |segment| {
        const compound = compoundNextReach(segment.compound());
        reach = switch (segment.combinator) {
            .next_sibling => @max(reach + 1, compound),
            .subsequent_sibling, .descendant, .child => compound,
        };
        deepest = @max(deepest, reach);
    }
    return deepest;
}

fn compoundNextReach(compound: Selector.Compound) usize {
    var reach: usize = 0;
    for (compound.parts) |part| {
        const nested: []const Selector.Selector = switch (part) {
            .pseudo_class => |pseudo| switch (pseudo) {
                .first_child, .only_child => {
                    reach = @max(reach, 1);
                    continue;
                },
                .not, .is, .where, .has => |selectors| selectors,
                .nth_child_of, .nth_last_child_of => |of| of.selectors,
                else => continue,
            },
            else => continue,
        };
        for (nested) |selector| {
            reach = @max(reach, nextReach(selector));
        }
    }
    return reach;
}

/// Pseudo-classes whose match reads other elements of a form or select, e.g the
/// form's default button, the fieldset's first levent, ...
fn readsOtherFormElements(pseudo: Selector.PseudoClass) bool {
    return switch (pseudo) {
        .default, .valid, .invalid, .disabled, .enabled, .read_only, .read_write, .checked => true,
        else => false,
    };
}

/// Elements whose insertion or removal can change a form pseudo-class elsewhere
fn isFormElement(el: *Element) bool {
    return switch (el.getTag()) {
        .form, .input, .button, .select, .textarea, .output, .object, .fieldset, .legend, .option, .optgroup => true,
        .custom => if (el.is(Element.Html.Custom)) |custom| custom.isFormAssociated() else false,
        else => false,
    };
}

/// E:has(S) reads E's subtree, so a change under E can change what it matches.
/// But if the argument is only made of descendants and child combinators, the
/// selector can only change when the change matches S's subject.
/// What an element needs for a compound to match it, one key per compound:
/// a name it carries as id, class, tag or attribute, or its tag. An element
/// with none of the keys matches none of the compounds.
const Keys = struct {
    tags: std.EnumSet(Tag) = .empty,
    names: std.HashMapUnmanaged([]const u8, void, AttributeNameContext, std.hash_map.default_max_load_percentage) = .empty,

    fn isEmpty(self: *const Keys) bool {
        return self.tags.count() == 0 and self.names.count() == 0;
    }

    // False when the compound has no key: it can match any element
    fn add(self: *Keys, allocator: Allocator, compound: Selector.Compound) Allocator.Error!bool {
        for (compound.parts) |*part| {
            switch (part.*) {
                .id, .class, .tag_name => |name| {
                    try self.names.put(allocator, name, {});
                    return true;
                },
                .attribute => |attr| {
                    try self.names.put(allocator, attr.name.str(), {});
                    return true;
                },
                else => {},
            }
        }
        for (compound.parts) |part| {
            switch (part) {
                .tag => |tag| {
                    self.tags.insert(tag);
                    return true;
                },
                else => {},
            }
        }
        return false;
    }

    fn matches(self: *const Keys, el: *Element) bool {
        if (selectorTag(el)) |tag| {
            if (self.tags.contains(tag)) {
                return true;
            }
        }
        if (self.names.count() == 0) {
            return false;
        }
        if (self.names.contains(el.getTagNameLower())) {
            return true;
        }
        if (el.getId()) |id| {
            if (self.names.contains(id)) {
                return true;
            }
        }
        if (el.getClassName()) |class_attr| {
            var it = std.mem.tokenizeAny(u8, class_attr, &std.ascii.whitespace);
            while (it.next()) |class| {
                if (self.names.contains(class)) {
                    return true;
                }
            }
        }
        for (el._attributes.entries()) |*entry| {
            if (self.names.contains(entry.name())) {
                return true;
            }
        }
        return false;
    }
};

/// The compounds a change reaches through, by key; `any` when one has no key,
/// or isn't known.
const Compounds = struct {
    any: bool = false,
    keys: Keys = .{},

    fn add(self: *Compounds, allocator: Allocator, compound: ?Selector.Compound) Allocator.Error!void {
        if (self.any) {
            return;
        }
        const c = compound orelse {
            self.any = true;
            return;
        };
        if (try self.keys.add(allocator, c) == false) {
            self.any = true;
        }
    }

    fn addStateKey(reads: *Compounds, allocator: Allocator, compound: Selector.Compound, enclosing: ?Selector.Compound) !void {
        if (reads.any or try reads.keys.add(allocator, compound)) return;
        if (enclosing) |outer| {
            if (try reads.keys.add(allocator, outer)) return;
        }
        // :is(.group .button, .link):hover requires the hovered element to
        // match one branch's subject. An unkeyed branch can match anything.
        for (compound.parts) |part| {
            if (part != .pseudo_class) continue;
            switch (part.pseudo_class) {
                .is, .where => |selectors| {
                    for (selectors) |selector| try reads.add(allocator, selector.rightmost());
                    return;
                },
                else => {},
            }
        }
        reads.any = true;
    }

    fn matches(self: *const Compounds, el: *Element) bool {
        return self.any or self.keys.matches(el);
    }
};

// A style write only changes `div:empty[style]` on an empty div: el has to
// match the rest of the compound, whatever its style.
const StyleReaders = struct {
    // One any element can match, or too many to check on every write
    any: bool = false,
    list: std.ArrayList(Reader) = .empty,

    const max_readers = 32;

    const Reader = struct {
        compound: Selector.Compound,
        // The one it's an argument of, testing the same element
        enclosing: ?Selector.Compound,
    };

    fn add(self: *StyleReaders, allocator: Allocator, compound: Selector.Compound, enclosing: ?Selector.Compound) Allocator.Error!void {
        if (self.any) {
            return;
        }
        const narrowed = narrows(compound) or (if (enclosing) |outer| narrows(outer) else false);
        if (narrowed == false or self.list.items.len == max_readers) {
            self.any = true;
            return;
        }
        try self.list.append(allocator, .{ .compound = compound, .enclosing = enclosing });
    }

    fn matches(self: *const StyleReaders, el: *Element, frame: *Frame) bool {
        if (self.any) {
            return true;
        }
        for (self.list.items) |reader| {
            if (matchesRest(el, reader.compound, frame) == false) {
                continue;
            }
            if (reader.enclosing) |outer| {
                if (matchesRest(el, outer, frame) == false) {
                    continue;
                }
            }
            return true;
        }
        return false;
    }

    fn matchesRest(el: *Element, compound: Selector.Compound, frame: *Frame) bool {
        for (compound.parts) |*part| {
            if (isChecked(part) and SelectorList.matchesPart(el, part, .{ .scope = frame.document.asNode() }, null, frame) == false) {
                return false;
            }
        }
        return true;
    }

    fn narrows(compound: Selector.Compound) bool {
        for (compound.parts) |*part| {
            if (isChecked(part)) {
                return true;
            }
        }
        return false;
    }

    // The parts read off the element alone, and not its style
    fn isChecked(part: *const Selector.Part) bool {
        return switch (part.*) {
            .id, .class, .tag, .tag_name => true,
            .attribute => |attr| attr.name.eql(comptime .wrap("style")) == false,
            .pseudo_class => |pseudo| pseudo == .empty,
            .universal, .pseudo_element, .never => false,
        };
    }
};

const HoverPosition = struct {
    sizes: bool,
    // Combinators from the hovered compound to the rule subject. Unknown
    // inside a relational selector or a complex selector-list argument.
    following: ?[]const Selector.Segment,
    enclosing: ?Selector.Compound = null,
};

// A change to X:hover can reach X's subtree, or its next sibling's
// subtree through X:hover + Y. Unknown and wider sibling dependencies use
// the full style stamp. Compounds keeps one necessary key per selector.
const HoverReads = struct {
    // Hovered elements whose rules can change boxes or cached container answers.
    sizing: Compounds = .{},
    subtree: Compounds = .{},
    next: Compounds = .{},
    full: bool = false,

    fn add(self: *HoverReads, allocator: Allocator, compound: Selector.Compound, pos: HoverPosition) !void {
        if (self.full) return;
        const tail = pos.following orelse {
            self.full = true;
            return;
        };
        const reads = if (tail.len == 0 or tail[0].combinator == .child or tail[0].combinator == .descendant)
            &self.subtree
        else if (tail[0].combinator == .next_sibling and
            (tail.len == 1 or tail[1].combinator == .child or tail[1].combinator == .descendant))
            &self.next
        else {
            self.full = true;
            return;
        };
        if (pos.sizes) try self.sizing.addStateKey(allocator, compound, pos.enclosing);
        try reads.addStateKey(allocator, compound, pos.enclosing);
    }
};

const HasKeys = struct {
    // An argument that can change without its subject moving, or with no key.
    any: bool = false,
    keys: Keys = .{},

    // How many ancestors of a subject an argument reaches: `:has(> a > img)`
    // (stored as `:scope > a > img`) 2, so its subject moving can only change
    // the match of its 2 nearest ancestors. Unbounded with a descendant
    // combinator.
    depth: usize = 0,
    unbounded: bool = false,

    fn isEmpty(self: *const HasKeys) bool {
        return self.any == false and self.keys.isEmpty();
    }

    fn add(self: *HasKeys, allocator: Allocator, argument: Selector.Selector) Allocator.Error!void {
        if (self.any) {
            // no point tracking anything else
            return;
        }

        if (reachesOutside(argument)) {
            self.any = true;
            return;
        }

        for (argument.segments()) |segment| {
            if (segment.combinator != .child) {
                self.unbounded = true;
            }
        }
        self.depth = @max(self.depth, argument.segments().len);

        if (try self.keys.add(allocator, argument.rightmost()) == false) {
            self.any = true;
        }
    }

    fn matches(self: *const HasKeys, el: *Element) bool {
        return self.keys.matches(el);
    }

    // Whether a :has() argument's match can change without its subject moving.
    fn reachesOutside(selector: Selector.Selector) bool {
        if (compoundReachesOutside(selector.first())) {
            return true;
        }
        for (selector.segments()) |segment| {
            switch (segment.combinator) {
                .next_sibling, .subsequent_sibling => return true,
                .descendant, .child => {},
            }
            if (compoundReachesOutside(segment.compound())) {
                return true;
            }
        }
        return false;
    }

    fn compoundReachesOutside(compound: Selector.Compound) bool {
        for (compound.parts) |part| {
            const pseudo = switch (part) {
                .pseudo_class => |pseudo| pseudo,
                else => continue,
            };
            switch (pseudo) {
                .not, .is, .where => |selectors| for (selectors) |selector| {
                    if (reachesOutside(selector)) {
                        return true;
                    }
                },
                .empty, .first_child, .last_child, .only_child, .first_of_type, .last_of_type, .only_of_type, .nth_child, .nth_last_child, .nth_child_of, .nth_last_child_of, .nth_of_type, .nth_last_of_type, .has, .focus_within => return true,
                else => if (readsOtherFormElements(pseudo)) {
                    return true;
                },
            }
        }
        return false;
    }
};

/// Something changed in the detached tree. Selectors never cross this, so
/// all this can ever invalidate are caches within that tree.
pub fn detachedChanged(self: *StyleManager, node: *Node) bool {
    // Nothing here bumps a version it could be checked against
    self.layout_memo.forgetLast();
    self.markQueriesStale();
    if (self.rulesPending()) {
        return true;
    }
    var memos: Memos = .empty;
    var budget: usize = 0;
    inline for (memo_fields) |field| {
        const group = &@field(self, field);
        if (group.detached and group.fresh(self.frame)) {
            memos.insert(@field(Memo, field));
            budget += group.memo.count();
        }
    }
    // A detached element's box sizes to its tree: the layout memo too
    if (self.layout_memo.detached and self.layout_memo.live()) {
        memos.insert(.layout);
        budget += self.layout_memo.map.count();
    }
    if (budget == 0) {
        return true;
    }
    return self.dropSubtree(node.getRootNode(.{ .composed = true }), memos, &budget);
}

/// When the class on an element changes.  For example .hidden{display: none}
const ClassReach = enum(u8) {
    // Order matters: narrowest to widest.
    subtree, // the element and whatever inherits them
    parent_subtree, // sibling combinator, all later siblings
    full, // something in a :has(...) argument. ARG!

    fn widest(a: ClassReach, b: ClassReach) ClassReach {
        return @fromBackingInt(@intCast(@max(@backingInt(a), @backingInt(b))));
    }
};

// What a rule's declarations do to the boxes of the elements it matches.
const BoxReach = enum(u8) {
    // Order matters: narrowest to widest.
    none, // nothing layout or a hit band keeps: visibility, opacity, z-index...
    hit, // a vertical inset or a transform: applied on every read, but a hit band holds the top
    layout,

    fn widest(a: BoxReach, b: BoxReach) BoxReach {
        return @fromBackingInt(@intCast(@max(@backingInt(a), @backingInt(b))));
    }

    // Of a property by the memos it reaches, when its value isn't known
    fn ofMemos(memos: Memos) BoxReach {
        if (memos.contains(.layout) or memos.contains(.heights)) {
            return .layout;
        }
        // geometry could be a vertical inset
        return if (memos.contains(.geometry) or memos.contains(.transform)) .hit else .none;
    }

    fn ofReach(reach: Reach) BoxReach {
        return switch (reach) {
            .none => .none,
            .hit => .hit,
            .heights, .layout => .layout,
        };
    }

    // Field by field (see Reach)
    fn of(declared: *const Declarations) BoxReach {
        var reach: BoxReach = .none;
        inline for (group_fields) |group| {
            const fields = @field(declared, group);
            inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |field| {
                const moves: BoxReach = comptime .ofReach(Reach.ofDeclared(group, field));
                if (moves != .none and @field(fields, field) != null) {
                    reach = reach.widest(moves);
                }
            }
        }
        return reach;
    }
};

/// What a change to one value reaches past its group's memo. Each group lists
/// its fields that don't reach the layout (Declared.reaches), with the
/// properties setting them: the reach of a declared field, of a computed
/// field and of a property all come from that one list. Not listed: .layout.
const Reach = enum(u8) {
    // Order matters: narrowest to widest.
    none, // nothing layout or a hit band keeps: visibility, opacity, z-index...
    // Applied on every read, never cached (a vertical inset: layout.boxTop,
    // layout.insetHeight; a transform's translations: layout.translateShift),
    // but a hit band holds the top
    hit,
    heights, // the vertical layout, not the widths
    layout,

    const Field = struct {
        // In the group's Declared
        field: []const u8,
        // In its Computed, when the name differs
        computed: ?[]const u8 = null,
        reach: Reach,
        // The properties setting it, which set nothing wider: a shorthand
        // that also sets a field not listed here is left out
        properties: []const []const u8,
    };

    fn ofDeclared(comptime group: []const u8, comptime field: []const u8) Reach {
        @setEvalBranchQuota(100_000);
        for (@FieldType(Declarations, group).reaches) |listed| {
            if (std.mem.eql(u8, listed.field, field)) {
                return listed.reach;
            }
        }
        return .layout;
    }

    fn ofComputed(comptime group: []const u8, comptime field: []const u8) Reach {
        @setEvalBranchQuota(100_000);
        for (@FieldType(StyleManager, group).Declared.reaches) |listed| {
            if (std.mem.eql(u8, listed.computed orelse listed.field, field)) {
                return listed.reach;
            }
        }
        return .layout;
    }

    // The widest of the fields listing it
    fn ofProperty(comptime group: []const u8, comptime name: []const u8) Reach {
        @setEvalBranchQuota(100_000);
        var reach: ?Reach = null;
        for (@FieldType(Declarations, group).reaches) |listed| {
            for (listed.properties) |property| {
                if (std.mem.eql(u8, property, name)) {
                    reach = if (reach) |r| @fromBackingInt(@max(@backingInt(r), @backingInt(listed.reach))) else listed.reach;
                }
            }
        }
        return reach orelse .layout;
    }

    // The memos reading a value of `group`'s with this reach
    fn memos(comptime self: Reach, comptime group: []const u8) Memos {
        var result: Memos = groupMemos(@field(Memo, group));
        switch (self) {
            .none, .hit => {},
            .heights => result.insert(.heights),
            .layout => result.insert(.layout),
        }
        return result;
    }

    // A name that doesn't exist would read as not listed: .layout
    comptime {
        @setEvalBranchQuota(100_000);
        for (group_fields) |group| {
            const Spec = @FieldType(Declarations, group);
            const Computed = @FieldType(StyleManager, group).Computed;
            for (Spec.reaches) |listed| {
                std.debug.assert(@hasField(Spec, listed.field));
                std.debug.assert(@hasField(Computed, listed.computed orelse listed.field));
                for (listed.properties) |property| {
                    var declared = false;
                    for (Spec.names) |name| {
                        declared = declared or std.mem.eql(u8, name, property);
                    }
                    std.debug.assert(declared);
                }
            }
        }
    }
};

// How the tracked selectors use a class (or the class attribute).
const ClassUse = struct {
    reach: ClassReach,

    // What its rules declare, all of them together
    boxes: BoxReach,

    // Within that reach, the elements whose match the class can change: the
    // subjects of the rules it's in, an index in class_subjects. Everything
    // (any_subject) once it's in a subject's own compound, as the element's
    // style then changes, and what inherits from it.
    subjects: u32,

    // Every rule it's in has it in the subject's own compound, and declares
    // values, not a custom property (which what's under the subject reads):
    // it changes the element's values, and what inherits them, nothing else.
    own_values: bool,

    // The groups its rules declare values of, all of them together
    groups: Memos,

    const any_subject = std.math.maxInt(u32);
};

// What a rule's declarations do to the elements it matches, for the classes
// in its selector (see ClassUse)
const RuleEffect = struct {
    boxes: BoxReach,
    groups: Memos,
    // false: it declares custom properties, which what's under its subject reads
    values: bool,
};

// A use of `use`'s class, in a compound reaching `reach`, in a rule whose
// subject is `subject`; null when the class is the subject's own, or the
// subject isn't known.
fn noteClassUse(self: *StyleManager, use: *ClassUse, first: bool, reach: ClassReach, subject: ?Selector.Compound, effect: RuleEffect, own_values: bool) Allocator.Error!void {
    const allocator = self.arena.allocator();
    if (first) {
        use.* = .{ .reach = reach, .boxes = effect.boxes, .subjects = ClassUse.any_subject, .own_values = own_values, .groups = effect.groups };
        if (subject != null) {
            use.subjects = @intCast(self.class_subjects.items.len);
            try self.class_subjects.append(allocator, .{});
        }
    } else {
        use.reach = use.reach.widest(reach);
        use.boxes = use.boxes.widest(effect.boxes);
        use.own_values = use.own_values and own_values;
        use.groups = use.groups.unionWith(effect.groups);
    }
    if (use.subjects == ClassUse.any_subject) {
        return;
    }
    const subjects = &self.class_subjects.items[use.subjects];
    try subjects.add(allocator, subject);
    if (subjects.any) {
        use.subjects = ClassUse.any_subject;
    }
}

const max_class_attribute_selectors = 256;

// Sites repeat a few: Tailwind Typography puts [class~=not-prose] in every
// .prose rule, over a thousand of them
fn listClassAttributeSelector(self: *StyleManager, attr: *const Selector.Attribute) Allocator.Error!void {
    for (self.class_attribute_selectors.items) |*listed| {
        if (sameClassMatch(listed, attr)) {
            return;
        }
    }
    if (self.class_attribute_selectors.items.len == max_class_attribute_selectors) {
        self.class_attribute_unlisted = true;
        return;
    }
    try self.class_attribute_selectors.append(self.arena.allocator(), attr.*);
}

// Whether two [class...] selectors match the same strings (see
// classAttributeMatchChanged): the name is class in both
fn sameClassMatch(a: *const Selector.Attribute, b: *const Selector.Attribute) bool {
    if (a.value_case != b.value_case or std.meta.activeTag(a.matcher) != std.meta.activeTag(b.matcher)) {
        return false;
    }
    return switch (a.matcher) {
        .presence => true,
        inline else => |value, tag| std.mem.eql(u8, value, @field(b.matcher, @tagName(tag))),
    };
}

// `subject` is the reach of the selector's subject compound: .subtree for a
// rule's selector, the enclosing compound's for an :is() argument. `own`:
// that compound is the rule's subject, `rule_subject` (null: not known).
fn collectClassReach(self: *StyleManager, selector: Selector.Selector, subject: ClassReach, own: bool, rule_subject: ?Selector.Compound, effect: RuleEffect) Allocator.Error!void {
    const segments = selector.segments();
    for (0..segments.len + 1) |i| {
        const compound = if (i == 0) selector.first() else segments[i - 1].compound();
        // The combinator to the compound's right relates it to the subject.
        // In a :has() argument (.full) every compound reaches everything.
        const reach: ClassReach = if (i == segments.len or subject == .full) subject else switch (segments[i].combinator) {
            .descendant, .child => .subtree,
            .next_sibling, .subsequent_sibling => .parent_subtree,
        };
        try self.collectCompoundClassReach(compound, reach, own and i == segments.len, rule_subject, effect);
    }
}

fn collectCompoundClassReach(self: *StyleManager, compound: Selector.Compound, reach: ClassReach, own: bool, rule_subject: ?Selector.Compound, effect: RuleEffect) Allocator.Error!void {
    const subject = if (own) null else rule_subject;
    const own_values = own and reach == .subtree and effect.values;
    for (compound.parts) |part| {
        switch (part) {
            .class => |class| {
                const gop = try self.class_reach.getOrPut(self.arena.allocator(), class);
                try self.noteClassUse(gop.value_ptr, gop.found_existing == false, reach, subject, effect, own_values);
            },
            .attribute => |attr| if (attr.name.eql(comptime .wrap("class"))) {
                const first = self.class_attribute == null;
                if (first) {
                    self.class_attribute = .{ .reach = reach, .boxes = effect.boxes, .subjects = ClassUse.any_subject, .own_values = own_values, .groups = effect.groups };
                }
                try self.noteClassUse(&self.class_attribute.?, first, reach, subject, effect, own_values);
                try self.listClassAttributeSelector(attr);
            },
            .pseudo_class => |pseudo| switch (pseudo) {
                .not, .is, .where => |selectors| for (selectors) |selector| {
                    try self.collectClassReach(selector, reach, own, rule_subject, effect);
                },
                // A sibling's class changes which index the element has
                .nth_child_of, .nth_last_child_of => |of| for (of.selectors) |selector| {
                    try self.collectClassReach(selector, reach.widest(.parent_subtree), false, null, effect);
                },
                .has => |selectors| for (selectors) |selector| {
                    try self.collectClassReach(selector, .full, false, null, effect);
                },
                // tests the host, the element this compound tests
                .host_matching => |argument| try self.collectCompoundClassReach(argument, reach, own, rule_subject, effect),
                // :focus-visible changes only with focus, or for the focused element
                .focus, .focus_visible => self.focus_reach = if (self.focus_reach) |current| current.widest(reach) else reach,
                .focus_within => self.focus_within_reach = if (self.focus_within_reach) |current| current.widest(reach) else reach,
                else => {},
            },
            else => {},
        }
    }
}

/// `el`'s class attribute went from `old` to `new` (null: absent), `el`
/// connected. Drops the memo entries the classes added or removed can reach.
/// Returns false when that's everything: the caller reports a full style change.
pub fn classChanged(self: *StyleManager, el: *Element, old: ?[]const u8, new: ?[]const u8) bool {
    self.assertOwns(el);
    if (self.rulesPending()) {
        // the rebuild resets every memo
        return true;
    }
    var reach: ?ClassReach = null;
    var moves: BoxReach = .none;
    var subjects: ClassSubjects = .{};
    var own_values = true;
    var groups: Memos = .empty;
    // [class*=x] reads the string, [class] its presence
    if (self.class_attribute) |use| {
        if (self.classAttributeMatchChanged(el, old, new)) {
            reach = use.reach;
            moves = use.boxes;
            subjects.add(self, use);
            own_values = use.own_values;
            groups = use.groups;
        }
    }
    inline for (.{ .{ old, new }, .{ new, old } }) |pair| {
        var it = std.mem.tokenizeAny(u8, pair[0] orelse "", &std.ascii.whitespace);
        outer: while (it.next()) |class| {
            var others = std.mem.tokenizeAny(u8, pair[1] orelse "", &std.ascii.whitespace);
            while (others.next()) |other| {
                if (std.mem.eql(u8, class, other)) {
                    continue :outer;
                }
            }
            if (self.class_reach.get(class)) |use| {
                reach = if (reach) |current| current.widest(use.reach) else use.reach;
                moves = moves.widest(use.boxes);
                subjects.add(self, use);
                own_values = own_values and use.own_values;
                groups = groups.unionWith(use.groups);
            }
        }
    }
    const scope = reach orelse return true;
    if (scope == .full) {
        return false;
    }
    if (own_values) {
        // Only el's values can change, and those that did are stored: what
        // reads them goes, as for an inline write of the properties that
        // changed. Unless the layout does: below drops only the boxes el
        // moves, an inline write all of them.
        if (self.ownValuesChanged(el, groups)) |changed| scoped: {
            const own_reach = self.ratioReach(el, changed.reach);
            if (own_reach.contains(.layout)) {
                break :scoped;
            }
            const dropped = self.dropInheritors(el, &changed);
            if (dropped == false) {
                break :scoped;
            }
            if (own_reach.intersectWith(query_affecting_memos).count() != 0) {
                self.markQueriesStale();
            }
            self.boxWritten(el, own_reach, changed.moves_box);
            return true;
        }
    }

    const node = el.asNode();
    if (groups.contains(.container)) {
        subjects.container = el;
    }
    return self.apply(.{
        .boxes = moves,
        .queries = moves == .layout or groups.intersectWith(query_affecting_memos).count() != 0,
        .roots = &.{reachRoot(node, scope)},
        .subjects = if (subjects.any) null else &subjects,
    });
}

const OwnChange = struct {
    // The memos reading the values that changed
    reach: Memos = .empty,
    // Whether one of them places a box (see BoxReach.of): a hit reads the
    // others as it goes
    moves_box: bool = false,
};

// What changed in el's values in `groups`, el's classes having changed, and
// with them only what rules declaring those groups match (see
// ClassUse.own_values). el's entries hold the new values: what inherits them
// is the caller's to drop. Null, nothing replaced, when a group read this
// version doesn't hold el, or its parent for an inherited one: what was read
// from the old values isn't known.
fn ownValuesChanged(self: *StyleManager, el: *Element, groups: Memos) ?OwnChange {
    const frame = self.frame;
    const parent = el.asNode().flatTreeParentElement(frame);
    inline for (memo_fields) |field| {
        const group = &@field(self, field);
        // Not read since the last full style change: nothing holds its values
        if (groups.contains(@field(Memo, field)) and group.fresh(frame)) {
            const G = @TypeOf(group.*);
            // Without an entry, `generated` wasn't read: only what sizes el from
            // its content does
            if (group.memo.contains(el) == false and (comptime std.mem.eql(u8, field, "generated") == false)) {
                return null;
            }
            if (G.inherits and parent != null and group.memo.contains(parent.?) == false) {
                return null;
            }
        }
    }

    var change: OwnChange = .{};
    inline for (memo_fields) |field| {
        const group = &@field(self, field);
        const read = (comptime std.mem.eql(u8, field, "generated") == false) or group.memo.contains(el);
        if (groups.contains(@field(Memo, field)) and group.fresh(frame) and read) {
            const G = @TypeOf(group.*);
            const old = G.load(group.memo.get(el).?);
            _ = group.memo.remove(el);
            // Refilled the way a read does, through its group's one caller:
            // another call site would take the fill out of line from it
            const new = switch (comptime @field(Memo, field)) {
                .visibility => self.visibilityProps(el),
                .geometry => self.geometryProps(el),
                .touch_action => self.touchActionProps(el),
                .text => self.text.ownProps(self.arena.allocator(), el, frame),
                .text_wrap => self.textWrapProps(el),
                .grid => self.gridProps(el),
                .grid_template => self.gridTemplate(el),
                .container => self.container.ownProps(self.arena.allocator(), el, frame),
                .transform => self.transform.ownProps(self.arena.allocator(), el, frame),
                .enclosure => self.enclosure.ownProps(self.arena.allocator(), el, frame),
                .border => self.border.ownProps(self.arena.allocator(), el, frame),
                .generated => self.generated.ownProps(self.arena.allocator(), el, frame),
                .layout, .heights => comptime unreachable,
            };
            const changed = if (@typeInfo(G.Computed).@"struct".backing_integer) |Bits|
                @as(Bits, @bitCast(old)) != @as(Bits, @bitCast(new))
            else
                std.meta.eql(old, new) == false;
            if (changed) {
                inline for (@typeInfo(G.Computed).@"struct".field_names) |name| {
                    if (std.meta.eql(@field(old, name), @field(new, name)) == false) {
                        change.reach = change.reach.unionWith(comptime fieldReach(field, name));
                        if (comptime fieldMovesBox(field, name)) {
                            change.moves_box = true;
                        }
                    }
                }
            }
        }
    }
    return change;
}

// What inherits el's values in the inherited groups `change` reaches goes:
// they're el's old ones. el keeps its new entries. False, nothing dropped,
// when one couldn't be stored: what's under it can't be told apart then.
// Not Records.put: a second caller would take it out of the fills' loops.
fn dropInheritors(self: *StyleManager, el: *Element, change: *const OwnChange) bool {
    inline for (memo_fields) |field| {
        const group = &@field(self, field);
        if (change.reach.contains(@field(Memo, field)) and group.memo.contains(el) == false) {
            return false;
        }
    }
    inline for (memo_fields) |field| {
        const group = &@field(self, field);
        const G = @TypeOf(group.*);
        if (G.inherits and change.reach.contains(@field(Memo, field))) {
            const new = group.memo.get(el).?;
            self.dropInherited(&group.memo, el.asNode());
            group.memo.restore(el, new);
        }
    }
    return true;
}

// The memos reading a group's computed field
fn fieldReach(comptime group: []const u8, comptime field: []const u8) Memos {
    return Reach.ofComputed(group, field).memos(group);
}

// Whether a computed field places a box (see BoxReach.of): a hit reads the
// others as it goes
fn fieldMovesBox(comptime group: []const u8, comptime field: []const u8) bool {
    return Reach.ofComputed(group, field) != .none;
}

// The subjects the changed classes of one classChanged can reach
const ClassSubjects = struct {
    any: bool = false,
    compounds: [4]*const Compounds = undefined,
    len: u8 = 0,
    // The element, when its container-name or type can change
    container: ?*Element = null,

    fn add(self: *ClassSubjects, style_manager: *const StyleManager, use: ClassUse) void {
        if (use.subjects == ClassUse.any_subject or self.len == self.compounds.len) {
            self.any = true;
            return;
        }
        self.compounds[self.len] = &style_manager.class_subjects.items[use.subjects];
        self.len += 1;
    }

    fn matches(self: *const ClassSubjects, el: *Element) bool {
        for (self.compounds[0..self.len]) |compounds| {
            if (compounds.keys.matches(el)) {
                return true;
            }
        }
        return false;
    }
};

// Whether a [class...] selector matches `new` and not `old`, or the reverse
// (change.attributeSet skips same-value writes).
fn classAttributeMatchChanged(self: *const StyleManager, el: *const Element, old: ?[]const u8, new: ?[]const u8) bool {
    if (self.class_attribute_unlisted) {
        return true;
    }
    const html = el._namespace == .html;
    // Most selectors' values can't be in either string: they start or end
    // with a byte neither holds
    var bytes: std.StaticBitSet(256) = .empty;
    for (old orelse "") |c| {
        bytes.set(c);
    }
    for (new orelse "") |c| {
        bytes.set(c);
    }
    for (self.class_attribute_selectors.items) |*attr| {
        if (attr.value_case == .sensitive) {
            const value: []const u8 = switch (attr.matcher) {
                .presence => "",
                inline else => |value| value,
            };
            if (value.len != 0 and (bytes.isSet(value[0]) == false or bytes.isSet(value[value.len - 1]) == false)) {
                continue;
            }
        }
        const before = if (old) |value| SelectorList.matchesAttributeValue(value, attr, html) else false;
        const after = if (new) |value| SelectorList.matchesAttributeValue(value, attr, html) else false;
        if (before != after) {
            return true;
        }
    }
    return false;
}

/// The document's active element went from `old` to `new`. Drops the memo
/// entries their :focus and :focus-within matches reach, like a class toggled
/// on the elements that flip. Returns false when that's everything: the caller
/// reports a full style change.
pub fn focusChanged(self: *StyleManager, old: ?*Element, new: ?*Element) bool {
    if (self.rulesPending()) {
        // the rebuild resets every memo
        return true;
    }
    const focus = self.focus_reach;
    const within = self.focus_within_reach;
    if (focus == null and within == null) {
        return true;
    }
    if (focus == .full or within == .full) {
        self.markQueriesStale();
        return false;
    }

    var roots: [4]*Node = undefined;
    var len: usize = 0;
    var sizes = false;
    inline for (.{ .{ old, new }, .{ new, old } }) |pair| {
        if (pair[0]) |el| {
            const node = el.asNode();
            if (focus) |reach| {
                sizes = sizes or self.focus_sizing.matches(el);
                roots[len] = reachRoot(node, reach);
                len += 1;
            }
            if (within) |reach| {
                const other: ?*Node = if (pair[1]) |o| o.asNode() else null;
                if (other == null or node.contains(other.?) == false) {
                    // Its ancestors flip up to the first one holding the
                    // other end, and the topmost one's subtree covers them.
                    var top = node;
                    sizes = sizes or self.focus_within_sizing.matches(el);
                    while (top._parent) |parent| {
                        if (parent._type != .element) {
                            if (parent._type == .document or node.isConnected()) {
                                // Every ancestor (from or to no focus), or
                                // out of a shadow tree into its host
                                self.markQueriesStale();
                                return false;
                            }
                            break;
                        }
                        if (other) |o| {
                            if (parent.contains(o)) {
                                break;
                            }
                        }
                        top = parent;
                        sizes = sizes or self.focus_within_sizing.matches(parent.as(Element));
                    }
                    roots[len] = reachRoot(top, reach);
                    len += 1;
                }
            }
        }
    }

    return self.apply(.state(roots[0..len], sizes));
}

// Walk only the elements whose :hover match flips. The common ancestors
// of the two targets stay hovered. Bound the scratch space and fall back
// to the full stamp when many matching ancestors change together.
pub fn hoverChanged(self: *StyleManager, old: *Element, new: *Element) bool {
    if (self.rulesPending() or self.hover.full or self.frame.page_group.element_shadow_roots.count() != 0) return false;
    var roots: [16]*Node = undefined;
    var count: usize = 0;
    var sizes = false;
    for ([_][2]*Element{ .{ old, new }, .{ new, old } }) |pair| {
        var current: ?*Element = pair[0];
        while (current) |el| : (current = el.parentElement()) {
            if (el.asNode().contains(pair[1].asNode())) break;
            sizes = sizes or self.hover.sizing.matches(el);
            if (self.hover.subtree.matches(el)) {
                if (count == roots.len) return false;
                roots[count] = el.asNode();
                count += 1;
            }
            if (self.hover.next.matches(el)) {
                if (el.nextElementSibling()) |next| {
                    if (count == roots.len) return false;
                    roots[count] = next.asNode();
                    count += 1;
                }
            }
        }
    }
    if (count == 0) return true;
    return self.apply(.state(roots[0..count], sizes));
}

// What a change to the cascade can reach, as its entry point worked it out.
// apply does the rest, for all of them.
const Change = struct {
    // The groups whose values can change
    groups: Memos = all_groups,
    // What it does to the boxes of the elements it restyles
    boxes: BoxReach,
    // Whether a container query can answer differently
    queries: bool,
    // The subtrees that lose their styles
    roots: []const *Node = &.{},
    // Under a root, only these do. Null: everything
    subjects: ?*const ClassSubjects = null,
    // A tree change finds its own roots (see applyMove)
    moved: ?*const Moved = null,

    fn state(roots: []const *Node, sizes: bool) Change {
        return .{ .boxes = if (sizes) .layout else .none, .queries = sizes, .roots = roots };
    }
};

const Moved = struct {
    parent: *Node,
    child: *Node,
    previous: ?*Node,
    next: ?*Node,
    op: TreeChange,
};

// Drops what `change` reaches. False when that's everything, or costs more
// than starting over: the caller reports a full style change.
fn apply(self: *StyleManager, change: Change) bool {
    const outer = self.applying;
    self.applying = true;
    defer self.endApply(outer);
    if (change.queries) {
        self.markQueriesStale();
    }
    if (change.boxes == .hit) {
        self.inline_bumps += 1;
    }
    var drop = Drop.init(self, change.groups) orelse {
        if (change.boxes == .layout) {
            self.bumpLayout();
        }
        return true;
    };
    if (change.moved) |moved| {
        drop.includeBoxes();
        return self.applyMove(moved, &drop);
    }

    // recordDropped speaks for every memo, the layout's included
    const covers = change.boxes == .layout and change.groups.eql(all_groups);
    var boxes_included = change.boxes != .layout;
    for (change.roots) |root| {
        if (self.droppedCovers(root)) {
            // nothing under it was read since it was dropped, boxes included
            continue;
        }
        if (boxes_included == false) {
            boxes_included = true;
            drop.includeBoxes();
        }
        if (change.subjects) |subjects| {
            switch (self.dropSubjects(root, subjects, &drop)) {
                .dropped => continue,
                .over_budget => return false,
                .unknown => {},
            }
        }
        if (drop.restyle(root) == false) {
            return false;
        }
        if (covers) {
            self.recordDropped(root);
        }
    }
    return true;
}

// The grids it changed are checked by the next read: until then, some of what
// changed still has its old styles (see LayoutMemo.checkGrids)
fn endApply(self: *StyleManager, outer: bool) void {
    self.applying = outer;
    if (self.layout_memo.changed_grids.count() != 0) {
        self.unsynced = true;
    }
}

// No changed class is a subject's own: root keeps its style, and so does
// what's under it but the rules' subjects, with what inherits from those.
// Unknown: root's whole subtree has to go.
fn dropSubjects(self: *StyleManager, root: *Node, subjects: *const ClassSubjects, drop: *Drop) enum { dropped, over_budget, unknown } {
    if (subjects.container) |el| {
        // What's under it can find another container
        if (self.containerChanged(el)) {
            return .unknown;
        }
    }
    // Looking for them costs more per element than dropping it, and
    // like dropSubtree, past what's cached that's more than starting over
    var visits = drop.budget *| 8;
    var tw = TreeWalker.Full.Elements.init(root, .{});
    while (tw.next()) |under| {
        if (visits == 0) {
            return .over_budget;
        }
        visits -= 1;
        if (under._flags.shadow_host) {
            // what it reaches in there isn't known
            return .unknown;
        }
        if (under.asNode() == root or subjects.matches(under) == false) {
            continue;
        }
        if (drop.restyle(under.asNode()) == false) {
            return .over_budget;
        }
        tw.tw.skipChildren();
    }
    return .dropped;
}

// Where the drop starts for a match that flips on `node`
fn reachRoot(node: *Node, reach: ClassReach) *Node {
    return switch (reach) {
        .subtree => node,
        .parent_subtree => node._parent orelse node,
        .full => unreachable,
    };
}

pub const TreeChange = enum { inserted, removed };

/// The parser inserted `child` in `parent`. False when the caller's stamp is
/// the cheapest way to cover it, as in any parse where nothing was read: the
/// memos are empty. Once a script has read styles or boxes mid-parse, each
/// insert drops what it can change, like a script's own insert.
pub fn parserInserted(self: *StyleManager, parent: *Node, child: *Node) bool {
    if (self.rulesPending()) {
        return false;
    }
    self.markQueriesStale();
    // The elements with something to keep, near enough
    var kept: usize = 0;
    inline for (memo_fields) |field| {
        const group = &@field(self, field);
        if (group.fresh(self.frame)) {
            kept = @max(kept, group.memo.count());
        }
    }
    if (kept == 0) {
        return false;
    }
    // A long parse nothing may read again: dropping around an insert costs a
    // fraction of computing an element, so this many of them stay well under
    // what the stamp would cost the next read.
    const fills = self.memoFills();
    if (self.parser_fills != fills) {
        self.parser_fills = fills;
        self.parser_inserts = 0;
    }
    self.parser_inserts += 1;
    if (self.parser_inserts > kept / 4) {
        return false;
    }
    // A script can move the node the parser appends to
    if (parent.isConnected() == false or parent.ownerFrame(self.frame) != self.frame) {
        return false;
    }
    // Without the stamp, nothing else tells the child indexes they moved
    self.nth.clear();
    return self.treeChanged(parent, child, child.previousSibling(), child.nextSibling(), .inserted);
}

/// `child` was inserted/removed from `parent`. Drop the memo entries that can
/// change. Returns false if treeChanged wasn't able to prune only the tree, in
/// which case the caller should report a full style change.
pub fn treeChanged(self: *StyleManager, parent: *Node, child: *Node, previous: ?*Node, next: ?*Node, op: TreeChange) bool {
    if (self.rulesPending()) {
        // doesn't matter, a rebuild is needed anyways.
        self.bumpLayout();
        return true;
    }
    self.markQueriesStale();

    if (parent._type == .document) {
        // everything is under the root, invaliding its tree is the same as a
        // full invalidation, so there's no optimization to be had here.
        return false;
    }

    // Boxes move whatever the cascade does
    return self.apply(.{
        .boxes = .layout,
        .queries = false, // marked above
        .moved = &.{ .parent = parent, .child = child, .previous = previous, .next = next, .op = op },
    });
}

fn applyMove(self: *StyleManager, moved: *const Moved, drop: *Drop) bool {
    const parent = moved.parent;
    const child = moved.child;

    // The child's siblings and what its parent pushes around, then whatever
    // gets restyled below.
    drop.childMoved(moved);

    if ((self.focus_reach != null or self.focus_within_reach != null) and self.holdsFocus(child)) {
        // :focus-within on the ancestors
        return false;
    }
    // Usually parent's subtree, wider when the moved subtree reaches a match
    // above it: a :has() anchor, a form's validity
    var root = parent;
    if (self.reads_form or self.has.isEmpty() == false) {
        if (self.has.any) {
            return false;
        }
        const reach = self.movedReach(child) orelse return false;
        root = movedRoot(parent, reach);
    }

    // Past the budget, dropping costs more than recomputing what's cached.
    if (self.droppedCovers(root)) {
        // Changes batched between two reads: parent's subtree was dropped and
        // nothing filled since, but what this inserts can come with entries
        // (read while detached).
        if (moved.op == .inserted and drop.subtree(child) == false) {
            return false;
        }
    } else if (root != parent or (if (child.is(Element)) |el| self.readsAllSiblings(el, moved.previous, moved.next) or movesClosedDetailsSummary(parent, el) else false)) {
        // Widened (a :has() anchor, a form), or a match reads every sibling
        // and there are some, or a closed details' first summary can change:
        // everything under root, which batching can skip next time
        if (moved.op == .removed and drop.subtree(child) == false) {
            return false;
        }
        if (drop.restyle(root) == false) {
            return false;
        }
        self.recordDropped(root);
    } else {
        // What moved, and the siblings whose matches read across the gap it
        // opened or closed. parent's own match doesn't change but for :empty.
        if (drop.subtree(child) == false) {
            return false;
        }
        if (child._type == .element and self.dropSiblings(moved.previous, moved.next, drop) == false) {
            return false;
        }
    }
    if (self.reads_empty and emptinessFlips(parent, child)) {
        // parent's :empty, and through `:empty + x` and `:empty ~ x` its later
        // siblings
        var node: ?*Node = parent;
        while (node) |n| : (node = n.nextSibling()) {
            if (drop.restyle(n) == false) {
                return false;
            }
        }
    }
    return true;
}

// The memos a change drops from, and the boxes it moves when the layout memo
// can keep the rest: a restyled element's entries then go with its styles.
// Once it can't (see LayoutMemo.boxesMoved), the whole layout memo goes, as it
// does when a caller returns false for a full style change.
const Drop = struct {
    style_manager: *StyleManager,
    memos: Memos,
    // What's cached: visiting more elements costs more than starting over
    budget: usize,
    // Whether memos has the layout's, to keep up with the boxes that move
    scoped: bool = false,

    // Null when none of `groups` holds anything. A memo the next read clears
    // anyway holds nothing to drop.
    fn init(style_manager: *StyleManager, groups: Memos) ?Drop {
        var memos: Memos = .empty;
        var budget: usize = 0;
        inline for (memo_fields) |field| {
            const group = &@field(style_manager, field);
            if (groups.contains(@field(Memo, field)) and group.memo.count() != 0 and group.fresh(style_manager.frame)) {
                memos.insert(@field(Memo, field));
                budget += group.memo.count();
            }
        }
        if (budget == 0) {
            return null;
        }
        return .{ .style_manager = style_manager, .memos = memos, .budget = budget };
    }

    // The change moves boxes
    fn includeBoxes(self: *Drop) void {
        const sm = self.style_manager;
        if (sm.layout_memo.live() and sm.layout_memo.unscoped_sizing == false) {
            self.scoped = true;
            self.memos.insert(.layout);
            self.budget += sm.layout_memo.map.count();
        } else {
            sm.bumpLayout();
        }
    }

    fn giveUp(self: *Drop) void {
        self.scoped = false;
        self.memos.remove(.layout);
        self.style_manager.bumpLayout();
    }

    // `node`'s subtree loses its styles, where it is. False past the budget.
    fn restyle(self: *Drop, node: *Node) bool {
        self.restyled(node);
        return self.subtree(node);
    }

    // The entries alone: the boxes around it are the caller's
    fn subtree(self: *Drop, node: *Node) bool {
        return self.style_manager.dropSubtree(node, self.memos, &self.budget);
    }

    // A child entered or left its parent.
    // Positions are counted in the flat tree, which is the DOM's only where
    // no shadow tree or slot is involved.
    fn childMoved(self: *Drop, moved: *const Moved) void {
        if (self.scoped == false) {
            return;
        }
        const sm = self.style_manager;
        const el = moved.parent.is(Element) orelse return self.giveUp();
        if (el._flags.shadow_host or el.is(Element.Html.Slot) != null or moved.child._flags.assigned_slot) {
            return self.giveUp();
        }

        // The children before it keep their offsets. Text takes no position,
        // but can make its parent taller.
        var index: ?u32 = 0;
        if (previousElement(moved.previous)) |before| {
            const last = sm.layout_memo.lastInFlow(el, before.as(Element)) orelse return self.giveUp();
            const entry = sm.layout_memo.map.getPtr(last);
            // Not placed: nothing after it is either
            index = if (entry) |e| (if (e.get(.offset) != null) e.position + 1 else null) else null;
        }
        if (sm.layout_memo.boxesMoved(el, index, moved.next, null, moved.child) == false) {
            self.giveUp();
        }
    }

    // `node`'s subtree is about to lose its styles: its box can change in
    // any way, and so can the boxes inside it.
    fn restyled(self: *Drop, node: *Node) void {
        if (self.scoped == false) {
            return;
        }
        const sm = self.style_manager;
        const el = node.is(Element) orelse return self.giveUp();
        const parent = node.flatTreeParentElement(sm.frame) orelse return self.giveUp();
        const entry = sm.layout_memo.map.getPtr(el);
        const index: ?u32 = if (entry) |e| (if (e.get(.offset) != null) e.position else null) else null;
        if (sm.layout_memo.boxesMoved(parent, index, node, node, node) == false) {
            self.giveUp();
        }
    }
};

// Whether no box before a change in `parent` is known to be in its flow,
// `previous` being the node before it. As far as the memo knows, like
// memoizedHeightDeclared: a box it doesn't hold doesn't count.
pub fn startsFlow(self: *StyleManager, parent: *Element, previous: ?*Node) bool {
    const group = &self.visibility;
    if (group.fresh(self.frame) == false or parent._flags.shadow_host or parent.is(Element.Html.Slot) != null) {
        return true;
    }
    var node = previous;
    // A run of appends with no read between puts boxes it doesn't hold here
    var looked: usize = 0;
    while (node) |n| : (node = n.previousSibling()) {
        looked += 1;
        if (looked > 16) {
            return true;
        }
        const el = n.is(Element) orelse continue;
        const vis = @TypeOf(group.*).load(group.memo.get(el) orelse continue);
        if (vis.display != .none and vis.box != .contents and vis.floated == false and vis.position.outOfFlow() == false) {
            return false;
        }
    }
    return true;
}

// Whether el's height is declared, as far as the memo knows: a tree change
// doesn't cascade to find out. Not knowing, the walk goes on.
pub fn memoizedHeightDeclared(self: *StyleManager, el: *Element) bool {
    const group = &self.geometry;
    if (group.fresh(self.frame) == false) {
        return false;
    }
    const stored = group.memo.getPtr(el) orelse return false;
    const own = @TypeOf(group.*).load(stored.*);
    // A sized flex-basis replaces it in a column, no shorter than the content
    return own.height.resolves() and own.flex_sized_basis == false;
}

pub fn hasSizedBasis(self: *StyleManager, el: *Element) bool {
    return self.geometry.ownProp(self.arena.allocator(), el, "flex_sized_basis", self.frame);
}

// Whether `child` entering or leaving between `previous` and `next` can
// change the match of a sibling beyond the nearest ones (`~`, :nth-child()...).
// Not for an append when only earlier siblings are read: there's nothing
// after it.
fn readsAllSiblings(self: *const StyleManager, child: *Element, previous: ?*Node, next: ?*Node) bool {
    const siblings = &self.siblings;
    if (siblings.following.matches(child) and nextElement(next) != null) {
        return true;
    }
    if (siblings.later.any or siblings.later.keys.isEmpty() == false) {
        var sibling = nextElement(next);
        while (sibling) |s| : (sibling = nextElement(s.nextSibling())) {
            if (siblings.later.matches(s.as(Element))) {
                return true;
            }
        }
    }
    if (siblings.earlier.any or siblings.earlier.keys.isEmpty() == false) {
        var sibling = previousElement(previous);
        while (sibling) |s| : (sibling = previousElement(s.previousSibling())) {
            if (siblings.earlier.matches(s.as(Element))) {
                return true;
            }
        }
    }
    return false;
}

fn nextElement(from: ?*Node) ?*Node {
    var sibling = from;
    while (sibling) |s| : (sibling = s.nextSibling()) {
        if (s._type == .element) {
            return s;
        }
    }
    return null;
}

pub fn previousElement(from: ?*Node) ?*Node {
    var sibling = from;
    while (sibling) |s| : (sibling = s.previousSibling()) {
        if (s._type == .element) {
            return s;
        }
    }
    return null;
}

// The siblings of a gap (an element inserted or removed between `previous`
// and `next`) whose match can change (see SiblingReads), with their subtrees.
// Only the nearest ones: readsAllSiblings sent the rest to the parent's
// subtree.
fn dropSiblings(self: *StyleManager, previous: ?*Node, next: ?*Node, drop: *Drop) bool {
    var sibling = next;
    for (0..self.siblings.next) |i| {
        const s = nextElement(sibling) orelse break;
        if (self.dropRestyled(s, i < self.siblings.next_subtrees, drop) == false) {
            return false;
        }
        sibling = s.nextSibling();
    }
    if (self.siblings.previous) {
        if (previousElement(previous)) |s| {
            if (self.dropRestyled(s, self.siblings.previous_subtree, drop) == false) {
                return false;
            }
        }
    }
    return true;
}

// `node`'s own match changed, and with `subtree` the matches under it. Its
// box can change in any way, and so can the boxes inside it, which it sizes:
// their layout goes either way. Without `subtree` the styles under it stay,
// but for what inherits from it.
fn dropRestyled(self: *StyleManager, node: *Node, subtree: bool, drop: *Drop) bool {
    drop.restyled(node);
    // What finds node as its container is under it
    if (subtree or self.containerChanged(node.as(Element))) {
        return drop.subtree(node);
    }
    const el = node.as(Element);
    var layout: Memos = .empty;
    var it = drop.memos.iterator();
    while (it.next()) |memo| {
        switch (memo) {
            .layout, .heights => layout.insert(memo),
            inline else => |m| {
                const group = &@field(self, @tagName(m));
                if (comptime @TypeOf(group.*).inherits) {
                    self.dropInherited(&group.memo, node);
                } else {
                    _ = group.memo.remove(el);
                }
            },
        }
    }
    if (layout.count() == 0) {
        return true;
    }
    return self.dropSubtree(node, layout, &drop.budget);
}

/// The entries a full style change drops: those the next read would
/// have kept.
pub fn memoEntries(self: *StyleManager) usize {
    var entries: usize = 0;
    inline for (memo_fields) |field| {
        const group = &@field(self, field);
        if (group.fresh(self.frame)) {
            entries += group.memo.count();
        }
    }
    if (self.layout_memo.live()) {
        entries += self.layout_memo.map.count();
    }
    return entries;
}

fn memoFills(self: *const StyleManager) usize {
    var fills: usize = 0;
    inline for (memo_fields) |field| {
        fills += @field(self, field).fills;
    }
    return fills;
}

// Whether `parent` is under a root dropped since the memos last filled. Then
// nothing under it has an entry: whatever entered it since came through an
// insertion, which dropped what it brought.
fn droppedCovers(self: *StyleManager, parent: *Node) bool {
    if (self.dropped_fills != self.memoFills()) {
        self.dropped_len = 0;
        return false;
    }
    for (self.dropped[0..self.dropped_len]) |root| {
        if (root.contains(parent)) {
            return true;
        }
    }
    return false;
}

fn recordDropped(self: *StyleManager, root: *Node) void {
    const fills = self.memoFills();
    if (self.dropped_fills != fills) {
        self.dropped_len = 0;
        self.dropped_fills = fills;
    }
    if (self.dropped_len == self.dropped.len) {
        std.mem.copyForwards(*Node, self.dropped[0 .. self.dropped.len - 1], self.dropped[1..]);
        self.dropped_len -= 1;
    }
    self.dropped[self.dropped_len] = root;
    self.dropped_len += 1;
}

// Focus inside a shadow tree counts: :focus-within crosses into the host
fn holdsFocus(self: *const StyleManager, child: *Node) bool {
    const active = self.frame.document._active_element orelse return false;
    return child.isHostIncludingInclusiveAncestorOf(active.asNode());
}

// Whether `child`'s subtree holds an element whose insertion or removal
// changes a match outside it: a form element or a :has() subject.
const MovedReach = struct {
    // A form control: the forms, fieldsets and selects around read it
    form: bool = false,
    // A :has() subject: how many ancestors of the moved subtree can anchor
    // on it. One HasKeys.depth or deeper inside has all its anchors moving
    // with it.
    has: usize = 0,
};

// What outside `child`'s subtree its insertion or removal can change. Null
// when that can be anywhere: a :has() subject any ancestor can anchor on, or a
// control whose form owner, radio group or default button can be elsewhere.
fn movedReach(self: *const StyleManager, child: *Node) ?MovedReach {
    var reach: MovedReach = .{};
    var tw = TreeWalker.Full.Elements.init(child, .{});
    while (tw.next()) |el| {
        if (self.reads_form and isFormElement(el)) {
            if (el.hasAttributeSafe(comptime .wrap("form"))) {
                // owned by a form anywhere
                return null;
            }
            if (el.is(Input)) |input| {
                if (input._input_type == .radio) {
                    // a group's validity reads every radio in the form owner
                    return null;
                }
            }
            if (self.reads_default and Element.Html.Form.isSubmitButton(el)) {
                return null;
            }
            reach.form = true;
        }
        if (self.has.matches(el)) {
            if (self.has.unbounded) {
                return null;
            }
            var inside: usize = 0;
            var node = el.asNode();
            while (node != child and inside < self.has.depth) : (inside += 1) {
                node = node._parent orelse break;
            }
            reach.has = @max(reach.has, self.has.depth - inside);
        }
    }
    return reach;
}

// The subtree to drop for `reach` around `parent`: the parent of the highest
// element whose match can change, as it can reach its later siblings.
fn movedRoot(parent: *Node, reach: MovedReach) *Node {
    var highest: ?*Node = null;
    if (reach.has != 0) {
        // The moved subject's anchors: parent, and so on up
        var anchor = parent;
        for (1..reach.has) |_| {
            anchor = anchor._parent orelse break;
        }
        highest = anchor;
    }
    if (reach.form) {
        var node: ?*Node = parent;
        while (node) |n| : (node = n._parent) {
            const el = n.is(Element) orelse continue;
            switch (el.getTag()) {
                .form, .fieldset, .select => if (highest == null or n.contains(highest.?)) {
                    highest = n;
                },
                else => {},
            }
        }
    }
    const top = highest orelse return parent;
    return top._parent orelse top;
}

fn emptinessFlips(parent: *Node, child: *Node) bool {
    if (countsForEmpty(child) == false) {
        return false;
    }
    var it = parent.childrenIterator();
    while (it.next()) |other| {
        if (other != child and countsForEmpty(other)) {
            return false;
        }
    }
    return true;
}

// What makes an element not :empty (see selector/List.zig)
fn countsForEmpty(node: *Node) bool {
    const cdata = node.is(Node.CData) orelse return true;
    return switch (cdata._type) {
        .comment, .processing_instruction => false,
        else => cdata.getLength() > 0,
    };
}

/// Drops `root`'s subtree from `memos` (.layout: the layout memo), and what
/// inherits from it outside the DOM subtree: a host's shadow tree, the nodes
/// assigned to a slot. False once it visits more elements than `budget`.
fn dropSubtree(self: *StyleManager, root: *Node, memos: Memos, budget: *usize) bool {
    var tw = TreeWalker.Full.Elements.init(root, .{});
    while (tw.next()) |el| {
        if (budget.* == 0) {
            return false;
        }
        budget.* -= 1;
        if (comptime lp.IS_TEST) {
            self.walked += 1;
        }

        var it = memos.iterator();
        while (it.next()) |memo| {
            switch (memo) {
                .layout, .heights => self.layout_memo.remove(el),
                inline else => |group| _ = @field(self, @tagName(group)).memo.remove(el),
            }
        }
        if (el.hostedShadowRoot(self.frame)) |shadow| {
            if (self.dropSubtree(shadow.asNode(), memos, budget) == false) {
                return false;
            }
        }
        if (el.is(Element.Html.Slot)) |slot| {
            for (slot._assigned.items) |assigned| {
                if (self.dropSubtree(assigned, memos, budget) == false) {
                    return false;
                }
            }
        }
    }
    return true;
}

/// The memos an inline write can invalidate on its own, one per Group. Plus
/// the layout memos comes from several groups.
const Memo = enum { visibility, geometry, touch_action, text, text_wrap, grid, grid_template, container, transform, enclosure, border, generated, layout, heights };
const Memos = std.EnumSet(Memo);

const all_groups: Memos = blk: {
    var memos: Memos = .empty;
    for (memo_fields) |field| {
        memos.insert(@field(Memo, field));
    }
    break :blk memos;
};

comptime {
    for (memo_fields) |field| {
        _ = @field(Memo, field);
    }
}

/// Invalidates the memos an inline style write of `name` on `el` can change.
/// This returns false when an individual memo cannot be cleared. The caller
/// must report a full style change.
pub fn inlineStyleWritten(self: *StyleManager, el: *Element, id: properties.Id) bool {
    self.assertOwns(el);
    const translated = self.mayTranslate(el);
    if (id == .transform or id == .translate) {
        // Before the style attribute is updated, which notes it too
        el._flags.has_inline_transform = true;
    }
    if (properties.borderParts(id) != null) {
        el._flags.has_inline_border = true;
    }
    if (reorders(id)) {
        self.frame.page.inline_order = true;
    }
    if (el.asNode().isConnected() == false) {
        return self.detachedChanged(el.asNode());
    }
    if (self.rulesPending() or self.style_readers.matches(el, self.frame)) {
        return false;
    }
    if (@backingInt(id) >= properties.known_count) {
        const reach = self.varReach(id);
        if (reach.intersectWith(query_affecting_memos).count() != 0) {
            self.markQueriesStale();
        }
        return self.customChanged(el, reach);
    }
    var reach = propertyReach(id);
    if (reach.contains(.container) and self.queriesContainers()) {
        // What finds el as its container is under it
        return false;
    }
    if (self.insetOnlyMoves(el, id)) {
        reach.remove(.layout);
    }
    if (reach.intersectWith(query_affecting_memos).count() != 0) {
        self.markQueriesStaleUnder(el);
    }
    if (reach.eql(.initOne(.transform)) and self.movedAcross(el, translated)) {
        self.layout_memo.origin_memo = null;
        self.origin_bumps += 1;
        return true;
    }
    // z-index orders boxes, it doesn't move them
    self.invalidateInline(el, reach, id != .@"z-index");
    return true;
}

// A left or right only places the box, applied on every read like a top
// (see Reach), unless the box is pinned on both sides: it then
// stretches between them, and that width is cached (see widthSizing).
fn insetOnlyMoves(self: *StyleManager, el: *Element, id: properties.Id) bool {
    return switch (id) {
        .left => self.geometry.ownProp(self.arena.allocator(), el, "right", self.frame).unit == .auto,
        .right => self.geometry.ownProp(self.arena.allocator(), el, "left", self.frame).unit == .auto,
        else => false,
    };
}

/// `el`'s style attribute went from `old` to `new` (null: absent), `el`
/// connected: setAttribute('style'), cssText. Like an inline write (see
/// inlineStyleWritten) of what changed. Returns false when that can't be
/// scoped: the caller reports a full style change.
pub fn styleAttributeChanged(self: *StyleManager, el: *Element, old: ?[]const u8, new: ?[]const u8) bool {
    self.assertOwns(el);
    if (self.rulesPending() or self.style_readers.matches(el, self.frame)) {
        return false;
    }
    var reach: Memos = .empty;
    var it = declaredReach(old).unionWith(declaredReach(new)).iterator();
    while (it.next()) |memo| {
        if (sameDeclarations(old, new, memo) == false) {
            reach.insert(memo);
        }
    }
    if (reach.contains(.container) and self.queriesContainers()) {
        // What finds el as its container is under it
        return false;
    }
    const custom_reach = self.customReach(old, new).unionWith(self.customReach(new, old));
    if (custom_reach.intersectWith(query_affecting_memos).count() != 0) {
        self.markQueriesStale();
    } else if (reach.intersectWith(query_affecting_memos).count() != 0) {
        self.markQueriesStaleUnder(el);
    }
    self.invalidateInline(el, reach, true);
    return self.customChanged(el, custom_reach);
}

// What the custom properties `text` declares reach, those `other` declares
// the same aside.
fn customReach(self: *const StyleManager, text: ?[]const u8, other: ?[]const u8) Memos {
    var reach: Memos = .empty;
    if (self.var_reach.items.len == 0) {
        return reach;
    }
    var it = CssParser.parseDeclarationsList(text orelse "");
    while (it.next()) |declaration| {
        const id = self.frame.page_group.css_custom_names.lookup(declaration.name) orelse continue;
        const memos = self.varReach(id);
        if (memos.subsetOf(reach)) {
            continue;
        }
        const a = customDeclared(text, declaration.name);
        const b = customDeclared(other, declaration.name);
        const same = a.important == b.important and std.mem.eql(u8, a.value orelse "", b.value orelse "");
        if (same == false) {
            reach = reach.unionWith(memos);
        }
    }
    return reach;
}

// A style attribute's winning declaration of a custom property
fn customDeclared(text: ?[]const u8, name: []const u8) Slot {
    var slot: Slot = .{};
    var it = CssParser.parseDeclarationsList(text orelse "");
    while (it.next()) |declaration| {
        if (std.mem.eql(u8, declaration.name, name)) {
            _ = slot.apply(declaration.value, declaration.important);
        }
    }
    return slot;
}

// The custom properties `el` declares changed, the ones reaching `reach`:
// everything under it inherits them. False when that can't be scoped.
fn customChanged(self: *StyleManager, el: *Element, reach: Memos) bool {
    if (reach.count() == 0) {
        return true;
    }
    const moves: BoxReach = .ofMemos(reach);
    if (moves != .none) {
        self.layout_memo.origin_memo = null;
    }
    return self.apply(.{
        .groups = reach.intersectWith(all_groups),
        .boxes = moves,
        .queries = false, // the callers marked them
        .roots = &.{el.asNode()},
    });
}

// The memos a style attribute's declarations reach
fn declaredReach(text: ?[]const u8) Memos {
    var reach: Memos = .empty;
    var it = CssParser.parseDeclarationsList(text orelse "");
    while (it.next()) |declaration| {
        const id = knownId(declaration.name) orelse continue;
        reach = reach.unionWith(propertyReach(id));
    }
    return reach;
}

// Whether `old` and `new` declare the same for `memo`, in the same order: a
// shorthand and its longhands fold by position (the style object expands
// `margin` in place), so `margin: 0; margin-left: 5px` and its reverse differ.
fn sameDeclarations(old: ?[]const u8, new: ?[]const u8, memo: Memo) bool {
    var old_it = CssParser.parseDeclarationsList(old orelse "");
    var new_it = CssParser.parseDeclarationsList(new orelse "");
    while (true) {
        const a = nextReaching(&old_it, memo);
        const b = nextReaching(&new_it, memo);
        const x = a orelse return b == null;
        const y = b orelse return false;
        // the parser trims values
        if (x.id != y.id or x.important != y.important or std.mem.eql(u8, x.value, y.value) == false) {
            return false;
        }
    }
}

const Reaching = struct { id: properties.Id, value: []const u8, important: bool };

fn nextReaching(it: *CssParser.DeclarationsIterator, memo: Memo) ?Reaching {
    while (it.next()) |declaration| {
        const id = knownId(declaration.name) orelse continue;
        if (propertyReach(id).contains(memo)) {
            return .{ .id = id, .value = declaration.value, .important = declaration.important };
        }
    }
    return null;
}

fn invalidateInline(self: *StyleManager, el: *Element, reach_: Memos, moves_box: bool) void {
    const reach = self.ratioReach(el, reach_);
    inline for (memo_fields) |field| {
        const group = &@field(self, field);
        // A stale memo: the next read clears it
        if (reach.contains(@field(Memo, field)) and group.fresh(self.frame)) {
            if (comptime @TypeOf(group.*).inherits) {
                self.dropInherited(&group.memo, el.asNode());
            } else {
                // el1.style.width = '100px' might change the bounding
                // rect of its parent or children, but not their styles.
                _ = group.memo.remove(el);
            }
        }
    }
    self.boxWritten(el, reach, moves_box);
}

// el's own values in `reach` changed, and their entries are up to date or
// gone: the boxes that follow them. The callers marked the container answers
// stale.
fn boxWritten(self: *StyleManager, el: *Element, reach: Memos, moves_box: bool) void {
    if (moves_box) {
        if (reach.count() != 0) {
            self.inline_bumps += 1;
        }
        self.layout_memo.origin_memo = null;
        self.origin_bumps += 1;
    }
    if (reach.contains(.layout)) {
        self.layout_bumps += 1;
    }
    if (reach.contains(.heights)) {
        self.layout_memo.heightWritten(el);
    }
}

// An aspect ratio turns a height into a width (see declaredSize): what
// reaches the heights then reaches the layout.
fn ratioReach(self: *StyleManager, el: *Element, reach_: Memos) Memos {
    var reach = reach_;
    if (reach.contains(.heights) and self.hadAspectRatio(el)) {
        reach.remove(.heights);
        reach.insert(.layout);
    }
    return reach;
}

// Whether a write of el's transform left it at the same height, as a
// carousel's every frame does: the hit bands hold only tops and bottoms.
// el's entry then holds the new values: not for a style attribute's write,
// whose declarations are parsed after it's reported.
// `translated`: whether anything could move it before (see mayTranslate).
fn movedAcross(self: *StyleManager, el: *Element, translated: bool) bool {
    const group = &self.transform;
    if (translated and group.fresh(self.frame) == false) {
        return false;
    }
    const old: Transform.Computed = if (translated) group.memo.get(el) orelse return false else .{};
    _ = group.memo.remove(el);
    const new = group.ownProps(self.arena.allocator(), el, self.frame);
    return old.transform_y == new.transform_y and old.translate_y == new.translate_y;
}

// Whether the layout read an aspect ratio of el's: one it read is in the
// geometry memo, until a restyle drops both.
fn hadAspectRatio(self: *StyleManager, el: *Element) bool {
    if (self.geometry.fresh(self.frame) == false) {
        return false;
    }
    const cached = self.geometry.memo.getPtr(el) orelse return false;
    return @TypeOf(self.geometry).load(cached.*).aspect_ratio.isNone() == false;
}

/// Drops `root`'s entry and those of everything that inherits from it.
fn dropInherited(self: *StyleManager, memo: anytype, root: *Node) void {
    var tw = TreeWalker.Full.init(root, .{});
    while (tw.next()) |node| {
        const el = node.is(Element) orelse continue;
        if (comptime lp.IS_TEST) {
            self.walked += 1;
        }
        if (memo.remove(el) == false) {
            // inheritedProps stores an element with its whole ancestor chain,
            // so if there's nothing removed here, none of the descendants
            // can be cached either, stop here.
            tw.skipChildren();
            continue;
        }
        if (el.hostedShadowRoot(self.frame)) |shadow| {
            self.dropInherited(memo, shadow.asNode());
        }
        if (el.is(Element.Html.Slot)) |slot| {
            for (slot._assigned.items) |assigned| {
                // also a DOM child of the host: whichever visit comes first
                // finds it cached
                self.dropInherited(memo, assigned);
            }
        }
    }
}

// A known property's id, by a name as written (any case)
fn knownId(name: []const u8) ?properties.Id {
    var buf: [64]u8 = undefined;
    if (name.len > buf.len) {
        return null;
    }
    return properties.idOf(std.ascii.lowerString(&buf, name));
}

/// The viewport this frame lays out in: the page's, or its iframe's content box.
pub fn getViewport(self: *StyleManager) Viewport {
    if (self.frame.iframe == null) {
        return self.frame.page.getViewport();
    }
    self.syncViewport();
    return self.iframe_viewport;
}

// Nothing tells a frame that its iframe was resized: the parent's layout is
// lazy. So a read compares the parent's version, and only when it moved
// measures the iframe again.
fn syncViewport(self: *StyleManager) void {
    const iframe = self.frame.iframe orelse return;
    const parent = self.frame.parent orelse return;
    const parent_styles = &parent._style_manager;
    // The parent can be in an iframe too, or have container queries to ask again
    parent_styles.rebuildIfDirty() catch {};
    if (self.iframe_viewport_version == parent_styles.geometryVersion()) {
        return;
    }

    var viewport = self.frame.page.getViewport();
    // The screen is still the page's
    viewport.screen_width = viewport.screen_width orelse viewport.width;
    viewport.screen_height = viewport.screen_height orelse viewport.height;
    const el = iframe.asElement();
    if (el.isVisible(parent)) {
        const layout = @import("layout.zig");
        // lossyCast saturates: a `width=1e10` or `inf` attribute is out of u32 range
        viewport.width = std.math.lossyCast(u32, layout.innerWidth(el, parent));
        viewport.height = std.math.lossyCast(u32, layout.innerHeight(el, parent));
    } else {
        viewport.width = 0;
        viewport.height = 0;
    }

    // Measuring can bump it
    self.iframe_viewport_version = parent_styles.geometryVersion();
    if (std.meta.eql(viewport, self.iframe_viewport)) {
        return;
    }
    self.iframe_viewport = viewport;
    self.viewportChanged();
}

/// Every box is sized against the viewport, so nothing laid out is kept.
pub fn viewportChanged(self: *StyleManager) void {
    self.bumpLayout();
    // The rules were built for the old viewport's media queries
    if (!self.dirty and self.mediaFlipped()) {
        self.sheetModified();
    }
}

fn mediaFlipped(self: *StyleManager) bool {
    const viewport = self.getViewport();
    var it = self.media_results.iterator();
    while (it.next()) |e| {
        if (MediaQuery.matches(e.key_ptr.*, viewport) != e.value_ptr.*) {
            return true;
        }
    }
    return false;
}

const query_affecting_memos: Memos = .initMany(&.{ .layout, .heights, .geometry, .container });

pub inline fn bumpLayout(self: *StyleManager) void {
    self.layout_bumps += 1;
    self.markQueriesStale();
}

inline fn markQueriesStale(self: *StyleManager) void {
    self.last_container_match = null;
    if (self.query_results.count() != 0) {
        self.queries_stale = true;
        self.stale_under = null;
        self.unsynced = true;
    }
}

/// el's own values changed, inline. Inside a size container that can't resize
/// the container, nor anything outside it: its inline size doesn't read its
/// content. Only the containers under it are asked again.
fn markQueriesStaleUnder(self: *StyleManager, el: *Element) void {
    self.last_container_match = null;
    if (self.query_results.count() == 0) {
        return;
    }
    const under = self.sizeContainerAbove(el);
    if (self.queries_stale and self.stale_under != under) {
        self.stale_under = null;
    } else {
        self.stale_under = under;
    }
    self.queries_stale = true;
    self.unsynced = true;
}

// The nearest ancestor known to be a size container with a box, from the
// memos: an invalidation doesn't cascade to find out.
fn sizeContainerAbove(self: *StyleManager, el: *Element) ?*Element {
    if (self.container.fresh(self.frame) == false or self.visibility.fresh(self.frame) == false) {
        return null;
    }
    var current = el.asNode().flatTreeParentElement(self.frame);
    while (current) |ancestor| : (current = ancestor.asNode().flatTreeParentElement(self.frame)) {
        const stored = self.container.memo.get(ancestor) orelse continue;
        if (@TypeOf(self.container).load(stored).kind == .normal) {
            continue;
        }
        const shown = @TypeOf(self.visibility).load(self.visibility.memo.get(ancestor) orelse continue);
        if (shown.in_display_none or shown.box == .contents) {
            continue;
        }
        return ancestor;
    }
    return null;
}

// Whether el is under `ancestor`, in the flat tree
fn isUnder(self: *StyleManager, el: *Element, ancestor: *Element) bool {
    var current = el.asNode().flatTreeParentElement(self.frame);
    while (current) |a| : (current = a.asNode().flatTreeParentElement(self.frame)) {
        if (a == ancestor) {
            return true;
        }
    }
    return false;
}

fn queriesContainers(self: *const StyleManager) bool {
    return self.container_rules.items.len != 0;
}

/// Whether el's container-type or container-name changed in a restyle, which
/// changes what's under it finds as its container. Without an entry no lookup
/// went through el (findContainer leaves one). Refills the entry.
fn containerChanged(self: *StyleManager, el: *Element) bool {
    if (self.queriesContainers() == false or self.container.fresh(self.frame) == false) {
        return false;
    }
    const stored = self.container.memo.get(el) orelse return false;
    const old = @TypeOf(self.container).load(stored);
    _ = self.container.memo.remove(el);
    return std.meta.eql(old, self.container.ownProps(self.arena.allocator(), el, self.frame)) == false;
}

/// A mutation, or anything else that moves boxes, can resize a container
/// without restyling what's under it: the queries are asked again, and the
/// memos go only if an answer changed. Runs from rebuildIfDirty, which
/// every read starts with.
noinline fn recheckQueries(self: *StyleManager) void {
    // A query's own reads: the read that asked it has synced
    if (self.querying.items.len != 0) {
        return;
    }
    self.queries_stale = false;
    self.last_container_match = null;
    const under = self.stale_under;
    self.stale_under = null;
    if (self.query_results_version != self.frame.page_group.style_version) {
        self.query_results.clearRetainingCapacity();
        return;
    }
    // Asking one can cascade and add others, which are then asked too
    var i: usize = 0;
    while (i < self.query_results.count()) : (i += 1) {
        const key = self.query_results.keys()[i];
        if (under) |scope| {
            // A height can follow a box outside the scope's
            if (key[1].axes.height == false and self.isUnder(key[0], scope) == false) {
                continue;
            }
        }
        if (self.answerKept(key[0], key[1])) {
            continue;
        }
        if (self.evaluateQuery(key[0], key[1]) != self.query_results.values()[i]) {
            self.query_results.clearRetainingCapacity();
            Frame.change.rulesChanged(self.frame);
            return;
        }
    }
}

/// Whether the container still has the sizes the answer read: the layout
/// memo keeps a box's entry only while nothing that styles, sizes or shows
/// it changed. Not font sizes, which it doesn't hold, nor a percentage
/// padding, which reads the containing block.
fn answerKept(self: *StyleManager, container: *Element, query: *const ContainerQuery.Query) bool {
    if (query.font_needs.em or query.font_needs.rem or self.layout_memo.version != self.layoutVersion()) {
        return false;
    }
    const entry = self.layout_memo.map.getPtr(container) orelse return false;
    if (query.axes.width and (entry.get(.box_width) == null or self.boxEdges(container, .width).padding.fraction != 0)) {
        return false;
    }
    if (query.axes.height and (entry.get(.box_height) == null or self.boxEdges(container, .height).padding.fraction != 0)) {
        return false;
    }
    return true;
}

/// The version the layout memos are valid for.
pub fn layoutVersion(self: *const StyleManager) usize {
    return self.frame.page_group.style_version + self.layout_bumps;
}

/// The version Document.extent is valid for: the layout's, plus height writes
/// that changed the root's content height.
pub fn extentVersion(self: *const StyleManager) usize {
    return self.layoutVersion() + self.extent_bumps;
}

/// Each known property's memos: the ones that read it. A property not listed
/// reaches nothing. A custom property reaches what
/// the properties reading it through var() do, see varReach.
const property_reach = blk: {
    // font-size isn't cascaded by any group, but text wraps at it
    const names = Declarations.names ++ [_][]const u8{ "font", "font-size" };
    @setEvalBranchQuota(names.len * names.len * 200);

    var result: [properties.known_count]Memos = @splat(.empty);
    for (names) |name| {
        var memos: Memos = .empty;
        for (group_fields) |field| {
            const Spec = @FieldType(Declarations, field);
            for (Spec.names) |declared| {
                if (std.mem.eql(u8, name, declared)) {
                    // layout reads everything, except what the group lists
                    // (the safer option)
                    memos = memos.unionWith(Reach.ofProperty(field, name).memos(field));
                }
            }
        }
        if (memos.count() == 0) {
            memos.insert(.layout);
        }
        result[@backingInt(@field(properties.Id, name))] = memos;
    }
    // An axis shorthand reaches what its longhands do
    for (properties.axis_shorthands) |shorthand| {
        result[@backingInt(shorthand.name)] = result[@backingInt(shorthand.x)].unionWith(result[@backingInt(shorthand.y)]);
    }
    break :blk result;
};

fn propertyReach(id: properties.Id) Memos {
    const index = @backingInt(id);
    if (index >= property_reach.len) {
        // a custom property: see varReach
        return .empty;
    }
    return property_reach[index];
}

// What reading custom property `id` through var() reaches: nothing for a
// known property, or a custom one no tracked property has read.
fn varReach(self: *const StyleManager, id: properties.Id) Memos {
    const index = std.math.sub(usize, @backingInt(id), properties.known_count) catch return .empty;
    return if (index < self.var_reach.items.len) self.var_reach.items[index] else .empty;
}

/// Rank and document-order bits of the next rule. A rule outside any layer
/// carries UNLAYERED_RANK from the start; finalizeLayerRanks stamps the
/// layered ones once every layer is known.
fn nextPriority(self: *StyleManager, layer: u16) !u64 {
    try self.rule_layers.append(self.arena.allocator(), layer);
    const rank: u64 = if (layer == NO_LAYER) UNLAYERED_RANK else 0;
    const priority = (rank << RANK_SHIFT) | @min(self.next_doc_order, MAX_DOC_ORDER);
    self.next_doc_order += 1;
    return priority;
}

/// Whether every selector of a list ends in a pseudo-element. A scan rather
/// than a parse: anything it can't tell reads as false, and parsedRules skips
/// those selectors anyway.
fn selectsOnlyPseudoElements(text: []const u8) bool {
    var depth: usize = 0;
    var pseudo = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '\\' => i += 1,
            '"', '\'' => |quote| {
                i += 1;
                while (i < text.len and text[i] != quote) : (i += 1) {
                    if (text[i] == '\\') {
                        i += 1;
                    }
                }
            },
            '(', '[' => depth += 1,
            ')', ']' => depth -|= 1,
            ',' => if (depth == 0) {
                if (pseudo == false) {
                    return false;
                }
                pseudo = false;
            },
            ':' => if (depth == 0 and startsPseudoElement(text[i + 1 ..])) {
                pseudo = true;
            },
            else => {},
        }
    }
    return pseudo;
}

// `::name`, or one of the pseudo-elements CSS2 wrote with a single colon.
fn startsPseudoElement(after_colon: []const u8) bool {
    if (after_colon.len > 0 and after_colon[0] == ':') {
        return true;
    }
    for ([_][]const u8{ "before", "after", "first-line", "first-letter" }) |name| {
        if (std.ascii.startsWithIgnoreCase(after_colon, name) == false) {
            continue;
        }
        const rest = after_colon[name.len..];
        if (rest.len == 0) {
            return true;
        }
        switch (rest[0]) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '\\', 0x80...0xFF => {},
            else => return true,
        }
    }
    return false;
}

pub fn sheetModified(self: *StyleManager) void {
    self.dirty = true;
    self.unsynced = true;
    self.keyframes_mentioned = null;
    Frame.change.rulesChanged(self.frame);
    Frame.css_animations.documentChanged(self.frame);
}

/// A new sheet joined the document's list. Following every sheet that added
/// a rule, its rules come last in cascade order: the next sync adds them on
/// top of the others, as a rebuild would. Anything else rebuilds.
pub fn sheetAdded(self: *StyleManager, sheet: *CSSStyleSheet) void {
    if (self.dirty or !self.rebuilt or !self.sheetAppendable(sheet)) {
        return self.sheetModified();
    }
    self.queueSheet(sheet) catch self.sheetModified();
}

/// Every rule of `sheet` is about to be replaced (replaceSync, a <style>'s
/// new text). When its rules are last in document order, the next sync drops them
/// and adds the new ones: true, and the sheet hands its old rules to retire
/// instead of freeing them. Anything else rebuilds.
pub fn sheetReplacing(self: *StyleManager, sheet: *CSSStyleSheet) bool {
    if (self.dirty) {
        self.sheetModified();
        return false;
    }
    if (std.mem.findScalar(*CSSStyleSheet, self.pending_sheets.items, sheet) != null) {
        // Its rules aren't in the index yet: they can go. Its pending add
        // reads the new ones.
        return false;
    }
    if (!self.reindexable(sheet)) {
        self.sheetModified();
        return false;
    }
    self.queueSheet(sheet) catch {
        self.sheetModified();
        return false;
    };
    if (sheet == self.last_rule_sheet) {
        // A sheet after it added no rule: nothing to drop
        self.truncate_from = self.last_rule_start;
    }
    self.replaced_sheet = sheet;
    self.reindexes += 1;
    return true;
}

const MAX_REINDEXES = 32;

fn reindexable(self: *const StyleManager, sheet: *CSSStyleSheet) bool {
    if (!self.rebuilt or self.pending_sheets.items.len != 0 or !self.lastInCascade(sheet)) {
        return false;
    }
    // Each one grows the arena and the retired rules
    if (self.reindexes >= MAX_REINDEXES) {
        return false;
    }
    // Doc orders aren't reused: past half, a rebuild renumbers before they saturate
    if (self.next_doc_order >= MAX_DOC_ORDER / 2) {
        return false;
    }
    // Keyframes are by name: no way to take a sheet's own out
    if (self.animationsEnabled()) {
        return false;
    }
    if (sheet._owner_node != null) {
        return true;
    }
    // Adopted once, by the document alone: a second adoption has its rules
    // elsewhere too
    return sheet._adoptions == 1 and self.frame.document._adopted_style_sheets.count(sheet) == 1;
}

/// Keeps a rule that sheetReplacing accepted until the next rebuild. False
/// when it can't, after making that rebuild come first: the caller frees it.
pub fn retire(self: *StyleManager, entry: RuleStore.Entry) bool {
    self.retired.append(self.frame.page_group.recycling, entry) catch {
        self.sheetModified();
        return false;
    };
    return true;
}

fn queueSheet(self: *StyleManager, sheet: *CSSStyleSheet) !void {
    try self.pending_sheets.append(self.arena.allocator(), sheet);
    self.unsynced = true;
    self.keyframes_mentioned = null;
    Frame.change.rulesChanged(self.frame);
    Frame.css_animations.documentChanged(self.frame);
}

// The next read changes the rules: a rebuild, or pending sheets. Either way
// sheetModified or sheetAdded moved style_version, so no memo is fresh until
// then and there's nothing to invalidate precisely.
fn rulesPending(self: *const StyleManager) bool {
    return self.dirty or self.pending_sheets.items.len != 0;
}

fn sheetAppendable(self: *const StyleManager, sheet: *CSSStyleSheet) bool {
    const last = self.pending_sheets.getLastOrNull() orelse self.last_rule_sheet;
    if (sheet == last) {
        // already in the cascade, or about to be
        return false;
    }
    const sheets = self.frame.document._style_sheets orelse return false;
    var past_last = last == null;
    for (sheets._sheets.items) |s| {
        if (s == last) {
            past_last = true;
        }
        if (s == sheet) {
            return past_last;
        }
    }
    // Not the document's (a shadow tree's), or `last` is an adopted sheet,
    // which follows every listed one
    return false;
}

// The sheets sheetAdded and sheetReplacing queued, in document order, after
// truncate_from's rules go. One with a layer rebuilds: ranks are only known
// once every layer is.
fn addPendingSheets(self: *StyleManager) !void {
    errdefer self.dirty = true;
    const pending = self.pending_sheets.items;
    defer self.pending_sheets.clearRetainingCapacity();

    for (pending) |sheet| {
        if (!self.sheetApplies(sheet)) {
            continue;
        }
        try sheet.ensureParsed(self.frame);
        if (storeHasLayer(&sheet._store, 0)) {
            return self.rebuild();
        }
    }

    if (self.truncate_from) |cut| {
        self.truncate_from = null;
        self.truncateRules(cut);
    }
    if (self.replaced_sheet) |sheet| {
        self.replaced_sheet = null;
        self.cascade.dropSheet(sheet);
    }

    const build_arena = try self.frame.getArena("StyleManager.addPendingSheets");
    defer build_arena.release();
    for (pending) |sheet| {
        const source = self.cascade.sourceCount();
        try self.addDocumentSheet(build_arena.allocator(), sheet);
        self.placeSources(source, sheet);
    }
}

// A sheet in the document's cascade, not a tree's
fn addDocumentSheet(self: *StyleManager, build_arena: Allocator, sheet: *CSSStyleSheet) !void {
    const start = self.next_doc_order;
    if (try self.parseSheetIfApplies(build_arena, sheet)) {
        self.last_rule_sheet = sheet;
        self.last_rule_start = start;
    }
}

// The full cascade's sources from `start` on are `sheet`'s, just added at the
// end. Those of a later sheet whose rules take no doc order (only the full
// cascade reads them) stay after them: last_rule_sheet doesn't see that sheet.
fn placeSources(self: *StyleManager, start: u32, sheet: *const CSSStyleSheet) void {
    const sources = self.cascade.sources.items;
    if (start == sources.len) {
        return;
    }
    const own = self.sheetPosition(sheet) orelse return;
    var at = start;
    var seen: ?*const CSSStyleSheet = null;
    var after = false;
    while (at > 0) : (at -= 1) {
        const source = &sources[at - 1];
        if (source.tree != 0) {
            continue;
        }
        if (source.sheet != seen) {
            seen = source.sheet;
            const other = if (source.sheet) |s| self.sheetPosition(s) else null;
            after = other != null and other.? > own;
        }
        if (!after) {
            break;
        }
    }
    if (at != start) {
        self.cascade.moveTail(start, at);
    }
}

// Where `sheet` is in the document's cascade: its own sheets, then its
// adopted ones. Null for another's.
fn sheetPosition(self: *const StyleManager, sheet: *const CSSStyleSheet) ?usize {
    const document = self.frame.document;
    const own: []const *CSSStyleSheet = if (document._style_sheets) |sheets| sheets._sheets.items else &.{};
    for (own, 0..) |s, i| {
        if (s == sheet) {
            return i;
        }
    }
    for (document._adopted_style_sheets.items(), own.len..) |s, i| {
        if (s == sheet) {
            return i;
        }
    }
    return null;
}

// Drops the document's rules from doc order `cut` on: last_rule_sheet's
fn truncateRules(self: *StyleManager, cut: u32) void {
    inline for (memo_fields) |field| {
        @field(self, field).truncate(cut);
    }
    var it = self.lazy_rules.valueIterator();
    while (it.next()) |rules| {
        rules.truncate(cut);
    }
}

// As deep as addStoredRules reads
fn storeHasLayer(store: *const RuleStore, depth: u8) bool {
    if (depth >= MAX_AT_RULE_NESTING) {
        return false;
    }
    for (store.entries()) |*entry| {
        if (entry._kind == .layer) {
            return true;
        }
        if (entry._children) |children| {
            if (storeHasLayer(children, depth + 1)) {
                return true;
            }
        }
    }
    return false;
}

/// Rebuilds the rule list from all document stylesheets.
/// Called lazily when dirty flag is set and rules are needed.
pub fn rebuildIfDirty(self: *StyleManager) !void {
    if (!self.unsynced) {
        return;
    }
    return self.sync();
}

noinline fn sync(self: *StyleManager) !void {
    // First: a new viewport can flip a media query, which asks for a rebuild
    self.syncViewport();
    if (self.dirty) {
        try self.rebuild();
    } else if (self.pending_sheets.items.len != 0) {
        try self.addPendingSheets();
    }
    self.unsynced = self.frame.iframe != null;
    if (self.queries_stale) {
        self.recheckQueries();
    }
    if (self.layout_memo.changed_grids.count() != 0 and self.applying == false) {
        self.layout_memo.checkGrids();
    }
}

fn rebuild(self: *StyleManager) !void {

    // There are some allocations that only need to live for the duration of
    // this rebuild. Having two arena (build_arena and self.arena) isn't ideal
    // as it's easy to use the wrong one.
    const build_arena = try self.frame.getArena("StyleManager.rebuild");
    defer {
        self.layers = .empty;
        self.layer_ids = .empty;
        self.next_anon_layer = 0;
        build_arena.release();
    }

    self.dirty = false;
    errdefer self.dirty = true;
    self.rebuilt = true;
    self.style_readers = .{};
    self.reads_form = false;
    self.reads_default = false;
    self.siblings = .{};
    self.reads_empty = false;
    self.focus_reach = null;
    self.focus_sizing = .{};
    self.focus_within_sizing = .{};
    self.focus_within_reach = null;
    self.hover = .{};
    self.z_index_rules = false;
    self.order_rules = false;
    self.place_rules = false;
    self.class_subjects = .empty;
    self.class_attribute = null;
    self.class_attribute_selectors = .empty;
    self.class_attribute_unlisted = false;
    self.has = .{};
    self.dropped_len = 0;
    var caps: [memo_fields.len]Capacities = undefined;
    inline for (memo_fields, &caps) |field, *c| {
        c.* = @field(self, field).capacities();
    }
    const lazy_rules_count = self.lazy_rules.count();
    const attribute_names_count = self.attribute_names.count();
    const class_reach_count = self.class_reach.count();

    self.arena.resetRetain();
    self.selectors.startRebuild();
    self.generated_blocks = .empty;
    self.generated_content = false;
    self.unlisted_columns = false;
    self.nth = .{ .allocator = self.arena.allocator(), .walk_only = true };
    self.layout_memo = .{};
    self.hit_bands = .{};
    if (comptime lp.IS_DEBUG) {
        self.oracle.reset();
    }
    self.ancestors = .{};

    self.next_doc_order = 1;
    self.rule_layers = .empty;
    self.last_rule_sheet = null;
    // the rebuild reads them with the rest
    self.pending_sheets = .empty;
    self.truncate_from = null;
    self.replaced_sheet = null;
    self.reindexes = 0;
    // nothing points into them now
    self.freeRetired();

    const arena = self.arena.allocator();

    inline for (memo_fields, caps) |field, c| {
        try @field(self, field).reset(arena, c);
    }

    self.lazy_rules = .empty;
    try self.lazy_rules.ensureTotalCapacity(arena, lazy_rules_count);
    self.var_reach = .empty;
    self.var_blocks = .empty;
    self.animation_rules = .initFill(.{});
    self.cascade = .{ .kept = self.cascade.kept };
    self.keyframes = .empty;
    self.container_rules = .empty;
    self.current_container = 0;
    self.sheet_bases = .empty;
    self.current_base = 0;
    self.querying = .empty;
    self.query_results = .empty;
    self.media_results = .empty;
    self.queries_stale = false;
    self.last_container_match = null;
    self.attribute_names = .empty;
    try self.attribute_names.ensureTotalCapacity(arena, attribute_names_count);
    self.class_reach = .empty;
    try self.class_reach.ensureTotalCapacity(arena, class_reach_count);

    self.trees = .empty;
    self.tree_ids = .empty;
    if (self.frame.document._style_sheets) |sheets| {
        for (sheets._sheets.items) |sheet| {
            try self.addDocumentSheet(build_arena.allocator(), sheet);
        }
    }
    for (self.frame.document._adopted_style_sheets.items()) |sheet| {
        try self.addDocumentSheet(build_arena.allocator(), sheet);
    }

    // Trees with the same rules share them: a component's <style>, copied
    // into each of its instances, adds its rules once. By hash, then
    // compared; a collision just doesn't share.
    var rulesets: std.AutoHashMapUnmanaged(u64, u16) = .empty;
    // each ruleset's sheets, by id - 1
    var ruleset_sheets: std.ArrayList([]const *CSSStyleSheet) = .empty;
    // In the order they were attached: one added later doesn't renumber the
    // rulesets, which Cascade.keep would otherwise re-index
    var ordered: std.ArrayList(*ShadowRoot) = .empty;
    var trees = self.cascadeTrees();
    while (trees.next()) |shadow| {
        try ordered.append(build_arena.allocator(), shadow);
    }
    std.mem.sort(*ShadowRoot, ordered.items, {}, struct {
        fn lessThan(_: void, a: *ShadowRoot, b: *ShadowRoot) bool {
            return a._order < b._order;
        }
    }.lessThan);
    for (ordered.items) |shadow| {
        const sheets = try treeSheets(build_arena.allocator(), shadow);
        const hash = try self.rulesHash(sheets);
        const gop = try rulesets.getOrPut(build_arena.allocator(), hash);
        if (gop.found_existing) {
            const id = gop.value_ptr.*;
            if (self.sameRules(ruleset_sheets.items[id - 1], sheets)) {
                try self.tree_ids.put(arena, shadow, id);
                continue;
            }
        }
        if (self.trees.items.len == MAX_TREES) {
            break;
        }
        try self.trees.append(arena, shadow);
        try ruleset_sheets.append(build_arena.allocator(), sheets);
        self.current_tree = @intCast(self.trees.items.len);
        defer self.current_tree = 0;
        if (gop.found_existing == false) {
            gop.value_ptr.* = self.current_tree;
        }
        try self.tree_ids.put(arena, shadow, self.current_tree);
        for (sheets) |sheet| {
            _ = try self.parseSheetIfApplies(build_arena.allocator(), sheet);
        }
    }

    try self.finalizeLayerRanks(build_arena.allocator());
}

// A shadow root's sheets in cascade order: its own, then its adopted ones
fn treeSheets(build_arena: Allocator, shadow: *const ShadowRoot) ![]const *CSSStyleSheet {
    const own: []const *CSSStyleSheet = if (shadow._style_sheets) |list| list._sheets.items else &.{};
    const adopted = shadow._adopted_style_sheets.items();
    if (adopted.len == 0) {
        return own;
    }
    if (own.len == 0) {
        return adopted;
    }
    return std.mem.concat(build_arena, *CSSStyleSheet, &.{ own, adopted });
}

/// Whether `query` matches the viewport, remembered for viewportChanged.
fn mediaMatches(self: *StyleManager, query: []const u8) Allocator.Error!bool {
    if (self.media_results.get(query)) |holds| {
        return holds;
    }
    const holds = MediaQuery.matches(query, self.getViewport());
    const arena = self.arena.allocator();
    try self.media_results.put(arena, try arena.dupe(u8, query), holds);
    return holds;
}

// Whether the sheet added a rule
fn parseSheetIfApplies(self: *StyleManager, build_arena: Allocator, sheet: *CSSStyleSheet) !bool {
    // Its owner's media attribute too: a sheet comes in or goes with the viewport
    if (!sheet._disabled) {
        if (sheet._owner_node) |owner| {
            if (owner.getAttributeSafe(comptime .wrap("media"))) |media| {
                _ = try self.mediaMatches(media);
            }
        }
    }
    if (!self.sheetApplies(sheet)) {
        return false;
    }
    const before = self.next_doc_order;
    self.parseSheet(build_arena, sheet) catch |err| {
        log.err(.browser, "StyleManager parseSheet", .{ .err = err });
        return err;
    };
    return self.next_doc_order != before;
}

// What the applying sheets hold, for sharing their rules (see rebuild)
fn rulesHash(self: *StyleManager, sheets: []const *CSSStyleSheet) !u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (sheets) |sheet| {
        if (!self.sheetApplies(sheet)) {
            continue;
        }
        try sheet.ensureParsed(self.frame);
        hasher.update(std.mem.asBytes(&sheetHash(sheet)));
        // the url its rules' url()s resolve against
        hasher.update(sheet._href orelse "");
        // the url's end
        hasher.update(&.{0});
    }
    return hasher.final();
}

// A page of components has hundreds of sheets, few of which change between two
// rebuilds.
fn sheetHash(sheet: *CSSStyleSheet) u64 {
    if (sheet._rules_hash) |hash| {
        if (comptime lp.IS_DEBUG) {
            // Something changed a rule without resetting _rules_hash
            std.debug.assert(hash == computeSheetHash(sheet));
        }
        return hash;
    }
    const hash = computeSheetHash(sheet);
    sheet._rules_hash = hash;
    return hash;
}

fn computeSheetHash(sheet: *const CSSStyleSheet) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hashStore(&hasher, &sheet._store);
    return hasher.final();
}

fn hashStore(hasher: *std.hash.Wyhash, store: *const RuleStore) void {
    for (store.entries()) |*entry| {
        hasher.update(std.mem.asBytes(&entry._kind));
        hasher.update(entry.text());
        for (entry._block.entries()) |*declaration| {
            hasher.update(std.mem.asBytes(&declaration._id));
            hasher.update(std.mem.asBytes(&declaration._important));
            hasher.update(declaration.value());
        }
        if (entry._children) |children| {
            hasher.update("{");
            hashStore(hasher, children);
            hasher.update("}");
        }
    }
}

// Both parsed by rulesHash
fn sameRules(self: *StyleManager, a: []const *CSSStyleSheet, b: []const *CSSStyleSheet) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < a.len and !self.sheetApplies(a[i])) i += 1;
        while (j < b.len and !self.sheetApplies(b[j])) j += 1;
        if (i == a.len or j == b.len) {
            return i == a.len and j == b.len;
        }
        // one constructed sheet adopted by both
        if (a[i] != b[j]) {
            if (sameStore(&a[i]._store, &b[j]._store) == false) {
                return false;
            }
            if (std.mem.eql(u8, a[i]._href orelse "", b[j]._href orelse "") == false) {
                return false;
            }
        }
        i += 1;
        j += 1;
    }
}

fn sameStore(a: *const RuleStore, b: *const RuleStore) bool {
    const as = a.entries();
    const bs = b.entries();
    if (as.len != bs.len) {
        return false;
    }
    for (as, bs) |*x, *y| {
        if (x._kind != y._kind or std.mem.eql(u8, x.text(), y.text()) == false) {
            return false;
        }
        const xd = x._block.entries();
        const yd = y._block.entries();
        if (xd.len != yd.len) {
            return false;
        }
        for (xd, yd) |*dx, *dy| {
            if (dx._id != dy._id or dx._important != dy._important or std.mem.eql(u8, dx.value(), dy.value()) == false) {
                return false;
            }
        }
        if (x._children) |xc| {
            const yc = y._children orelse return false;
            if (sameStore(xc, yc) == false) {
                return false;
            }
        } else if (y._children != null) {
            return false;
        }
    }
    return true;
}

// A rule's tree is a u16, 0 the document's, and NO_TREE no tree.
const MAX_TREES = std.math.maxInt(u16) - 1;
const NO_TREE: u16 = std.math.maxInt(u16);

// The shadow roots whose sheets join this frame's cascade: those with sheets
// (their own or adopted), in this frame's document.
fn cascadeTrees(self: *const StyleManager) CascadeTrees {
    return .{
        .it = self.frame.page_group.element_shadow_roots.valueIterator(),
        .document = self.frame.document.asNode(),
    };
}

const CascadeTrees = struct {
    it: Element.ShadowRootLookup.ValueIterator,
    document: *Node,

    fn next(self: *CascadeTrees) ?*ShadowRoot {
        while (self.it.next()) |shadow_ptr| {
            const shadow = shadow_ptr.*;
            const own = if (shadow._style_sheets) |sheets| sheets._sheets.items.len else 0;
            if (own == 0 and shadow._adopted_style_sheets.items().len == 0) {
                continue;
            }
            if (shadow._host.asNode().getRootNode(.{ .composed = true }) == self.document) {
                return shadow;
            }
        }
        return null;
    }
};

/// A sheet is in the cascade unless it's disabled or its owner's media
/// attribute doesn't match: `<link rel=stylesheet media=print>` is fetched and
/// listed in document.styleSheets, but its rules don't apply on screen.
fn sheetApplies(self: *StyleManager, sheet: *const CSSStyleSheet) bool {
    if (sheet._disabled) {
        return false;
    }
    const owner = sheet._owner_node orelse return true;
    const media = owner.getAttributeSafe(comptime .wrap("media")) orelse return true;
    return MediaQuery.matches(media, self.getViewport());
}

pub fn isHidden(self: *StyleManager, el: *Element, options: CheckVisibilityOptions) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return self.visibilityProps(el).isHidden(options);
}

pub const Rendering = enum { visible, invisible, none };

/// `.none` hides `el` and its subtree (display:none, here or above, or
/// content-visibility's skipped contents).
/// `.invisible` hides `el` alone: visibility:hidden inherits, but a
/// descendant can set it back to visible.
pub fn rendering(self: *StyleManager, el: *Element) Rendering {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .visible;
    const props = self.visibilityProps(el);
    if (props.isHidden(.{ .check_skipped = true })) return .none;
    return if (props.visibility_hidden) .invisible else .visible;
}

/// Computed content-visibility: hidden, which needn't apply (see contentSkip).
pub fn hasContentVisibilityHidden(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return self.visibilityProps(el).content_hidden;
}

/// content-visibility: hidden. `.contents`: el is rendered but its children
/// aren't. `.all`: el is inside an ancestor's skipped contents, which
/// isHidden reports with check_skipped.
pub const ContentSkip = enum { no, contents, all };

pub fn contentSkip(self: *StyleManager, el: *Element) ContentSkip {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .no;
    const props = self.visibilityProps(el);
    if (props.in_skipped_contents) return .all;
    return if (props.skips_contents) .contents else .no;
}

/// The element's own display:none. Use `isHidden` to see if it's hidden by an ancestor
/// Honors the UA stylesheet rules per HTML Rendering §15.3.1 "Hidden elements".
pub fn hasDisplayNone(self: *StyleManager, el: *Element) bool {
    return self.display(el) == .none;
}

/// `display: contents`. On the root element it computes to block instead.
pub fn hasDisplayContents(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return self.generatesBox(el) == false;
}

/// Whether a block flow goes through el to its children, in its place.
pub noinline fn flowsThrough(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return self.generatesBox(el) == false;
}

/// Own property, not inherited; honors the UA hidden-element rules.
pub fn display(self: *StyleManager, el: *Element) Display {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .other;
    return self.visibilityProps(el).display;
}

/// The `display` the cascade gave el, for getComputedStyle.
pub fn displayKeyword(self: *StyleManager, el: *Element) DisplayKeyword {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .ua;
    return self.visibilityProps(el).keyword;
}

/// True when `el` generates an inline-level box: a plain `inline` box or an
/// atomic inline (`inline-block`, `inline-flex`, ...). Block containers,
/// tables and `display: contents` are false.
pub fn isInlineLevel(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return switch (self.visibilityProps(el).box) {
        .inline_level, .atomic_inline => true,
        else => false,
    };
}

/// Computed display:none coming only from inline style or an author stylesheet
/// rule — the UA stylesheet's hidden elements (<head>, <script>, [hidden], …)
/// are NOT counted, so document scaffolding is preserved. Used by the HTML
/// dump's "invisible" strip mode.
pub fn hasAuthorDisplayNone(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    const p = self.visibilityProps(el);
    // `inherit` too is an author's. A <noscript> computes to none whatever
    // the author set, see neverRendered
    return p.keyword != .ua and p.display == .none and (p.keyword == .none or neverRendered(el) == false);
}

/// Computed visibility:hidden, which inherits from the ancestors. Ignores
/// display:none: an ancestor with display:none means the element isn't
/// rendered, but its computed `visibility` still reflects inherited visibility.
pub fn hasVisibilityHiddenInherited(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return self.visibilityProps(el).visibility_hidden;
}

pub fn hasPointerEventsNone(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return self.visibilityProps(el).pointer_events_none;
}

/// Blink's VisibleToHitTestRequest, plus display:contents, which generates no
/// box to hit. Ignores display:none, which callers handle for the whole subtree.
pub fn isHitTestable(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return true;
    const p = self.visibilityProps(el);
    return !p.visibility_hidden and !p.pointer_events_none and self.generatesBox(el);
}

/// What Document.hitTest asks of every element in the point's band, from one
/// read of each memo: hasDisplayNone, isHitTestable, position, and what
/// LineCursor.Mode.of takes four calls to find.
pub const HitFacts = struct {
    display_none: bool = false,
    // isHitTestable
    hittable: bool = true,
    // display: contents: no box, so its children's box parent is its own
    contents: bool = false,
    // A flex row: its children with a box sit side by side (isFlexRowItem)
    row: bool = false,
    // It places its in-flow children (Alongside.grid)
    grid: bool = false,
    position: Position = .static,
    line: Line = .line,

    /// Paints above the flow, it and its subtree. display: contents has no
    /// box, so its position does nothing.
    pub fn positioned(self: HitFacts) bool {
        return self.position != .static and self.contents == false;
    }

    pub const Line = enum {
        block, // isBlockLevel
        cell, // isTableCell
        float, // placed by its parent's floats (layout.floatLeft)
        line,
    };
};

pub fn hitFacts(self: *StyleManager, el: *Element) HitFacts {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{};
    const visibility = self.visibilityProps(el);
    // On the root element it computes to block instead
    const contents = visibility.box == .contents and if (el.asNode().parentNode()) |parent| parent._type != .document else true;
    const in_flow = visibility.position.outOfFlow() == false and visibility.floated == false;
    return .{
        .display_none = visibility.display == .none,
        .hittable = !visibility.visibility_hidden and !visibility.pointer_events_none and contents == false,
        .contents = contents,
        .row = visibility.display == .flex and visibility.flex_column == false,
        .grid = visibility.display == .grid,
        .position = visibility.position,
        .line = if (visibility.floated and visibility.box != .contents) .float else switch (visibility.box) {
            .block_level, .table, .table_row, .table_row_group => if (in_flow) .block else .line,
            .table_cell => if (in_flow) .cell else .line,
            .inline_level, .atomic_inline, .contents => .line,
        },
    };
}

/// `el`'s z-index, which only a positioned box and a flex or grid item have:
/// callers check (HitFacts.positioned, isFlexOrGridItem). Document.hitTest reads it only for a hit, and the
/// boxes above one.
pub fn zIndex(self: *StyleManager, el: *Element) ZIndex {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .auto;
    if (self.z_index_rules == false and el._flags.has_inline_style == false) {
        return .auto;
    }
    return self.geometry.ownProp(self.arena.allocator(), el, "z_index", self.frame);
}

// When `el`, a box that isn't positioned, paints in its flow, and whether its
// subtree does with it. A block in an inline box is a block.
fn paintPhase(self: *StyleManager, el: *Element) struct { PaintOrder.Phase, bool } {
    const vis = self.visibilityProps(el);
    if (vis.item_of != .none) {
        return .{ .@"inline", true };
    }
    if (vis.floated) {
        return .{ .float, true };
    }
    return switch (vis.box) {
        .atomic_inline => .{ .@"inline", true },
        .inline_level => .{ .@"inline", el.getTag().isReplacedOrControl() },
        .contents => .{ .@"inline", false },
        .block_level, .table, .table_row, .table_row_group, .table_cell => .{ .block, false },
    };
}

// The phase of `el`'s own box.
fn ownPaintPhase(self: *StyleManager, el: *Element) PaintOrder.Phase {
    const phase, const is_unit = self.paintPhase(el);
    if (phase != .@"inline" or is_unit) {
        return phase;
    }
    var child = el.asNode().firstChild();
    while (child) |node| : (child = node.nextSibling()) {
        const child_el = node.is(Element) orelse continue;
        if (self.flowRole(child_el) == .block) {
            return .block;
        }
    }
    return phase;
}

/// What a box passes on to its subtree of where it paints (CSS 2.1 Appendix
/// E). A positioned box with a z-index makes a stacking context: everything
/// in its subtree paints inside it, ordered there, and the whole of it sits
/// at its z-index among its siblings in the enclosing one.
pub const Stacking = struct {
    // The contexts the subtree is in, outermost first (the root's isn't listed)
    contexts: []const PaintOrder.Context = &.{},
    // The nearest positioned box since the innermost context started: the
    // subtree paints above the flow, at its place
    anchor: ?*Element = null,
    // The box makes the innermost context
    root: bool = false,
    // The innermost box since then that the flow paints as a unit
    unit: ?*const PaintOrder.Unit = null,

    /// `el`'s, from its parent's. Reads the z-index of a positioned box,
    /// and allocates for one with a z-index.
    pub fn of(allocator: Allocator, above: Stacking, el: *Element, facts: HitFacts, style_manager: *StyleManager) !Stacking {
        if (facts.positioned() == false) {
            var unit = above.unit;
            if (facts.contents == false) {
                const phase, const is_unit = style_manager.paintPhase(el);
                if (is_unit) {
                    const own = try allocator.create(PaintOrder.Unit);
                    own.* = .{ .box = el, .phase = phase, .up = above.unit };
                    unit = own;
                }
            }
            return .{ .contexts = above.contexts, .anchor = above.anchor, .unit = unit };
        }
        const z = style_manager.zIndex(el);
        if (z == .auto) {
            return .{ .contexts = above.contexts, .anchor = el };
        }
        const contexts = try allocator.alloc(PaintOrder.Context, above.contexts.len + 1);
        @memcpy(contexts[0..above.contexts.len], above.contexts);
        // z-index: 0 shares auto's level, the flow sits between it and -1
        contexts[above.contexts.len] = .{ .box = el, .level = 2 * @as(i64, @backingInt(z)) };
        return .{ .contexts = contexts, .root = true };
    }

    /// Where `el`, the box this is the stacking of, itself paints
    pub fn order(self: Stacking, el: *Element, style_manager: *StyleManager) PaintOrder {
        // A context's own box paints at its bottom, under all it holds
        if (self.root) {
            return .{ .contexts = self.contexts, .level = std.math.minInt(i64), .box = el };
        }
        // So do a positioned box's and a unit's
        const at_bottom = if (self.unit) |unit| unit.box == el else self.anchor == el;
        return .{
            .contexts = self.contexts,
            .level = if (self.anchor == null) -1 else 0,
            .anchor = self.anchor,
            .unit = self.unit,
            .phase = if (at_bottom) .bottom else style_manager.ownPaintPhase(el),
            .box = el,
        };
    }
};

/// Where a box paints, as the level it has in each stacking context it's in,
/// from the root's in: see Stacking.
pub const PaintOrder = struct {
    contexts: []const Context,
    // In the innermost
    level: i64,
    // On level 0: the positioned box whose place in tree order it paints at
    anchor: ?*Element = null,
    // In the flow of the context or the anchor, see flowCovers
    unit: ?*const Unit = null,
    phase: Phase = .bottom,
    box: *Element,

    pub const Context = struct {
        box: ?*Element, // null: the box's own level
        level: i64,
    };

    /// What a flow paints, bottom first (Appendix E, steps 4, 5 and 7)
    pub const Phase = enum { bottom, block, float, @"inline" };

    /// A float, an inline-block, or a flex or grid item: its whole subtree
    /// paints in its own phase, ordered there. Only a positioned box in it
    /// escapes.
    pub const Unit = struct {
        box: *Element,
        phase: Phase,
        up: ?*const Unit, // the one it's in

        fn depth(self: Unit) usize {
            var n: usize = 0;
            var up = self.up;
            while (up) |unit| : (up = unit.up) {
                n += 1;
            }
            return n;
        }
    };

    /// Paints over `other`, the earlier of the two in tree order
    pub fn covers(self: PaintOrder, other: PaintOrder, frame: *const Frame) bool {
        var i: usize = 0;
        while (true) : (i += 1) {
            const mine = self.at(i);
            const theirs = other.at(i);
            if (mine.level != theirs.level) {
                return mine.level > theirs.level;
            }
            if (mine.box != null and mine.box == theirs.box) {
                // Inside the same context, the order in it decides
                continue;
            }
            if (mine.box == null and theirs.box == null and self.anchor == other.anchor) {
                return self.flowCovers(other, frame);
            }
            // On one level, the later in tree order paints on top. A box
            // above the flow paints at its anchor's place, which is earlier
            // than a positioned box (or context) in the anchor's subtree.
            if (mine.box != null) {
                return true;
            }
            const anchor = self.anchor orelse return true;
            const placed = theirs.box orelse other.anchor orelse return true;
            var up = placed.asNode().flatTreeParentElement(frame);
            while (up) |el| : (up = el.asNode().flatTreeParentElement(frame)) {
                if (el == anchor) {
                    return false;
                }
            }
            return true;
        }
    }

    // covers, for two boxes of one flow: the phases of what holds them in the
    // innermost unit they share decide
    fn flowCovers(self: PaintOrder, other: PaintOrder, frame: *const Frame) bool {
        var mine: Unit = .{ .box = self.box, .phase = self.phase, .up = self.unit };
        var theirs: Unit = .{ .box = other.box, .phase = other.phase, .up = other.unit };
        var my_depth = mine.depth();
        var their_depth = theirs.depth();
        while (my_depth > their_depth) : (my_depth -= 1) {
            mine = mine.up.?.*;
        }
        while (their_depth > my_depth) : (their_depth -= 1) {
            theirs = theirs.up.?.*;
        }
        while (mine.up) |my_up| {
            const their_up = theirs.up.?;
            if (my_up.box == their_up.box) {
                break;
            }
            mine = my_up.*;
            theirs = their_up.*;
        }

        if (@backingInt(mine.phase) >= @backingInt(theirs.phase)) {
            return true;
        }
        if (mine.phase != .block) {
            // A float under earlier inline content. Lines make room for
            // floats, but layout doesn't shorten them: the float is the one
            // that shows there.
            return true;
        }
        // A block in an inline box, which layout gives a box around it
        var up = mine.box.asNode().flatTreeParentElement(frame);
        while (up) |el| : (up = el.asNode().flatTreeParentElement(frame)) {
            if (el == theirs.box) {
                return true;
            }
        }
        // The block's own text is inline content too. Where in the block it
        // is isn't known here: all of the block counts. It makes room for a
        // float.
        return theirs.phase == .@"inline" and (mine.box.getTag().isReplacedOrControl() or hasOwnText(mine.box));
    }

    fn hasOwnText(el: *Element) bool {
        var child = el.asNode().firstChild();
        while (child) |node| : (child = node.nextSibling()) {
            const text = node.is(Node.CData.Text) orelse continue;
            if (isAllWhitespace(text.ownData()) == false) {
                return true;
            }
        }
        return false;
    }

    fn at(self: PaintOrder, i: usize) Context {
        return if (i < self.contexts.len) self.contexts[i] else .{ .box = null, .level = self.level };
    }
};

pub const ZIndex = enum(i32) {
    auto = std.math.minInt(i32),
    _,

    fn of(z: i64) ZIndex {
        return @fromBackingInt(@intCast(std.math.clamp(z, std.math.minInt(i32) + 1, std.math.maxInt(i32))));
    }
};

/// Computed text-transform, which inherits: the nearest of `el` and its
/// ancestors with its own value, else none.
pub fn textTransform(self: *StyleManager, el: *Element) TextTransform {
    self.assertOwns(el);
    var current: ?*Element = el;
    while (current) |elem| : (current = elem.parentElement()) {
        const own = self.ownTextTransform(elem);
        if (own != .inherit) {
            return own;
        }
    }
    return .none;
}

// The border-spacing of the table a row, a row group or the table itself is in
fn partSpacing(self: *StyleManager, part: *Element, comptime axis: Element.Axis) f64 {
    var el: ?*Element = part;
    for (0..3) |_| {
        const e = el orelse return 0;
        if (e.getTag() == .table) {
            const spacing = self.tableSpacing(e) orelse return 0;
            return if (axis == .width) spacing.width() else spacing.height();
        }
        el = e.parentElement();
    }
    return 0;
}

/// el's border-spacing and border-collapse, as inherited: its own or an ancestor's
pub fn borderSpacing(self: *StyleManager, el: *Element) struct { spacing: BorderSpacing, collapse: bool } {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{ .spacing = BorderSpacing.px(0, 0), .collapse = false };
    var spacing: ?BorderSpacing = null;
    var collapse: ?BorderCollapse = null;
    var current: ?*Element = el;
    while (current) |e| : (current = e.parentElement()) {
        const own: Text.Computed = if (!self.text.hasRules() and !e._flags.has_inline_style) blk: {
            // No style sheet declares it: only a table's own defaults
            var c: Text.Computed = .{};
            if (e.getTag() == .table) {
                Text.finish(&c, e, self.frame, &Priorities(Text.Declared).initFill(0));
            }
            break :blk c;
        } else self.text.ownProps(self.arena.allocator(), e, self.frame);
        if (spacing == null and own.border_spacing.set) spacing = own.border_spacing;
        if (collapse == null and own.border_collapse != .inherit) collapse = own.border_collapse;
        if (spacing != null and collapse != null) break;
    }
    return .{ .spacing = spacing orelse BorderSpacing.px(0, 0), .collapse = collapse == .collapse };
}

/// The spacing around and between a table's cells (border-spacing), null when
/// its borders collapse or there's none
pub fn tableSpacing(self: *StyleManager, table: *Element) ?BorderSpacing {
    const found = self.borderSpacing(table);
    if (found.collapse) return null;
    return if (found.spacing.across == 0 and found.spacing.down == 0) null else found.spacing;
}

/// `el`'s own cascaded text-transform; `.inherit` when it takes its parent's.
/// For tree walks that already know the parent's value.
pub fn ownTextTransform(self: *StyleManager, el: *Element) TextTransform {
    self.rebuildIfDirty() catch return .inherit;
    // Most pages declare no text-transform: skip the cascade and the memo.
    if (!self.text.hasRules() and !el._flags.has_inline_style) {
        return TextTransform.uaDefault(el.getTag()) orelse .inherit;
    }
    return self.text.ownProps(self.arena.allocator(), el, self.frame).text_transform;
}

/// The two parts of computed white-space: white-space-collapse and
/// text-wrap-mode.
pub fn whiteSpace(self: *StyleManager, el: *Element) text_measure.WhiteSpace {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{};
    return self.textWrap(el).whiteSpace();
}

/// For tree walks that already know the parent's value, this returns null
/// when it takes its parent value.
pub fn ownWhiteSpace(self: *StyleManager, el: *Element) ?text_measure.WhiteSpace {
    self.rebuildIfDirty() catch return null;
    if (self.text_wrap.hasRules() or el._flags.has_inline_style) {
        // Resolved: the parent's is memoized by now
        return self.textWrapProps(el).whiteSpace();
    }
    const ua = WhiteSpace.uaDefault(el.getTag()) orelse return null;
    const computed: TextWrap.Computed = .{ .white_space_collapse = ua.collapse, .text_wrap_mode = ua.wrap };
    return computed.whiteSpace();
}

// el's resolved white-space. Most pages declare none: then the UA's is found
// up the ancestors without the cascade, up to one with an inline style.
fn textWrap(self: *StyleManager, el: *Element) TextWrap.Computed {
    if (self.text_wrap.hasRules()) {
        return self.textWrapProps(el);
    }
    var own: TextWrap.Cascaded = .{};
    var current: ?*Element = el;
    while (current) |elem| : (current = elem.asNode().flatTreeParentElement(self.frame)) {
        const above: TextWrap.Cascaded = if (elem._flags.has_inline_style) blk: {
            // Resolved, so it ends the walk
            const p = self.textWrapProps(elem);
            break :blk .{ .text_wrap_mode = p.text_wrap_mode, .white_space_collapse = p.white_space_collapse };
        } else blk: {
            const ua = WhiteSpace.uaDefault(elem.getTag()) orelse continue;
            break :blk .{ .text_wrap_mode = ua.wrap, .white_space_collapse = ua.collapse };
        };
        if (own.white_space_collapse == .inherit) {
            own.white_space_collapse = above.white_space_collapse;
        }
        if (own.text_wrap_mode == .inherit) {
            own.text_wrap_mode = above.text_wrap_mode;
        }
        if (own.white_space_collapse != .inherit and own.text_wrap_mode != .inherit) {
            break;
        }
    }
    return .resolve(own, .{});
}

/// Whether el's computed `direction` is rtl.
pub fn isRtl(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return self.visibilityProps(el).rtl;
}

/// The axes along which `el` is a scroll container: its own computed overflow
/// on that axis is auto, scroll or overlay. No ancestor walk.
pub fn overflowAxes(self: *StyleManager, el: *Element) Element.ScrollAxes {
    self.rebuildIfDirty() catch return .{};
    const x, const y = self.geometry.ownPair(self.arena.allocator(), el, "overflow_x_scrolls", "overflow_y_scrolls", self.frame);
    return .{ .x = x, .y = y };
}

/// Whether a script can scroll `el`: its overflow on either axis is hidden,
/// auto, scroll or overlay (clip makes no scroll container). The other axis
/// then computes to auto or hidden (CSS Overflow 3), so it scrolls on both.
pub fn isScrollContainer(self: *StyleManager, el: *Element) bool {
    self.rebuildIfDirty() catch return false;
    const x, const y = self.geometry.ownPair(self.arena.allocator(), el, "overflow_x_couples", "overflow_y_couples", self.frame);
    return x or y;
}

/// The axes along which `el` keeps a scroll from chaining out of it: its own
/// computed overscroll-behavior on that axis is contain or none. No ancestor
/// walk.
pub fn overscrollContainAxes(self: *StyleManager, el: *Element) Element.ScrollAxes {
    self.rebuildIfDirty() catch return .{};
    const x, const y = self.geometry.ownPair(self.arena.allocator(), el, "overscroll_x_contains", "overscroll_y_contains", self.frame);
    return .{ .x = x, .y = y };
}

/// The axes along which the effective touch-action of `el`, its own
/// intersected with its ancestors', forbids a touch from panning.
pub fn touchPanBlockedAxes(self: *StyleManager, el: *Element) Element.ScrollAxes {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{};
    const p = self.touchActionProps(el);
    return .{ .x = p.pan_x_blocked, .y = p.pan_y_blocked };
}

/// Own computed width or height in px, from inline style, a sheet rule or a
/// presentational attribute. An auto width with an aspect ratio is the one
/// the ratio gives a declared height. Null when undeclared or when it needs
/// layout to resolve.
pub fn declaredSize(self: *StyleManager, el: *Element, comptime axis: Element.Axis) ?f64 {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;
    const allocator = self.arena.allocator();
    if (axis == .height) {
        const length = self.geometry.ownProp(allocator, el, "height", self.frame);
        return @max(0, length.resolve(self, el) orelse return null);
    }
    const length, const ratio = self.geometry.ownPair(allocator, el, "width", "aspect_ratio", self.frame);
    if (length.resolve(self, el)) |px| {
        return @max(0, px);
    }
    if (length.unit == .auto and ratio.isNone() == false) {
        const geometry = self.geometryProps(el);
        const height = @max(0, geometry.height.resolve(self, el) orelse return null);
        if (geometry.aspect_ratio_auto == false or self.borderBox(el) == false) {
            // Both sizes are of the box the ratio is
            return ratio.widthOf(height);
        }
        // Border-box sizes, a content-box ratio. A percentage padding isn't
        // read: the width would follow the containing block's.
        const vertical_edges = self.boxEdges(el, .height);
        const horizontal_edges = self.boxEdges(el, .width);
        const vertical = vertical_edges.padding.px + vertical_edges.border;
        const horizontal = horizontal_edges.padding.px + horizontal_edges.border;
        return ratio.widthOf(@max(0, height - vertical)) + horizontal;
    }
    return null;
}

pub const UsedAspectRatio = struct {
    ratio: Ratio,
    border_box: bool, // of the border box, else of the content box
};

/// el's aspect-ratio, or the one its width and height attributes map to
/// (see Geometry.finish).
pub fn aspectRatio(self: *StyleManager, el: *Element) ?UsedAspectRatio {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;
    // Read on every auto height: the one field, rarely set
    const ratio = self.geometry.ownProp(self.arena.allocator(), el, "aspect_ratio", self.frame);
    if (ratio.isNone()) {
        return null;
    }
    const auto = self.geometry.ownProp(self.arena.allocator(), el, "aspect_ratio_auto", self.frame);
    return .{ .ratio = ratio, .border_box = auto == false and self.borderBox(el) };
}

// Whether el's sizes are its border box's. An inherited box-sizing is found
// on each read, not kept in el's entry: a write to an ancestor drops that
// one's entry only. A loop: scripts nest boxes deeper than the stack.
// Out of line: boxEdges is hot, and only calls it for `inherit`.
noinline fn borderBox(self: *StyleManager, el: *Element) bool {
    var current = el;
    while (true) {
        const box_sizing = self.geometry.ownProp(self.arena.allocator(), current, "box_sizing", self.frame);
        if (box_sizing != .inherit) {
            return box_sizing == .border_box;
        }
        current = current.asNode().flatTreeParentElement(self.frame) orelse return false;
    }
}

/// Whether a replaced element's undeclared size on `axis` is its natural
/// one: a percentage width isn't, nor a height an aspect ratio gives.
pub fn takesNaturalSize(self: *StyleManager, el: *Element, comptime axis: Element.Axis) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return true;
    return switch (axis) {
        .width => self.geometry.ownProp(self.arena.allocator(), el, "width", self.frame).percentage() == null,
        .height => self.geometry.ownProp(self.arena.allocator(), el, "aspect_ratio", self.frame).isNone(),
    };
}

/// A root container's declared height. html's percentage is of the viewport,
/// body's of html's declared height (none if html has none).
pub fn rootHeight(self: *StyleManager, el: *Element) ?f64 {
    return self.rootLength(el, "height");
}

/// Like rootHeight, its min-height: 0 when it has none.
pub fn rootMinHeight(self: *StyleManager, el: *Element) f64 {
    return self.rootLength(el, "min_height") orelse 0;
}

fn rootLength(self: *StyleManager, el: *Element, comptime prop: []const u8) ?f64 {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;
    const length = self.geometry.ownProp(self.arena.allocator(), el, prop, self.frame);
    if (length.percentage()) |percent| {
        const base: f64 = switch (el.getTag()) {
            .html => @floatFromInt(self.getViewport().height),
            else => blk: {
                const html = el.asNode().parentNode().?.is(Element) orelse return null;
                break :blk self.rootHeight(html) orelse return null;
            },
        };
        return @max(0, percent.of(base));
    }
    return @max(0, length.resolve(self, el) orelse return null);
}

/// Like declaredSize, but only the inline style counts.
pub fn inlineSize(self: *StyleManager, el: *Element, comptime axis: Element.Axis) ?f64 {
    self.assertOwns(el);
    const length = @field(inlineDeclared(Geometry.Declared, el, self.frame).resolved(.any, .{ .style_manager = self, .el = el }), @tagName(axis)) orelse return null;
    return @max(0, length.resolve(self, el) orelse return null);
}

pub const WidthSizing = union(enum) {
    fixed: f64, // A resolved length
    percent: Percent, // Of the containing block
    fill, // The containing block's width
    grow, // A flex item that grows
    shrink, // Shrink-to-fit its content, no wider than the space it has
    intrinsic, // min-, max- or fit-content: its content's width, whatever the space
    contents, // display: contents  generates no box
};

pub fn widthSizing(self: *StyleManager, el: *Element) WidthSizing {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .shrink;

    const vis = self.visibilityProps(el);
    if (vis.box == .contents) {
        return .contents;
    }

    const width = self.geometry.ownProp(self.arena.allocator(), el, "width", self.frame);
    if (width.percentage()) |percent| {
        return .{ .percent = percent };
    }
    if (width.resolve(self, el)) |px| {
        return .{ .fixed = @max(0, px) };
    }
    if (width.unit == .content) {
        return .intrinsic;
    }
    if (vis.position.outOfFlow()) {
        // Pinned on both sides, it stretches between them (CSS 2 §10.3.7).
        // It's blockified, so an inline box does too; a table and a
        // replaced box keep their own width.
        const left, const right = self.geometry.ownPair(self.arena.allocator(), el, "left", "right", self.frame);
        if (vis.box == .table or el.getTag().isReplacedOrControl() or left.unit == .auto or right.unit == .auto) {
            return .shrink;
        }
        return .fill;
    }
    // A row fills its table; the table and its cells shrink to their content
    if ((vis.box != .block_level and vis.box != .table_row and vis.box != .table_row_group) or el.getTag().isReplacedOrControl() or vis.floated) {
        return .shrink;
    }
    if (vis.item_of != .row) {
        // Block, grid and column-flex containers stretch their children
        return .fill;
    }
    return if (self.geometry.ownProp(self.arena.allocator(), el, "flex_grow", self.frame)) .grow else .shrink;
}

/// An in-flow child of a row flex container: one of the row's flex items.
pub fn isFlexRowItem(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    const vis = self.visibilityProps(el);
    return vis.item_of == .row and vis.position.outOfFlow() == false;
}

pub fn isFlexOrGridItem(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return self.visibilityProps(el).item_of != .none;
}

/// A flex row that collects its items into multiple lines.
pub fn flexWraps(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    const row = self.visibilityProps(el);
    return row.display == .flex and !row.flex_column and row.flex_wrap;
}

/// The wrapping flex row that puts el's children on its lines: el itself, or
/// the box parent of a display: contents el.
pub fn wrappingRow(self: *StyleManager, el: *Element) ?*Element {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;
    const props = self.visibilityProps(el);
    if (props.display == .flex) {
        return if (!props.flex_column and props.flex_wrap) el else null;
    }
    if (boxGenerated(el, props)) {
        return null;
    }
    const row = self.boxParent(el) orelse return null;
    return if (self.flexWraps(row)) row else null;
}

/// A flex item's flex-basis: its size on the main axis before it flexes.
pub const FlexBasis = union(enum) {
    // Its width or height
    auto,
    // Its content's size, whatever its width or height
    content,
    px: f64,
    percent: Percent,
};

pub fn flexBasis(self: *StyleManager, el: *Element) FlexBasis {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .auto;
    const zero, const sized = self.geometry.ownPair(self.arena.allocator(), el, "flex_zero_basis", "flex_sized_basis", self.frame);
    if (zero) {
        return .{ .px = 0 };
    }
    if (sized == false) {
        return .auto;
    }
    const basis = self.grid.ownProp(self.arena.allocator(), el, "flex_basis", self.frame);
    if (basis.percentage()) |percent| {
        return .{ .percent = percent };
    }
    if (basis.resolve(self, el)) |px| {
        // a calc() can go below 0, a basis can't
        return .{ .px = @max(0, px) };
    }
    return if (basis.unit == .content) .content else .auto;
}

/// Whether items can be placed in another order than their source's: a rule or a
/// style attribute declared an `order`, or a grid item's place (see
/// layout.hasOrder).
/// False on most pages. As of the last rebuild: an invalidation asks, and
/// mustn't start one (see LayoutMemo.boxesMoved).
pub fn mayOrder(self: *const StyleManager) bool {
    return self.order_rules or self.place_rules or self.frame.page.inline_order;
}

/// mayOrder, for a flex container's items: only `order` moves those
pub fn mayOrderFlex(self: *const StyleManager) bool {
    return self.order_rules or self.frame.page.inline_order;
}

/// A flex or grid item's order.
pub fn itemOrder(self: *StyleManager, el: *Element) i32 {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return 0;
    if (self.order_rules == false and el._flags.has_inline_style == false) {
        return 0;
    }
    return self.grid.ownProp(self.arena.allocator(), el, "order", self.frame);
}

fn reorders(id: properties.Id) bool {
    return switch (id) {
        .order, .grid, .@"grid-template", .@"grid-template-columns", .@"grid-template-areas", .@"grid-template-rows", .@"grid-auto-rows", .@"grid-auto-flow" => true,
        .@"grid-area", .@"grid-row", .@"grid-row-start", .@"grid-row-end", .@"grid-column", .@"grid-column-start", .@"grid-column-end" => true,
        else => false,
    };
}

/// Whether a declaration block's text can declare what `reorders` lists: the
/// word order, not a part of another one (border-top), or a grid property other
/// than its columns' and its gaps.
pub fn declaresOrder(text: []const u8) bool {
    var grid_from: usize = 0;
    if (std.ascii.findIgnoreCase(text, "auto-fit") != null) {
        return true;
    }
    while (std.ascii.findIgnoreCasePos(text, grid_from, "grid")) |at| : (grid_from = at + 4) {
        const rest = std.mem.trimStart(u8, text[at + 4 ..], &std.ascii.whitespace);
        if (std.mem.startsWith(u8, rest, ":")) {
            return true;
        }
        if (std.mem.startsWith(u8, rest, "-") == false) {
            continue;
        }
        for ([_][]const u8{ "-template-columns", "-auto-columns", "-gap", "-row-gap", "-column-gap" }) |other| {
            if (std.ascii.startsWithIgnoreCase(rest, other)) break;
        } else return true;
    }
    var from: usize = 0;
    while (std.ascii.findIgnoreCasePos(text, from, "order")) |at| : (from = at + 5) {
        if (at == 0) {
            return true;
        }
        const before = text[at - 1];
        if (std.ascii.isAlphanumeric(before) == false and before != '-' and before != '_') {
            return true;
        }
    }
    return false;
}

pub fn itemGrows(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return self.geometry.ownProp(self.arena.allocator(), el, "flex_grow", self.frame);
}

/// A flex item's flex-grow: how much of its line's free space it takes
/// against the other items'.
pub fn flexGrowFactor(self: *StyleManager, el: *Element) f64 {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return 0;
    return self.grid.ownProp(self.arena.allocator(), el, "flex_grow", self.frame).value();
}

/// A flex item's flex-shrink: with its base size, how much of its line's
/// overflow it gives up against the other items'.
pub fn flexShrinkFactor(self: *StyleManager, el: *Element) f64 {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return 1;
    return self.grid.ownProp(self.arena.allocator(), el, "flex_shrink", self.frame).value();
}

pub fn flexShrinks(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return self.geometry.ownProp(self.arena.allocator(), el, "flex_no_shrink", self.frame) == false;
}

/// The left and right margins together. A percentage resolves against the
/// containing block's width.
pub fn inlineMargins(self: *StyleManager, el: *Element, containing_width: ?f64) f64 {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return 0;
    const left, const right = self.geometry.ownPair(self.arena.allocator(), el, "margin_left", "margin_right", self.frame);
    return self.inlineSum(el, left, right, containing_width);
}

/// The left and right offsets of a positioned box, 0 for one in flow. A
/// percentage resolves against the containing block's width.
pub fn inlineInsets(self: *StyleManager, el: *Element, containing_width: f64) f64 {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return 0;
    if (self.visibilityProps(el).position.outOfFlow() == false) {
        return 0;
    }
    const left, const right = self.geometry.ownPair(self.arena.allocator(), el, "left", "right", self.frame);
    return self.inlineSum(el, left, right, containing_width);
}

// A left and right length together, in px. A percentage resolves against
// the containing block's width (0 when it isn't known); auto and values
// that need layout are 0.
fn inlineSum(self: *StyleManager, el: *Element, left: Length, right: Length, containing_width: ?f64) f64 {
    var total: f64 = 0;
    for ([_]Length{ left, right }) |length| {
        total += length.resolve(self, el) orelse
            if (length.percentage()) |percent| (if (containing_width) |width| percent.of(width) else 0) else 0;
    }
    return total;
}

/// What separates el's content box from its border box on an axis: the
/// padding and the borders on its two sides together, and which of the two
/// boxes a declared size is. A percentage is of the containing block's
/// width, on both axes.
pub const BoxEdges = struct {
    padding: Percent = .{ .fraction = 0 },
    border: f64 = 0,
    border_box: bool = false,
    // Of the padding, what a declared size holds whatever box-sizing says: a
    // table's border-spacing round its cells
    inside: f64 = 0,
};

pub fn boxEdges(self: *StyleManager, el: *Element, comptime axis: Element.Axis) BoxEdges {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{};
    const geometry = self.geometryProps(el);
    const start, const end = switch (axis) {
        .width => .{ geometry.padding_left, geometry.padding_right },
        .height => .{ geometry.padding_top, geometry.padding_bottom },
    };
    const border = if (geometry.bordered) self.ownBorders(el, axis) else 0;
    // A table's border-spacing goes round its cells too, inside its declared
    // width (Chrome's tables size their border box)
    const around: f64 = if (el.getTag() == .table) self.partSpacing(el, axis) else 0;
    if (start.isNone() and end.isNone() and border == 0 and around == 0) {
        // box-sizing only matters to a box with padding or a border
        return .{};
    }
    var edges: BoxEdges = .{ .border = border, .border_box = if (geometry.box_sizing == .inherit) self.borderBox(el) else geometry.box_sizing == .border_box, .inside = around * 2 };
    edges.padding.px += around * 2;
    for ([_]Length{ start, end }) |length| {
        if (length.percentage()) |percent| {
            // A negative padding is invalid, a calc() below 0 is 0: the
            // sum is clamped where the percentage resolves
            edges.padding.fraction += percent.fraction;
            edges.padding.px += percent.px;
        } else {
            edges.padding.px += @max(0, length.resolve(self, el) orelse 0);
        }
    }
    return edges;
}

/// The used width of el's border on a side
pub inline fn borderWidth(self: *StyleManager, el: *Element, comptime side: Side) f64 {
    return if (self.isBordered(el)) self.ownBorder(el, side) else 0;
}

noinline fn ownBorder(self: *StyleManager, el: *Element, comptime side: Side) f64 {
    return self.boxBorder(el, self.borderOn(el, self.border.ownProps(self.arena.allocator(), el, self.frame), side));
}

/// el's borders on an axis's two sides together
pub inline fn borderSum(self: *StyleManager, el: *Element, comptime axis: Element.Axis) f64 {
    return if (self.isBordered(el)) self.ownBorders(el, axis) else 0;
}

noinline fn ownBorders(self: *StyleManager, el: *Element, comptime axis: Element.Axis) f64 {
    const own = self.border.ownProps(self.arena.allocator(), el, self.frame);
    return self.boxBorder(el, switch (axis) {
        .width => self.borderOn(el, own, .left) + self.borderOn(el, own, .right),
        .height => self.borderOn(el, own, .top) + self.borderOn(el, own, .bottom),
    });
}

// `width`, or 0 for a box that takes no borders: display: contents has no
// box, and a table's rows and row groups only have any when they collapse.
fn boxBorder(self: *StyleManager, el: *Element, width: f64) f64 {
    if (width == 0) {
        return 0;
    }
    return switch (self.visibilityProps(el).box) {
        .contents => if (self.generatesBox(el)) width else 0,
        .table_row, .table_row_group => if (self.takesMargins(el)) width else 0,
        else => width,
    };
}

inline fn isBordered(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    if (self.mayHaveBorder(el) == false) {
        return false;
    }
    return self.geometry.ownProp(self.arena.allocator(), el, "bordered", self.frame);
}

inline fn mayHaveBorder(self: *const StyleManager, el: *const Element) bool {
    return el._flags.has_inline_border or self.border.has_rules or mayHaveUaBorder(el);
}

// What Geometry.Computed.bordered holds
fn hasBorderStyle(self: *StyleManager, el: *Element) bool {
    if (self.mayHaveBorder(el) == false) {
        return false;
    }
    return Border.isReset(self.border.ownProps(self.arena.allocator(), el, self.frame)) == false;
}

fn borderOn(self: *StyleManager, el: *Element, own: Border.Computed, comptime side: Side) f64 {
    if (@field(own, @tagName(side) ++ "_style") != .line) {
        return 0;
    }
    const px = @field(own, @tagName(side) ++ "_width").resolve(self, el) orelse return 0;
    // Whole pixels, and a line at least one wide (CSS Values 4 §6.2, "snap
    // a length as a border width")
    return if (px <= 0) 0 else @max(1, @floor(px));
}

/// el's padding and border on an axis's start side (left, top): together,
/// how far its content box sits inside its border box. A percentage is of
/// the containing block's width, on both axes.
pub const StartEdge = struct {
    padding: Percent = .{ .fraction = 0 },
    border: f64 = 0,
};

pub fn startEdge(self: *StyleManager, el: *Element, comptime axis: Element.Axis) StartEdge {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{};
    const field = switch (axis) {
        .width => "padding_left",
        .height => "padding_top",
    };
    // One read: a position walk asks for every box it passes
    const start, const bordered = self.geometry.ownPair(self.arena.allocator(), el, field, "bordered", self.frame);
    const border = if (bordered) self.ownBorder(el, if (axis == .width) .left else .top) else 0;
    // A table's border-spacing before its first cells (see boxEdges)
    const around: f64 = if (el.getTag() == .table) self.partSpacing(el, axis) else 0;
    if (start.isNone()) {
        return .{ .padding = .{ .fraction = 0, .px = around }, .border = border };
    }
    if (start.percentage()) |percent| {
        return .{ .padding = .{ .fraction = percent.fraction, .px = percent.px + around }, .border = border };
    }
    return .{ .padding = .{ .fraction = 0, .px = @max(0, start.resolve(self, el) orelse 0) + around }, .border = border };
}

/// One of el's margins. A length's percentage is of the containing block's
/// width; auto takes the free space on its side.
pub const Margin = union(enum) {
    auto,
    length: Percent,
};

pub fn margin(self: *StyleManager, el: *Element, comptime side: Side) Margin {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{ .length = .{ .fraction = 0 } };
    // One value: a position walk reads this for every box it passes
    const length = self.geometry.ownProp(self.arena.allocator(), el, "margin_" ++ @tagName(side), self.frame);
    if (length.unit == .auto) {
        return .auto;
    }
    if (length.percentage()) |percent| {
        return .{ .length = percent };
    }
    return .{ .length = .{ .fraction = 0, .px = length.resolve(self, el) orelse 0 } };
}

/// How many of el's left and right margins are auto: none on a box that
/// takes no margins (display: contents, a table's cell, row or row group).
pub fn autoMargins(self: *StyleManager, el: *Element) u2 {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return 0;
    if (self.takesMargins(el) == false) {
        return 0;
    }
    const left, const right = self.geometry.ownPair(self.arena.allocator(), el, "margin_left", "margin_right", self.frame);
    return @as(u2, @intFromBool(left.unit == .auto)) + @intFromBool(right.unit == .auto);
}

/// el's top and bottom margins, from one read: a flow walk asks for every
/// child. An auto one is 0 (layout.Anchor handles a positioned box's), and so
/// are both on a plain inline box, whose margins don't move its line (CSS 2
/// §10.6.1), or a box that takes no margins.
pub fn blockMargins(self: *StyleManager, el: *Element) [2]Percent {
    self.assertOwns(el);
    const none: [2]Percent = .{ .{ .fraction = 0 }, .{ .fraction = 0 } };
    self.rebuildIfDirty() catch return none;
    const top, const bottom = self.geometry.ownPair(self.arena.allocator(), el, "margin_top", "margin_bottom", self.frame);
    if (top.isNone() and bottom.isNone()) {
        return none;
    }
    if (self.visibilityProps(el).box == .inline_level and el.getTag().isReplacedOrControl() == false) {
        return none;
    }
    if (self.takesMargins(el) == false) {
        return none;
    }
    var result = none;
    for ([_]Length{ top, bottom }, &result) |length, *side| {
        if (length.unit == .auto) {
            continue;
        }
        side.* = length.percentage() orelse .{ .fraction = 0, .px = length.resolve(self, el) orelse 0 };
    }
    return result;
}

const SelfAlignment = enum(u3) {
    auto,
    stretch,
    start, // and what isn't modelled: baseline
    center,
    end,
    // Like start when the item is larger than its container
    safe_center,
    safe_end,

    const keywords: std.StaticStringMapWithEql(SelfAlignment, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
        .{ "auto", .auto },
        .{ "normal", .stretch },
        .{ "stretch", .stretch },
        .{ "legacy", .stretch },
        .{ "center", .center },
        .{ "end", .end },
        .{ "flex-end", .end },
        .{ "self-end", .end },
    });

    fn parse(value: []const u8) SelfAlignment {
        var it = std.mem.tokenizeAny(u8, value, &std.ascii.whitespace);
        var keyword = it.next() orelse return .start;
        const safe = std.ascii.eqlIgnoreCase(keyword, "safe");
        if (safe or std.ascii.eqlIgnoreCase(keyword, "unsafe")) {
            keyword = it.next() orelse return .start;
        }
        const alignment = keywords.get(keyword) orelse return .start;
        if (safe) {
            return switch (alignment) {
                .center => .safe_center,
                .end => .safe_end,
                else => alignment,
            };
        }
        return alignment;
    }
};

// A place-* shorthand's two values, the block axis's first: one alone is both
fn placeParts(value: []const u8) [2][]const u8 {
    var it = std.mem.tokenizeAny(u8, value, &std.ascii.whitespace);
    while (it.next()) |token| {
        for ([_][]const u8{ "safe", "unsafe", "first", "last" }) |modifier| {
            if (std.ascii.eqlIgnoreCase(token, modifier)) break;
        } else {
            const rest = std.mem.trim(u8, value[it.index..], &std.ascii.whitespace);
            return .{ value[0..it.index], if (rest.len == 0) value[0..it.index] else rest };
        }
    }
    return .{ value, value };
}

/// justify-self or justify-items: SelfAlignment, and the sides that only
/// exist across.
const InlineAlignment = packed struct(u5) {
    to: To,
    // Like start when the item is larger than its area
    safe: bool = false,

    const To = enum(u4) { auto, stretch, start, center, end, self_start, self_end, left, right };

    const keywords: std.StaticStringMapWithEql(To, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
        .{ "auto", .auto },
        .{ "normal", .stretch },
        .{ "stretch", .stretch },
        .{ "center", .center },
        .{ "end", .end },
        .{ "flex-end", .end },
        .{ "self-start", .self_start },
        .{ "self-end", .self_end },
        .{ "left", .left },
        .{ "right", .right },
        // `last baseline`, which isn't modelled
        .{ "last", .end },
    });

    fn parse(value: []const u8) InlineAlignment {
        var it = std.mem.tokenizeAny(u8, value, &std.ascii.whitespace);
        var keyword = it.next() orelse return .{ .to = .start };
        const safe = std.ascii.eqlIgnoreCase(keyword, "safe");
        if (safe or std.ascii.eqlIgnoreCase(keyword, "unsafe")) {
            keyword = it.next() orelse return .{ .to = .start };
        }
        if (std.ascii.eqlIgnoreCase(keyword, "legacy")) {
            // Alone, or with left, right or center
            keyword = it.next() orelse "normal";
        }
        return .{ .to = keywords.get(keyword) orelse .start, .safe = safe };
    }

    // Whether the item is as wide as its content, not its area
    fn fits(self: InlineAlignment) bool {
        return self.to != .stretch and self.to != .auto;
    }
};

/// Where a flex row, or a grid's area, puts one of its items on the cross axis,
/// when it isn't at the top (see layout.crossShift).
pub const CrossPlace = struct {
    row: *Element, // its box parent
    wraps: bool,
    // The fraction of the free space above the item
    above: f64,
    // Not when there's none: the item overflows at the bottom only
    safe: bool,
};

/// Null for one at the top, or that isn't a flex row's or a grid's child.
pub fn crossPlace(self: *StyleManager, el: *Element) ?CrossPlace {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;
    const own = self.visibilityProps(el);
    if (own.item_of == .none or own.box == .contents or own.display == .none) {
        return null;
    }
    const row = self.boxParent(el) orelse return null;
    const row_props = self.visibilityProps(row);
    if (own.item_of != .row and (row_props.display != .grid or own.position.outOfFlow())) {
        return null;
    }
    if (own.position.outOfFlow() == false) {
        // An auto margin takes the free space before the alignment does
        const top, const bottom = self.geometry.ownPair(self.arena.allocator(), el, "margin_top", "margin_bottom", self.frame);
        if (top.unit == .auto or bottom.unit == .auto) {
            if (top.unit != .auto) {
                return null;
            }
            return .{ .row = row, .wraps = row_props.flex_wrap, .above = if (bottom.unit == .auto) 0.5 else 1, .safe = true };
        }
    }
    const alignment = if (own.align_self == .auto) row_props.align_items else own.align_self;
    return .{
        .row = row,
        .wraps = row_props.flex_wrap,
        .above = switch (alignment) {
            .auto, .stretch, .start => return null,
            .center, .safe_center => 0.5,
            .end, .safe_end => 1,
        },
        .safe = alignment == .safe_center or alignment == .safe_end,
    };
}

/// What el's box parent makes of its height when el is one of its flex
/// items: a column sizes its items together (layout.sizeColumn), a row
/// stretches one to its height and a wrapping row to its line's, by
/// align-self (auto: the row's align-items), unless an auto top or bottom
/// margin takes the free space. Every boxHeight asks (see setFlexHeight):
/// the parent's props come first, and el's only for a flex container's child.
pub const FlexHeight = enum(u8) {
    // Not asked yet (see CachedHeights)
    unknown,
    none,
    column,
    row,
    line,
    // A grid's item, which stretches to its area
    cell,
    // or is a percentage of it
    cell_percent,
    // A table's cell, as tall as its row
    table_cell,

    // Whether its height is its own, or what sizes it caches it: the ones from
    // `line` on are finished when they're read (see layout.boxHeight)
    pub inline fn isNatural(self: FlexHeight) bool {
        return @backingInt(self) < @backingInt(FlexHeight.line);
    }

    pub fn inCell(self: FlexHeight) bool {
        return self == .cell or self == .cell_percent;
    }
};

pub fn flexHeight(self: *StyleManager, el: *Element) FlexHeight {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .none;
    // boxParent, keeping the props it reads
    var next = el.asNode().flatTreeParentElement(self.frame);
    const row_props = while (next) |p| : (next = p.asNode().flatTreeParentElement(self.frame)) {
        const props = self.visibilityProps(p);
        if (boxGenerated(p, props)) {
            break props;
        }
    } else return .none;
    const own = self.visibilityProps(el);
    if (row_props.display != .flex and row_props.display != .grid) {
        const in_flow = own.position.outOfFlow() == false and own.floated == false;
        return if (own.box == .table_cell and in_flow) .table_cell else .none;
    }
    if (own.position.outOfFlow() or own.box == .contents or own.display == .none) {
        return .none;
    }
    if (row_props.display == .grid) {
        const height = self.geometry.ownProp(self.arena.allocator(), el, "height", self.frame);
        if (height.percentage() != null) {
            return .cell_percent;
        }
        if (height.unit != .auto) {
            return .none;
        }
    } else if (row_props.flex_column) {
        return .column;
    }
    const stretches = switch (own.align_self) {
        .auto => row_props.align_items == .stretch,
        .stretch => true,
        else => false,
    };
    if (stretches == false) {
        return .none;
    }
    const top, const bottom = self.geometry.ownPair(self.arena.allocator(), el, "margin_top", "margin_bottom", self.frame);
    if (top.unit == .auto or bottom.unit == .auto) {
        return .none;
    }
    if (row_props.display == .grid) {
        return if (self.keepsNaturalHeight(el)) .none else .cell;
    }
    return if (row_props.flex_wrap) .line else .row;
}

// Whether a grid's area doesn't stretch el (CSS Grid 1 §6.2): one with a ratio,
// or replaced. TODO: `stretch` itself does.
fn keepsNaturalHeight(self: *StyleManager, el: *Element) bool {
    const tag = el.getTag();
    return (tag.isReplacedOrControl() and tag != .button) or self.aspectRatio(el) != null;
}

/// A percentage height, of the containing block's when that's definite
/// (see layout.definiteHeight)
pub fn heightPercent(self: *StyleManager, el: *Element) ?Percent {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;
    return self.geometry.ownProp(self.arena.allocator(), el, "height", self.frame).percentage();
}

/// What places a flex row's free space.
pub const FlexRow = struct {
    wraps: bool,
    justify: Justify, // never start, end, left or right
    // Its items go from its right edge to its left one: direction: rtl or
    // row-reverse, but not both
    reversed: bool,
};

pub fn flexRow(self: *StyleManager, el: *Element) ?FlexRow {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;
    const visibility = self.visibilityProps(el);
    if (visibility.display != .flex or visibility.flex_column) {
        return null;
    }
    const reverse = visibility.flex_reverse;
    const reversed = visibility.rtl != reverse;
    return .{
        .wraps = visibility.flex_wrap,
        .justify = switch (visibility.justify) {
            .start => if (reverse) .flex_end else .flex_start,
            .end => if (reverse) .flex_start else .flex_end,
            .left => if (reversed) .flex_end else .flex_start,
            .right => if (reversed) .flex_start else .flex_end,
            else => |justify| justify,
        },
        .reversed = reversed,
    };
}

/// What places a flex column's free space, when its items' auto margins
/// don't take it (see layout.mainShift). Null for a box that isn't one.
pub fn flexColumnJustify(self: *StyleManager, el: *Element) ?Justify {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;
    const visibility = self.visibilityProps(el);
    if (visibility.display != .flex or visibility.flex_column == false) {
        return null;
    }
    return switch (visibility.justify) {
        // left and right aren't on this axis: they're start
        .start, .left, .right => .flex_start,
        .end => .flex_end,
        else => |justify| justify,
    };
}

pub const AutoBlockMargins = struct {
    top: bool = false,
    bottom: bool = false,

    pub fn count(self: AutoBlockMargins) f64 {
        return @floatFromInt(@as(u2, @intFromBool(self.top)) + @intFromBool(self.bottom));
    }
};

/// Which of el's top and bottom margins are auto: in a flex column, they
/// take its free space (see layout.mainShift).
pub fn autoBlockMargins(self: *StyleManager, el: *Element) AutoBlockMargins {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{};
    if (self.takesMargins(el) == false) {
        return .{};
    }
    const top, const bottom = self.geometry.ownPair(self.arena.allocator(), el, "margin_top", "margin_bottom", self.frame);
    return .{ .top = top.unit == .auto, .bottom = bottom.unit == .auto };
}

/// el's left and right margins together: what it takes on its line beyond
/// its width, an auto one 0. Like margin, from one read: a line walk asks for
/// every sibling.
pub fn inlineMarginSum(self: *StyleManager, el: *Element) Percent {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{ .fraction = 0 };
    const left, const right = self.geometry.ownPair(self.arena.allocator(), el, "margin_left", "margin_right", self.frame);
    var sum: Percent = .{ .fraction = 0 };
    if (left.isNone() and right.isNone()) {
        return sum;
    }
    for ([_]Length{ left, right }) |length| {
        if (length.percentage()) |percent| {
            sum.fraction += percent.fraction;
            sum.px += percent.px;
        } else {
            sum.px += length.resolve(self, el) orelse 0;
        }
    }
    return sum;
}

/// The nearest element to el that generates a box, or `el` itself it it does
pub fn boxElement(self: *StyleManager, el: *Element) ?*Element {
    self.assertOwns(el);
    if (self.generatesBox(el)) {
        return el;
    }
    return self.boxParent(el);
}

/// The nearest ancestor that generates a box
pub fn boxParent(self: *StyleManager, el: *Element) ?*Element {
    var parent = el.asNode().flatTreeParentElement(self.frame);
    while (parent) |p| : (parent = p.asNode().flatTreeParentElement(self.frame)) {
        if (self.generatesBox(p)) {
            return p;
        }
    }
    return null;
}

pub fn generatesBox(self: *StyleManager, el: *Element) bool {
    return boxGenerated(el, self.visibilityProps(el));
}

fn boxGenerated(el: *Element, props: Visibility.Computed) bool {
    if (props.box != .contents) {
        return true;
    }
    const parent = el.asNode().parentNode() orelse return false;
    // if we're at the root, and we have `display: contents`, we still force a block
    return parent._type == .document;
}

/// The nearest ancestor whose width el's percentages and fill resolve
/// against; null for the viewport. A plain inline box is skipped: a block
/// inside a span sizes off the block around the span. An absolutely
/// positioned box sizes off its nearest positioned ancestor, a fixed one
/// off the viewport.
pub fn containingBlock(self: *StyleManager, el: *Element) ?*Element {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return self.boxParent(el);
    switch (self.visibilityProps(el).position) {
        .fixed => return null,
        .absolute => {
            var current = self.boxParent(el);
            while (current) |c| : (current = self.boxParent(c)) {
                if (self.visibilityProps(c).position != .static) {
                    return c;
                }
            }
            return null;
        },
        .static, .relative, .sticky => {},
    }
    return self.blockContainer(self.boxParent(el) orelse return null);
}

/// el, if it's a block container (anything but a plain inline box), else
/// its containing block. Text in el wraps at this box's width.
pub fn blockContainer(self: *StyleManager, el: *Element) ?*Element {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return el;
    var current: ?*Element = el;
    while (current) |c| : (current = self.boxParent(c)) {
        if (self.plainInline(c) == false) {
            return c;
        }
    }
    return null;
}

/// A plain inline box, like <span> or <b>: text runs through it on the same
/// line, with no box boundary of its own.
pub fn isPlainInline(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return self.plainInline(el);
}

fn plainInline(self: *StyleManager, el: *Element) bool {
    const vis = self.visibilityProps(el);
    if (vis.box != .inline_level or el.getTag().isReplacedOrControl()) {
        return false;
    }
    // Floats and out-of-flow boxes are blockified (flex and grid items
    // already are, see Visibility.Computed.resolve)
    return vis.position.outOfFlow() == false and vis.floated == false;
}

/// The children lay out side by side: a flex row, a grid or a table row.
/// Elsewhere block children stack and only inline-level ones share a line.
pub fn laysOutInRow(self: *StyleManager, el: *Element) bool {
    return switch (self.childFlow(el)) {
        .block, .in_grid => false,
        .row, .grid => true,
    };
}

pub const ChildFlow = enum {
    // blocks stack, line-level boxes share a line
    block,
    // every child on one line: a flex row, a table row
    row,
    // a grid's items fill its columns, then wrap onto the next row
    grid,
    // none: a display: contents child of a grid, whose children are in its rows
    in_grid,
};

/// Whether el's text wraps at el's own width: anything but an inline box,
/// whose text wraps with its line (see layout.contentHeight).
pub fn wrapsOwnText(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return switch (self.visibilityProps(el).box) {
        .inline_level, .contents => false,
        .atomic_inline, .block_level, .table, .table_row, .table_row_group, .table_cell => true,
    };
}

/// How el lays its children out (see layout.Flow).
// Inline: Flow.of and contentWidth read it for every box, and LLVM stops
// inlining it once contentsFlow is called from it (flex +0.4%)
pub inline fn childFlow(self: *StyleManager, el: *Element) ChildFlow {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .block;
    const vis = self.visibilityProps(el);
    return switch (vis.display) {
        .flex => if (vis.flex_column) .block else .row,
        .grid => switch (self.gridFlow(el)) {
            .stack => .block,
            .wrap => .grid,
        },
        else => switch (vis.box) {
            .table_row => .row,
            .contents => self.contentsFlow(el),
            else => .block,
        },
    };
}

// A display: contents element's ChildFlow, from its box parent's
noinline fn contentsFlow(self: *StyleManager, el: *Element) ChildFlow {
    const parent = self.boxParent(el) orelse return .block;
    const vis = self.visibilityProps(parent);
    if (vis.display == .flex and vis.flex_column == false) {
        return .row;
    }
    return if (vis.display == .grid) .in_grid else .block;
}

const GridFlow = enum {
    // one column: the items stack, like blocks
    stack,
    // the items fill the columns, then wrap onto the next row (see
    // layout.Flow). grid-auto-flow: column is this too, with a column for each
    // item. TODO: its rows, when grid-template-rows has several.
    wrap,
};

/// The grid whose columns size el, an in-flow item: a wrapping one
/// (ChildFlow.grid), or one with a single column that declares its size.
pub fn gridOf(self: *StyleManager, el: *Element) ?*Element {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;
    // Most boxes aren't an item: before looking for the grid
    const vis = self.visibilityProps(el);
    if (vis.item_of != .other or vis.position.outOfFlow()) {
        return null;
    }
    const grid = self.boxParent(el) orelse return null;
    if (self.visibilityProps(grid).display != .grid) {
        return null;
    }
    return switch (self.gridFlow(grid)) {
        .wrap => grid,
        .stack => if (self.gridTracks(grid).sized) grid else null,
    };
}

pub fn gridItemFits(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    // Every block in normal flow asks: most aren't a grid's or a flex column's
    const vis = self.visibilityProps(el);
    if (vis.item_of != .other or vis.position.outOfFlow()) {
        return false;
    }
    const parent = self.boxParent(el) orelse return false;
    if (self.visibilityProps(parent).display != .grid) {
        return false;
    }
    return self.justifyIn(self.gridProps(el), parent).fits();
}

fn justifyIn(self: *StyleManager, item: Grid.Computed, grid: *Element) InlineAlignment {
    return if (item.justify_self.to == .auto) self.gridProps(grid).justify_items else item.justify_self;
}

/// Where a grid puts an item in its area, across (see layout.gridItemLeft).
pub const InlinePlace = struct {
    // The fraction of the area's free space left of the item
    before: f64 = 0,
    // Like start when the item is larger than its area
    safe: bool = false,
    // The grid's columns go from its right edge to its left one
    rtl: bool = false,
    // The grid's gridTracks, and whether its childFlow is .grid
    tracks: GridTracks = .{},
    wraps: bool = false,
};

pub fn inlinePlace(self: *StyleManager, item: *Element, grid: *Element) InlinePlace {
    self.assertOwns(item);
    self.rebuildIfDirty() catch return .{};
    // A position walk reads this for every item: one read of each
    const own = self.grid.ownProp(self.arena.allocator(), item, "justify_self", self.frame);
    const container = self.gridProps(grid);
    const justify = if (own.to == .auto) container.justify_items else own;
    const rtl = self.visibilityProps(grid).rtl;
    const at_start: f64 = if (rtl) 1 else 0;
    return .{
        .before = switch (justify.to) {
            .auto, .stretch, .start => at_start,
            .end => 1 - at_start,
            .center => 0.5,
            .left => 0,
            .right => 1,
            .self_start => if (self.visibilityProps(item).rtl) 1 else 0,
            .self_end => if (self.visibilityProps(item).rtl) 0 else 1,
        },
        .safe = justify.safe,
        .rtl = rtl,
        .tracks = self.tracksIn(grid, container),
        .wraps = flowOf(container) == .wrap,
    };
}

pub const Alongside = enum {
    // on a line of its own, at its parent's left (isBlockLevel)
    block,
    // after the boxes and text on its line
    line,
    // beside every sibling before it: a flex row's item, a table cell
    row,
    // in a grid's column (layout.gridItemLeft)
    grid,
    // beside the floats before it (layout.floatLeft)
    float,
};

pub const Place = struct {
    alongside: Alongside,
    // The box el sits in: its parent, or past the display: contents ones it's
    // in. Null for the root element.
    parent: ?*Element,
};

/// Where el's left comes from.
pub fn placeOf(self: *StyleManager, el: *Element) Place {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{ .alongside = .line, .parent = el.asNode().flatTreeParentElement(self.frame) };
    const box = self.boxParent(el);
    return .{ .alongside = self.alongsideIn(el, box), .parent = box };
}

/// How el sits among its siblings, for its left (see Element.LineCursor):
/// isFlexRowItem, isTableCell, isBlockLevel and its grid in one read of its
/// props and its parent's.
pub fn alongside(self: *StyleManager, el: *Element) Alongside {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .line;
    return self.alongsideIn(el, self.boxParent(el));
}

inline fn alongsideIn(self: *StyleManager, el: *Element, box: ?*Element) Alongside {
    const vis = self.visibilityProps(el);
    // display: contents has no box to take out of the flow
    if (vis.position.outOfFlow() and vis.box != .contents) {
        return .line;
    }
    if (box) |parent| {
        const parent_vis = self.visibilityProps(parent);
        switch (parent_vis.display) {
            .flex => if (parent_vis.flex_column == false) return .row,
            // the grid places its own children (layout.Flow)
            .grid => if (vis.box != .contents) return .grid,
            .none, .other => {},
        }
    }
    if (vis.floated and vis.box != .contents) {
        return .float;
    }
    return switch (vis.box) {
        .table_cell => .row,
        .block_level, .table, .table_row, .table_row_group => .block,
        .inline_level, .atomic_inline, .contents => .line,
    };
}

/// How a grid places its items.
fn gridFlow(self: *StyleManager, el: *Element) GridFlow {
    return flowOf(self.gridProps(el));
}

fn flowOf(grid: Grid.Computed) GridFlow {
    return if (grid.flow_column or fixedTracks(grid) >= 2 or grid.fills) .wrap else .stack;
}

pub const GridTracks = struct {
    // tracks of a fixed count
    tracks: u8 = 0,
    // whether they declare sizes (see gridColumns), or share the width evenly
    sized: bool = false,
    // whether a repeat(auto-fill) or (auto-fit) adds as many more as fit (see
    // gridFill), and the latter, whose empty ones at the end go
    fills: bool = false,
    fits: bool = false,
    // grid-auto-flow: column, so as many more as its items need
    flow_column: bool = false,
};

/// A .wrap grid's column tracks.
pub fn gridTracks(self: *StyleManager, el: *Element) GridTracks {
    return self.tracksIn(el, self.gridProps(el));
}

// tracksOf, for the grid itself: the only column of one without a template is its
// content's width when justify-content places it
fn tracksIn(self: *StyleManager, el: *Element, grid: Grid.Computed) GridTracks {
    var tracks = tracksOf(grid);
    if (tracks.sized == false and tracks.tracks == 0 and tracks.fills == false and self.visibilityProps(el).justify != .flex_start) {
        tracks.sized = true;
    }
    return tracks;
}

fn tracksOf(grid: Grid.Computed) GridTracks {
    return .{ .tracks = fixedTracks(grid), .sized = grid.sized or grid.flow_column, .fills = grid.fills, .fits = grid.fits, .flow_column = grid.flow_column };
}

// grid-template-areas makes the columns grid-template-columns doesn't
fn fixedTracks(grid: Grid.Computed) u8 {
    return @max(grid.tracks, grid.area_columns);
}

/// A column of a .wrap grid, its lengths in px
pub const GridTrack = struct {
    min: Size = .auto,
    max: Size = .auto,

    pub const Size = union(enum) {
        auto,
        min_content,
        max_content,
        px: f64,
        // These two are never a min. An fr is a share of the space left.
        fr: f64,
        fit_content: f64,
    };
};

/// How many columns a grid's repeat(auto-fill) or (auto-fit) adds in a grid that
/// wide (CSS Grid 1 §7.2.3.2): once at least.
pub fn gridFill(self: *StyleManager, el: *Element, width: f64, column_gap: f64) u32 {
    const columns = self.gridTemplate(el).columns;
    var others: f64 = 0;
    var repeated: f64 = 0;
    for (columns.entries[0..columns.len], columns.counts[0..columns.len], 0..) |entry, count, i| {
        const track = self.gridTrack(el, entry, width);
        const size = switch (track.max) {
            .px => |px| if (track.min == .px) @max(px, track.min.px) else px,
            else => if (track.min == .px) track.min.px else 0,
        };
        if (i >= columns.fill_at and i < columns.fill_at + columns.fill_len) {
            repeated += size + column_gap;
        } else {
            others += (size + column_gap) * @as(f64, @floatFromInt(count));
        }
    }
    const times = if (repeated > 0) @floor((width + column_gap - others) / repeated + 1e-9) else 1;
    return @as(u32, @intFromFloat(std.math.clamp(times, 1, max_fill))) * columns.fill_len;
}

// No grid has more columns than this, as Chrome
const max_fill = 1_000_000;

/// The sizes of a grid's columns, `before` of them implicit ones before the first
/// it declares, and `fill` of those repeat()'s (see gridFill). A percentage is of
/// `width`, or auto when that's what they size.
pub fn gridColumns(self: *StyleManager, el: *Element, before: u32, fill: u32, width: ?f64, result: []GridTrack) void {
    const template = self.gridTemplate(el);
    const auto = self.gridTrack(el, template.auto_columns, width);
    const props = self.gridProps(el);
    const declared = if (template.columns.len == 0) props.tracks else template.columns.count() + fill;
    for (result, 0..) |*track, i| {
        if (i < before or i - before >= declared) {
            track.* = auto;
        } else if (template.columns.len == 0) {
            // Those whose sizes aren't known share the width
            track.* = .{ .min = .{ .px = 0 }, .max = .{ .fr = 1 } };
        } else {
            track.* = self.gridTrack(el, template.columns.at(@intCast(i - before), fill), width);
        }
    }
}

fn gridTrack(self: *StyleManager, el: *Element, track: GridTemplate.Track, width: ?f64) GridTrack {
    return .{ .min = self.trackSize(el, track.min, width), .max = self.trackSize(el, track.max, width) };
}

/// Where a grid puts the space its rows leave: .flex_start when it stretches its
/// auto ones instead.
pub fn gridAlign(self: *StyleManager, el: *Element) Justify {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .flex_start;
    return self.gridProps(el).align_content;
}

/// Where a grid puts the space its columns leave: .flex_start when it
/// stretches its auto ones instead (normal), never left or right. TODO:
/// Justify.parse gives flex-start that value too, and it doesn't stretch them.
pub fn gridJustify(self: *StyleManager, el: *Element) Justify {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .flex_start;
    const visibility = self.visibilityProps(el);
    return switch (visibility.justify) {
        .flex_end => .end,
        .left => if (visibility.rtl) .end else .start,
        .right => if (visibility.rtl) .start else .end,
        else => |justify| justify,
    };
}

fn trackSize(self: *StyleManager, el: *Element, size: GridTemplate.Size, width: ?f64) GridTrack.Size {
    var px = if (size.length.percentage()) |percent| percent.of(width orelse return .auto) else size.length.resolve(self, el) orelse 0;
    if (size.within) {
        px = @min(px, width orelse return .auto);
    }
    return switch (size.kind) {
        .auto => .auto,
        .min_content => .min_content,
        .max_content => .max_content,
        .length => .{ .px = @max(0, px) },
        .fr => .{ .fr = size.length.value },
        .fit_content => .{ .fit_content = @max(0, px) },
    };
}

fn gridTemplate(self: *StyleManager, el: *Element) GridTemplate.Computed {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{};
    return self.grid_template.ownProps(self.arena.allocator(), el, self.frame);
}

/// Where an item goes along one axis of its grid.
pub const GridLines = struct {
    // A line number, negative from the end; 0 for auto
    start: i8 = 0,
    end: i8 = 0,
    // 0 for none
    span: u8 = 0,
    // Whether that line is named after an area the grid doesn't have: the first
    // one past those it declares
    start_unknown: bool = false,
    end_unknown: bool = false,

    fn isAuto(self: GridLines) bool {
        return self.start == 0 and self.end == 0 and self.span <= 1;
    }
};

/// Where a grid item's grid-column puts it, in a grid whose items aren't placed
/// (see layout.hasOrder).
pub fn gridColumn(self: *StyleManager, el: *Element) GridLines {
    return linesOf(self.gridProps(el), "column");
}

fn linesOf(item: Grid.Computed, comptime axis: []const u8) GridLines {
    return .{ .start = @field(item, axis ++ "_start"), .end = @field(item, axis ++ "_end"), .span = @field(item, axis ++ "_span") };
}

pub const GridItemPlace = struct {
    column: GridLines,
    row: GridLines,
    order: i32,
};

/// Where a grid's item asks to be.
pub fn gridItemPlace(self: *StyleManager, item: *Element, grid: *Element) GridItemPlace {
    self.assertOwns(item);
    self.rebuildIfDirty() catch return .{ .column = .{}, .row = .{}, .order = 0 };
    const own = self.gridProps(item);
    var place: GridItemPlace = .{ .column = linesOf(own, "column"), .row = linesOf(own, "row"), .order = own.order };
    if (own.column_start_name == 0 and own.column_end_name == 0 and own.row_start_name == 0 and own.row_end_name == 0) {
        return place;
    }
    const template = self.gridTemplate(grid);
    inline for (.{ "column", "row" }) |axis| {
        const lines = &@field(place, axis);
        const names = &@field(template, axis ++ "_lines");
        inline for (.{ "start", "end" }) |side| {
            const name = @field(own, axis ++ "_" ++ side ++ "_name");
            if (name != 0) {
                const number = @field(lines, side);
                if (template.line(axis, side, names, name, number)) |line| {
                    @field(lines, side) = line;
                } else {
                    @field(lines, side) = 0;
                    // Auto when it can be one that isn't held
                    @field(lines, side ++ "_unknown") = template.areas.more == false and names.more == false;
                }
            }
        }
    }
    return place;
}

/// Whether an item of `grid` can't be placed by only following the one before it
/// (see layout.hasOrder): it has an order or a row, or needs a column the grid
/// doesn't declare.
pub fn needsPlacing(self: *StyleManager, item: *Element, grid: *Element) bool {
    self.assertOwns(item);
    self.rebuildIfDirty() catch return false;
    const own = self.gridProps(item);
    if (own.order != 0 or own.row_start != 0 or own.row_end != 0 or own.row_span > 1) {
        return true;
    }
    if (own.column_start_name != 0 or own.column_end_name != 0 or own.row_start_name != 0 or own.row_end_name != 0) {
        return true;
    }
    return self.columnNeedsPlacing(linesOf(own, "column"), grid);
}

/// needsPlacing for a ::before or ::after
pub fn generatedNeedsPlacing(self: *StyleManager, box: *const GeneratedBox, grid: *Element) bool {
    return box.row.isAuto() == false or self.columnNeedsPlacing(box.column, grid);
}

fn columnNeedsPlacing(self: *StyleManager, lines: GridLines, grid: *Element) bool {
    if (lines.isAuto()) {
        return false;
    }
    const container = self.gridProps(grid);
    if (container.dense or container.flow_column) {
        return true;
    }
    if (lines.start == 1 and lines.end == -1) {
        return false;
    }
    if (container.fills or lines.start < 0 or lines.end < 0) {
        // How many columns there are follows the grid's width
        return true;
    }
    const columns: i32 = @max(1, fixedTracks(container));
    const span: i32 = @max(1, lines.span);
    if (lines.start != 0) {
        return @max(lines.start + span - 1, @as(i32, lines.end) - 1) > columns or (lines.end != 0 and lines.end <= lines.start);
    }
    return lines.end - 1 > columns or span > columns or (lines.end != 0 and lines.end - span < 1);
}

/// How a grid's items are placed
pub const GridAuto = struct {
    // The rows it declares
    rows: u32,
    // Whether its rows have sizes (see gridRows)
    sized_rows: bool,
    by_column: bool,
    dense: bool,
};

pub fn gridAuto(self: *StyleManager, el: *Element) GridAuto {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{ .rows = 0, .sized_rows = false, .by_column = false, .dense = false };
    const grid = self.gridProps(el);
    return .{ .rows = @max(grid.rows, grid.area_rows), .sized_rows = grid.sized_rows or grid.sized_auto_rows, .by_column = grid.flow_column, .dense = grid.dense };
}

/// The sizes of a grid's rows, `before` of them implicit ones before the first
/// it declares. A percentage is of `height`, or auto without one.
pub fn gridRows(self: *StyleManager, el: *Element, before: u32, height: ?f64, result: []GridTrack) void {
    const auto = self.gridAuto(el);
    if (auto.sized_rows == false) {
        @memset(result, .{});
        return;
    }
    const template = self.gridTemplate(el);
    // Once for auto-fill: TODO, as many as fit its height
    const declared = @as(u32, template.rows.count()) + template.rows.fill_len;
    for (result, 0..) |*track, i| {
        const row = @as(i64, @intCast(i)) - before;
        const size = if (row >= 0 and row < declared)
            template.rows.at(@intCast(row), template.rows.fill_len)
        else
            // The ones after the declared rows go through grid-auto-rows' list
            // from its start, the ones before from its end
            template.auto_rows.around(if (row < 0) row else row - declared);
        track.* = self.gridTrack(el, size, height);
    }
}

/// Whether a percentage is among those
pub fn gridRowsPercent(self: *StyleManager, el: *Element) bool {
    if (self.gridAuto(el).sized_rows == false) {
        return false;
    }
    const template = self.gridTemplate(el);
    return template.rows.hasPercent() or template.auto_rows.hasPercent();
}

pub fn isGrid(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return self.visibilityProps(el).display == .grid;
}

pub const GridItem = struct {
    column: GridLines,
    // see gridItemFits
    fits: bool,
};

/// gridColumn and gridItemFits for an item of `grid` (gridOf),
/// from one read of its props.
pub fn gridItem(self: *StyleManager, item: *Element, grid: *Element) GridItem {
    self.assertOwns(item);
    self.rebuildIfDirty() catch return .{ .column = .{}, .fits = false };
    const props = self.gridProps(item);
    return .{ .column = linesOf(props, "column"), .fits = self.justifyIn(props, grid).fits() };
}

/// Whether the margins of el's stacked children collapse where they meet
/// (CSS 2 §8.3.1): not between a flex column's or a grid's items.
pub fn collapsesMargins(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return true;
    return switch (self.visibilityProps(el).display) {
        .flex, .grid => false,
        .none, .other => true,
    };
}

/// Whether el's children are items: it's a flex or a grid container
pub fn hasItems(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return switch (self.visibilityProps(el).display) {
        .flex, .grid => true,
        .none, .other => false,
    };
}

/// The gap between a flex or grid container's columns (.width) or its rows
/// (.height), in px. A percentage is no gap: it's of the content box, which
/// the gaps size.
pub fn gap(self: *StyleManager, el: *Element, comptime axis: Element.Axis) f64 {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return 0;
    // A table's border-spacing: between a row's cells, and between its rows
    switch (el.getTag()) {
        .tr => if (axis == .width) return self.partSpacing(el, axis),
        .table, .tbody, .thead, .tfoot => if (axis == .height) return self.partSpacing(el, axis),
        else => {},
    }
    switch (self.visibilityProps(el).display) {
        .flex, .grid => {},
        .none, .other => return 0,
    }
    const field = switch (axis) {
        .width => "column_gap",
        .height => "row_gap",
    };
    const length = self.grid.ownProp(self.arena.allocator(), el, field, self.frame);
    // a calc() can go below 0, a gap can't
    return @max(0, length.resolve(self, el) orelse 0);
}

fn gridProps(self: *StyleManager, el: *Element) Grid.Computed {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{};
    return self.grid.ownProps(self.arena.allocator(), el, self.frame);
}

pub fn sizeContainment(self: *StyleManager, el: *Element) Container.Kind {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .normal;
    if (self.container.hasRules() == false and el._flags.has_inline_style == false) {
        return .normal;
    }
    return self.container.ownProp(self.arena.allocator(), el, "kind", self.frame);
}

/// Callers have run rebuildIfDirty.
pub fn containerRuleMatches(self: *StyleManager, el: *Element, index: u16) bool {
    const parent = el.asNode().flatTreeParentElement(self.frame) orelse return false;
    const version = self.frame.page_group.style_version;
    if (self.last_container_match) |last| {
        if (last.parent == parent and last.rule == index and last.version == version) {
            return last.holds;
        }
    }
    const holds = self.containerRuleMatchesFrom(parent, index);
    if (self.querying.items.len == 0) {
        self.last_container_match = .{ .parent = parent, .rule = index, .version = version, .holds = holds };
    }
    return holds;
}

fn containerRuleMatchesFrom(self: *StyleManager, parent: *Element, index: u16) bool {
    var current = index;
    while (current != 0) {
        const rule = self.container_rules.items[current - 1];
        if (self.anyQueryHolds(parent, rule.queries) == false) {
            return false;
        }
        current = rule.parent;
    }
    return true;
}

fn anyQueryHolds(self: *StyleManager, first_ancestor: *Element, queries: []const ContainerQuery.Query) bool {
    for (queries) |*query| {
        const container = self.findContainer(first_ancestor, query) orelse continue;
        if (query.isNameOnly() or self.queryHolds(container, query)) {
            return true;
        }
    }
    return false;
}

fn findContainer(self: *StyleManager, first_ancestor: *Element, query: *const ContainerQuery.Query) ?*Element {
    const has_rules = self.container.hasRules();
    const memo = if (has_rules) self.container.freshMemo(self.frame) else null;
    var current: ?*Element = first_ancestor;
    while (current) |ancestor| : (current = ancestor.asNode().flatTreeParentElement(self.frame)) {
        if (has_rules == false and ancestor._flags.has_inline_style == false) {
            continue;
        }
        var computed: Container.Computed = undefined;
        const props: *const Container.Computed = if (memo) |m|
            m.getPtr(ancestor) orelse blk: {
                computed = self.container.ownProps(self.arena.allocator(), ancestor, self.frame);
                break :blk &computed;
            }
        else blk: {
            computed = self.container.ownProps(self.arena.allocator(), ancestor, self.frame);
            break :blk &computed;
        };
        if (props.kind.contains(query.axes) == false) {
            continue;
        }
        if (query.name != null) {
            if (props.named.containsHash(query.name_hash) == false) {
                continue;
            }
        }
        return ancestor;
    }
    return null;
}

fn queryHolds(self: *StyleManager, container: *Element, query: *const ContainerQuery.Query) bool {
    const version = self.frame.page_group.style_version;
    if (self.query_results_version != version) {
        self.query_results.clearRetainingCapacity();
        self.query_results_version = version;
        self.queries_stale = false;
    } else if (self.query_results.get(.{ container, query })) |holds| {
        return holds;
    }
    const holds = self.evaluateQuery(container, query);
    if (self.query_results.count() == 0) {
        self.query_results_version = self.frame.page_group.style_version;
        self.queries_stale = false;
    }
    self.query_results.put(self.arena.allocator(), .{ container, query }, holds) catch {};
    return holds;
}

/// Sizing `container` cascades other elements, whose queries containment
/// keeps from reaching it again. A cycle anyway fails the query.
fn evaluateQuery(self: *StyleManager, container: *Element, query: *const ContainerQuery.Query) bool {
    if (self.querying.items.len != 0 and std.mem.findScalar(*Element, self.querying.items, container) != null) {
        return false;
    }
    const arena = self.arena.allocator();
    self.querying.append(arena, container) catch return false;
    defer _ = self.querying.pop();
    // Without a box the query is unknown, which fails even under `not`
    const props = self.visibilityProps(container);
    if (props.isHidden(.{}) or boxGenerated(container, props) == false) {
        return false;
    }

    const layout = @import("layout.zig");
    const viewport = self.getViewport();
    const holds = query.matches(.{
        .width = if (query.axes.width) layout.innerWidth(container, self.frame) else 0,
        .height = if (query.axes.height) layout.queryHeight(container, self.frame) else 0,
        .viewport_width = @floatFromInt(viewport.width),
        .viewport_height = @floatFromInt(viewport.height),
        .font_size = if (query.font_needs.em) self.computedFontSize(container) else 0,
        .root_font_size = if (query.font_needs.rem) self.computedFontSize(self.frame.document.getDocumentElement()) else 0,
    });
    return holds;
}

/// Whether `el`'s margins apply: not without a box, and not on a table's
/// cell, row or row group (CSS 2 §8.3), which the table places. Out of the
/// flow those are blocks.
pub fn takesMargins(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    const vis = self.visibilityProps(el);
    switch (vis.box) {
        .contents => return self.generatesBox(el),
        .table_cell, .table_row, .table_row_group => return vis.position.outOfFlow() or vis.floated,
        else => return true,
    }
}

/// An in-flow table cell: it sits beside its sibling cells.
pub fn isTableCell(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    const vis = self.visibilityProps(el);
    if (vis.box != .table_cell) {
        return false;
    }
    return vis.position.outOfFlow() == false and vis.floated == false;
}

/// A table with table-layout: fixed, its columns sized by its first row
pub fn tableFixed(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return self.visibilityProps(el).table_fixed;
}

/// The part of a table an in-flow box is, for its column widths (layout.TableCells)
pub const TablePart = enum { table, group, row, cell, other };

pub fn tablePart(self: *StyleManager, el: *Element) TablePart {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .other;
    const vis = self.visibilityProps(el);
    if (vis.display == .none) {
        return .other;
    }
    // A table floated or positioned still lays out its own parts
    if (vis.box == .table) {
        return .table;
    }
    if (vis.position.outOfFlow() or vis.floated) {
        return .other;
    }
    return switch (vis.box) {
        .table_row_group => .group,
        .table_row => .row,
        .table_cell => .cell,
        else => .other,
    };
}

pub fn isBlockLevel(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    const vis = self.visibilityProps(el);
    switch (vis.box) {
        .block_level, .table, .table_row, .table_row_group => {},
        .inline_level, .atomic_inline, .contents, .table_cell => return false,
    }
    return vis.position.outOfFlow() == false and vis.floated == false;
}

/// How a box takes part in its parent's flow, for the walks that would
/// otherwise ask hasDisplayNone, isOutOfFlow and isBlockLevel of every child.
pub const FlowRole = enum {
    // display: none
    none,
    // position: absolute or fixed
    out_of_flow,
    // isBlockLevel: on a line of its own
    block,
    // on its parent's current line: inline-level, a table cell
    line,
    // beside the floats before it, out of the line (layout.Flow)
    float,
    // a <br>: ends its line, the next box starts the next one
    line_break,
};

pub fn flowRole(self: *StyleManager, el: *Element) FlowRole {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .line;
    const visibility = self.visibilityProps(el);
    if (visibility.display == .none) {
        return .none;
    }
    if (visibility.position.outOfFlow()) {
        // Tested in here: one more test on every read costs a walk over many
        // siblings 3%
        return if (visibility.box == .contents) .line else .out_of_flow;
    }
    if (visibility.floated and visibility.box != .contents) {
        return .float;
    }
    return switch (visibility.box) {
        .block_level, .table, .table_row, .table_row_group => .block,
        .inline_level => if (visibility.line_break) .line_break else .line,
        .atomic_inline, .contents, .table_cell => .line,
    };
}

/// The side a box in its parent's flow floats to, and the floats before it
/// that it goes below.
pub fn floatPlacement(self: *StyleManager, el: *Element) struct { side: Float, clear: Clear } {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{ .side = .none, .clear = .none };
    const visibility = self.visibilityProps(el);
    const side: Float = if (visibility.floated == false) .none else if (visibility.float_right) .right else .left;
    const geometry = self.geometryProps(el);
    const clear: Clear = if (geometry.clear_left)
        (if (geometry.clear_right) .both else .left)
    else if (geometry.clear_right) .right else .none;
    return .{ .side = side, .clear = clear };
}

/// The kind of box el generates once blockified (CSS Display §2.7): a float,
/// an out-of-flow box and a flex or grid item are block-level whatever their
/// `display`. innerText breaks lines on it.
pub const UsedDisplay = enum {
    none,
    contents,
    block,
    @"inline",
    atomic_inline,
    table_cell,
    table_row,
    table_row_group,
};

pub fn usedBox(self: *StyleManager, el: *Element) UsedDisplay {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .@"inline";
    const visibility = self.visibilityProps(el);
    if (visibility.display == .none) {
        return .none;
    }
    const kind: UsedDisplay = switch (visibility.box) {
        .block_level, .table => .block,
        .contents => .contents,
        .inline_level => .@"inline",
        .atomic_inline => .atomic_inline,
        .table_cell => .table_cell,
        .table_row => .table_row,
        .table_row_group => .table_row_group,
    };
    const blockified = switch (kind) {
        .none, .block, .contents => false,
        // A flex or grid item's box already is (Visibility.Computed.resolve)
        .@"inline", .atomic_inline, .table_cell, .table_row, .table_row_group => visibility.position.outOfFlow() or visibility.floated,
    };
    return if (blockified) .block else kind;
}

/// A flex or grid item, a float or an out-of-flow box: its display computes
/// to a block-level one (CSS Display §2.7).
pub fn isBlockified(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    const vis = self.visibilityProps(el);
    return vis.item_of != .none or vis.floated or vis.position.outOfFlow();
}

/// position: absolute or fixed. Not for display: contents, which has no box
/// to take out of the flow.
pub fn isOutOfFlow(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    const vis = self.visibilityProps(el);
    return vis.position.outOfFlow() and vis.box != .contents;
}

/// Own property, not inherited.
pub fn position(self: *StyleManager, el: *Element) Position {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .static;
    return self.visibilityProps(el).position;
}

/// position, for layout: display: contents has no box to position.
pub fn boxPosition(self: *StyleManager, el: *Element) Position {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .static;
    const vis = self.visibilityProps(el);
    return if (vis.box == .contents) .static else vis.position;
}

/// `position: fixed` on `el` or on a box above it.
pub fn inFixedBox(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return self.visibilityProps(el).in_fixed;
}

/// Overflow along x is clipped or scrolled within the box, so it doesn't
/// widen the ancestors' scrollable area.
pub fn clipsOverflowX(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    return self.geometry.ownProp(self.arena.allocator(), el, "overflow_x_clips", self.frame);
}

/// Axes on which a box prevents overflow from reaching its containing blocks.
pub fn overflowClipAxes(self: *StyleManager, el: *Element) Element.ScrollAxes {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{};
    const geometry = self.geometry.ownProps(self.arena.allocator(), el, self.frame);
    // Visible computes to auto when the other axis is neither visible nor
    // clip (CSS Overflow 3). That axis then also contains the overflow.
    return .{
        .x = geometry.overflow_x_clips or geometry.overflow_y_couples,
        .y = geometry.overflow_y_clips or geometry.overflow_x_couples,
    };
}

/// A length that may depend on the containing block's size.
pub const BoxLength = union(enum) {
    px: f64,
    percent: Percent, // Of the containing block
};

pub const Side = enum { top, right, bottom, left };

/// The top and bottom insets an auto height spans between (CSS 2 §10.6.4):
/// those of an absolutely positioned or fixed box with both. Null for any
/// other box. Unlike with the width, a form control stretches too; a table
/// and a replaced box keep their own height.
pub fn heightInsets(self: *StyleManager, el: *Element) ?[2]BoxLength {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;
    if (self.visibilityProps(el).position.outOfFlow() == false) {
        return null;
    }
    const top, const bottom = self.insets(el, .top, .bottom);
    if (top == null or bottom == null) {
        return null;
    }
    if (self.visibilityProps(el).box == .table) {
        return null;
    }
    // min-, max- or fit-content: its content's height, not what's between
    if (self.geometry.ownProps(self.arena.allocator(), el, self.frame).height.unit == .content) {
        return null;
    }
    switch (el.getTag()) {
        .input, .select, .textarea, .button => {},
        else => |tag| if (tag.isReplacedOrControl()) {
            return null;
        },
    }
    return .{ top.?, bottom.? };
}

/// A positioned box's insets on one axis's two sides (top and bottom, or
/// left and right). Null for auto, and for values that need layout.
pub fn insets(self: *StyleManager, el: *Element, comptime start: Side, comptime end: Side) [2]?BoxLength {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{ null, null };
    const first, const second = self.geometry.ownPair(self.arena.allocator(), el, @tagName(start), @tagName(end), self.frame);
    return .{ self.widthLimit(el, first), self.widthLimit(el, second) };
}

/// False when nothing can move el with a transform: the common case, asked on
/// every position read ahead of translation.
pub inline fn mayTranslate(self: *const StyleManager, el: *const Element) bool {
    return el._flags.has_inline_transform or self.transform.has_rules or self.rulesPending();
}

/// How far el's transform translations and its translate property move it
/// on each axis, a percentage being of its own border box. Null when they
/// don't move it.
pub noinline fn translation(self: *StyleManager, el: *Element) ?[2]Percent {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;
    if (self.mayTranslate(el) == false) {
        return null;
    }
    const own = self.transform.ownProps(self.arena.allocator(), el, self.frame);
    if (own.isNone()) {
        return null;
    }
    // Neither can be transformed (CSS Transforms 1 §2)
    if (self.generatesBox(el) == false or self.plainInline(el)) {
        return null;
    }
    var x: Percent = .{ .fraction = 0 };
    var y: Percent = .{ .fraction = 0 };
    self.addTranslation(el, &x, own.transform_x);
    self.addTranslation(el, &x, own.translate_x);
    self.addTranslation(el, &y, own.transform_y);
    self.addTranslation(el, &y, own.translate_y);
    return .{ x, y };
}

fn addTranslation(self: *StyleManager, el: *Element, sum: *Percent, length: Length) void {
    if (length.percentage()) |percent| {
        sum.fraction += percent.fraction;
        sum.px += percent.px;
    } else {
        sum.px += length.resolve(self, el) orelse 0;
    }
}

/// min-width and max-width. Null where they don't limit: auto, none, the
/// intrinsic keywords, and values that need layout.
pub fn widthLimits(self: *StyleManager, el: *Element) struct { min: ?BoxLength, max: ?BoxLength } {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{ .min = null, .max = null };
    const min, const max = self.geometry.ownPair(self.arena.allocator(), el, "min_width", "max_width", self.frame);
    return .{ .min = self.widthLimit(el, min), .max = self.widthLimit(el, max) };
}

/// min-height and max-height in px. Null if there's no limit (aka auto), and
/// for a percentage: see heightLimitPercents.
pub fn heightLimits(self: *StyleManager, el: *Element) struct { min: ?f64, max: ?f64 } {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{ .min = null, .max = null };
    const min, const max = self.geometry.ownPair(self.arena.allocator(), el, "min_height", "max_height", self.frame);
    return .{ .min = self.heightLimit(el, min), .max = self.heightLimit(el, max) };
}

fn heightLimit(self: *StyleManager, el: *Element, length: Length) ?f64 {
    return @max(0, length.resolve(self, el) orelse return null);
}

/// min-height and max-height, where they're a percentage of the containing
/// block's height. None is while has_percent_height_limit is false.
pub fn heightLimitPercents(self: *StyleManager, el: *Element) struct { min: ?Percent, max: ?Percent } {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{ .min = null, .max = null };
    const min, const max = self.geometry.ownPair(self.arena.allocator(), el, "min_height", "max_height", self.frame);
    return .{ .min = min.percentage(), .max = max.percentage() };
}

fn widthLimit(self: *StyleManager, el: *Element, length: Length) ?BoxLength {
    if (length.percentage()) |percent| {
        return .{ .percent = percent };
    }
    return .{ .px = length.resolve(self, el) orelse return null };
}

/// Whether el is a block in a block flow that makes no block formatting
/// context: its first and last child's margins can go out of it (CSS 2
/// §8.3.1), unless enclosesMargin.
pub fn makesMarginFlow(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    const vis = self.visibilityProps(el);
    if (vis.box != .block_level or vis.display != .other or vis.item_of != .none or vis.floated or vis.position.outOfFlow()) {
        return false;
    }
    if (vis.keyword == .flow_root or vis.keyword == .flow_root_list_item) {
        return false;
    }
    const tag = el.getTag();
    if (tag == .html or tag == .fieldset or tag.isReplacedOrControl()) {
        return false;
    }
    // body's overflow is the viewport's
    return tag == .body or self.isScrollContainer(el) == false;
}

/// Whether the rest of el's style keeps a margin on that edge in: a padding,
/// a border, a ::before or ::after, containment or columns.
pub fn enclosesMargin(self: *StyleManager, el: *Element, comptime edge: LayoutMemo.Edge) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return true;
    const allocator = self.arena.allocator();
    if (self.geometry.ownProp(allocator, el, "padding_" ++ @tagName(edge), self.frame).isNone() == false) {
        return true;
    }
    if (self.borderWidth(el, @field(Side, @tagName(edge))) != 0) {
        return true;
    }
    if (self.generatedBox(el, if (edge == .top) .before else .after)) |box| {
        if (box.stopsMargins()) {
            return true;
        }
    }
    if (self.enclosure.hasRules() or el._flags.has_inline_style) {
        const own = self.enclosure.ownProps(allocator, el, self.frame);
        if (own.contained or own.column_count or own.column_width) {
            return true;
        }
    }
    return self.sizeContainment(el) != .normal;
}

/// The vertical span holding every box of an element's subtree (its own, and
/// a positioned descendant's wherever that sits), in whole document pixels
/// rounded outward: a point outside it hits nothing in the subtree.
pub const HitBand = struct {
    lo: i32,
    hi: i32,

    pub const none: HitBand = .{ .lo = std.math.maxInt(i32), .hi = std.math.minInt(i32) };

    pub fn of(top: f64, height: f64) HitBand {
        // saturates, and widening is always safe
        return .{ .lo = std.math.lossyCast(i32, @floor(top)), .hi = std.math.lossyCast(i32, @ceil(top + height)) };
    }

    pub fn add(self: *HitBand, other: HitBand) void {
        self.lo = @min(self.lo, other.lo);
        self.hi = @max(self.hi, other.hi);
    }

    pub fn holds(self: HitBand, y: f64) bool {
        return y >= @as(f64, @floatFromInt(self.lo)) and y <= @as(f64, @floatFromInt(self.hi));
    }
};

// Document.hitTest walks every element: a positioned box can sit anywhere, so
// where a subtree starts says nothing about what's in it. A walk that finds
// no bands records one per element it visits, and the next ones skip the
// subtrees whose band the point is outside of. Nothing is kept across a
// change that can move a box: the first hit test after one walks everything
// again.
const HitBands = struct {
    map: Records(HitBand) = .{},

    // What the bands were recorded for. A fixed box moves with the scroll.
    version: usize = 0,
    scroll_y: u32 = 0,

    // The walk recording them finished
    complete: bool = false,

    // The last point tested and what it hit: a click is a move, a press and
    // a release at one point. Unlike the bands, a hit also reads what no
    // version tracks (inert, an inline transform): see hitInputWritten.
    last: ?LastHit = null,

    // One couldn't be stored. Its parent's would cover it, but a missing
    // band has to mean a subtree no walk went into.
    failed: bool = false,
};

// Every change that can move a box bumps one of these. A scoped tree, class
// or focus change does through Drop: extent_bumps when the layout memo
// kept the rest, layout_bumps when it couldn't.
pub fn hitVersion(self: *const StyleManager) usize {
    return self.extentVersion() + self.inline_bumps + self.scroll_bumps;
}

/// An element's scroll position changed
pub fn elementScrolled(self: *StyleManager) void {
    self.scroll_bumps += 1;
}

/// Bumped by every change that can resize or move a box, a transform
/// included: hitVersion, which a hit reads alongside what it doesn't track.
pub fn geometryVersion(self: *const StyleManager) usize {
    return self.hitVersion() + self.origin_bumps;
}

/// Whether a walk recorded the bands and no box moved since. When not, they
/// are reset for the caller to record: setHitBand for every element it
/// visits, then hitBandsRecorded.
pub fn hasHitBands(self: *StyleManager, scroll_y: u32) bool {
    self.rebuildIfDirty() catch {};
    const bands = &self.hit_bands;
    const version = self.hitVersion();
    if (bands.complete and bands.version == version and bands.scroll_y == scroll_y) {
        return true;
    }
    bands.map.clear();
    bands.* = .{
        .map = bands.map,
        .version = version,
        .scroll_y = scroll_y,
    };
    return false;
}

pub const HitPoint = struct { x: f64, y: f64, scroll_x: u32, ignore_x: bool };
const LastHit = struct { point: HitPoint, element: ?*Element };

/// Only after hasHitBands returned true. The outer null: the point isn't
/// the last one tested, or something a hit reads was written since.
pub fn lastHit(self: *const StyleManager, point: HitPoint) ??*Element {
    const last = self.hit_bands.last orelse return null;
    return if (std.meta.eql(last.point, point)) last.element else null;
}

/// After a walk, recording or not.
pub fn setLastHit(self: *StyleManager, point: HitPoint, element: ?*Element) void {
    const bands = &self.hit_bands;
    if (bands.complete and bands.version == self.hitVersion()) {
        bands.last = .{ .point = point, .element = element };
    }
}

/// An attribute or an inline style was written, whether or not a memo
/// reads it.
pub fn hitInputWritten(self: *StyleManager) void {
    self.hit_bands.last = null;
}

/// Only after hasHitBands returned true
pub fn getHitBand(self: *const StyleManager, el: *const Element) ?HitBand {
    return self.hit_bands.map.get(el);
}

pub fn setHitBand(self: *StyleManager, el: *Element, band: HitBand) void {
    const bands = &self.hit_bands;
    const index = self.claimSlot(el) orelse {
        bands.failed = true;
        return;
    };
    bands.map.put(self.arena.allocator(), index, band) catch |err| {
        log.warn(.browser, "StyleManager hit bands", .{ .err = err });
        bands.failed = true;
    };
}

pub fn hitBandsRecorded(self: *StyleManager) void {
    const bands = &self.hit_bands;
    // The walk only read; if anything moved a box meanwhile, they're stale
    bands.complete = bands.failed == false and bands.version == self.hitVersion();
}

/// Callers must have run rebuildIfDirty, which resets the memo.
pub noinline fn visibilityProps(self: *StyleManager, el: *Element) Visibility.Computed {
    return self.visibility.inheritedProps(self.arena.allocator(), el, self.frame);
}

fn textWrapProps(self: *StyleManager, el: *Element) TextWrap.Computed {
    return self.text_wrap.inheritedProps(self.arena.allocator(), el, self.frame);
}

/// Callers must have run rebuildIfDirty, which resets the memo.
fn geometryProps(self: *StyleManager, el: *Element) Geometry.Computed {
    return self.geometry.ownProps(self.arena.allocator(), el, self.frame);
}

/// Callers must have run rebuildIfDirty, which resets the memo.
fn touchActionProps(self: *StyleManager, el: *Element) TouchAction.Computed {
    return self.touch_action.inheritedProps(self.arena.allocator(), el, self.frame);
}

/// A Group's rule lookup work, counted in tests.
const Work = struct {
    // bucket hash lookups: the id, each class and the tag of the element,
    // and of its parent when parent-keyed rules exist
    probes: usize = 0,
    // selectors matched against the element
    matches: usize = 0,
};

/// Taken before the arena resets, to presize the new containers.
const Capacities = struct {
    subject: BucketCapacities,
    parent: BucketCapacities,
    other_rules: usize,
};

const BucketCapacities = struct {
    id: u32,
    class: u32,
    tag: u32,
};

/// One property group's rules and memo. A rule joins only the groups it
/// declares something in.
fn Group(comptime Spec: type) type {
    return struct {
        const Self = @This();
        const Declared = Spec.Declared;
        // What we return
        const Computed = Spec.Computed;
        // What we store in our memo, see store/load
        const Stored = if (@hasDecl(Spec, "Stored")) Spec.Stored else Computed;
        // The element's own value, only used while resolving, never stored
        const Cascaded = if (@hasDecl(Spec, "Cascaded")) Spec.Cascaded else Computed;
        // Whether entries hold resolved values, an ancestor's included: then
        // an element's reach its descendants' entries. Otherwise they hold
        // the element's own.
        const inherits = Cascaded != Computed;
        const Field = std.meta.FieldEnum(Declared);
        const fields = @typeInfo(Declared).@"struct".field_names;

        // applyRules' bucket lookups and selector matches, so tests can count
        // work instead of timing it. Per group type, not a field: applyRules
        // only has a const Self.
        var work: if (lp.IS_TEST) Work else void = if (lp.IS_TEST) .{} else {};

        comptime {
            // compute copies each declared value into its Cascaded namesake
            for (fields) |field| {
                std.debug.assert(@FieldType(Cascaded, field) == @typeInfo(@FieldType(Declared, field)).optional.child);
            }
        }

        const Rule = struct {
            props: RuleProps,
            selector: Selector.Selector, // Single selector, not a list

            // Packed priority: important:1 | layer_rank:11 | specificity:30 |
            // doc_order:22. A layered rule's rank bits stay 0 until
            // finalizeLayerRanks knows every layer and stamps them from
            // rule_layers[doc_order - 1].
            priority: u64,

            // What the selector's `>` asks of the subject's parent, 0 for nothing
            parent_needs: u64,

            // What the selector asks of the subject's ancestors, 0 for nothing
            ancestor_needs: AncestorFilter.Bits,

            // Where the rules next to it in its list start that have the same
            // left part: everything left of the subject's compound, its
            // combinator included (set by bucket). Where that fails for an
            // element it fails for all of them, and parent_needs and
            // ancestor_needs, read off it, are theirs too.
            run: u32 = 0,

            container: u16,
        };

        const RuleList = std.MultiArrayList(Rule);

        // A rule's Declared without the optionals: which fields it sets, and
        // their values. Read for every candidate rule, so kept small.
        const RuleProps = struct {
            set: std.EnumSet(Field) = .empty,
            // The block in var_blocks, plus one, of a rule whose values wait
            // for an element. What it sets isn't known before: `set` is full.
            unresolved: u32 = 0,
            values: Cascaded = .{},

            fn init(declared: *const Declared) RuleProps {
                var self: RuleProps = .{};
                inline for (fields) |field| {
                    if (@field(declared, field)) |value| {
                        @field(self.values, field) = value;
                        self.set.insert(@field(Field, field));
                    }
                }
                return self;
            }
        };

        /// Rules filed under an id, class or tag, probed with one element's.
        const Buckets = struct {
            id: std.StringHashMapUnmanaged(RuleList) = .empty,
            class: std.StringHashMapUnmanaged(RuleList) = .empty,
            tag: std.AutoHashMapUnmanaged(Tag, RuleList) = .empty,

            fn isEmpty(self: *const Buckets) bool {
                return self.id.count() == 0 and self.class.count() == 0 and self.tag.count() == 0;
            }

            fn capacities(self: *const Buckets) BucketCapacities {
                return .{ .id = self.id.count(), .class = self.class.count(), .tag = self.tag.count() };
            }

            fn reset(self: *Buckets, allocator: Allocator, caps: BucketCapacities) !void {
                self.* = .{};
                try self.id.ensureTotalCapacity(allocator, caps.id);
                try self.class.ensureTotalCapacity(allocator, caps.class);
                try self.tag.ensureTotalCapacity(allocator, caps.tag);
            }

            fn list(self: *Buckets, allocator: Allocator, key: BucketKey) !*RuleList {
                return switch (key) {
                    .id => |id| (try self.id.getOrPutValue(allocator, id, .empty)).value_ptr,
                    .class => |class| (try self.class.getOrPutValue(allocator, class, .empty)).value_ptr,
                    .tag => |tag| (try self.tag.getOrPutValue(allocator, tag, .empty)).value_ptr,
                    .other => unreachable,
                };
            }

            fn stamp(self: *Buckets, sm: *const StyleManager) void {
                inline for (.{ &self.id, &self.class, &self.tag }) |map| {
                    var it = map.valueIterator();
                    while (it.next()) |rules| {
                        stampRuleList(sm, rules);
                    }
                }
            }

            // An emptied list keeps its key: no rule in it matches
            fn truncate(self: *Buckets, cut: u32) void {
                inline for (.{ &self.id, &self.class, &self.tag }) |map| {
                    var it = map.valueIterator();
                    while (it.next()) |rules| {
                        truncateRuleList(rules, cut);
                    }
                }
            }

            // Checks the rules filed under `keyed`'s id, classes and tag
            // against `el`: the same element, or its parent.
            fn apply(self: *const Buckets, keyed: *Element, p: *Cascaded, priorities: *Priorities(Declared), el: *Element, has: *ElementHas, ctx: SelectorList.Context, frame: *Frame) void {
                if (keyed.getId()) |id| {
                    count(.probes);
                    if (self.id.get(id)) |rules| {
                        checkRules(&rules, p, priorities, el, has, ctx, frame);
                    }
                }

                if (keyed.getClassName()) |class_attr| {
                    var it = std.mem.tokenizeAny(u8, class_attr, &std.ascii.whitespace);
                    while (it.next()) |class| {
                        count(.probes);
                        if (self.class.get(class)) |rules| {
                            checkRules(&rules, p, priorities, el, has, ctx, frame);
                        }
                    }
                }

                count(.probes);
                if (selectorTag(keyed)) |tag| {
                    if (self.tag.get(tag)) |rules| {
                        checkRules(&rules, p, priorities, el, has, ctx, frame);
                    }
                }
            }
        };

        // One tree's rules, bucketed
        const Rules = struct {
            // Rules keyed by their rightmost compound's id, class or tag
            subject: Buckets = .{},

            // Rules with no such key whose `>` pins the subject's parent, keyed by
            // that parent compound (Tailwind's `.space-x-4 > * ~ *`, `.row > *`)
            parent: Buckets = .{},

            // the whole point of the parent/subject optimization is to try to keep
            // rules out of here, because it's the slowest and largest.
            other_rules: RuleList = .empty,

            fn stamp(self: *Rules, sm: *const StyleManager) void {
                stampRuleList(sm, &self.other_rules);
                self.parent.stamp(sm);
                self.subject.stamp(sm);
            }

            fn truncate(self: *Rules, cut: u32) void {
                truncateRuleList(&self.other_rules, cut);
                self.parent.truncate(cut);
                self.subject.truncate(cut);
            }

            // The rules of `ctx`'s tree that can match el
            fn apply(self: *const Rules, p: *Cascaded, priorities: *Priorities(Declared), el: *Element, has: *ElementHas, ctx: SelectorList.Context, frame: *Frame) void {
                self.subject.apply(el, p, priorities, el, has, ctx, frame);

                if (self.parent.isEmpty() == false) {
                    // The DOM parent, as `>` matches: a shadow root's children have
                    // none, and no parent-keyed rule can match them.
                    if (el.asNode()._parent) |parent| {
                        if (parent.is(Element)) |parent_el| {
                            self.parent.apply(parent_el, p, priorities, el, has, ctx, frame);
                        }
                    }
                }

                checkRules(&self.other_rules, p, priorities, el, has, ctx, frame);
            }
        };

        // Rules that only matter to an element another one sets something on
        // (see Border.isReset): checked after those, and only then
        const has_resets = @hasDecl(Spec, "isReset");
        const Resets = struct {
            document: Rules = .{},
            shadows: std.ArrayList(Rules) = .empty,
        };
        resets: if (has_resets) Resets else void = if (has_resets) .{} else {},

        // The document's rules
        document: Rules = .{},

        // Each shadow tree ruleset's (StyleManager.trees), by id - 1. Its
        // elements match these, not the document's.
        shadows: std.ArrayList(Rules) = .empty,

        // Whether any bucketed rule is !important, so importantRuleWins can
        // skip the cascade on the many pages without one.
        has_important: bool = false,
        has_rules: bool = false,

        // Valid while Page.style_version == memo_version.
        memo: Records(Stored) = .{},
        memo_version: usize = 0,

        // The memo an Oracle check fills from nothing, in the memo's place
        shadow: if (lp.IS_DEBUG) Records(Stored) else void = if (lp.IS_DEBUG) .{} else {},

        // Entries put, ever: see StyleManager.dropped
        fills: usize = 0,

        // Whether the memo holds a detached element (see detachedChanged)
        detached: bool = false,

        // inheritedProps' scratch, kept so each walk doesn't reallocate
        path: std.ArrayList(struct { el: *Element, own: Cascaded }) = .empty,

        // inheritedProps' cascades, so tests can count work instead of timing it
        cascades: if (lp.IS_TEST) usize else void = if (lp.IS_TEST) 0 else {},

        fn hasRules(self: *const Self) bool {
            return self.has_rules;
        }

        // The document's, which the next rebuild's mostly are
        fn capacities(self: *const Self) Capacities {
            return .{
                .parent = self.document.parent.capacities(),
                .subject = self.document.subject.capacities(),
                .other_rules = self.document.other_rules.len,
            };
        }

        fn reset(self: *Self, allocator: Allocator, caps: Capacities) !void {
            self.memo = .{};
            if (comptime lp.IS_DEBUG) {
                self.shadow = .{};
            }
            self.path = .empty;

            try self.document.parent.reset(allocator, caps.parent);
            try self.document.subject.reset(allocator, caps.subject);

            self.document.other_rules = .{};
            self.shadows = .empty;
            if (comptime has_resets) {
                self.resets = .{};
            }
            self.has_important = false;
            self.has_rules = false;
            try self.document.other_rules.ensureTotalCapacity(allocator, caps.other_rules);
        }

        // `tree`: the rule's, see StyleManager.trees
        fn bucket(self: *Self, allocator: Allocator, tree: u16, placement: Placement, rule: Rule) !void {
            const is_reset = if (comptime has_resets) rule.props.unresolved == 0 and Spec.isReset(rule.props.values) else false;
            const document, const shadows = if (comptime has_resets)
                (if (is_reset) .{ &self.resets.document, &self.resets.shadows } else .{ &self.document, &self.shadows })
            else
                .{ &self.document, &self.shadows };
            const rules = if (tree == 0) document else blk: {
                if (shadows.items.len < tree) {
                    try shadows.appendNTimes(allocator, .{}, tree - shadows.items.len);
                }
                break :blk &shadows.items[tree - 1];
            };
            const list: *RuleList = switch (placement) {
                .parent => |key| try rules.parent.list(allocator, key),
                .subject => |key| try rules.subject.list(allocator, key),
                .other => &rules.other_rules,
            };
            var placed = rule;
            placed.run = @intCast(list.len);
            if (list.len != 0 and sameLeft(list.items(.selector)[list.len - 1], rule.selector)) {
                placed.run = list.items(.run)[list.len - 1];
            }
            try list.append(allocator, placed);
            // Resets alone set nothing
            self.has_rules = self.has_rules or is_reset == false;
            if (rule.priority & IMPORTANT_BIT != 0) {
                self.has_important = true;
            }
        }

        fn stampRules(self: *Self, sm: *const StyleManager) void {
            self.document.stamp(sm);
            for (self.shadows.items) |*rules| {
                rules.stamp(sm);
            }
            if (comptime has_resets) {
                self.resets.document.stamp(sm);
                for (self.resets.shadows.items) |*rules| {
                    rules.stamp(sm);
                }
            }
        }

        fn stampRuleList(sm: *const StyleManager, rules: *RuleList) void {
            for (rules.items(.priority)) |*priority| {
                priority.* |= sm.layerRank(priority.*) << RANK_SHIFT;
            }
        }

        // Drops the document's rules from doc order `cut` on. Its trees' are
        // in their own lists.
        fn truncate(self: *Self, cut: u32) void {
            self.document.truncate(cut);
            if (comptime has_resets) {
                self.resets.document.truncate(cut);
            }
        }

        // A list holds its rules in doc order: those from `cut` on are its tail
        fn truncateRuleList(rules: *RuleList, cut: u32) void {
            const priorities = rules.items(.priority);
            var len = rules.len;
            while (len > 0 and docOrder(priorities[len - 1]) >= cut) {
                len -= 1;
            }
            rules.shrinkRetainingCapacity(len);
        }

        fn ownProps(self: *Self, allocator: Allocator, el: *Element, frame: *Frame) Computed {
            comptime std.debug.assert(Cascaded == Computed);
            const memo = self.freshMemo(frame);
            if (memo.getPtr(el)) |cached| {
                return load(cached.*);
            }
            const computed = self.compute(el, frame);
            const index = frame._style_manager.claimSlot(el) orelse return computed;
            memo.put(allocator, index, store(computed)) catch |err| {
                log.warn(.browser, "StyleManager memo", .{ .err = err });
                return computed;
            };
            self.fills += 1;
            if (self.detached == false and el.asNode().isConnected() == false) {
                self.detached = true;
            }
            return computed;
        }

        /// One of ownProps' values, for a caller that reads one: ownProps
        /// copies them all.
        fn ownProp(self: *Self, allocator: Allocator, el: *Element, comptime field: []const u8, frame: *Frame) @FieldType(Computed, field) {
            if (Stored == Computed) {
                if (self.freshMemo(frame).getPtr(el)) |cached| {
                    return @field(cached, field);
                }
            }
            return @field(self.ownProps(allocator, el, frame), field);
        }

        /// ownProp for two values, from the one lookup.
        fn ownPair(self: *Self, allocator: Allocator, el: *Element, comptime first: []const u8, comptime second: []const u8, frame: *Frame) struct { @FieldType(Computed, first), @FieldType(Computed, second) } {
            if (Stored == Computed) {
                if (self.freshMemo(frame).getPtr(el)) |cached| {
                    return .{ @field(cached, first), @field(cached, second) };
                }
            }
            const computed = self.ownProps(allocator, el, frame);
            return .{ @field(computed, first), @field(computed, second) };
        }

        /// Resolves the path up to the first memoized ancestor, so each
        /// element is cascaded once per memo version however deep the tree.
        fn inheritedProps(self: *Self, allocator: Allocator, el: *Element, frame: *Frame) Computed {
            const memo = self.freshMemo(frame);
            // The usual read: no path to keep
            if (memo.get(el)) |cached| {
                return load(cached);
            }
            // Reentrant: a container query sizes its container mid-cascade
            const base = self.path.items.len;
            defer self.path.shrinkRetainingCapacity(base);
            var above: Computed = .{};
            var current: ?*Element = el;
            while (current) |elem| : (current = elem.asNode().flatTreeParentElement(frame)) {
                if (memo.getPtr(elem)) |cached| {
                    above = load(cached.*);
                    break;
                }
                if (comptime lp.IS_TEST) {
                    self.cascades += 1;
                }
                self.path.append(allocator, .{ .el = elem, .own = self.compute(elem, frame) }) catch |err| {
                    log.warn(.browser, "StyleManager path", .{ .err = err });
                    // Degrades to the element's own values, without its ancestors
                    return .resolve(self.compute(el, frame), .{});
                };
            }

            // The walk stopped at a memoized ancestor, whose tree is el's,
            // or at the root of el's tree.
            const path = self.path.items[base..];
            if (current == null and path.len != 0 and self.detached == false) {
                self.detached = path[path.len - 1].el.asNode().isConnected() == false;
            }
            self.fills += path.len;
            var storing = true;
            var it = std.mem.reverseIterator(path);
            while (it.next()) |step| {
                above = .resolve(step.own, above);
                if (storing) {
                    // Not below an ancestor that isn't stored: dropInherited
                    // stops at an uncached element
                    const index = frame._style_manager.claimSlot(step.el) orelse {
                        storing = false;
                        continue;
                    };
                    memo.put(allocator, index, store(above)) catch |err| {
                        log.warn(.browser, "StyleManager memo", .{ .err = err });
                        storing = false;
                    };
                }
            }
            return above;
        }

        fn fresh(self: *const Self, frame: *const Frame) bool {
            return self.memo_version == frame.page_group.style_version;
        }

        fn store(computed: Computed) Stored {
            return if (Stored == Computed) computed else .pack(computed);
        }

        fn load(stored: Stored) Computed {
            return if (Stored == Computed) stored else stored.unpack();
        }

        fn freshMemo(self: *Self, frame: *Frame) *Records(Stored) {
            const version = frame.page_group.style_version;
            if (self.memo_version != version) {
                self.memo.clear();
                self.detached = false;
                self.memo_version = version;
            }
            return &self.memo;
        }

        fn compute(self: *const Self, el: *Element, frame: *Frame) Cascaded {
            // Debug only check to make sure any attribute we access is known.
            // Protects against adding reads to un-tracked attributes.
            const previous = fill_check.enter(&frame._style_manager);
            defer fill_check.exit(previous);

            var p: Cascaded = .{};
            if (@hasDecl(Spec, "startFromUa")) {
                Spec.startFromUa(&p, el);
            }
            var priorities: Priorities(Declared) = .initFill(0);

            if (comptime Declared.names.len != 0) {
                const inline_style = inlineDeclared(Declared, el, frame);
                if (inline_style.isEmpty() == false) {
                    inline for (.{ .normal, .important }, .{ INLINE_PRIORITY, INLINE_IMPORTANT_PRIORITY }) |importance, priority| {
                        const inline_declared = inline_style.resolved(importance, .{ .style_manager = &frame._style_manager, .el = el });
                        inline for (fields) |field| {
                            if (@field(inline_declared, field)) |value| {
                                @field(p, field) = value;
                                priorities.set(@field(Field, field), priority);
                            }
                        }
                    }
                }
            }

            if (self.has_rules) {
                applyRules(&self.document, self.shadows.items, &p, &priorities, el, frame);
            }
            if (comptime has_resets) {
                const takes_resets = if (comptime @hasDecl(Spec, "takesResets")) Spec.takesResets(&p, el, frame) else Spec.isReset(p) == false;
                if (takes_resets) {
                    applyRules(&self.resets.document, self.resets.shadows.items, &p, &priorities, el, frame);
                }
            }

            if (@hasDecl(Spec, "finish")) {
                Spec.finish(&p, el, frame, &priorities);
            }
            return p;
        }

        // Whether an !important rule beats a normal inline declaration of the
        // properties `declared` sets: the cascade seeded with just that
        // declaration, every other property out of reach.
        fn importantRuleWins(self: *const Self, declared: *const Declared, el: *Element, frame: *Frame) bool {
            if (self.has_important == false or declaresAny(declared) == false) {
                return false;
            }
            var p: Cascaded = .{};
            var priorities: Priorities(Declared) = .initFill(INLINE_IMPORTANT_PRIORITY);
            inline for (fields) |field| {
                if (@field(declared, field) != null) {
                    priorities.set(@field(Field, field), INLINE_PRIORITY);
                }
            }

            applyRules(&self.document, self.shadows.items, &p, &priorities, el, frame);
            if (comptime has_resets) {
                applyRules(&self.resets.document, self.resets.shadows.items, &p, &priorities, el, frame);
            }

            inline for (fields) |field| {
                if (@field(declared, field) != null and priorities.get(@field(Field, field)) != INLINE_PRIORITY) {
                    return true;
                }
            }
            return false;
        }

        // checkRules keeps the strongest rule per property, so the order the
        // lists are walked in doesn't change the result.
        fn applyRules(of_document: *const Rules, of_shadows: []const Rules, p: *Cascaded, priorities: *Priorities(Declared), el: *Element, frame: *Frame) void {
            var has: ElementHas = .{};
            const document = frame.document.asNode();
            const trees = frame._style_manager.elementTrees(el) orelse {
                return of_document.apply(p, priorities, el, &has, .{ .scope = document }, frame);
            };
            if (trees.own == 0) {
                of_document.apply(p, priorities, el, &has, .{ .scope = document }, frame);
            } else if (shadowRules(of_shadows, trees.own)) |rules| {
                rules.apply(p, priorities, el, &has, .{ .scope = document, .tree = trees.own_root }, frame);
            }
            // A host, matched by the :host rules of the tree it hosts. A
            // compound with a class or tag never matches the featureless host:
            // they're all in other_rules.
            if (shadowRules(of_shadows, trees.hosted)) |rules| {
                checkRules(&rules.other_rules, p, priorities, el, &has, .{ .scope = document, .tree = trees.hosted_root }, frame);
            }
        }

        fn shadowRules(shadows: []const Rules, tree: u16) ?*const Rules {
            if (tree == 0 or tree > shadows.len) {
                return null;
            }
            return &shadows[tree - 1];
        }

        inline fn count(comptime field: std.meta.FieldEnum(Work)) void {
            if (comptime lp.IS_TEST) {
                @field(work, @tagName(field)) += 1;
            }
        }

        // Where rule i's run starts (see Rule.run): what rejected it for el
        // rejects the rest, which the walk then steps over.
        fn skipRun(all: *const RuleList.Slice, i: usize, el: *Element, ctx: SelectorList.Context, nth: *SelectorList.NthCache, frame: *Frame) usize {
            const start = all.items(.run)[i];
            if (comptime lp.IS_DEBUG) {
                for (all.items(.selector)[start .. i + 1]) |skipped| {
                    std.debug.assert(matchesSelector(el, skipped, ctx, nth, frame) == false);
                }
            }
            return start;
        }

        // `rules` are of ctx's tree
        fn checkRules(rules: *const RuleList, p: *Cascaded, priorities: *Priorities(Declared), el: *Element, has: *ElementHas, ctx: SelectorList.Context, frame: *Frame) void {
            const nth = frame._style_manager.nthCache();
            const all = rules.slice();
            // Last first: among rules of equal specificity the later one is
            // the stronger, and the ones it beats are then skipped unmatched.
            var i = all.len;
            rules: while (i > 0) {
                i -= 1;
                const priority = all.items(.priority)[i];
                const rule = &all.items(.props)[i];
                const selector = all.items(.selector)[i];
                const parent_needs = all.items(.parent_needs)[i];
                const ancestor_needs = all.items(.ancestor_needs)[i];
                if (parent_needs != 0) {
                    const parent = has.parent orelse blk: {
                        const parent = KeyBits.ofParent(el);
                        has.parent = parent;
                        break :blk parent;
                    };
                    // A parent without one of them fails the `>`, whatever
                    // the rest of the selector says.
                    if (parent_needs & ~parent != 0) {
                        i = skipRun(&all, i, el, ctx, nth, frame);
                        continue;
                    }
                }
                if (ancestor_needs != 0) {
                    const ancestors = has.ancestors orelse blk: {
                        const ancestors = frame._style_manager.ancestorFilter(el);
                        has.ancestors = ancestors;
                        break :blk ancestors;
                    };
                    // No ancestor carries one of the tokens the selector needs
                    if (ancestor_needs & ~ancestors != 0) {
                        i = skipRun(&all, i, el, ctx, nth, frame);
                        continue;
                    }
                }
                var matched = false;
                // Only the properties the rule sets: one or two, of many
                var set = rule.set.iterator();
                while (set.next()) |f| {
                    // Only a rule that sets a property nothing stronger has set
                    // yet is worth matching, once.
                    if (priority <= priorities.getPtrConst(f).*) {
                        continue;
                    }
                    if (matched == false) {
                        count(.matches);
                        switch (SelectorList.matchSides(el, selector, ctx, nth, frame)) {
                            .both => {},
                            .subject_failed => continue :rules,
                            .left_failed => {
                                i = skipRun(&all, i, el, ctx, nth, frame);
                                continue :rules;
                            },
                        }
                        const container = all.items(.container)[i];
                        if (container != 0 and frame._style_manager.containerRuleMatches(el, container) == false) {
                            continue :rules;
                        }
                        matched = true;
                        if (rule.unresolved != 0) {
                            applyUnresolved(frame._style_manager.var_blocks.items[rule.unresolved - 1], priority, p, priorities, el, frame);
                            continue :rules;
                        }
                    }
                    switch (f) {
                        inline else => |field| @field(p, @tagName(field)) = @field(rule.values, @tagName(field)),
                    }
                    priorities.set(f, priority);
                }
            }
        }

        // A matching rule's block, parsed with el's variables.
        fn applyUnresolved(block: []const Var.Declaration, priority: u64, p: *Cascaded, priorities: *Priorities(Declared), el: *Element, frame: *Frame) void {
            const resolver: Var.Resolver = .{ .style_manager = &frame._style_manager, .el = el };
            var declared: Declared = .{};
            for (block) |declaration| {
                var buf: Var.Buffer = undefined;
                declared.apply(declaration.id, resolver.resolve(declaration.id, declaration.value, &buf));
            }
            inline for (fields) |field| {
                if (@field(declared, field)) |value| {
                    const f = @field(Field, field);
                    if (priority > priorities.get(f)) {
                        @field(p, field) = value;
                        priorities.set(f, priority);
                    }
                }
            }
        }
    };
}

/// An option or optgroup of a drop-down select (a menu list), or an option in such an optgroup:
/// the select shows its chosen option itself, so their text is laid out nowhere (see
/// Range.measureText; they're still in innerText, the accessibility tree, and can be chosen).
pub fn inMenuList(el: *Element) bool {
    switch (el.getTag()) {
        .option, .optgroup, .hr => {},
        else => return false,
    }
    var parent = el.parentElement() orelse return false;
    if (parent.getTag() == .optgroup) {
        parent = parent.parentElement() orelse return false;
    }
    const select = parent.is(Element.Html.Select) orelse return false;
    return select.isMenuList();
}

/// Not rendered whatever its display: see Cascaded.never_rendered.
pub fn neverRendered(el: *Element) bool {
    return el.getTag() == .noscript or inClosedDetails(el);
}

/// Whether getComputedStyle reports none for an element neverRendered hides
/// and no author rule styles. A <noscript> does. A closed <details>' content
/// keeps its own display unless the UA hides it anyway: Chrome hides that
/// content with ::details-content, not with its display.
pub fn neverRenderedReportsNone(el: *Element, frame: *Frame) bool {
    return el.getTag() == .noscript or matchesUaDisplayNoneRule(el, frame);
}

/// A child of a closed <details> other than its summary.
fn inClosedDetails(el: *Element) bool {
    const parent = el.parentElement() orelse return false;
    const details = parent.is(Element.Html.Details) orelse return false;
    if (!details.isClosed()) return false;
    return el.getTag() != .summary or details.summary() != el;
}

/// A <summary> entering or leaving a closed <details>: it can make another
/// summary the first, which inClosedDetails reads.
fn movesClosedDetailsSummary(parent: *Node, child: *Element) bool {
    if (child.getTag() != .summary) return false;
    const details = parent.is(Element.Html.Details) orelse return false;
    return details.isClosed();
}

/// Centralizes UA-stylesheet display:none truth so `getComputedStyle().display`
/// (via `hasDisplayNone`) and `el.checkVisibility()` (via `isHidden`) agree.
/// Spec: HTML Rendering §15.3.1 "Hidden elements".
fn matchesUaDisplayNoneRule(el: *Element, frame: *Frame) bool {
    // Tag check first: O(1) switch, exits for the ~95% of elements with
    // ordinary tags before we touch the attribute list.
    const tag = el.getTag();
    if (tag.isHiddenByUaStylesheet()) return true;

    // until-found hides with content-visibility instead, see Visibility.finish
    if (el.hasAttributeInterned("hidden") and el.isHiddenUntilFound() == false) return true;

    // input[type="hidden" i] { display: none !important }
    // _input_type is parsed case-insensitively at attribute-set time.
    if (tag == .input) {
        if (el.is(Input)) |input| {
            if (input._input_type == .hidden) return true;
        }
    }

    if (tag == .dialog) {
        // dialog:not([open]) { display: none }
        // dialog:popover-open { display: block }
        if (!el.hasAttributeSafe(comptime .wrap("open")) and !popover.isOpen(el, frame)) return true;
    } else if (el.hasAttributeInterned("popover") and !popover.isOpen(el, frame)) {
        // [popover]:not(:popover-open):not(dialog[open]) { display: none }
        return true;
    }

    // A closed details' content, all but its first summary, is neverRendered,
    // which beats an author display too
    return false;
}

/// Add a rule's declarations under `selector_text`: a style rule's own
/// selector or, for a nested rule, that selector resolved against its parent's.
/// Returns what addSelectorRules does.
fn addStoredRule(self: *StyleManager, entry: *const RuleStore.Entry, selector_text: []const u8, layer: u16) !bool {
    if (selector_text.len == 0) {
        return false;
    }
    try self.cascade.addRule(self, selector_text, &entry._block, if (layer == NO_LAYER) null else layer, self.current_container, self.current_base, self.current_tree, self.current_sheet);
    const folded = extractDeclared(Declarations, &entry._block, self.frame);
    const lazy = try self.extractLazyDeclarations(&entry._block);

    // A custom rule holds selector_text until the property is looked up, but it
    // doesn't need a copy: the sheet frees a rule's selector only along with
    // sheetModified(), and every lookup rebuilds first.
    if (folded.isEmpty()) {
        return self.addSelectorRules(selector_text, &no_declarations, &no_declarations, null, lazy, layer);
    }
    var blocks: Var.Blocks = undefined;
    const unresolved = folded.uses_var and try self.unresolvedBlocks(&folded, &blocks);
    const blocks_ptr: ?*const Var.Blocks = if (unresolved) &blocks else null;
    const normal = folded.props(.normal);
    if (folded.anyImportant() == false) {
        return self.addSelectorRules(selector_text, &normal, &no_declarations, blocks_ptr, lazy, layer);
    }
    const important = folded.props(.important);
    return self.addSelectorRules(selector_text, &normal, &important, blocks_ptr, lazy, layer);
}

// Fills `blocks` with the rule's declarations of each group that reads a
// var(). False when no group reads one.
// Out of line: inlined into addStoredRule, the rules that never get here pay
// for it (the style perf scenario went +0.4% instructions).
noinline fn unresolvedBlocks(self: *StyleManager, folded: *const Slots(Declarations), blocks: *Var.Blocks) !bool {
    const arena = self.arena.allocator();
    var any = false;
    inline for (.{ .normal, .important }, 0..) |importance, i| {
        const block = try folded.unresolved(arena, importance);
        inline for (group_fields, 0..) |field, group| {
            const own = try Var.blockOf(@FieldType(Declarations, field), arena, block) orelse &.{};
            blocks[i][group] = own;
            any = any or own.len != 0;
        }
    }
    return any;
}

const no_declarations: Declarations = .{};

/// A style rule appended at or after the sheet that emitted the last rule is
/// last in cascade order, so it joins the buckets directly. Anything else
/// takes the rebuild path.
pub fn ruleInserted(self: *StyleManager, sheet: *CSSStyleSheet, index: u32) void {
    if (self.dirty or !self.sheetApplies(sheet)) {
        // The pending rebuild reads the sheet's rules and picks it up.
        return;
    }
    if (self.pending_sheets.items.len != 0) {
        if (std.mem.findScalar(*CSSStyleSheet, self.pending_sheets.items, sheet) != null) {
            // Its pending add reads every rule it has by then
            return;
        }
        // Added now, a rule of a sheet after them would number ahead of
        // their rules
        return self.sheetModified();
    }
    const entry = &sheet._store.entries()[index];
    // A rule with nested rules takes the rebuild path, which adds them.
    if (entry._kind != .style or entry._children != null or !self.appendable(sheet, index)) {
        return self.sheetModified();
    }
    const before = self.next_doc_order;
    const source = self.cascade.sourceCount();
    const animations = self.animationRuleCount();
    self.current_base = self.sheetBase(sheet) catch return self.sheetModified();
    self.current_sheet = sheet;
    const changed = self.addStoredRule(entry, entry.text(), NO_LAYER) catch return self.sheetModified();
    self.placeSources(source, sheet);
    if (self.next_doc_order != before and sheet != self.last_rule_sheet) {
        self.last_rule_sheet = sheet;
        self.last_rule_start = before;
    }
    if (self.animationRuleCount() != animations) {
        Frame.css_animations.documentChanged(self.frame);
    }
    if (!changed) {
        // Nothing tracked changed, so every memoized answer still holds.
        return;
    }
    Frame.change.rulesChanged(self.frame);
}

fn appendable(self: *const StyleManager, sheet: *CSSStyleSheet, index: u32) bool {
    if (index + 1 != sheet._store.length()) {
        return false;
    }
    return self.lastInCascade(sheet);
}

// Whether `sheet` is last_rule_sheet or one after it, of the document's own
// sheets then its adopted ones: its rules are last in document order
fn lastInCascade(self: *const StyleManager, sheet: *CSSStyleSheet) bool {
    const document = self.frame.document;
    const own: []const *CSSStyleSheet = if (document._style_sheets) |sheets| sheets._sheets.items else &.{};
    var past_last = self.last_rule_sheet == null;
    for (own) |s| {
        if (s == self.last_rule_sheet) {
            past_last = true;
        }
        if (s == sheet) {
            return past_last;
        }
    }
    const adopted = &document._adopted_style_sheets;
    for (adopted.items()) |s| {
        if (s == self.last_rule_sheet) {
            past_last = true;
        }
        if (s == sheet) {
            // A shadow root adopting it too needs the rule in its tree
            return past_last and adopted.count(sheet) == sheet._adoptions;
        }
    }
    return false;
}

/// The lazy declarations of a block. Names within one
/// declaration block are already unique, so there is nothing to dedup here.
fn extractLazyDeclarations(self: *StyleManager, block: *const DeclarationBlock) !LazyDeclarations {
    const arena = self.arena.allocator();

    var declared: std.ArrayList(LazyDeclaration) = .empty;
    var lazy_animation: LazyAnimation = .{};
    var it = block.iterator(&self.frame.page_group.css_custom_names);
    while (it.next()) |declaration| {
        if (isLazy(declaration.id)) {
            // Not duping declaration.value is risky, but ok. Any write to the
            // declaration which would free the value also makes the StyleManager
            // as dirty and a rebuild would happen 100% of the time before the
            // freed value was accessed.
            try declared.append(arena, .{
                .id = declaration.id,
                .value = declaration.value,
                .important = declaration.important,
            });
        } else if (Animation.Property.fromId(declaration.id)) |animation_property| {
            lazy_animation.declare(animation_property, declaration.value, declaration.important);
        }
    }
    return .{ .declared = declared.items, .animation = lazy_animation };
}

pub const BucketKey = union(enum) {
    other,
    tag: Tag,
    id: []const u8,
    class: []const u8,

    fn rank(self: BucketKey) u2 {
        return switch (self) {
            .other => 0,
            .tag => 1,
            .class => 2,
            .id => 3,
        };
    }

    // On a tie the later one wins
    fn orBetter(self: BucketKey, candidate: BucketKey) BucketKey {
        return if (candidate.rank() >= self.rank()) candidate else self;
    }
};

/// Where a group files a rule.
const Placement = union(enum) {
    other,
    parent: BucketKey,
    subject: BucketKey,
};

/// Null for a selector we skip (see getBucketKey).
fn placeSelector(selector: Selector.Selector) ?Placement {
    const key = getBucketKey(selector.rightmost()) orelse return null;
    if (key != .other) {
        // our goal is just to limit things that end up in .other
        return .{ .subject = key };
    }

    const compound = parentCompound(selector) orelse return .other;
    const parent_key = getBucketKey(compound) orelse return .other;
    if (parent_key == .other) {
        return .other;
    }
    return .{ .parent = parent_key };
}

/// The compound a `>` requires the subject's parent to match, looking past
/// any `+`/`~` chain (siblings share the parent).
fn parentCompound(selector: Selector.Selector) ?Selector.Compound {
    const i = parentSegment(selector) orelse return null;
    return if (i == 0) selector.first() else selector.segments()[i - 1].compound();
}

// The `>` whose left compound is the subject's parent: the subject's own,
// or a sibling's before it (same parent)
fn parentSegment(selector: Selector.Selector) ?usize {
    var i = selector.segments().len;
    while (i > 0) {
        i -= 1;
        switch (selector.segments()[i].combinator) {
            .next_sibling, .subsequent_sibling => {},
            .child => return i,
            .descendant => return null,
        }
    }
    return null;
}

/// What checkRules learned about the element, computed on the first rule that asks.
const ElementHas = struct {
    parent: ?u64 = null,
    ancestors: ?AncestorFilter.Bits = null,
};

// The rulesets whose rules can match an element: its tree's, and for a host
// the shadow tree's it hosts (:host rules). NO_TREE for a tree without
// sheets. The roots are what the selectors match in.
pub const Trees = struct {
    own: u16,
    hosted: u16,
    own_root: ?*ShadowRoot,
    hosted_root: ?*ShadowRoot,

    pub fn has(self: Trees, tree: u16) bool {
        return tree == self.own or tree == self.hosted;
    }

    // How a rule of `tree`, which `has`, is matched. Outside @scope, a
    // stylesheet's :scope is the root element.
    pub fn context(self: Trees, tree: u16, selector: Selector.Selector, document: *Node) SelectorList.Context {
        const root = if (tree != self.own)
            self.hosted_root
        else if (tree == self.hosted and subjectIsHost(selector))
            self.hosted_root
        else
            self.own_root;
        return .{ .scope = document, .tree = root };
    }
};

// Null without shadow roots: every rule and element is the document's, which
// the hot loops then don't check.
pub fn elementTrees(self: *const StyleManager, el: *Element) ?Trees {
    // Small enough to inline: called for every element and var() lookup
    if (self.frame.page_group.element_shadow_roots.count() == 0) {
        return null;
    }
    return self.scopedTrees(el);
}

noinline fn scopedTrees(self: *const StyleManager, el: *Element) Trees {
    const own_root = el.asNode().containingShadowRoot();
    const hosted_root = el.hostedShadowRoot(self.frame);
    return .{
        .own = if (own_root) |shadow| self.tree_ids.get(shadow) orelse NO_TREE else 0,
        .hosted = if (hosted_root) |shadow| self.tree_ids.get(shadow) orelse NO_TREE else NO_TREE,
        .own_root = own_root,
        .hosted_root = hosted_root,
    };
}

/// A Bloom filter, per element, of the classes, ids and tags its
/// ancestors carry, limited to those some selector needs on an ancestor of its
/// subject. A rule needing one the filter lacks can't match, so checkRules
/// skips it without walking up the tree. A false positive only means a full
/// match. Valid while neither the tree nor anything a selector reads changes:
/// keyed on dom_version + style_version, like nthCache.
const AncestorFilter = struct {
    const Bits = u64;

    // Every token some selector needs on an ancestor, by hash
    tokens: std.AutoHashMapUnmanaged(u64, void) = .empty,
    // An element's filter, kept until something adds a bit it lacks: a token
    // to an ancestor (tokensAdded), the element to other ancestors (moved),
    // a token to the set (needed). A bit too many only rejects less, so a
    // removal keeps them. An element has one only if its ancestors do.
    memo: Records(Bits) = .{},
    // of()'s scratch: the ancestors without a memoized filter, nearest first
    path: std.ArrayList(*Element) = .empty,

    fn bits(hash: u64) Bits {
        const one: Bits = 1;
        return (one << @as(u6, @truncate(hash))) | (one << @as(u6, @truncate(hash >> 6)));
    }

    fn tagHash(tag: Tag) u64 {
        return std.hash.int(@as(u64, @backingInt(tag)));
    }

    fn nameHash(name: []const u8) u64 {
        return std.hash.Wyhash.hash(0, name);
    }

    // The compounds left of a `>` or ` ` are ancestors of the subject. One
    // left of `+`/`~` is a sibling of the compound to its right, which is the
    // subject, an ancestor of it, or a sibling of either: same parent.
    fn needed(self: *AncestorFilter, allocator: Allocator, selector: Selector.Selector) Allocator.Error!Bits {
        // The parent's compound is parent_needs': this filter can't reject
        // what that doesn't already
        const parent = parentSegment(selector);
        var needs: Bits = 0;
        for (selector.segments(), 0..) |segment, i| {
            switch (segment.combinator) {
                .descendant, .child => {},
                .next_sibling, .subsequent_sibling => continue,
            }
            if (i == parent) {
                continue;
            }
            const compound = if (i == 0) selector.first() else selector.segments()[i - 1].compound();
            for (compound.parts) |part| {
                const hash = switch (part) {
                    .tag => |tag| tagHash(tag),
                    .id => |id| nameHash(id),
                    .class => |class| nameHash(class),
                    else => continue,
                };
                const entry = try self.tokens.getOrPut(allocator, hash);
                if (entry.found_existing == false) {
                    // An ancestor carrying it has a filter without its bits
                    self.memo.clear();
                }
                needs |= bits(hash);
            }
        }
        return needs;
    }

    // el's own tokens, as a filter of its descendants sees them
    fn own(self: *const AncestorFilter, el: *Element) Bits {
        var b: Bits = 0;
        if (selectorTag(el)) |tag| {
            b |= self.add(tagHash(tag));
        }
        if (el.getAttributeInterned("id")) |id| {
            b |= self.add(nameHash(id));
        }
        if (el.getAttributeInterned("class")) |class_attr| {
            var it = std.mem.tokenizeAny(u8, class_attr, &.{ '\t', '\n', 0x0C, '\r', ' ' });
            while (it.next()) |class| {
                b |= self.add(nameHash(class));
            }
        }
        return b;
    }

    fn add(self: *const AncestorFilter, hash: u64) Bits {
        return if (self.tokens.contains(hash)) bits(hash) else 0;
    }

    // The nearest element up the `_parent` chain matchDescendant walks
    fn parentElement(el: *Element) ?*Element {
        var node = el.asNode()._parent;
        while (node) |n| : (node = n._parent) {
            if (n.is(Element)) |parent| {
                return parent;
            }
        }
        return null;
    }

    fn of(self: *AncestorFilter, sm: *StyleManager, el: *Element) Bits {
        if (self.memo.get(el)) |b| {
            return b;
        }

        const allocator = sm.arena.allocator();
        self.path.clearRetainingCapacity();
        var above: Bits = 0;
        var current: ?*Element = el;
        while (current) |e| : (current = parentElement(e)) {
            if (self.memo.get(e)) |b| {
                // e's filter is its ancestors'; the path below e sees e too
                above = b | self.own(e);
                break;
            }
            self.path.append(allocator, e) catch {
                // Saturated: rejects nothing
                return std.math.maxInt(Bits);
            };
        }

        // Down from the topmost unmemoized ancestor: each one's filter is its
        // parent's plus the parent's own tokens.
        var kept = true;
        var i = self.path.items.len;
        while (i > 0) {
            i -= 1;
            const e = self.path.items[i];
            if (sm.claimSlot(e)) |index| {
                self.memo.put(allocator, index, above) catch {
                    kept = false;
                };
            } else {
                kept = false;
            }
            if (i > 0) {
                above |= self.own(e);
            }
        }
        if (kept == false) {
            // A hole in the path would let a descendant keep an entry its
            // ancestor no longer has, which moved() relies on
            self.memo.clear();
        }
        return above;
    }

    // `node` was inserted: a subtree carrying filters from where it was before
    // drops them. A fresh one has none.
    fn moved(self: *AncestorFilter, node: *Node) void {
        const el = node.is(Element) orelse return;
        if (self.memo.contains(el) == false) {
            // Nor does anything under it (see memo)
            return;
        }
        var tw = TreeWalker.Full.init(node, .{});
        while (tw.next()) |n| {
            const e = n.is(Element) orelse continue;
            if (self.memo.remove(e) == false) {
                tw.skipChildren();
            }
        }
    }

    // el's class or id went from `old` to `new`: its descendants' filters
    // lack the bits of a token it gained that some rule needs. Its own
    // filter is its ancestors'.
    fn tokensAdded(self: *AncestorFilter, el: *Element, comptime kind: enum { class, id }, old: ?[]const u8, new: ?[]const u8) void {
        if (self.memo.count() == 0 or el.firstElementChild() == null) {
            return;
        }
        if (kind == .id) {
            // One token, as own() reads it
            const id = new orelse return;
            if (old) |o| {
                if (std.mem.eql(u8, o, id)) {
                    return;
                }
            }
            if (self.tokens.contains(nameHash(id))) {
                self.memo.clear();
            }
            return;
        }
        var it = std.mem.tokenizeAny(u8, new orelse return, &.{ '\t', '\n', 0x0C, '\r', ' ' });
        while (it.next()) |token| {
            if (self.tokens.contains(nameHash(token)) == false) {
                continue;
            }
            if (old) |o| {
                var was = std.mem.tokenizeAny(u8, o, &.{ '\t', '\n', 0x0C, '\r', ' ' });
                const had = while (was.next()) |w| {
                    if (std.mem.eql(u8, w, token)) break true;
                } else false;
                if (had) {
                    continue;
                }
            }
            self.memo.clear();
            return;
        }
    }
};

/// The tag a tag selector matches el by. An element without a dedicated Tag
/// (another namespace's dir or li, an XML item) matches by its name
/// (matchesPart), so it's filed under the tag of that name.
pub fn selectorTag(el: *Element) ?Tag {
    const tag = el.getTag();
    if (tag != .unknown) {
        return tag;
    }
    var buf: [32]u8 = undefined;
    const name = el.getLocalName();
    if (name.len > buf.len) {
        return null;
    }
    return std.meta.stringToEnum(Tag, std.ascii.lowerString(&buf, name));
}

/// A tag, id or class as one of 64 bits: an element's set holds every bit a
/// compound's tags, ids and classes need, or the compound can't match it.
const KeyBits = struct {
    fn ofParent(el: *Element) u64 {
        const parent = el.asNode()._parent orelse return 0;
        const parent_el = parent.is(Element) orelse return 0;
        const tag = parent_el.getTag();
        if (tag == .unknown) {
            // Matches a tag selector by name
            return std.math.maxInt(u64);
        }
        var bits = ofTag(tag);
        if (parent_el.getId()) |id| {
            bits |= ofName(id);
        }
        if (parent_el.getClassName()) |class_attr| {
            // The separators classAttributeContains splits on
            var it = std.mem.tokenizeAny(u8, class_attr, &.{ '\t', '\n', 0x0C, '\r', ' ' });
            while (it.next()) |class| {
                bits |= ofName(class);
            }
        }
        return bits;
    }

    fn needed(compound: Selector.Compound) u64 {
        var bits: u64 = 0;
        for (compound.parts) |part| {
            switch (part) {
                .tag => |tag| bits |= ofTag(tag),
                .id => |id| bits |= ofName(id),
                .class => |class| bits |= ofName(class),
                else => {},
            }
        }
        return bits;
    }

    fn ofTag(tag: Tag) u64 {
        return bit(std.hash.int(@as(u64, @backingInt(tag))));
    }

    fn ofName(name: []const u8) u64 {
        return bit(std.hash.Wyhash.hash(0, name));
    }

    fn bit(hash: u64) u64 {
        return @as(u64, 1) << @intCast(hash >> 58);
    }
};

/// Optimization. A lone `:where(X)` matches exactly what X does. What changes
/// is its priority (it has zero specificity). So we need to remain aware of
/// the :where with respect to the priority, but we can unwrap so that it
/// hopefully doesn't land in the .other list. getBucketKey already has some
/// optimization for :where(...), but unwrapping simple cases provides even
/// greater optimization benefits, e.g. `:where(.gap > :not(:last-child))` is
/// keyed by its parent.
pub fn unwrapWhere(selector: Selector.Selector) Selector.Selector {
    if (selector.segments().len != 0 or selector.first().parts.len != 1) {
        return selector;
    }

    const inner = switch (selector.first().parts[0]) {
        .pseudo_class => |pc| switch (pc) {
            .where => |list| list,
            else => return selector,
        },
        else => return selector,
    };
    if (inner.len != 1 or getBucketKey(inner[0].rightmost()) == null) {
        return selector;
    }
    return inner[0];
}

/// Returns the best bucket key for a compound selector, or null if the
/// selector should be skipped: a pseudo-element, or one the parser marked as
/// never matching (active, visited, etc.). `:focus`, `:focus-within` and
/// `:target` are kept: a focus move or fragment change drops what they reach.
/// Priority: id > class > tag > other
pub fn getBucketKey(compound: Selector.Compound) ?BucketKey {
    var best_key: BucketKey = .other;

    for (compound.parts) |part| {
        switch (part) {
            .id => |id| best_key = best_key.orBetter(.{ .id = id }),
            .class => |class| best_key = best_key.orBetter(.{ .class = class }),
            .tag => |tag| best_key = best_key.orBetter(.{ .tag = tag }),
            .tag_name => {
                // Custom tag - put in other bucket (can't efficiently look up)
                // Keep current best_key if we have something better
            },
            .pseudo_class => |pc| {
                switch (pc) {
                    // The element _has_ to match the argument, so we can key
                    // this to whatever the argument's subject requires. A list
                    // (`:where(.a, .b)`) doesn't have to match any, so that
                    // always lands in .other
                    .where, .is => |list| if (list.len == 1) {
                        // An argument we'd skip gives no key
                        const inner = getBucketKey(list[0].rightmost()) orelse continue;
                        best_key = best_key.orBetter(inner);
                    },
                    else => {},
                }
            },
            .pseudo_element, .never => return null,
            .universal, .attribute => {},
        }
    }

    return best_key;
}

/// Extracts the tracked properties from a declaration block. The block holds
/// one entry per name in first-declared order, so folding it in order gives a
/// shorthand and its longhands the same precedence as the source text.
fn extractDeclared(comptime Declared: type, block: *const DeclarationBlock, frame: *const Frame) Slots(Declared) {
    var slots: Slots(Declared) = .{};
    var it = block.iterator(&frame.page_group.css_custom_names);
    while (it.next()) |declaration| {
        slots.apply(declaration.id, declaration.value, declaration.important);
    }
    return slots;
}

// See CONTEXT_BIT
fn contextBit(selector: Selector.Selector, important: bool) u64 {
    return if (subjectIsHost(selector) == important) CONTEXT_BIT else 0;
}

// A :host rule matches the host from inside its shadow tree; any other rule
// matches an element from its own tree.
pub fn subjectIsHost(selector: Selector.Selector) bool {
    for (selector.rightmost().parts) |part| {
        switch (part) {
            .pseudo_class => |pseudo| switch (pseudo) {
                .host, .host_matching => return true,
                else => {},
            },
            else => {},
        }
    }
    return false;
}

// Computes CSS specificity for a selector.
// Returns packed value: (id_count << 20) | (class_count << 10) | element_count
pub fn computeSpecificity(selector: Selector.Selector) u32 {
    return selectorSpecificity(selector, false);
}

fn selectorSpecificity(selector: Selector.Selector, relative: bool) u32 {
    var ids: u32 = 0;
    var classes: u32 = 0; // includes classes, attributes, pseudo-classes
    var elements: u32 = 0; // includes elements, pseudo-elements

    // The parser adds a leading :scope to every relative :has() argument.
    // Only the compounds the author supplied contribute specificity.
    if (!relative) countCompoundSpecificity(selector.first(), &ids, &classes, &elements);

    // Count specificity for subsequent segments
    for (selector.segments()) |segment| {
        countCompoundSpecificity(segment.compound(), &ids, &classes, &elements);
    }

    // Pack into single u32: (ids << 20) | (classes << 10) | elements
    // This gives us 10 bits each, supporting up to 1023 of each type
    return (@as(u32, @min(ids, 1023)) << 20) | (@as(u32, @min(classes, 1023)) << 10) | @min(elements, 1023);
}

fn countCompoundSpecificity(compound: Selector.Compound, ids: *u32, classes: *u32, elements: *u32) void {
    for (compound.parts) |part| {
        switch (part) {
            .id => ids.* += 1,
            .class => classes.* += 1,
            .tag, .tag_name, .pseudo_element => elements.* += 1,
            .universal => {}, // zero specificity
            .attribute, .never => classes.* += 1,
            .pseudo_class => |pc| {
                switch (pc) {
                    // :where() has zero specificity
                    .where => {},
                    // :not(), :is(), :has() take specificity of their most specific argument
                    .not, .is, .has => |nested| {
                        var max_nested: u32 = 0;
                        for (nested) |nested_sel| {
                            const spec = selectorSpecificity(nested_sel, pc == .has);
                            if (spec > max_nested) max_nested = spec;
                        }
                        // Unpack and add to our counts
                        ids.* += (max_nested >> 20) & 0x3FF;
                        classes.* += (max_nested >> 10) & 0x3FF;
                        elements.* += max_nested & 0x3FF;
                    },
                    // :nth-child(An+B of S) is a pseudo-class plus its most specific argument
                    .nth_child_of, .nth_last_child_of => |nth_of| {
                        var max_nested: u32 = 0;
                        for (nth_of.selectors) |nested_sel| {
                            const spec = computeSpecificity(nested_sel);
                            if (spec > max_nested) max_nested = spec;
                        }
                        ids.* += (max_nested >> 20) & 0x3FF;
                        classes.* += 1 + ((max_nested >> 10) & 0x3FF);
                        elements.* += max_nested & 0x3FF;
                    },
                    // :host(<compound>) is a pseudo-class plus its argument
                    .host_matching => |argument| {
                        classes.* += 1;
                        countCompoundSpecificity(argument, ids, classes, elements);
                    },
                    // All other pseudo-classes count as class-level specificity
                    else => classes.* += 1,
                }
            },
        }
    }
}

// Whether two selectors have the same left part (see Rule.run). A lone
// compound has none.
fn sameLeft(a: Selector.Selector, b: Selector.Selector) bool {
    const as = a.segments();
    const bs = b.segments();
    if (as.len == 0 or as.len != bs.len or deepEql(a.first().parts, b.first().parts) == false) {
        return false;
    }
    for (as, bs, 0..) |x, y, i| {
        if (x.combinator != y.combinator) {
            return false;
        }
        // the last segment's compound is the subject
        if (i + 1 != as.len and deepEql(x.compound().parts, y.compound().parts) == false) {
            return false;
        }
    }
    return true;
}

// Structural equality that follows slices and nested selectors
fn deepEql(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    if (T == Selector.Selector) {
        if (deepEql(a.first().parts, b.first().parts) == false or a.segments().len != b.segments().len) {
            return false;
        }
        for (a.segments(), b.segments()) |x, y| {
            if (x.combinator != y.combinator or deepEql(x.compound().parts, y.compound().parts) == false) {
                return false;
            }
        }
        return true;
    }
    if (T == String) {
        return std.mem.eql(u8, a.str(), b.str());
    }
    switch (@typeInfo(T)) {
        .pointer => |info| switch (info.size) {
            .slice => {
                if (a.len != b.len) {
                    return false;
                }
                for (a, b) |x, y| {
                    if (deepEql(x, y) == false) {
                        return false;
                    }
                }
                return true;
            },
            .one => return deepEql(a.*, b.*),
            else => @compileError("deepEql: " ++ @typeName(T)),
        },
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                if (deepEql(@field(a, name), @field(b, name)) == false) {
                    return false;
                }
            }
            return true;
        },
        .@"union" => {
            const Active = std.meta.Tag(T);
            if (@as(Active, a) != @as(Active, b)) {
                return false;
            }
            switch (a) {
                inline else => |value, tag| return deepEql(value, @field(b, @tagName(tag))),
            }
        },
        .optional => {
            const x = a orelse return b == null;
            const y = b orelse return false;
            return deepEql(x, y);
        },
        .void => return true,
        else => return a == b,
    }
}

// `nth` is nthCache(), fetched once for the rules of a list: this runs for
// every one of them.
// `ctx` is Trees.context() of the rule's tree.
fn matchesSelector(el: *Element, selector: Selector.Selector, ctx: SelectorList.Context, nth: *SelectorList.NthCache, frame: *Frame) bool {
    return SelectorList.matchesIn(el.asNode(), selector, ctx, nth, frame);
}

// Valid while no element enters or leaves a tree: a parser insert only stamps
// the style version.
pub fn nthCache(self: *StyleManager) *SelectorList.NthCache {
    const page = self.frame.page;
    const version = page.group.dom_version +% page.group.style_version;
    if (self.nth_version != version) {
        self.nth.clear();
        self.nth_version = version;
    }
    return &self.nth;
}

/// Only the values the dumpers act on; everything else is `other`.
pub const Display = enum(u2) {
    none,
    flex,
    grid,
    other,
};

/// A `display` value as getComputedStyle reports it, from the one parse the
/// cascade makes of it. Display and Box are what layout reads of it.
pub const DisplayKeyword = enum(u5) {
    // No author value, or `revert`: the tag's default
    ua,
    // The parent's value
    inherit,
    none,
    contents,
    block,
    inline_,
    inline_block,
    flow_root,
    list_item,
    inline_list_item,
    flow_root_list_item,
    inline_flow_root_list_item,
    flex,
    inline_flex,
    grid,
    inline_grid,
    table,
    inline_table,
    table_row_group,
    table_header_group,
    table_footer_group,
    table_row,
    table_cell,
    table_column_group,
    table_column,
    table_caption,
    ruby,
    block_ruby,
    ruby_text,
    webkit_box,
    webkit_inline_box,

    /// Null for an invalid value, which the cascade drops, and for
    /// `revert-layer`, which isn't modelled: an earlier rule wins instead.
    pub fn parse(value: []const u8) ?DisplayKeyword {
        var it = std.mem.tokenizeAny(u8, value, &std.ascii.whitespace);
        const first = it.next() orelse return null;
        const second = it.next() orelse {
            if (single_keywords.get(first)) |keyword| {
                return keyword;
            }
            return fromParts(&.{first});
        };
        const third = it.next() orelse return fromParts(&.{ first, second });
        if (it.next() != null) {
            return null;
        }
        return fromParts(&.{ first, second, third });
    }

    /// Whether a declaration of it is kept: parse's values and `revert-layer`.
    pub fn isValid(value: []const u8) bool {
        if (parse(value) != null) {
            return true;
        }
        return std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, &std.ascii.whitespace), "revert-layer");
    }

    // The keywords outside the outer/inner/list-item grammar
    const single_keywords = std.StaticStringMapWithEql(DisplayKeyword, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
        .{ "none", .none },                             .{ "contents", .contents },
        .{ "inline-block", .inline_block },             .{ "inline-flex", .inline_flex },
        .{ "inline-grid", .inline_grid },               .{ "inline-table", .inline_table },
        .{ "table-row-group", .table_row_group },       .{ "table-header-group", .table_header_group },
        .{ "table-footer-group", .table_footer_group }, .{ "table-row", .table_row },
        .{ "table-cell", .table_cell },                 .{ "table-column-group", .table_column_group },
        .{ "table-column", .table_column },             .{ "table-caption", .table_caption },
        .{ "ruby-text", .ruby_text },                   .{ "-webkit-box", .webkit_box },
        .{ "-webkit-inline-box", .webkit_inline_box },  .{ "-webkit-flex", .flex },
        .{ "-webkit-inline-flex", .inline_flex },       .{ "inherit", .inherit },
        .{ "initial", .inline_ },                       .{ "unset", .inline_ },
        .{ "revert", .ua },
    });

    // `<display-outside> || <display-inside>`, or a list item with an
    // optional outer type and flow or flow-root, in any order
    fn fromParts(parts: []const []const u8) ?DisplayKeyword {
        const Outer = enum { block, @"inline" };
        const Inner = enum { flow, @"flow-root", flex, grid, table, ruby, math };
        var outer: ?Outer = null;
        var inner: ?Inner = null;
        var list_item = false;
        for (parts) |part| {
            if (std.ascii.eqlIgnoreCase(part, "list-item")) {
                if (list_item) return null;
                list_item = true;
            } else if (enumIgnoreCase(Outer, part)) |o| {
                if (outer != null) return null;
                outer = o;
            } else if (enumIgnoreCase(Inner, part)) |i| {
                if (inner != null) return null;
                inner = i;
            } else {
                return null;
            }
        }
        const is_inline = if (outer) |o| o == .@"inline" else (inner == .ruby or inner == .math);
        if (list_item) {
            return switch (inner orelse .flow) {
                .flow => if (is_inline) .inline_list_item else .list_item,
                .@"flow-root" => if (is_inline) .inline_flow_root_list_item else .flow_root_list_item,
                else => null,
            };
        }
        return switch (inner orelse .flow) {
            // Math layout only applies to MathML elements: flow elsewhere
            .flow, .math => if (is_inline) .inline_ else .block,
            .@"flow-root" => if (is_inline) .inline_block else .flow_root,
            .flex => if (is_inline) .inline_flex else .flex,
            .grid => if (is_inline) .inline_grid else .grid,
            .table => if (is_inline) .inline_table else .table,
            .ruby => if (is_inline) .ruby else .block_ruby,
        };
    }

    fn enumIgnoreCase(comptime E: type, value: []const u8) ?E {
        inline for (@typeInfo(E).@"enum".field_names) |name| {
            if (std.ascii.eqlIgnoreCase(value, name)) {
                return @field(E, name);
            }
        }
        return null;
    }

    /// The value getComputedStyle reports; null for ua and inherit, which
    /// the element's tag or parent decide.
    pub fn computed(self: DisplayKeyword) ?[]const u8 {
        return switch (self) {
            .ua, .inherit => null,
            .inline_ => "inline",
            .inline_list_item => "inline list-item",
            .flow_root_list_item => "flow-root list-item",
            .inline_flow_root_list_item => "inline flow-root list-item",
            .block_ruby => "block ruby",
            .webkit_box => "-webkit-box",
            .webkit_inline_box => "-webkit-inline-box",
            inline else => |keyword| comptime blk: {
                var name = @tagName(keyword)[0..].*;
                std.mem.replaceScalar(u8, &name, '_', '-');
                const final = name;
                break :blk &final;
            },
        };
    }

    fn display(self: DisplayKeyword) Display {
        return switch (self) {
            .none => .none,
            .flex, .inline_flex => .flex,
            .grid, .inline_grid => .grid,
            else => .other,
        };
    }

    // Null for the tag's default box
    fn box(self: DisplayKeyword) ?Box {
        return switch (self) {
            .ua, .inherit, .none, .table_column_group, .table_column => null,
            .contents => .contents,
            .block, .flow_root, .list_item, .flow_root_list_item, .flex, .grid, .table_caption, .block_ruby, .webkit_box => .block_level,
            .inline_, .inline_list_item, .ruby, .ruby_text => .inline_level,
            .inline_block, .inline_flow_root_list_item, .inline_flex, .inline_grid, .inline_table, .webkit_inline_box => .atomic_inline,
            .table => .table,
            .table_row => .table_row,
            .table_row_group, .table_header_group, .table_footer_group => .table_row_group,
            .table_cell => .table_cell,
        };
    }
};

/// Where justify-content puts a flex row's or column's free space.
pub const Justify = enum(u4) {
    // flex-start, normal, stretch: none before the first item
    flex_start,
    flex_end,
    // The container's edges, whichever its items start from. flexRow and
    // flexColumnJustify turn them into the two above.
    start,
    end,
    left,
    right,
    center,
    space_between,
    space_around,
    space_evenly,

    // align-content, for a grid's rows: flex_start is only normal and stretch
    fn parseRows(value: []const u8) Justify {
        var it = std.mem.tokenizeAny(u8, value, &std.ascii.whitespace);
        while (it.next()) |token| {
            for ([_][]const u8{ "flex-start", "baseline" }) |start| {
                if (std.ascii.eqlIgnoreCase(token, start)) {
                    return .start;
                }
            }
        }
        return switch (parse(value)) {
            .flex_end => .end,
            .left, .right => .start,
            else => |justify| justify,
        };
    }

    fn parse(value: []const u8) Justify {
        var it = std.mem.tokenizeAny(u8, value, &std.ascii.whitespace);
        while (it.next()) |token| {
            inline for (.{
                .{ "center", .center },
                .{ "flex-end", .flex_end },
                .{ "start", .start },
                .{ "end", .end },
                .{ "left", .left },
                .{ "right", .right },
                .{ "space-between", .space_between },
                .{ "space-around", .space_around },
                .{ "space-evenly", .space_evenly },
            }) |keyword| {
                if (std.ascii.eqlIgnoreCase(token, keyword[0])) {
                    return keyword[1];
                }
            }
        }
        return .flex_start;
    }
};

const Box = enum(u3) {
    block_level,
    // A plain inline box: not a block container, so not a containing block
    inline_level,
    // inline outside, block container inside (inline-block, inline-flex, ...)
    atomic_inline,
    contents,
    table,
    // Stacks like a block, lays its cells out side by side
    table_row,
    // table-row-group, -header-group, -footer-group: stacks its rows like a
    // block, but takes no margins
    table_row_group,
    // Sits beside its siblings, like in an anonymous row when its parent
    // isn't one
    table_cell,

    fn uaDefault(tag: Tag) Box {
        return switch (tag) {
            .table => .table,
            .tr => .table_row,
            .td, .th => .table_cell,
            .slot => .contents,
            .form, .li, .dd, .dt, .details, .summary, .menu, .dir, .hgroup, .legend, .html, .body, .optgroup, .option => .block_level,
            .tbody, .thead, .tfoot => .table_row_group,
            .caption => .block_level,
            else => if (tag.isBlock()) .block_level else .inline_level,
        };
    }

    // The box of a flex or grid item: block-level, whatever its `display`
    // (CSS Display §2.7)
    fn blockified(self: Box) Box {
        return switch (self) {
            .inline_level, .atomic_inline, .table_cell, .table_row, .table_row_group => .block_level,
            .block_level, .contents, .table => self,
        };
    }
};

/// The case-changing part of `text-transform`. Used by innerText.
/// `full-width`, `full-size-kana` and `math-auto` are accepted but not
/// applied.
/// border-spacing, between a table's cells (and around them): across and down,
/// in quarter px
pub const BorderSpacing = packed struct(u33) {
    set: bool = false,
    across: u16 = 0,
    down: u16 = 0,

    pub const inherit: BorderSpacing = .{};

    pub fn px(across: f64, down: f64) BorderSpacing {
        const q = struct {
            fn of(v: f64) u16 {
                return @intFromFloat(std.math.clamp(@round(v * 4), 0, std.math.maxInt(u16)));
            }
        }.of;
        return .{ .set = true, .across = q(across), .down = q(down) };
    }

    pub fn width(self: BorderSpacing) f64 {
        return @as(f64, @floatFromInt(self.across)) / 4;
    }

    pub fn height(self: BorderSpacing) f64 {
        return @as(f64, @floatFromInt(self.down)) / 4;
    }

    fn parse(raw: []const u8) ?BorderSpacing {
        const value = std.mem.trim(u8, raw, " \t\r\n\x0c");
        if (inheritsKeyword(value)) return .inherit;
        if (std.ascii.eqlIgnoreCase(value, "initial")) return BorderSpacing.px(0, 0);
        var lengths: [2]f64 = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, value, " \t\r\n\x0c");
        while (it.next()) |part| {
            if (n == 2) return null;
            if (std.mem.eql(u8, part, "0")) {
                lengths[n] = 0;
            } else {
                const parsed = units.parse(part) catch return null;
                const factor = units.absoluteLengthFactor(parsed.unit) orelse return null;
                if (!std.math.isFinite(parsed.value) or parsed.value < 0) return null;
                lengths[n] = parsed.value * factor;
            }
            n += 1;
        }
        return switch (n) {
            1 => BorderSpacing.px(lengths[0], lengths[0]),
            2 => BorderSpacing.px(lengths[0], lengths[1]),
            else => null,
        };
    }
};

pub const BorderCollapse = enum(u2) {
    inherit,
    separate,
    collapse,

    fn parse(raw: []const u8) ?BorderCollapse {
        const value = std.mem.trim(u8, raw, " \t\r\n\x0c");
        if (inheritsKeyword(value)) return .inherit;
        if (std.ascii.eqlIgnoreCase(value, "collapse")) return .collapse;
        if (std.ascii.eqlIgnoreCase(value, "separate") or std.ascii.eqlIgnoreCase(value, "initial")) return .separate;
        return null;
    }
};

pub const TextTransform = enum(u3) {
    inherit, // also means it wasn't set
    none,
    capitalize,
    uppercase,
    lowercase,
    math_auto, // for getComputedStyle only

    // Null for an invalid value, which drops the declaration.
    fn parse(value: []const u8) ?TextTransform {
        const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
        if (std.ascii.eqlIgnoreCase(trimmed, "inherit") or std.ascii.eqlIgnoreCase(trimmed, "unset") or std.ascii.eqlIgnoreCase(trimmed, "revert") or std.ascii.eqlIgnoreCase(trimmed, "revert-layer")) {
            return .inherit;
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "initial") or std.ascii.eqlIgnoreCase(trimmed, "none")) {
            return .none;
        }
        // Only valid on its own.
        if (std.ascii.eqlIgnoreCase(trimmed, "math-auto")) {
            return .math_auto;
        }

        // `[ <case> || full-width || full-size-kana ]`: each at most once.
        var result: ?TextTransform = null;
        var full_width = false;
        var full_size_kana = false;
        var any = false;
        var it = std.mem.tokenizeAny(u8, trimmed, &std.ascii.whitespace);
        while (it.next()) |token| {
            any = true;
            const seen = if (std.ascii.eqlIgnoreCase(token, "full-width"))
                &full_width
            else if (std.ascii.eqlIgnoreCase(token, "full-size-kana"))
                &full_size_kana
            else
                null;
            if (seen) |flag| {
                if (flag.*) {
                    return null;
                }
                flag.* = true;
                continue;
            }

            const case: TextTransform = if (std.ascii.eqlIgnoreCase(token, "uppercase"))
                .uppercase
            else if (std.ascii.eqlIgnoreCase(token, "lowercase"))
                .lowercase
            else if (std.ascii.eqlIgnoreCase(token, "capitalize"))
                .capitalize
            else
                return null;
            if (result != null) {
                return null;
            }
            result = case;
        }
        if (any == false) {
            return null;
        }
        return result orelse .none;
    }

    fn uaDefault(tag: Tag) ?TextTransform {
        return switch (tag) {
            .button, .input, .select, .textarea => .none,
            else => null,
        };
    }

    /// The computed-value keyword, as getComputedStyle reports it.
    pub fn keyword(self: TextTransform) []const u8 {
        return switch (self) {
            .inherit, .none => "none",
            .math_auto => "math-auto",
            else => @tagName(self),
        };
    }
};

// white-space-collapse
const SpaceCollapse = enum(u3) {
    inherit,
    collapse,
    preserve,
    preserve_breaks,
    preserve_spaces,
    break_spaces,

    // null when invalid
    fn parse(value: []const u8) ?SpaceCollapse {
        const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
        if (isInheritKeyword(trimmed)) {
            return .inherit;
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "initial")) {
            return .collapse;
        }
        return keyword(trimmed);
    }

    fn keyword(token: []const u8) ?SpaceCollapse {
        if (std.ascii.eqlIgnoreCase(token, "collapse") or std.ascii.eqlIgnoreCase(token, "discard")) {
            return .collapse;
        }
        if (std.ascii.eqlIgnoreCase(token, "preserve")) {
            return .preserve;
        }
        if (std.ascii.eqlIgnoreCase(token, "preserve-breaks")) {
            return .preserve_breaks;
        }
        if (std.ascii.eqlIgnoreCase(token, "preserve-spaces")) {
            return .preserve_spaces;
        }
        if (std.ascii.eqlIgnoreCase(token, "break-spaces")) {
            return .break_spaces;
        }
        return null;
    }

    fn keepsSpaces(self: SpaceCollapse) bool {
        return switch (self) {
            .inherit, .collapse, .preserve_breaks => false,
            .preserve, .preserve_spaces, .break_spaces => true,
        };
    }
};

/// text-wrap-mode
const WrapMode = enum(u2) {
    inherit,
    wrap,
    nowrap,

    // null when invalid
    fn parse(value: []const u8) ?WrapMode {
        const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
        if (isInheritKeyword(trimmed)) {
            return .inherit;
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "initial")) {
            return .wrap;
        }
        return keyword(trimmed);
    }

    /// The `text-wrap` shorthand
    fn parseTextWrap(value: []const u8) ?WrapMode {
        const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
        if (isInheritKeyword(trimmed)) {
            return .inherit;
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "initial")) {
            return .wrap;
        }

        var any = false;
        var mode: ?WrapMode = null;

        var it = std.mem.tokenizeAny(u8, trimmed, &std.ascii.whitespace);
        while (it.next()) |token| {
            any = true;
            if (keyword(token)) |m| {
                if (mode != null) {
                    return null;
                }
                mode = m;
            } else if (isWrapStyle(token) == false) {
                return null;
            }
        }
        if (any == false) {
            return null;
        }
        return mode orelse .wrap;
    }

    fn keyword(token: []const u8) ?WrapMode {
        if (std.ascii.eqlIgnoreCase(token, "wrap")) return .wrap;
        if (std.ascii.eqlIgnoreCase(token, "nowrap")) return .nowrap;
        return null;
    }

    fn isWrapStyle(token: []const u8) bool {
        inline for (.{ "auto", "balance", "pretty", "stable" }) |style| {
            if (std.ascii.eqlIgnoreCase(token, style)) return true;
        }
        return false;
    }
};

/// The `white-space` shorthand: a legacy keyword, or any of a
/// white-space-collapse and a text-wrap-mode keyword. white-space-trim's
/// keywords are accepted but not applied.
const WhiteSpace = struct {
    collapse: SpaceCollapse = .inherit,
    wrap: WrapMode = .inherit,

    // Null for an invalid value, which drops the declaration.
    fn parse(value: []const u8) ?WhiteSpace {
        const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
        if (isInheritKeyword(trimmed)) return .{};
        if (std.ascii.eqlIgnoreCase(trimmed, "normal") or std.ascii.eqlIgnoreCase(trimmed, "initial")) return .{ .collapse = .collapse, .wrap = .wrap };
        if (std.ascii.eqlIgnoreCase(trimmed, "pre")) return .{ .collapse = .preserve, .wrap = .nowrap };
        if (std.ascii.eqlIgnoreCase(trimmed, "pre-wrap")) return .{ .collapse = .preserve, .wrap = .wrap };
        if (std.ascii.eqlIgnoreCase(trimmed, "pre-line")) return .{ .collapse = .preserve_breaks, .wrap = .wrap };

        var collapse: ?SpaceCollapse = null;
        var wrap: ?WrapMode = null;
        var any = false;
        var it = std.mem.tokenizeAny(u8, trimmed, &std.ascii.whitespace);
        while (it.next()) |token| {
            any = true;
            if (SpaceCollapse.keyword(token)) |c| {
                if (collapse != null) return null;
                collapse = c;
            } else if (WrapMode.keyword(token)) |w| {
                if (wrap != null) return null;
                wrap = w;
            } else if (isTrimKeyword(token) == false) {
                return null;
            }
        }
        if (any == false) return null;
        return .{ .collapse = collapse orelse .collapse, .wrap = wrap orelse .wrap };
    }

    fn uaDefault(tag: Tag) ?WhiteSpace {
        return switch (tag) {
            .pre => .{ .collapse = .preserve, .wrap = .nowrap },
            .textarea => .{ .collapse = .preserve, .wrap = .wrap },
            else => null,
        };
    }

    fn isTrimKeyword(token: []const u8) bool {
        inline for (.{ "discard-before", "discard-after", "discard-inner" }) |trim| {
            if (std.ascii.eqlIgnoreCase(token, trim)) return true;
        }
        return false;
    }
};

fn isInheritKeyword(value: []const u8) bool {
    return inheritsKeyword(value) or std.ascii.eqlIgnoreCase(value, "revert") or std.ascii.eqlIgnoreCase(value, "revert-layer");
}

/// A declared width or height. Values that need layout (auto, a calc() we
/// can't reduce) are `auto`: they win the cascade but give no size. The
/// intrinsic sizes, which follow the content, are `content`. A `percent`
/// resolves against the containing block, which only the width axis knows.
pub const Length = packed struct(u36) {
    value: f32 = 0,
    unit: Unit = .auto,

    // for space-saving, calc() is reduced to one relative term and a px term,
    // allowing us to store both directly.
    const Unit = enum(u4) { auto, content, px, vw, vh, vmin, vmax, percent, em, rem, calc_percent, calc_vw, calc_vh, calc_em, calc_rem };

    fn parse(text: []const u8) Length {
        if (isIntrinsic(text)) {
            return .{ .unit = .content };
        }
        if (Calc.isCalc(text)) {
            return Calc.parse(text);
        }
        const parsed = units.parse(text) catch return .{};
        if (parsed.value < 0) {
            return .{};
        }
        return fromParsed(parsed);
    }

    fn parseBasis(text: []const u8) Length {
        const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
        return if (std.ascii.eqlIgnoreCase(trimmed, "content")) .{ .unit = .content } else .parse(trimmed);
    }

    // An inset or a padding: it has no intrinsic sizes, and an inset may be
    // negative. auto, and what doesn't parse, are auto.
    fn parseEdge(text: []const u8) Length {
        if (Calc.isCalc(text)) {
            return Calc.parse(text);
        }
        return fromParsed(units.parse(text) catch return .{});
    }

    // A margin, which may be negative. Only `auto` is auto: it takes the
    // free space, so what doesn't parse (initial, unset) is 0.
    fn parseMargin(text: []const u8) Length {
        if (std.ascii.eqlIgnoreCase(text, "auto")) {
            return .{};
        }
        const length = parseEdge(text);
        return if (length.unit == .auto) .{ .unit = .px } else length;
    }

    fn fromParsed(parsed: units.Parsed) Length {
        return switch (parsed.unit) {
            inline .vw, .vh, .vmin, .vmax, .em, .rem => |unit| .{ .value = @floatCast(parsed.value), .unit = @field(Unit, @tagName(unit)) },
            .ex => .{ .value = @floatCast(parsed.value * 0.5), .unit = .em },
            .ch => .{ .value = @floatCast(parsed.value * units.ch_factor), .unit = .em },
            .rex => .{ .value = @floatCast(parsed.value * 0.5), .unit = .rem },
            .rch => .{ .value = @floatCast(parsed.value * units.ch_factor), .unit = .rem },
            .percentage => .{ .value = @floatCast(parsed.value), .unit = .percent },
            else => .{
                .value = @floatCast(parsed.value * (units.absoluteLengthFactor(parsed.unit) orelse return .{})),
                .unit = .px,
            },
        };
    }

    fn isIntrinsic(text: []const u8) bool {
        inline for (.{ "min-content", "max-content", "fit-content" }) |keyword| {
            if (std.ascii.eqlIgnoreCase(text, keyword)) {
                return true;
            }
        }
        return std.ascii.startsWithIgnoreCase(text, "fit-content(");
    }

    // auto, or a reset's 0
    fn isNone(self: Length) bool {
        return self.unit == .auto or (self.unit == .px and self.value == 0);
    }

    // A 0 in any unit, but for a calc()'s
    fn isZero(self: Length) bool {
        return switch (self.unit) {
            .px, .percent, .em, .rem, .vw, .vh, .vmin, .vmax => self.value == 0,
            else => false,
        };
    }

    // Whether resolve() gives a value
    fn resolves(self: Length) bool {
        return switch (self.unit) {
            .auto, .content, .percent, .calc_percent => false,
            else => true,
        };
    }

    // In px; null for what doesn't resolve on its own (auto, the intrinsic
    // sizes, a percentage).
    fn resolve(self: Length, style_manager: *StyleManager, el: *Element) ?f64 {
        return switch (self.unit) {
            .auto, .content, .percent, .calc_percent => null,
            .px => self.value,
            else => self.resolveRelative(style_manager, el),
        };
    }

    /// If this gets inlined, then resolve() becomes too big to inline into
    /// its callers, and that costs us more performance (hit testing went +3%
    /// instructions)
    noinline fn resolveRelative(self: Length, style_manager: *StyleManager, el: *Element) f64 {
        return switch (self.unit) {
            .vw, .vh, .vmin, .vmax, .em, .rem => self.value * unitSize(self.unit, style_manager, el),
            .calc_vw, .calc_vh, .calc_em, .calc_rem => {
                const terms = Calc.unpack(self.value);
                return terms.px + terms.coefficient * unitSize(self.unit, style_manager, el);
            },
            else => unreachable,
        };
    }

    // A percentage, as a fraction of the containing block plus px.
    fn percentage(self: Length) ?Percent {
        return switch (self.unit) {
            .percent => .{ .fraction = @as(f64, self.value) / 100.0 },
            .calc_percent => {
                const terms = Calc.unpack(self.value);
                return .{ .fraction = terms.coefficient / 100.0, .px = terms.px };
            },
            else => null,
        };
    }

    // The px in one of a relative unit
    fn unitSize(unit: Unit, style_manager: *StyleManager, el: *Element) f64 {
        return switch (unit) {
            .vw, .calc_vw => style_manager.viewportUnit(.width),
            .vh, .calc_vh => style_manager.viewportUnit(.height),
            .vmin => @min(style_manager.viewportUnit(.width), style_manager.viewportUnit(.height)),
            .vmax => @max(style_manager.viewportUnit(.width), style_manager.viewportUnit(.height)),
            .em, .calc_em => style_manager.computedFontSize(el),
            .rem, .calc_rem => style_manager.computedFontSize(style_manager.frame.document.getDocumentElement()),
            else => unreachable,
        };
    }
};

/// A preferred aspect ratio, as its two terms: a quotient would round
/// (200 / 60).
pub const Ratio = packed struct(u64) {
    width: f32 = 0,
    height: f32 = 0,

    // No ratio, or a degenerate one
    fn isNone(self: Ratio) bool {
        return self.width == 0;
    }

    pub fn widthOf(self: Ratio, height: f64) f64 {
        return height * self.width / self.height;
    }

    pub fn heightOf(self: Ratio, width: f64) f64 {
        return width * self.height / self.width;
    }
};

// `aspect-ratio: auto || <ratio>`. A ratio with a 0 side is degenerate: it
// behaves as auto, like a missing one (ratio 0).
const AspectRatio = struct {
    ratio: Ratio = .{},
    auto: bool = true,

    // Null for an invalid value, which drops the declaration, and for
    // inherit, which a memo of own values can't follow
    fn parse(value: []const u8) ?AspectRatio {
        for ([_][]const u8{ "initial", "unset", "revert", "revert-layer" }) |keyword| {
            if (std.ascii.eqlIgnoreCase(value, keyword)) {
                return .{};
            }
        }
        var result: AspectRatio = .{ .auto = false };
        var ratio: ?Ratio = null;
        var rest = value;
        while (true) {
            rest = std.mem.trimStart(u8, rest, &std.ascii.whitespace);
            if (rest.len == 0) {
                break;
            }
            if (std.ascii.startsWithIgnoreCase(rest, "auto")) {
                if (result.auto) return null;
                result.auto = true;
                rest = rest[4..];
                continue;
            }
            if (ratio != null) return null;
            const width = takeNumber(&rest) orelse return null;
            rest = std.mem.trimStart(u8, rest, &std.ascii.whitespace);
            var height: f32 = 1;
            if (std.mem.startsWith(u8, rest, "/")) {
                rest = std.mem.trimStart(u8, rest[1..], &std.ascii.whitespace);
                height = takeNumber(&rest) orelse return null;
            }
            ratio = if (width > 0 and height > 0) .{ .width = width, .height = height } else .{};
        }
        const r = ratio orelse return if (result.auto) result else null;
        if (r.isNone()) {
            return .{};
        }
        result.ratio = r;
        return result;
    }

    // A non-negative <number> at the start of `rest`, which moves past it
    fn takeNumber(rest: *[]const u8) ?f32 {
        const text = rest.*;
        var end: usize = 0;
        while (end < text.len and (std.ascii.isDigit(text[end]) or text[end] == '.')) : (end += 1) {}
        const number = std.fmt.parseFloat(f32, text[0..end]) catch return null;
        if (std.math.isFinite(number) == false) {
            return null;
        }
        rest.* = text[end..];
        return number;
    }
};

/// A percentage of the containing block, plus a px offset (calc(100% - 2rem)).
pub const Percent = struct {
    fraction: f64,
    px: f64 = 0,

    pub fn of(self: Percent, base: f64) f64 {
        return self.fraction * base + self.px;
    }
};

/// calc() reduced to a sum of terms, one per unit. A Length holds px
/// and at most one relative term (%, vw, vh, em, rem), each an f16 in the
/// value's bits. This is the only way I could make it fit, without growing
/// the type or storing it in a separate lookup. It means a calc(100% - 2rem)
/// stores the rem as pixels (DEFAULT_FONT_SIZE); a rem that's the only
/// relative term is kept. Not a huge deal given that we only track inline
/// font-sizes for now.
pub const Calc = struct {
    // Indexed by Term
    terms: [6]f64 = @splat(0),
    // A <number> (in px's slot), not a length: what * and / scale by
    number: bool = false,

    pub const Term = enum { px, percent, vw, vh, em, rem };

    // The value's bits: two f16s. Both finite, the f32 is too (its exponent
    // is in the high f16's), so it's never a NaN to compare.
    const Packed = packed struct(u32) { px: f16, coefficient: f16 };

    pub fn isCalc(text: []const u8) bool {
        inline for (.{ "calc(", "min(", "max(", "clamp(", "round(", "mod(", "rem(", "abs(", "sign(", "sqrt(", "pow(", "hypot(", "exp(", "log(" }) |name| {
            if (std.ascii.startsWithIgnoreCase(text, name)) return true;
        }
        return false;
    }

    fn parse(text: []const u8) Length {
        var parser: Parser = .{ .tokenizer = .{ .input = text } };
        const calc = parser.calc() orelse return .{};
        if (parser.nextToken() != null) {
            return .{};
        }
        return calc.toLength();
    }

    fn toLength(self: Calc) Length {
        if (self.number) {
            return .{};
        }
        var relative: ?Term = null;
        var px = self.terms[@backingInt(Term.px)];
        for (self.terms[1..], 1..) |coefficient, i| {
            if (coefficient == 0) continue;
            const term: Term = @fromBackingInt(@intCast(i));
            if (relative == null) {
                relative = term;
                continue;
            }
            // rem is last: next to another relative term, it's px
            if (term != .rem) {
                return .{};
            }
            px += coefficient * DEFAULT_FONT_SIZE;
        }
        const term = relative orelse return .{ .value = @floatCast(px), .unit = .px };
        const coefficient = self.terms[@backingInt(term)];
        if (px == 0) {
            return .{ .value = @floatCast(coefficient), .unit = switch (term) {
                .px => unreachable,
                .percent => .percent,
                inline else => |t| @field(Length.Unit, @tagName(t)),
            } };
        }
        const pair: Packed = .{ .px = @floatCast(px), .coefficient = truncate(coefficient) };
        if (std.math.isFinite(pair.px) == false or std.math.isFinite(pair.coefficient) == false) {
            return .{};
        }
        return .{ .value = @bitCast(pair), .unit = switch (term) {
            .px => unreachable,
            inline else => |t| @field(Length.Unit, "calc_" ++ @tagName(t)),
        } };
    }

    // Rounded toward zero. An f16 has 11 bits of precision: to the nearest,
    // 33.3333% is 33.34375%, and three of those are wider than their row.
    fn truncate(value: f64) f16 {
        const nearest: f16 = @floatCast(value);
        if (std.math.isFinite(nearest) == false or @abs(@as(f64, nearest)) <= @abs(value)) {
            return nearest;
        }
        // not 0, it's past value: the bits below are the next one down
        return @bitCast(@as(u16, @bitCast(nearest)) - 1);
    }

    fn unpack(value: f32) struct { coefficient: f64, px: f64 } {
        const pair: Packed = @bitCast(value);
        return .{ .coefficient = pair.coefficient, .px = pair.px };
    }

    fn fromLength(length: Length) ?Calc {
        var calc: Calc = .{};
        switch (length.unit) {
            .px => calc.terms[@backingInt(Term.px)] = length.value,
            .percent => calc.terms[@backingInt(Term.percent)] = length.value,
            .vw => calc.terms[@backingInt(Term.vw)] = length.value,
            .vh => calc.terms[@backingInt(Term.vh)] = length.value,
            .em => calc.terms[@backingInt(Term.em)] = length.value,
            .rem => calc.terms[@backingInt(Term.rem)] = length.value,
            .calc_percent => {
                const p = Calc.unpack(length.value);
                calc.terms[@backingInt(Term.px)] = p.px;
                calc.terms[@backingInt(Term.percent)] = p.coefficient;
            },
            .calc_vw => {
                const p = Calc.unpack(length.value);
                calc.terms[@backingInt(Term.px)] = p.px;
                calc.terms[@backingInt(Term.vw)] = p.coefficient;
            },
            .calc_vh => {
                const p = Calc.unpack(length.value);
                calc.terms[@backingInt(Term.px)] = p.px;
                calc.terms[@backingInt(Term.vh)] = p.coefficient;
            },
            .calc_em => {
                const p = Calc.unpack(length.value);
                calc.terms[@backingInt(Term.px)] = p.px;
                calc.terms[@backingInt(Term.em)] = p.coefficient;
            },
            .calc_rem => {
                const p = Calc.unpack(length.value);
                calc.terms[@backingInt(Term.px)] = p.px;
                calc.terms[@backingInt(Term.rem)] = p.coefficient;
            },
            else => return null,
        }
        return calc;
    }

    fn add(self: Calc, other: Calc, sign: f64) ?Calc {
        if (self.number != other.number) {
            return null;
        }
        var sum = self;
        for (&sum.terms, other.terms) |*term, o| {
            term.* += sign * o;
        }
        return sum;
    }

    fn scale(self: Calc, factor: f64) Calc {
        var scaled = self;
        for (&scaled.terms) |*term| {
            term.* *= factor;
        }
        return scaled;
    }

    // Recursive descent over the tokens: a sum of products of values. A + or
    // - needs whitespace around it, so `100%-2px` (a percentage, then -2px)
    // doesn't parse, as in a browser.
    pub const Parser = struct {
        tokenizer: Tokenizer,
        depth: u8 = 0,

        // A calc(), min(), max() or clamp(), through its `)`
        pub fn calc(self: *Parser) ?Calc {
            const first = self.nextToken() orelse return null;
            if (first != .function) {
                return null;
            }
            return self.function(first.function);
        }

        // Past `name(`, through its `)`
        fn function(self: *Parser, name: []const u8) ?Calc {
            if (std.ascii.eqlIgnoreCase(name, "calc")) return self.group();
            if (std.ascii.eqlIgnoreCase(name, "min")) return self.extreme(.min);
            if (std.ascii.eqlIgnoreCase(name, "max")) return self.extreme(.max);
            if (std.ascii.eqlIgnoreCase(name, "clamp")) return self.extreme(.clamp);
            inline for (comptime std.enums.values(Math)) |kind| {
                if (std.ascii.eqlIgnoreCase(name, @tagName(kind))) return self.math(kind);
            }
            return null;
        }

        const Math = enum { round, mod, rem, abs, sign, sqrt, pow, hypot, exp, log };

        // The stepped and signed functions of values in one unit, as min()
        // and max() are: round(), mod(), rem(), abs(), sign(), hypot(); and
        // those of numbers: sqrt(), pow(), exp(), log(). sign() is a number.
        // Null for two units (but see round), or what isn't a number (a NaN, a
        // 0 divisor).
        fn math(self: *Parser, comptime kind: Math) ?Calc {
            if (self.depth == 16) {
                return null;
            }
            self.depth += 1;
            defer self.depth -= 1;
            const Strategy = enum { nearest, up, down, @"to-zero" };
            var strategy: Strategy = .nearest;
            if (kind == .round) {
                const saved = self.tokenizer.position;
                const token = self.nextToken();
                if (token != null and token.? == .ident) {
                    strategy = for (std.enums.values(Strategy)) |each| {
                        if (std.ascii.eqlIgnoreCase(token.?.ident, @tagName(each))) break each;
                    } else return null;
                    if ((self.nextToken() orelse return null) != .comma) return null;
                } else {
                    self.tokenizer.position = saved;
                }
            }
            var args: [8]Calc = undefined;
            var n: usize = 0;
            while (true) {
                if (n == args.len) return null;
                args[n] = self.sum() orelse return null;
                n += 1;
                switch (self.nextToken() orelse return null) {
                    .comma => {},
                    .close_parenthesis => break,
                    else => return null,
                }
            }
            const a = args[0];
            const count: struct { least: usize, most: usize } = switch (kind) {
                .abs, .sign, .sqrt, .exp => .{ .least = 1, .most = 1 },
                .round, .log => .{ .least = 1, .most = 2 },
                .mod, .rem, .pow => .{ .least = 2, .most = 2 },
                .hypot => .{ .least = 1, .most = args.len },
            };
            if (n < count.least or n > count.most) {
                return null;
            }
            switch (kind) {
                .sqrt, .pow, .exp, .log => {
                    for (args[0..n]) |each| {
                        if (each.number == false) return null;
                    }
                    const x = a.terms[0];
                    const y = if (n == 2) args[1].terms[0] else 0;
                    return number(switch (kind) {
                        .sqrt => @sqrt(x),
                        .pow => std.math.pow(f64, x, y),
                        .exp => @exp(x),
                        .log => if (n == 2) @log(x) / @log(y) else @log(x),
                        else => unreachable,
                    });
                },
                .abs, .sign => {
                    const t = sharedTerm(a, a) orelse return null;
                    const x = a.terms[t];
                    if (kind == .sign) return number(std.math.sign(x));
                    var result = a;
                    result.terms[t] = @abs(x);
                    return result;
                },
                .hypot => {
                    var result = a;
                    for (args[1..n]) |each| {
                        if (each.number != result.number) return null;
                        const t = sharedTerm(result, each) orelse return null;
                        const sum_ = std.math.hypot(result.terms[t], each.terms[t]);
                        result = each;
                        result.terms[t] = sum_;
                    }
                    if (n == 1) {
                        const t = sharedTerm(a, a) orelse return null;
                        result.terms[t] = @abs(a.terms[t]);
                    }
                    return finite(result);
                },
                .round, .mod, .rem => {
                    // round(A) of a number steps by 1; of a length it needs its B
                    const b: Calc = if (n == 2) args[1] else if (a.number) number(1) orelse unreachable else return null;
                    if (a.number != b.number) return null;
                    const t = sharedTerm(a, b) orelse {
                        // round(50%, 1px) depends on what the % is of. Left
                        // unrounded, it's less than the step off.
                        const px_step = sharedTerm(b, b) == @backingInt(Term.px);
                        return if (kind == .round and px_step) finite(a) else null;
                    };
                    const x = a.terms[t];
                    // round() ignores its step's sign
                    const step = if (kind == .round) @abs(b.terms[t]) else b.terms[t];
                    if (step == 0) return null;
                    var result = if (a.terms[t] == 0) b else a;
                    result.terms[t] = switch (kind) {
                        .mod => x - step * @floor(x / step),
                        .rem => @rem(x, step),
                        .round => step * switch (strategy) {
                            // Halfway rounds up, toward +infinity
                            .nearest => @floor(x / step + 0.5),
                            .up => @ceil(x / step),
                            .down => @floor(x / step),
                            .@"to-zero" => @trunc(x / step),
                        },
                        else => unreachable,
                    };
                    return finite(result);
                },
            }
        }

        fn number(n: f64) ?Calc {
            var result: Calc = .{ .number = true };
            result.terms[0] = n;
            return finite(result);
        }

        fn finite(result: Calc) ?Calc {
            for (result.terms) |term| {
                if (std.math.isFinite(term) == false) return null;
            }
            return result;
        }

        // min(), max() and clamp(min, value, max) of values in one unit:
        // min(100%, 50%) is 50%. Of different units (min(100%, 500px)) it
        // depends on what the % is of, which a Length doesn't hold: null.
        // min() and max() fold as their arguments are read, any number of
        // them; one argument is itself, a sum (min(100% - 20px)) too.
        fn extreme(self: *Parser, comptime kind: enum { min, max, clamp }) ?Calc {
            if (self.depth == 16) {
                return null;
            }
            self.depth += 1;
            defer self.depth -= 1;
            var result: Calc = undefined;
            var clamp: [3]Calc = undefined;
            var n: usize = 0;
            while (true) {
                const each = self.sum() orelse return null;
                switch (kind) {
                    .clamp => {
                        if (n == clamp.len) return null;
                        clamp[n] = each;
                    },
                    .min, .max => result = if (n == 0) each else (pick(result, each, kind == .max) orelse return null),
                }
                n += 1;
                switch (self.nextToken() orelse return null) {
                    .comma => {},
                    .close_parenthesis => break,
                    else => return null,
                }
            }
            if (kind != .clamp) {
                return result;
            }
            if (n != 3) {
                return null;
            }
            // The min wins over a max below it: clamp(100px, 50px, 20px) is 100px
            return pick(clamp[0], pick(clamp[1], clamp[2], false) orelse return null, true);
        }

        // The less or the more of two values in one unit (a 0 is any's).
        // Null for two units, or a value that isn't a number (a NaN).
        fn pick(a: Calc, b: Calc, most: bool) ?Calc {
            if (a.number != b.number) {
                return null;
            }
            const t = sharedTerm(a, b) orelse return null;
            const x = a.terms[t];
            const y = b.terms[t];
            if (std.math.isNan(x) or std.math.isNan(y)) {
                return null;
            }
            return if (if (most) y > x else y < x) b else a;
        }

        // The one term two values have between them: any when both are 0
        fn sharedTerm(a: Calc, b: Calc) ?usize {
            var term: ?usize = null;
            for ([_]Calc{ a, b }) |each| {
                for (each.terms, 0..) |coefficient, i| {
                    if (coefficient == 0) continue;
                    if (term != null and term.? != i) return null;
                    term = i;
                }
            }
            return term orelse 0;
        }

        // A sum and its closing parenthesis
        fn group(self: *Parser) ?Calc {
            if (self.depth == 16) {
                return null;
            }
            self.depth += 1;
            defer self.depth -= 1;
            const total = self.sum() orelse return null;
            const close = self.nextToken() orelse return null;
            return if (close == .close_parenthesis) total else null;
        }

        fn sum(self: *Parser) ?Calc {
            var total = self.product() orelse return null;
            while (self.peekDelim("+-")) |op| {
                _ = self.nextToken();
                total = total.add(self.product() orelse return null, if (op == '+') 1 else -1) orelse return null;
            }
            return total;
        }

        fn product(self: *Parser) ?Calc {
            var total = self.value() orelse return null;
            while (self.peekDelim("*/")) |op| {
                _ = self.nextToken();
                const operand = self.value() orelse return null;
                if (op == '*') {
                    if (operand.number) {
                        total = total.scale(operand.terms[0]);
                    } else if (total.number) {
                        total = operand.scale(total.terms[0]);
                    } else {
                        return null;
                    }
                } else {
                    const divisor = operand.terms[0];
                    if (operand.number == false or divisor == 0) {
                        return null;
                    }
                    total = total.scale(1 / divisor);
                }
            }
            return total;
        }

        fn value(self: *Parser) ?Calc {
            var result: Calc = .{};
            switch (self.nextToken() orelse return null) {
                .number => |n| {
                    result.number = true;
                    result.terms[0] = n.value;
                },
                .percentage => |p| result.terms[@backingInt(Term.percent)] = @as(f64, p.unit_value) * 100,
                .dimension => |d| {
                    const unit = units.lookup(d.unit) orelse return null;
                    const n: f64 = d.value;
                    switch (unit) {
                        .vw => result.terms[@backingInt(Term.vw)] = n,
                        .vh => result.terms[@backingInt(Term.vh)] = n,
                        .em => result.terms[@backingInt(Term.em)] = n,
                        .ex => result.terms[@backingInt(Term.em)] = n * 0.5,
                        .ch => result.terms[@backingInt(Term.em)] = n * units.ch_factor,
                        .rem => result.terms[@backingInt(Term.rem)] = n,
                        .rex => result.terms[@backingInt(Term.rem)] = n * 0.5,
                        .rch => result.terms[@backingInt(Term.rem)] = n * units.ch_factor,
                        else => result.terms[0] = n * (units.absoluteLengthFactor(unit) orelse return null),
                    }
                },
                .parenthesis_block => return self.group(),
                .function => |name| return self.function(name),
                else => return null,
            }
            return result;
        }

        // The next token, past whitespace and comments
        pub fn nextToken(self: *Parser) ?Tokenizer.Token {
            while (self.tokenizer.next()) |token| {
                switch (token) {
                    .white_space, .comment => {},
                    else => return token,
                }
            }
            return null;
        }

        // An operator from `ops` next, without consuming it
        fn peekDelim(self: *Parser, comptime ops: []const u8) ?u8 {
            const saved = self.tokenizer.position;
            const token = self.nextToken();
            self.tokenizer.position = saved;
            const t = token orelse return null;
            if (t != .delim or std.mem.findScalar(u8, ops, t.delim) == null) {
                return null;
            }
            return t.delim;
        }
    };
};

/// Whether an element is rendered and takes pointer input.
const Visibility = struct {
    const Declared = struct {
        // A shorthand comes before its longhands, so a later longhand wins
        const names = [_][]const u8{ "display", "visibility", "opacity", "pointer-events", "flex-flow", "flex-direction", "flex-wrap", "place-content", "justify-content", "place-items", "align-items", "place-self", "align-self", "position", "float", "content-visibility", "direction", "table-layout" };

        const reaches = [_]Reach.Field{
            .{ .field = "visibility_hidden", .reach = .none, .properties = &.{"visibility"} },
            .{ .field = "opacity_zero", .computed = "in_opacity_zero", .reach = .none, .properties = &.{"opacity"} },
            .{ .field = "pointer_events_none", .reach = .none, .properties = &.{"pointer-events"} },
        };

        // Null for an invalid value: the declaration is dropped
        keyword: ?DisplayKeyword = null,
        flex_column: ?bool = null,
        flex_reverse: ?bool = null,
        flex_wrap: ?bool = null,
        table_fixed: ?bool = null,
        justify: ?Justify = null,
        align_items: ?SelfAlignment = null,
        align_self: ?SelfAlignment = null,
        // Inner null: an explicit inherit, which still wins the cascade
        visibility_hidden: ??bool = null,
        opacity_zero: ?bool = null,
        pointer_events_none: ??bool = null,
        position: ?Position = null,
        float: ?Float = null,
        // TODO (maybe): model 'auto' (we treat it as visible).
        content_hidden: ?bool = null,
        direction: ?Direction = null,

        pub fn accepts(id: properties.Id, value: []const u8) bool {
            return id != .display or DisplayKeyword.parse(value) != null;
        }

        fn apply(self: *Declared, id: properties.Id, value: []const u8) void {
            switch (id) {
                .display => {
                    self.keyword = DisplayKeyword.parse(value);
                },
                .@"flex-direction" => {
                    self.flex_column = isColumnDirection(value);
                    self.flex_reverse = isRowReverse(value);
                },
                .@"flex-wrap" => {
                    self.flex_wrap = isWrap(value);
                },
                .@"table-layout" => {
                    const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
                    if (std.ascii.eqlIgnoreCase(trimmed, "fixed")) {
                        self.table_fixed = true;
                    } else if (std.ascii.eqlIgnoreCase(trimmed, "auto")) {
                        self.table_fixed = false;
                    }
                },
                .@"align-items" => self.align_items = SelfAlignment.parse(value),
                .@"place-items" => self.align_items = SelfAlignment.parse(placeParts(value)[0]),
                .@"place-self" => self.align_self = SelfAlignment.parse(placeParts(value)[0]),
                .@"place-content" => self.justify = .parse(placeParts(value)[1]),
                .@"align-self" => self.align_self = SelfAlignment.parse(value),
                .@"justify-content" => {
                    self.justify = Justify.parse(value);
                },
                .@"flex-flow" => {
                    self.flex_column = false;
                    self.flex_reverse = false;
                    self.flex_wrap = false;
                    // Either order; an omitted one resets to row or nowrap
                    var it = std.mem.tokenizeAny(u8, value, &std.ascii.whitespace);
                    while (it.next()) |token| {
                        if (isColumnDirection(token)) {
                            self.flex_column = true;
                        }
                        if (isRowReverse(token)) {
                            self.flex_reverse = true;
                        }
                        if (isWrap(token)) {
                            self.flex_wrap = true;
                        }
                    }
                },
                .visibility => {
                    self.visibility_hidden = parseInheritedFlag(value, &.{ "hidden", "collapse" }, &.{ "visible", "initial" });
                },
                .opacity => {
                    self.opacity_zero = std.ascii.eqlIgnoreCase(value, "0");
                },
                .@"pointer-events" => {
                    self.pointer_events_none = parseInheritedFlag(value, &.{"none"}, &.{
                        "auto",         "initial", "visiblePainted", "visibleFill", "visibleStroke",
                        "visible",      "painted", "fill",           "stroke",      "all",
                        "bounding-box",
                    });
                },
                .position => {
                    self.position = Position.parse(value);
                },
                .float => {
                    self.float = Float.parse(value);
                },
                .direction => {
                    if (Direction.parse(value)) |direction| {
                        self.direction = direction;
                    }
                },
                .@"content-visibility" => {
                    const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
                    if (std.ascii.eqlIgnoreCase(trimmed, "hidden")) {
                        self.content_hidden = true;
                    } else if (std.ascii.eqlIgnoreCase(trimmed, "visible") or std.ascii.eqlIgnoreCase(trimmed, "auto") or std.ascii.eqlIgnoreCase(trimmed, "initial") or std.ascii.eqlIgnoreCase(trimmed, "unset")) {
                        self.content_hidden = false;
                    }
                },
                else => {},
            }
        }

        fn isColumnDirection(value: []const u8) bool {
            const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
            return std.ascii.eqlIgnoreCase(trimmed, "column") or std.ascii.eqlIgnoreCase(trimmed, "column-reverse");
        }

        // column-reverse isn't modelled: it lays out like column
        fn isRowReverse(value: []const u8) bool {
            const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
            return std.ascii.eqlIgnoreCase(trimmed, "row-reverse");
        }

        fn isWrap(value: []const u8) bool {
            const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
            return std.ascii.eqlIgnoreCase(trimmed, "wrap") or std.ascii.eqlIgnoreCase(trimmed, "wrap-reverse");
        }
    };

    // The element's own values, from the cascade.
    pub const Cascaded = struct {
        keyword: DisplayKeyword = .ua,
        // From the keyword, see finish. Without `author_display` it's the UA
        // fallback: .none when matchesUaDisplayNoneRule, else .other.
        display: Display = .other,
        // Without an author `display` it's the tag's UA default, see finish
        box: Box = .inline_level,
        flex_column: bool = false,
        flex_reverse: bool = false,
        flex_wrap: bool = false,
        table_fixed: bool = false,
        justify: Justify = .flex_start,
        align_items: SelfAlignment = .stretch,
        align_self: SelfAlignment = .auto,
        author_display: bool = false,
        // Null takes the parent's value
        visibility_hidden: ?bool = null,
        opacity_zero: bool = false,
        pointer_events_none: ?bool = null,
        // see Node.isOutsideFlatTree. Hidden like display:none
        outside_flat_tree: bool = false,
        // Not rendered whatever an author rule sets its display to: <noscript>
        // with scripting enabled (Chrome creates no box for it), and the
        // content of a closed <details> (Chrome hides its ::details-content).
        never_rendered: bool = false,
        position: Position = .static,
        float: Float = .none,
        // Declared, or the UA's for hidden=until-found, see finish
        content_hidden: bool = false,
        direction: Direction = .inherit,
        // A caption's box is block_level, but content-visibility doesn't apply
        caption: bool = false,
        // A <br>: a forced line break whatever its display, but none
        line_break: bool = false,
    };

    // What a box's children are to it: a flex or grid container's are its
    // items, laid out in a row by a flex row
    const Items = enum(u2) {
        none,
        row,
        other,
    };

    const Computed = packed struct(u64) {
        display: Display = .other,
        // Blockified for a flex or grid item, see resolve
        box: Box = .inline_level,
        // Unresolved: `inherit` reads the parent's, `ua` the tag's default
        keyword: DisplayKeyword = .ua,
        flex_column: bool = false,
        flex_reverse: bool = false,
        flex_wrap: bool = false,
        // table-layout: fixed, which only a table reads
        table_fixed: bool = false,
        justify: Justify = .flex_start,
        align_items: SelfAlignment = .stretch,
        align_self: SelfAlignment = .auto,
        visibility_hidden: bool = false, // inherited
        pointer_events_none: bool = false, // inherited
        rtl: bool = false, // direction, inherited
        in_display_none: bool = false, // This element or an ancestor
        in_opacity_zero: bool = false, // This element or an ancestor
        position: Position = .static,
        // Not for a flex or grid item, nor out of the flow (CSS 2 §9.7)
        floated: bool = false,
        float_right: bool = false,
        in_fixed: bool = false, // This element or an ancestor
        // What its children are to their box parent: its own, or its box
        // parent's for a display: contents box
        children_are: Items = .none,
        // What it is to its box parent: its parent's children_are
        item_of: Items = .none,
        // content-visibility: hidden, applying or not, for getComputedStyle
        content_hidden: bool = false,
        // content-visibility: hidden on a box it applies to: its children
        // aren't rendered, but it is
        skips_contents: bool = false,
        in_skipped_contents: bool = false, // An ancestor's skips_contents
        // A <br> that breaks its line (see FlowRole.line_break): not in a
        // flex or grid container, whose items are blockified
        line_break: bool = false,
        _: u21 = 0,

        fn resolve(own: Cascaded, parent: Computed) Computed {
            const inherits = own.keyword == .inherit;
            // No box, whatever its display: the layout, the PNG and hit
            // testing all skip a .none. getComputedStyle reports the keyword.
            const kind = if (own.never_rendered) .none else if (inherits) parent.display else own.display;
            const box = if (inherits) parent.box else own.box;
            const used_box = if (parent.children_are != .none) box.blockified() else box;
            var computed: Computed = .{
                .display = kind,
                .box = used_box,
                .keyword = own.keyword,
                .flex_column = own.flex_column,
                .flex_reverse = own.flex_reverse,
                .flex_wrap = own.flex_wrap,
                .table_fixed = own.table_fixed,
                .justify = own.justify,
                .align_items = own.align_items,
                .align_self = own.align_self,
                .visibility_hidden = own.visibility_hidden orelse parent.visibility_hidden,
                .pointer_events_none = own.pointer_events_none orelse parent.pointer_events_none,
                .rtl = switch (own.direction) {
                    .ltr => false,
                    .rtl => true,
                    .inherit, .revert_layer => parent.rtl,
                },
                .in_display_none = kind == .none or own.outside_flat_tree or parent.in_display_none,
                .in_opacity_zero = own.opacity_zero or parent.in_opacity_zero,
                .position = own.position,
                .floated = own.float != .none and parent.children_are == .none and own.position.outOfFlow() == false,
                .float_right = own.float == .right,
                .in_fixed = own.position == .fixed or parent.in_fixed,
                .children_are = if (box == .contents) parent.children_are else switch (kind) {
                    .flex => if (own.flex_column) .other else .row,
                    .grid => .other,
                    .none, .other => .none,
                },
                .item_of = parent.children_are,
                .content_hidden = own.content_hidden,
                .skips_contents = own.content_hidden and kind != .none and skipsContentsOf(used_box, own),
                .in_skipped_contents = parent.skips_contents or parent.in_skipped_contents,
            };
            // Chrome ignores a <br>'s display and float, but none: its box
            // is a break in the line. Kept apart: resolve runs for every
            // element, few are a <br>.
            if (own.line_break and kind != .none and parent.children_are == .none) {
                computed.line_break = true;
                computed.box = .inline_level;
                computed.floated = false;
            }
            return computed;
        }

        // The boxes content-visibility applies to. Not a table, a table's row
        // or group, nor a plain inline box, unless a float or out-of-flow
        // position blockifies it.
        fn skipsContentsOf(box: Box, own: Cascaded) bool {
            return switch (box) {
                .block_level => own.caption == false,
                .atomic_inline, .table_cell => true,
                .inline_level, .table_row, .table_row_group => own.float != .none or own.position.outOfFlow(),
                .table, .contents => false,
            };
        }

        fn isHidden(self: Computed, options: CheckVisibilityOptions) bool {
            return self.in_display_none or
                (options.check_skipped and self.in_skipped_contents) or
                (options.check_visibility and self.visibility_hidden) or
                (options.check_opacity and self.in_opacity_zero);
        }
    };

    // UA stylesheet display:none fallback (HTML Rendering §15.3.1 "Hidden
    // elements"). Applied only when no author rule for `display` matched the
    // element — per CSS Cascade §6.1 any normal-origin author rule beats UA
    // origin regardless of specificity, so `.x { display: flex }` on a
    // `<div class="x" hidden>` must report visible.
    pub fn finish(p: *Cascaded, el: *Element, frame: *Frame, priorities: *const Priorities(Declared)) void {
        p.outside_flat_tree = el.asNode().isOutsideFlatTree();
        p.never_rendered = neverRendered(el);
        // [hidden=until-found i]:not(embed) { content-visibility: hidden }
        if (priorities.get(.content_hidden) == 0 and el.isHiddenUntilFound()) {
            p.content_hidden = true;
        }
        // Chrome applies dir as an author hint: `revert` drops it with the
        // author's rules, `revert-layer` falls back to it
        if (priorities.get(.direction) == 0 or p.direction == .revert_layer) {
            p.direction = .fromAttribute(el);
        }
        // dialog { position: absolute } dialog:modal { position: fixed }
        if (priorities.get(.position) == 0 and isHtmlDialog(el)) {
            p.position = if (isModalDialog(el, frame)) .fixed else .absolute;
        }
        p.caption = p.keyword == .table_caption or (p.keyword == .ua and el.getTag() == .caption);
        p.line_break = el.getTag() == .br;
        // `revert` is the UA's value, as if nothing declared one
        p.author_display = p.keyword != .ua;
        p.display = p.keyword.display();
        p.box = p.keyword.box() orelse Box.uaDefault(el.getTag());
        if (!p.author_display and matchesUaDisplayNoneRule(el, frame)) {
            p.display = .none;
        }
    }
};

fn isHtmlDialog(el: *Element) bool {
    return el._type == .html and el.getTag() == .dialog;
}

fn isModalDialog(el: *Element, frame: *Frame) bool {
    const dialog = el.is(Element.Html.Dialog) orelse return false;
    return dialog.isModal(frame);
}

// HTML Rendering §15.3.3 "Flow content": a dialog is as wide and tall as its
// content, between both inline insets (both block ones too when modal), its
// auto margins centering it there.
//   dialog { inset-inline: 0; width: fit-content; height: fit-content }
//   dialog:modal { inset-block: 0; overflow: auto }, and max sizes
fn dialogGeometry(p: anytype, el: *Element, frame: *Frame, priorities: anytype) void {
    const zero: Length = .{ .unit = .px };
    if (priorities.get(.width) == 0) p.width = .{ .unit = .content };
    if (priorities.get(.height) == 0) p.height = .{ .unit = .content };
    if (priorities.get(.left) == 0) p.left = zero;
    if (priorities.get(.right) == 0) p.right = zero;
    if (isModalDialog(el, frame)) {
        if (priorities.get(.top) == 0) p.top = zero;
        if (priorities.get(.bottom) == 0) p.bottom = zero;
        // max-width, max-height: calc(100% - 6px - 2em). A Length has one
        // relative term, so its em is 16px.
        const limit: Length = .parse("calc(100% - 38px)");
        if (priorities.get(.max_width) == 0) p.max_width = limit;
        if (priorities.get(.max_height) == 0) {
            p.max_height = limit;
            frame._style_manager.has_percent_height_limit = true;
        }
        inline for (.{ "x", "y" }) |axis| {
            if (priorities.get(@field(Geometry.Field, "overflow_" ++ axis ++ "_scrolls")) == 0) {
                @field(p, "overflow_" ++ axis ++ "_scrolls") = true;
                @field(p, "overflow_" ++ axis ++ "_clips") = true;
                @field(p, "overflow_" ++ axis ++ "_couples") = true;
            }
        }
    }
}

/// The margins and paddings the UA stylesheet gives el (Chrome 159's
/// html.css), top, right, bottom, left; null when they're all 0. Headings
/// and pre are in px: layout reads font-size from inline styles only, so
/// their em would resolve at 16px, not at the UA's own font sizes.
pub const UaEdges = struct {
    margin: [4]Length = @splat(.{ .unit = .px }),
    padding: [4]Length = @splat(.{}),
};

pub fn uaEdges(el: *Element, frame: *const Frame) ?UaEdges {
    // getTag is namespace-blind: an svg <p> gets nothing
    if (el._type != .html) {
        return null;
    }
    const zero: Length = .{ .unit = .px };
    const em: Length = .{ .value = 1, .unit = .em };
    return switch (el.getTag()) {
        .body => .{ .margin = @splat(.{ .value = 8, .unit = .px }) },
        .p => .{ .margin = .{ em, zero, em, zero } },
        .h1 => blockMargin(21.44),
        .h2 => blockMargin(19.92),
        .h3 => blockMargin(18.72),
        .h4 => blockMargin(21.28),
        .h5 => blockMargin(22.1776),
        .h6 => blockMargin(24.9776),
        .pre, .plaintext => blockMargin(13),
        .unknown => {
            const name = el.getTagNameLower();
            return if (std.mem.eql(u8, name, "xmp") or std.mem.eql(u8, name, "listing")) blockMargin(13) else null;
        },
        .ul, .ol, .menu, .dir => .{
            .margin = if (inList(el)) @splat(zero) else .{ em, zero, em, zero },
            .padding = .{ .{}, .{}, .{}, .{ .value = 40, .unit = .px } },
        },
        .dl => if (inList(el)) null else .{ .margin = .{ em, zero, em, zero } },
        .dd => .{ .margin = .{ zero, zero, zero, .{ .value = 40, .unit = .px } } },
        .blockquote, .figure => .{ .margin = .{ em, .{ .value = 40, .unit = .px }, em, .{ .value = 40, .unit = .px } } },
        .hr => .{ .margin = .{ .{ .value = 0.5, .unit = .em }, .{}, .{ .value = 0.5, .unit = .em }, .{} } },
        .fieldset => .{
            .margin = .{ zero, .{ .value = 2, .unit = .px }, zero, .{ .value = 2, .unit = .px } },
            .padding = .{ .{ .value = 0.35, .unit = .em }, .{ .value = 0.75, .unit = .em }, .{ .value = 0.625, .unit = .em }, .{ .value = 0.75, .unit = .em } },
        },
        .legend => .{ .padding = .{ .{}, .{ .value = 2, .unit = .px }, .{}, .{ .value = 2, .unit = .px } } },
        .dialog => .{ .margin = @splat(.{ .unit = .auto }), .padding = @splat(em) },
        // Quirks mode only (HTML Rendering §15.3.3 "Flow content")
        .form => if (el.asNode().getDocument(frame).isQuirksMode()) .{ .margin = .{ zero, zero, em, zero } } else null,
        // Any input, as in Chrome, not only an image button
        .img, .embed, .object, .marquee => .{ .margin = spaceMargin(el, null) orelse return null },
        .input => blk: {
            const padding = inputPadding(el);
            const space = spaceMargin(el, inputMargin(el));
            if (padding == null and space == null) {
                break :blk null;
            }
            break :blk .{ .margin = space orelse @splat(zero), .padding = padding orelse @splat(.{}) };
        },
        .button => .{ .padding = padding_button },
        .textarea => .{ .padding = @splat(.{ .value = 2, .unit = .px }) },
        else => null,
    };
}

// revert-layer is read as revert: what earlier layers declare isn't kept
fn isRevert(value: []const u8) bool {
    return std.ascii.eqlIgnoreCase(value, "revert") or std.ascii.eqlIgnoreCase(value, "revert-layer");
}

/// The borders Chrome 159's UA stylesheet gives el, the same on its four
/// sides but for hr's. Where the platform draws the control (a checkbox, a
/// file input), there's none.
pub const UaBorder = struct {
    width: f32,
    bottom: f32,
    style: []const u8,
    color: []const u8,

    fn of(width: f32, style: []const u8, color: []const u8) UaBorder {
        return .{ .width = width, .bottom = width, .style = style, .color = color };
    }
};

pub fn uaBorder(el: *Element) ?UaBorder {
    if (mayHaveUaBorder(el) == false) {
        return null;
    }
    const gray = "rgb(118, 118, 118)";
    const black = "rgb(0, 0, 0)";
    return switch (el.getTag()) {
        .button => .of(2, "outset", black),
        .select, .textarea => .of(1, "solid", gray),
        .iframe => .of(if (hasFrameBorder(el)) 2 else 0, "inset", "currentcolor"),
        .dialog => .of(3, "solid", "currentcolor"),
        .fieldset => .of(2, "groove", "rgb(239, 239, 239)"),
        .hr => .{
            .width = 1,
            // size counts the borders in
            .bottom = if ((hrSize(el) orelse 2) <= 1) 0 else 1,
            .style = if (el.hasAttributeSafe(comptime .wrap("noshade")) or el.hasAttributeSafe(comptime .wrap("color"))) "solid" else "inset",
            .color = "currentcolor",
        },
        .input => switch ((el.is(Input) orelse return null)._input_type) {
            .submit, .reset, .button => .of(2, "outset", black),
            .color => .of(1, "solid", black),
            .checkbox, .radio, .range, .file, .image, .hidden => null,
            else => .of(2, "inset", gray),
        },
        else => null,
    };
}

// Without the attributes: every size read asks
inline fn mayHaveUaBorder(el: *const Element) bool {
    return switch (el.getTag()) {
        .input, .button, .select, .textarea, .iframe, .fieldset, .hr, .dialog => el._type == .html,
        else => false,
    };
}

fn hasFrameBorder(iframe: *Element) bool {
    const value = iframe.getAttributeSafe(comptime .wrap("frameborder")) orelse return true;
    // Not a number is 0
    return (reflection.parseInteger(value) orelse 0) != 0;
}

// An hr's size attribute: its height, borders included. Not a number is 0.
fn hrSize(hr: *Element) ?u32 {
    const value = hr.getAttributeSafe(comptime .wrap("size")) orelse return null;
    return std.math.lossyCast(u32, reflection.parseInteger(value) orelse 0);
}

/// Whether the UA stylesheet sizes el's border box
pub fn uaBorderBox(el: *const Element) bool {
    if (el._type != .html) {
        return false;
    }
    return switch (el.getTag()) {
        .button, .select, .table, .meter, .progress => true,
        .input => switch ((@constCast(el).is(Input) orelse return false)._input_type) {
            .search, .checkbox, .radio, .color, .submit, .reset, .button => true,
            else => false,
        },
        else => false,
    };
}

/// A width or height attribute's value as the property's, for an element
/// that maps it (Geometry.finish applies it the same way).
pub fn dimensionAttribute(el: *Element, comptime axis: Element.Axis) ?Length {
    const hints = Geometry.dimensionHintsOf(el) orelse return null;
    return Geometry.dimensionHint(el, hints, axis);
}

fn isImageInput(el: *Element) bool {
    const input = el.is(Element.Html.Input) orelse return false;
    return input._input_type == .image;
}

const padding_button = [4]Length{ .{ .value = 1, .unit = .px }, .{ .value = 6, .unit = .px }, .{ .value = 1, .unit = .px }, .{ .value = 6, .unit = .px } };

fn inputPadding(el: *Element) ?[4]Length {
    return switch ((el.is(Input) orelse return null)._input_type) {
        .submit, .reset, .button => padding_button,
        .date, .time, .@"datetime-local", .month, .week => .{ .{}, .{}, .{}, .{ .value = 1, .unit = .px } },
        .checkbox, .radio, .range, .file, .image, .hidden => null,
        .text, .password, .email, .url, .tel, .search, .number, .color => .{ .{ .value = 1, .unit = .px }, .{ .value = 2, .unit = .px }, .{ .value = 1, .unit = .px }, .{ .value = 2, .unit = .px } },
    };
}

// Chrome's for a checkbox and a radio button (top, right, bottom, left)
fn inputMargin(el: *Element) ?[4]Length {
    const px = struct {
        fn of(value: f32) Length {
            return .{ .value = value, .unit = .px };
        }
    }.of;
    return switch ((el.is(Input) orelse return null)._input_type) {
        .checkbox => .{ px(3), px(3), px(3), px(4) },
        .radio => .{ px(3), px(3), px(0), px(5) },
        else => null,
    };
}

// hspace and vspace map to the margins (HTML Rendering §15.4.3, §15.5.15),
// each over the UA sheet's on its axis
fn spaceMargin(el: *Element, ua: ?[4]Length) ?[4]Length {
    const h = Geometry.attributeDimension(el, comptime .wrap("hspace"), true);
    const v = Geometry.attributeDimension(el, comptime .wrap("vspace"), true);
    if (h == null and v == null) {
        return ua;
    }
    const base = ua orelse @as([4]Length, @splat(.{ .unit = .px }));
    return .{ v orelse base[0], h orelse base[1], v orelse base[2], h orelse base[3] };
}

fn blockMargin(px: f32) UaEdges {
    const length: Length = .{ .value = px, .unit = .px };
    return .{ .margin = .{ length, .{ .unit = .px }, length, .{ .unit = .px } } };
}

// A list inside another loses its block margins: :is(dir, dl, menu, ol, ul)
// :is(dir, dl, menu, ol, ul) { margin-block: 0 }
fn inList(el: *Element) bool {
    var current = el.asNode().parentElement();
    while (current) |ancestor| : (current = ancestor.asNode().parentElement()) {
        if (ancestor._type != .html) {
            continue;
        }
        switch (ancestor.getTag()) {
            .ul, .ol, .menu, .dir, .dl => return true,
            else => {},
        }
    }
    return false;
}

/// An element's box: its size and how it scrolls.
const Geometry = struct {
    const Declared = struct {
        const names = [_][]const u8{ "overflow-x", "overflow-y", "overscroll-behavior-x", "overscroll-behavior-y", "width", "height", "min-width", "max-width", "min-height", "max-height", "flex", "flex-grow", "flex-shrink", "flex-basis", "margin", "margin-inline", "margin-block", "margin-left", "margin-right", "margin-top", "margin-bottom", "margin-inline-start", "margin-inline-end", "margin-block-start", "margin-block-end", "inset", "inset-inline", "left", "right", "inset-inline-start", "inset-inline-end", "inset-block", "top", "bottom", "inset-block-start", "inset-block-end", "z-index", "aspect-ratio", "clear", "all", "padding", "padding-inline", "padding-block", "padding-top", "padding-right", "padding-bottom", "padding-left", "padding-inline-start", "padding-inline-end", "padding-block-start", "padding-block-end", "box-sizing" };

        // z-index only orders a hit. A left or a right is cached when the
        // other side pins the box too (see insetOnlyMoves).
        const reaches = [_]Reach.Field{
            .{ .field = "overscroll_x_contains", .reach = .none, .properties = &.{"overscroll-behavior-x"} },
            .{ .field = "overscroll_y_contains", .reach = .none, .properties = &.{"overscroll-behavior-y"} },
            .{ .field = "z_index", .reach = .none, .properties = &.{"z-index"} },
            .{ .field = "top", .reach = .hit, .properties = &.{ "top", "inset-block", "inset-block-start" } },
            .{ .field = "bottom", .reach = .hit, .properties = &.{ "bottom", "inset-block", "inset-block-end" } },
            .{ .field = "height", .reach = .heights, .properties = &.{"height"} },
            .{ .field = "min_height", .reach = .heights, .properties = &.{"min-height"} },
            .{ .field = "max_height", .reach = .heights, .properties = &.{"max-height"} },
        };

        overflow_x_scrolls: ?bool = null,
        overflow_x_clips: ?bool = null,
        overflow_y_clips: ?bool = null,
        overflow_x_couples: ?bool = null,
        overflow_y_couples: ?bool = null,
        flex_grow: ?bool = null,
        // Its flex-basis is 0, or a size the Grid group has. Neither: auto.
        flex_zero_basis: ?bool = null,
        flex_sized_basis: ?bool = null,
        flex_no_shrink: ?bool = null,
        overflow_y_scrolls: ?bool = null,
        overscroll_x_contains: ?bool = null,
        overscroll_y_contains: ?bool = null,
        z_index: ?ZIndex = null,
        box_sizing: ?BoxSizing = null,
        width: ?Length = null,
        height: ?Length = null,
        min_width: ?Length = null,
        max_width: ?Length = null,
        min_height: ?Length = null,
        max_height: ?Length = null,
        margin_left: ?Length = null,
        margin_right: ?Length = null,
        margin_top: ?Length = null,
        margin_bottom: ?Length = null,
        left: ?Length = null,
        right: ?Length = null,
        top: ?Length = null,
        bottom: ?Length = null,
        padding_top: ?Length = null,
        padding_right: ?Length = null,
        padding_bottom: ?Length = null,
        padding_left: ?Length = null,
        aspect_ratio: ?Ratio = null,
        aspect_ratio_auto: ?bool = null,
        clear_left: ?bool = null,
        clear_right: ?bool = null,

        fn apply(self: *Declared, id: properties.Id, value: []const u8) void {
            switch (id) {
                .clear => {
                    const clear = Clear.parse(value) orelse return;
                    self.clear_left = clear == .left or clear == .both;
                    self.clear_right = clear == .right or clear == .both;
                },
                .@"overflow-x" => {
                    self.overflow_x_scrolls = overflowScrolls(value);
                    self.overflow_x_clips = overflowClips(value);
                    self.overflow_x_couples = overflowCouples(value);
                },
                .@"flex-basis" => self.setBasis(.parseBasis(value)),
                .@"flex-grow" => {
                    self.flex_grow = flexGrows(value);
                },
                .@"flex-shrink" => {
                    if (flexFactor(value)) |factor| {
                        self.flex_no_shrink = factor == 0;
                    }
                },
                .flex => {
                    const flex: Flex = .parse(value);
                    self.setBasis(flex.basis);
                    self.flex_grow = flex.grows;
                    self.flex_no_shrink = flex.shrinks == false;
                },
                .margin => {
                    const sides = boxSides(value, Length.parseMargin) orelse return;
                    self.margin_left = sides.left;
                    self.margin_right = sides.right;
                    self.margin_top = sides.top;
                    self.margin_bottom = sides.bottom;
                },
                .@"margin-block" => {
                    const sides = inlineSides(value, Length.parseMargin) orelse return;
                    self.margin_top = sides.left;
                    self.margin_bottom = sides.right;
                },
                .@"margin-inline" => {
                    const sides = inlineSides(value, Length.parseMargin) orelse return;
                    self.margin_left = sides.left;
                    self.margin_right = sides.right;
                },
                .inset => {
                    const sides = boxSides(value, Length.parseEdge) orelse return;
                    self.left = sides.left;
                    self.right = sides.right;
                    self.top = sides.top;
                    self.bottom = sides.bottom;
                },
                .@"inset-block" => {
                    const sides = inlineSides(value, Length.parseEdge) orelse return;
                    self.top = sides.left;
                    self.bottom = sides.right;
                },
                .top, .@"inset-block-start" => {
                    self.top = Length.parseEdge(value);
                },
                .bottom, .@"inset-block-end" => {
                    self.bottom = Length.parseEdge(value);
                },
                .@"inset-inline" => {
                    const sides = inlineSides(value, Length.parseEdge) orelse return;
                    self.left = sides.left;
                    self.right = sides.right;
                },
                .left, .@"inset-inline-start" => {
                    self.left = Length.parseEdge(value);
                },
                .right, .@"inset-inline-end" => {
                    self.right = Length.parseEdge(value);
                },
                .@"margin-left", .@"margin-inline-start" => {
                    self.margin_left = Length.parseMargin(value);
                },
                .@"margin-right", .@"margin-inline-end" => {
                    self.margin_right = Length.parseMargin(value);
                },
                .@"margin-top", .@"margin-block-start" => {
                    self.margin_top = Length.parseMargin(value);
                },
                .@"margin-bottom", .@"margin-block-end" => {
                    self.margin_bottom = Length.parseMargin(value);
                },
                .@"overflow-y" => {
                    self.overflow_y_scrolls = overflowScrolls(value);
                    self.overflow_y_clips = overflowClips(value);
                    self.overflow_y_couples = overflowCouples(value);
                },
                .@"overscroll-behavior-x" => {
                    self.overscroll_x_contains = overscrollContains(value);
                },
                .@"overscroll-behavior-y" => {
                    self.overscroll_y_contains = overscrollContains(value);
                },
                .width => {
                    self.width = Length.parse(value);
                },
                .height => {
                    self.height = Length.parse(value);
                },
                .@"min-width" => {
                    self.min_width = Length.parse(value);
                },
                .@"max-width" => {
                    self.max_width = Length.parse(value);
                },
                .@"min-height" => {
                    self.min_height = Length.parse(value);
                },
                .@"max-height" => {
                    self.max_height = Length.parse(value);
                },
                .@"z-index" => {
                    if (parseZIndex(value)) |z| {
                        self.z_index = z;
                    }
                },
                .padding => {
                    const sides = boxSides(value, parsePadding) orelse return;
                    self.padding_top = sides.top;
                    self.padding_right = sides.right;
                    self.padding_bottom = sides.bottom;
                    self.padding_left = sides.left;
                },
                .@"padding-inline" => {
                    const sides = inlineSides(value, parsePadding) orelse return;
                    self.padding_left = sides.left;
                    self.padding_right = sides.right;
                },
                .@"padding-block" => {
                    const sides = inlineSides(value, parsePadding) orelse return;
                    self.padding_top = sides.left;
                    self.padding_bottom = sides.right;
                },
                .@"padding-top", .@"padding-block-start" => {
                    self.padding_top = parsePadding(value);
                },
                .@"padding-right", .@"padding-inline-end" => {
                    self.padding_right = parsePadding(value);
                },
                .@"padding-bottom", .@"padding-block-end" => {
                    self.padding_bottom = parsePadding(value);
                },
                .@"padding-left", .@"padding-inline-start" => {
                    self.padding_left = parsePadding(value);
                },
                .@"box-sizing" => {
                    self.box_sizing = .parse(value);
                },
                .all => {
                    self.box_sizing = .parse(value);
                    const edge = parsePadding(value);
                    self.padding_top, self.padding_right = .{ edge, edge };
                    self.padding_bottom, self.padding_left = .{ edge, edge };
                },
                .@"aspect-ratio" => {
                    const parsed = AspectRatio.parse(value) orelse return;
                    self.aspect_ratio = parsed.ratio;
                    self.aspect_ratio_auto = parsed.auto;
                },
                else => {},
            }
        }

        fn parsePadding(text: []const u8) Length {
            return if (isRevert(std.mem.trim(u8, text, &std.ascii.whitespace))) ua_padding else .parseEdge(text);
        }

        // top and bottom only from boxSides
        const Sides = struct { left: Length, right: Length, top: Length = .{}, bottom: Length = .{} };

        // The sides of a `top [right [bottom [left]]]` shorthand (margin,
        // inset, padding).
        fn boxSides(value: []const u8, comptime parse: fn ([]const u8) Length) ?Sides {
            var count: usize = 0;
            var tokens: [4][]const u8 = undefined;
            var it: Components = .{ .value = value };
            while (it.next()) |token| : (count += 1) {
                if (count == tokens.len) {
                    return null;
                }
                tokens[count] = token;
            }
            if (count == 0) {
                return null;
            }
            const right = tokens[@min(count - 1, 1)];
            return .{
                .left = parse(if (count == 4) tokens[3] else right),
                .right = parse(right),
                .top = parse(tokens[0]),
                .bottom = parse(tokens[if (count >= 3) 2 else 0]),
            };
        }

        // `start [end]` (margin-inline, inset-inline, padding-inline), in a
        // left-to-right flow
        fn inlineSides(value: []const u8, comptime parse: fn ([]const u8) Length) ?Sides {
            var it: Components = .{ .value = value };
            const start = it.next() orelse return null;
            return .{
                .left = parse(start),
                .right = parse(it.next() orelse start),
            };
        }

        // A shorthand's values: split at whitespace, but not inside a
        // function's parentheses (`0 calc(100% - 2rem)`).
        const Components = struct {
            value: []const u8,
            pos: usize = 0,

            fn next(self: *Components) ?[]const u8 {
                const v = self.value;
                while (self.pos < v.len and std.ascii.isWhitespace(v[self.pos])) {
                    self.pos += 1;
                }
                if (self.pos == v.len) {
                    return null;
                }
                const start = self.pos;
                var depth: usize = 0;
                while (self.pos < v.len) : (self.pos += 1) {
                    switch (v[self.pos]) {
                        '(' => depth += 1,
                        ')' => depth -|= 1,
                        else => |c| if (depth == 0 and std.ascii.isWhitespace(c)) break,
                    }
                }
                return v[start..self.pos];
            }
        };

        // `overlay` is Chrome's legacy alias of auto.
        fn overflowScrolls(value: []const u8) bool {
            return std.ascii.eqlIgnoreCase(value, "auto") or
                std.ascii.eqlIgnoreCase(value, "scroll") or
                std.ascii.eqlIgnoreCase(value, "overlay");
        }

        // Clipped or scrolled within the box: hidden, clip and the scrolling values.
        fn overflowClips(value: []const u8) bool {
            return overflowCouples(value) or std.ascii.eqlIgnoreCase(value, "clip");
        }

        fn overflowCouples(value: []const u8) bool {
            return overflowScrolls(value) or std.ascii.eqlIgnoreCase(value, "hidden");
        }

        fn flexGrows(value: []const u8) bool {
            const number = std.fmt.parseFloat(f64, std.mem.trim(u8, value, &std.ascii.whitespace)) catch return false;
            return number > 0;
        }

        // A non-negative <number>, null for anything else (a basis, a keyword)
        fn flexFactor(value: []const u8) ?f64 {
            const number = std.fmt.parseFloat(f64, std.mem.trim(u8, value, &std.ascii.whitespace)) catch return null;
            return if (number >= 0) number else null;
        }

        fn setBasis(self: *Declared, basis: Length) void {
            self.flex_zero_basis = basis.isZero();
            self.flex_sized_basis = basis.isZero() == false and basis.unit != .auto;
        }

        const Flex = struct {
            grows: bool,
            shrinks: bool,
            basis: Length,
            grow: f64,
            shrink: f64,

            // `none | auto | <flex-grow> <flex-shrink>? || <flex-basis>`
            fn parse(value: []const u8) Flex {
                const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
                if (std.ascii.eqlIgnoreCase(trimmed, "none")) {
                    return .{ .grows = false, .shrinks = false, .basis = .{}, .grow = 0, .shrink = 0 };
                }
                if (std.ascii.eqlIgnoreCase(trimmed, "auto")) {
                    return .{ .grows = true, .shrinks = true, .basis = .{}, .grow = 1, .shrink = 1 };
                }
                for ([_][]const u8{ "initial", "inherit", "unset", "revert", "revert-layer" }) |keyword| {
                    if (std.ascii.eqlIgnoreCase(trimmed, keyword)) {
                        return .{ .grows = false, .shrinks = true, .basis = .{}, .grow = 0, .shrink = 1 };
                    }
                }
                var grows: ?f64 = null;
                var shrinks: ?f64 = null;
                var basis: ?Length = null;
                var it: Components = .{ .value = trimmed };
                while (it.next()) |token| {
                    const factor = flexFactor(token) orelse {
                        basis = .parseBasis(token);
                        continue;
                    };
                    if (grows == null) {
                        grows = factor;
                    } else if (shrinks == null) {
                        shrinks = factor;
                    } else {
                        // A unitless 0 after both factors
                        basis = .{ .unit = .px };
                    }
                }
                const grow = grows orelse 1;
                const shrink = shrinks orelse 1;
                return .{ .grows = grow > 0, .shrinks = shrink > 0, .basis = basis orelse .{ .unit = .percent }, .grow = grow, .shrink = shrink };
            }
        };

        // Null for an invalid value, which drops the declaration.
        // Null for an invalid value, which drops the declaration, and for
        // inherit, which this memo of own values can't follow
        fn parseZIndex(value: []const u8) ?ZIndex {
            const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
            // Not inherited, so unset is initial; no UA rule sets it to revert to
            for ([_][]const u8{ "auto", "initial", "unset", "revert", "revert-layer" }) |keyword| {
                if (std.ascii.eqlIgnoreCase(trimmed, keyword)) {
                    return .auto;
                }
            }
            if (Calc.isCalc(trimmed)) {
                return calcZIndex(trimmed);
            }
            // A CSS <integer>: parseInt also takes 1_000
            const negative = std.mem.startsWith(u8, trimmed, "-");
            const digits = if (negative or std.mem.startsWith(u8, trimmed, "+")) trimmed[1..] else trimmed;
            if (digits.len == 0 or std.mem.indexOfNone(u8, digits, "0123456789") != null) {
                return null;
            }
            const z = std.fmt.parseInt(i64, trimmed, 10) catch {
                // Past i64: clamped like any value past i32
                return .of(if (negative) std.math.minInt(i64) else std.math.maxInt(i64));
            };
            return .of(z);
        }

        // A calc() resolving to a number, rounded to the nearest integer (ties
        // toward +infinity), as where an <integer> is expected
        fn calcZIndex(value: []const u8) ?ZIndex {
            var parser: Calc.Parser = .{ .tokenizer = .{ .input = value } };
            const calc = parser.calc() orelse return null;
            if (parser.nextToken() != null or calc.number == false) {
                return null;
            }
            const z = @floor(calc.terms[@backingInt(Calc.Term.px)] + 0.5);
            if (std.math.isNan(z)) {
                return null;
            }
            const limit: f64 = @floatFromInt(std.math.maxInt(i32));
            return .of(@intFromFloat(std.math.clamp(z, -limit, limit)));
        }

        // `contain` keeps the scroll in the box, `none` also kills the bounce we
        // don't render anyway; only `auto` lets a scroll chain outward.
        fn overscrollContains(value: []const u8) bool {
            return std.ascii.eqlIgnoreCase(value, "contain") or
                std.ascii.eqlIgnoreCase(value, "none");
        }
    };

    // The UA's margins and paddings, and presentational width and height
    // attributes: author-level hints. Any declaration beats both, `height:
    // auto` included.
    pub fn finish(p: *Computed, el: *Element, frame: *Frame, priorities: *const Priorities(Declared)) void {
        if (p.min_height.percentage() != null or p.max_height.percentage() != null) {
            frame._style_manager.has_percent_height_limit = true;
        }
        p.bordered = frame._style_manager.hasBorderStyle(el);
        if (priorities.get(.box_sizing) == 0 or p.box_sizing == .ua) {
            p.box_sizing = if (uaBorderBox(el)) .border_box else .content_box;
        }
        if (uaEdges(el, frame)) |ua| {
            inline for (.{ "top", "right", "bottom", "left" }, 0..) |side, i| {
                if (priorities.get(@field(Field, "margin_" ++ side)) == 0) {
                    @field(p, "margin_" ++ side) = ua.margin[i];
                }
                if (priorities.get(@field(Field, "padding_" ++ side)) == 0 or @field(p, "padding_" ++ side).unit == ua_padding.unit) {
                    @field(p, "padding_" ++ side) = ua.padding[i];
                }
            }
        } else inline for (.{ "top", "right", "bottom", "left" }) |side| {
            if (@field(p, "padding_" ++ side).unit == ua_padding.unit) {
                @field(p, "padding_" ++ side) = .{};
            }
        }
        if (dimensionHintsOf(el)) |hints| {
            if (priorities.get(.width) == 0) {
                if (dimensionHint(el, hints, .width)) |length| p.width = length;
            }
            if (priorities.get(.height) == 0) {
                if (dimensionHint(el, hints, .height)) |length| p.height = length;
            }
        }
        if (isHtmlDialog(el)) {
            dialogGeometry(p, el, frame, priorities);
        }
        switch (el.getTag()) {
            .hr => if (priorities.get(.height) == 0) {
                // Its size counts its two borders in
                const size = hrSize(el) orelse return;
                if (size > 1) {
                    p.height = .{ .value = @floatFromInt(size - 2), .unit = .px };
                }
            },
            .img, .video => {
                // A loaded image's natural ratio, which `auto` prefers to a
                // declared one, and to the attributes' (CSS Sizing 4 §5.1)
                if (p.aspect_ratio_auto) {
                    if (el.is(Element.Html.Image)) |img| {
                        if (img._natural_width > 0 and img._natural_height > 0) {
                            p.aspect_ratio = .{ .width = @floatFromInt(img._natural_width), .height = @floatFromInt(img._natural_height) };
                            return;
                        }
                    }
                }
                // Both, as numbers, map to `aspect-ratio: auto w / h`
                if (priorities.get(.aspect_ratio) != 0) {
                    return;
                }
                const width = attributeDimension(el, comptime .wrap("width"), true) orelse return;
                const height = attributeDimension(el, comptime .wrap("height"), true) orelse return;
                if (width.unit == .px and height.unit == .px and width.value > 0 and height.value > 0) {
                    p.aspect_ratio = .{ .width = width.value, .height = height.value };
                    p.aspect_ratio_auto = true;
                }
            },
            // Its attributes are its natural size (see Element.getElementAxis),
            // which `auto` prefers to a declared ratio
            .canvas => if (p.aspect_ratio_auto) {
                const width = canvasDimension(el, comptime .wrap("width")) orelse 300;
                const height = canvasDimension(el, comptime .wrap("height")) orelse 150;
                if (width > 0 and height > 0) {
                    p.aspect_ratio = .{ .width = width, .height = height };
                }
            },
            .br => if (priorities.get(.clear_left) == 0) {
                const value = el.getAttributeSafe(comptime .wrap("clear")) orelse return;
                const both = std.ascii.eqlIgnoreCase(value, "all") or std.ascii.eqlIgnoreCase(value, "both");
                p.clear_left = both or std.ascii.eqlIgnoreCase(value, "left");
                p.clear_right = both or std.ascii.eqlIgnoreCase(value, "right");
            },
            else => {},
        }
    }

    const Field = std.meta.FieldEnum(Declared);

    // Which of its width and height attributes an element maps to the
    // properties, and whether a zero counts (HTML Rendering §15.3.10
    // "Tables", §15.4.3 "Attributes for embedded content and images").
    const DimensionHints = struct {
        width: bool = true,
        height: bool = true,
        zero_width: bool = true,
        zero_height: bool = true,
    };

    fn dimensionHintsOf(el: *Element) ?DimensionHints {
        if (el._type != .html) {
            return null;
        }
        return switch (el.getTag()) {
            // td and th ignore a zero, table a zero width
            .table => .{ .zero_width = false },
            .tr => .{ .width = false },
            .td, .th => .{ .zero_width = false, .zero_height = false },
            .hr => .{ .height = false },
            .iframe, .img, .video, .embed, .object, .marquee, .col => .{},
            .input => if (isImageInput(el)) .{} else null,
            else => null,
        };
    }

    fn dimensionHint(el: *Element, hints: DimensionHints, comptime axis: Element.Axis) ?Length {
        return switch (axis) {
            .width => if (hints.width) attributeDimension(el, comptime .wrap("width"), hints.zero_width) else null,
            .height => if (hints.height) attributeDimension(el, comptime .wrap("height"), hints.zero_height) else null,
        };
    }

    fn attributeDimension(el: *Element, name: String, allow_zero: bool) ?Length {
        return parseDimension(el.getAttributeSafe(name) orelse return null, allow_zero);
    }

    // A canvas' width and height: non-negative integers
    fn canvasDimension(el: *Element, name: String) ?f32 {
        const attr = el.getAttributeSafe(name) orelse return null;
        const value = std.fmt.parseInt(u32, std.mem.trim(u8, attr, &std.ascii.whitespace), 10) catch return null;
        return @floatFromInt(value);
    }

    // HTML "rules for parsing dimension values": leading digits, then a `%`
    // for a percentage; anything after is ignored.
    fn parseDimension(text: []const u8, allow_zero: bool) ?Length {
        const trimmed = std.mem.trimStart(u8, text, &std.ascii.whitespace);
        var end: usize = 0;
        while (end < trimmed.len and std.ascii.isDigit(trimmed[end])) : (end += 1) {}
        if (end == 0) {
            return null;
        }
        if (end < trimmed.len and trimmed[end] == '.') {
            end += 1;
            while (end < trimmed.len and std.ascii.isDigit(trimmed[end])) : (end += 1) {}
        }
        const value = std.fmt.parseFloat(f32, std.mem.trimEnd(u8, trimmed[0..end], ".")) catch return null;
        if (value == 0 and allow_zero == false) {
            return null;
        }
        const percent = end < trimmed.len and trimmed[end] == '%';
        return .{ .value = value, .unit = if (percent) .percent else .px };
    }

    // One field, not two bools: every matching rule pays for each field
    // A reverted padding: until finish. A padding has no intrinsic sizes.
    const ua_padding: Length = .{ .unit = .content };

    const BoxSizing = enum(u2) {
        content_box,
        border_box,
        inherit,
        ua, // revert: until finish

        fn parse(value: []const u8) BoxSizing {
            const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
            if (std.ascii.eqlIgnoreCase(trimmed, "border-box")) return .border_box;
            if (std.ascii.eqlIgnoreCase(trimmed, "inherit")) return .inherit;
            return if (isRevert(trimmed)) .ua else .content_box;
        }
    };

    const Computed = packed struct(u762) {
        // Whether a side has a border style, from the border group: most
        // boxes have none, and every size read asks
        bordered: bool = false,
        overflow_x_scrolls: bool = false,
        overflow_x_clips: bool = false,
        overflow_y_clips: bool = false,
        overflow_x_couples: bool = false,
        overflow_y_couples: bool = false,
        flex_grow: bool = false,
        flex_zero_basis: bool = false,
        flex_sized_basis: bool = false,
        flex_no_shrink: bool = false,
        overflow_y_scrolls: bool = false,
        overscroll_x_contains: bool = false,
        overscroll_y_contains: bool = false,
        z_index: ZIndex = .auto,
        // Which box width and height are of (see StyleManager.borderBox)
        box_sizing: BoxSizing = .content_box,
        width: Length = .{},
        height: Length = .{},
        // auto, none and the intrinsic keywords don't limit
        min_width: Length = .{},
        max_width: Length = .{},
        min_height: Length = .{},
        max_height: Length = .{},
        // auto takes the free space (see layout.marginOn); values that need
        // layout are 0
        margin_left: Length = .{ .unit = .px },
        margin_right: Length = .{ .unit = .px },
        // auto is 0, except between a positioned box's insets (see
        // layout.Anchor)
        margin_top: Length = .{ .unit = .px },
        margin_bottom: Length = .{ .unit = .px },
        // Positioned boxes only; auto, and values that need layout, are auto
        left: Length = .{},
        right: Length = .{},
        top: Length = .{},
        bottom: Length = .{},
        // Values that need layout are 0, and so is a negative one once
        // resolved (see boxEdges)
        padding_top: Length = .{},
        padding_right: Length = .{},
        padding_bottom: Length = .{},
        padding_left: Length = .{},
        // aspect-ratio. Without `auto`, it's of the box box-sizing names,
        // with it of the content box.
        aspect_ratio: Ratio = .{},
        aspect_ratio_auto: bool = true,
        // The floats before it that it goes below (see floatPlacement)
        clear_left: bool = false,
        clear_right: bool = false,
    };

    // Memory optimization. We usedto store each value as a
    //          const Length = struct{value: f32, unit: enum(u3)};
    // But that wastes a lot of memory. So now we store it like a specialized
    // struct of arrays ("specialized", because the unit is bit-packed into bits)
    const Stored = struct {
        values: [length_count]f32,
        // each length's unit, two per byte, then the bools: bytes, so
        // neither needs a u64, which would pad the record
        units: [(length_count + 1) / 2]u8,
        flags: Flags,
        z_index: ZIndex,
        // its two terms: as a u64, Ratio would align the record to 8
        aspect_ratio: [2]f32,

        const names = @typeInfo(Computed).@"struct".field_names;
        const types = @typeInfo(Computed).@"struct".field_types;
        const length_count = std.mem.count(type, types, &.{Length});
        const Flags = u32;

        comptime {
            std.debug.assert(@bitSizeOf(Length.Unit) == 4);
            std.debug.assert(names.len - length_count - 1 <= @bitSizeOf(Flags));
        }

        fn pack(computed: Computed) Stored {
            var stored: Stored = .{ .values = undefined, .units = @splat(0), .flags = 0, .z_index = computed.z_index, .aspect_ratio = .{ computed.aspect_ratio.width, computed.aspect_ratio.height } };
            comptime var length = 0;
            comptime var flag = 0;
            inline for (names, types) |name, T| {
                const value = @field(computed, name);
                if (T == Length) {
                    stored.values[length] = value.value;
                    stored.units[length / 2] |= @as(u8, @backingInt(value.unit)) << (length % 2 * 4);
                    length += 1;
                } else if (T == BoxSizing) {
                    stored.flags |= @as(Flags, @backingInt(value)) << flag;
                    flag += 2;
                } else if (T != ZIndex and T != Ratio) {
                    stored.flags |= @as(Flags, @intFromBool(value)) << flag;
                    flag += 1;
                }
            }
            return stored;
        }

        fn unpack(self: Stored) Computed {
            var computed: Computed = .{ .z_index = self.z_index, .aspect_ratio = .{ .width = self.aspect_ratio[0], .height = self.aspect_ratio[1] } };
            comptime var length = 0;
            comptime var flag = 0;
            inline for (names, types) |name, T| {
                if (T == Length) {
                    const unit: std.meta.Tag(Length.Unit) = @truncate(self.units[length / 2] >> (length % 2 * 4));
                    @field(computed, name) = .{ .value = self.values[length], .unit = @fromBackingInt(unit) };
                    length += 1;
                } else if (T == BoxSizing) {
                    @field(computed, name) = @fromBackingInt(@as(u2, @truncate(self.flags >> flag)));
                    flag += 2;
                } else if (T != ZIndex and T != Ratio) {
                    @field(computed, name) = (self.flags >> flag) & 1 == 1;
                    flag += 1;
                }
            }
            return computed;
        }
    };
};

/// The axes a touch may not pan along: touch-action, intersected with the
/// ancestors' (an ancestor's `none` stops the pan too).
const TouchAction = struct {
    const Declared = struct {
        const names = [_][]const u8{"touch-action"};

        const reaches = [_]Reach.Field{
            .{ .field = "pan_x_blocked", .reach = .none, .properties = &.{"touch-action"} },
            .{ .field = "pan_y_blocked", .reach = .none, .properties = &.{"touch-action"} },
        };

        pan_x_blocked: ?bool = null,
        pan_y_blocked: ?bool = null,

        fn apply(self: *Declared, id: properties.Id, value: []const u8) void {
            if (id != .@"touch-action") return;
            const pans = parse(value) orelse return;
            self.pan_x_blocked = !pans.x;
            self.pan_y_blocked = !pans.y;
        }

        // The axes a touch may pan along; null for an invalid value. The
        // directional keywords count for their whole axis.
        fn parse(value: []const u8) ?Element.ScrollAxes {
            if (std.ascii.eqlIgnoreCase(value, "auto") or std.ascii.eqlIgnoreCase(value, "manipulation")) {
                return .{ .x = true, .y = true };
            }
            if (std.ascii.eqlIgnoreCase(value, "none")) {
                return .{};
            }
            var pans: Element.ScrollAxes = .{};
            var it = std.mem.tokenizeAny(u8, value, &std.ascii.whitespace);
            while (it.next()) |token| {
                if (std.ascii.eqlIgnoreCase(token, "pan-x") or std.ascii.eqlIgnoreCase(token, "pan-left") or std.ascii.eqlIgnoreCase(token, "pan-right")) {
                    pans.x = true;
                } else if (std.ascii.eqlIgnoreCase(token, "pan-y") or std.ascii.eqlIgnoreCase(token, "pan-up") or std.ascii.eqlIgnoreCase(token, "pan-down")) {
                    pans.y = true;
                } else if (!std.ascii.eqlIgnoreCase(token, "pinch-zoom")) {
                    return null;
                }
            }
            return pans;
        }
    };

    pub const Cascaded = struct {
        pan_x_blocked: bool = false,
        pan_y_blocked: bool = false,
    };

    const Computed = packed struct(u2) {
        pan_x_blocked: bool = false,
        pan_y_blocked: bool = false,

        fn resolve(own: Cascaded, parent: Computed) Computed {
            return .{
                .pan_x_blocked = own.pan_x_blocked or parent.pan_x_blocked,
                .pan_y_blocked = own.pan_y_blocked or parent.pan_y_blocked,
            };
        }
    };
};

/// Inherited text properties. Each element stores only its own cascaded
/// value; `.inherit` means it takes its parent's.
const Text = struct {
    const Declared = struct {
        const names = [_][]const u8{ "text-transform", "border-spacing", "border-collapse" };
        const reaches = [_]Reach.Field{};

        text_transform: ?TextTransform = null,
        border_spacing: ?BorderSpacing = null,
        border_collapse: ?BorderCollapse = null,

        fn apply(self: *Declared, id: properties.Id, value: []const u8) void {
            switch (id) {
                .@"text-transform" => self.text_transform = TextTransform.parse(value),
                .@"border-spacing" => self.border_spacing = BorderSpacing.parse(value),
                .@"border-collapse" => self.border_collapse = BorderCollapse.parse(value),
                else => {},
            }
        }
    };

    const Computed = packed struct(u38) {
        text_transform: TextTransform = .inherit,
        border_spacing: BorderSpacing = .inherit,
        border_collapse: BorderCollapse = .inherit,
    };

    pub fn finish(p: *Computed, el: *Element, _: *Frame, priorities: *const Priorities(Declared)) void {
        if (priorities.get(.text_transform) == 0) {
            if (TextTransform.uaDefault(el.getTag())) |ua| {
                p.text_transform = ua;
            }
        }
        if (priorities.get(.border_spacing) == 0 and el.getTag() == .table) {
            // The UA's 2px (table { border-spacing: 2px }), or the cellspacing attribute's
            p.border_spacing = BorderSpacing.px(2, 2);
            if (el.getAttributeSafe(comptime .wrap("cellspacing"))) |attr| {
                if (std.fmt.parseFloat(f64, std.mem.trim(u8, attr, &std.ascii.whitespace))) |v| {
                    if (v >= 0) p.border_spacing = BorderSpacing.px(v, v);
                } else |_| {}
            }
        }
    }
};

/// white-space, as its two longhands. Inherited: entries hold the resolved
/// values, so a read stops at the first ancestor with one.
const TextWrap = struct {
    const Declared = struct {
        const names = [_][]const u8{ "white-space", "white-space-collapse", "text-wrap-mode", "text-wrap" };
        const reaches = [_]Reach.Field{};

        text_wrap_mode: ?WrapMode = null,
        white_space_collapse: ?SpaceCollapse = null,

        fn apply(self: *Declared, id: properties.Id, value: []const u8) void {
            switch (id) {
                .@"white-space" => {
                    if (WhiteSpace.parse(value)) |white_space| {
                        self.white_space_collapse = white_space.collapse;
                        self.text_wrap_mode = white_space.wrap;
                    }
                },
                .@"white-space-collapse" => {
                    if (SpaceCollapse.parse(value)) |collapse| {
                        self.white_space_collapse = collapse;
                    }
                },
                .@"text-wrap-mode" => {
                    if (WrapMode.parse(value)) |mode| {
                        self.text_wrap_mode = mode;
                    }
                },
                .@"text-wrap" => {
                    if (WrapMode.parseTextWrap(value)) |mode| {
                        self.text_wrap_mode = mode;
                    }
                },
                else => {},
            }
        }
    };

    // `.inherit` takes the parent's
    pub const Cascaded = struct {
        text_wrap_mode: WrapMode = .inherit,
        white_space_collapse: SpaceCollapse = .inherit,
    };

    // Never `.inherit`: the root's parent has the initial values
    const Computed = packed struct(u5) {
        text_wrap_mode: WrapMode = .wrap,
        white_space_collapse: SpaceCollapse = .collapse,

        fn whiteSpace(self: Computed) text_measure.WhiteSpace {
            return .{
                .collapse = !self.white_space_collapse.keepsSpaces(),
                .newlines = switch (self.white_space_collapse) {
                    .preserve, .preserve_breaks, .break_spaces => true,
                    .inherit, .collapse, .preserve_spaces => false,
                },
                .wrap = self.text_wrap_mode != .nowrap,
            };
        }

        fn resolve(own: Cascaded, parent: Computed) Computed {
            return .{
                .text_wrap_mode = if (own.text_wrap_mode == .inherit) parent.text_wrap_mode else own.text_wrap_mode,
                .white_space_collapse = if (own.white_space_collapse == .inherit) parent.white_space_collapse else own.white_space_collapse,
            };
        }
    };

    pub fn finish(p: *Cascaded, el: *Element, _: *Frame, priorities: *const Priorities(Declared)) void {
        const ua = WhiteSpace.uaDefault(el.getTag()) orelse return;
        if (priorities.get(.white_space_collapse) == 0) {
            p.white_space_collapse = ua.collapse;
        }
        if (priorities.get(.text_wrap_mode) == 0) {
            p.text_wrap_mode = ua.wrap;
        }
    }
};

/// `direction`, as declared: Visibility holds the resolved value.
const Direction = enum(u2) {
    inherit, // also means it wasn't set
    ltr,
    rtl,
    revert_layer,

    // null when invalid
    fn parse(value: []const u8) ?Direction {
        const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
        if (std.ascii.eqlIgnoreCase(trimmed, "ltr") or std.ascii.eqlIgnoreCase(trimmed, "initial")) return .ltr;
        if (std.ascii.eqlIgnoreCase(trimmed, "rtl")) return .rtl;
        if (std.ascii.eqlIgnoreCase(trimmed, "revert-layer")) return .revert_layer;
        return if (isInheritKeyword(trimmed)) .inherit else null;
    }

    // dir=auto and <bdi> take their first strong character's direction, which
    // we don't look for: they inherit.
    fn fromAttribute(el: *Element) Direction {
        if (el._type != .html) {
            return .inherit;
        }
        if (el.getDir()) |dir| {
            if (std.ascii.eqlIgnoreCase(dir, "rtl")) return .rtl;
            if (std.ascii.eqlIgnoreCase(dir, "ltr")) return .ltr;
            return .inherit;
        }
        if (el.getTag() == .input) {
            if (el.is(Input)) |input| {
                return if (input._input_type == .tel) .ltr else .inherit;
            }
        }
        return .inherit;
    }
};

/// `inherit`, `unset` and `revert` are not handled, so they drop the
/// declaration. `initial` is the initial value, static.
pub const Position = enum(u3) {
    static,
    relative,
    absolute,
    fixed,
    sticky,

    // Null for an invalid value, which drops the declaration.
    fn parse(value: []const u8) ?Position {
        const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
        if (std.ascii.eqlIgnoreCase(trimmed, "static") or std.ascii.eqlIgnoreCase(trimmed, "initial")) return .static;
        if (std.ascii.eqlIgnoreCase(trimmed, "relative")) return .relative;
        if (std.ascii.eqlIgnoreCase(trimmed, "absolute")) return .absolute;
        if (std.ascii.eqlIgnoreCase(trimmed, "fixed")) return .fixed;
        if (std.ascii.eqlIgnoreCase(trimmed, "sticky") or std.ascii.eqlIgnoreCase(trimmed, "-webkit-sticky")) return .sticky;
        return null;
    }

    /// Out of flow, so the box sizes to its content. Sticky is not: it lays
    /// out in flow and is only offset when painted.
    fn outOfFlow(self: Position) bool {
        return self == .absolute or self == .fixed;
    }

    /// The computed-value keyword, as getComputedStyle reports it.
    pub fn keyword(self: Position) []const u8 {
        return @tagName(self);
    }
};

// float's and clear's CSS-wide keywords: neither is inherited, so unset is
// initial, and no UA rule sets one to revert to. inherit would take the
// parent's, which isn't followed: none, as it nearly always is.
fn resetsToNone(value: []const u8) bool {
    for ([_][]const u8{ "initial", "unset", "revert", "revert-layer", "inherit" }) |keyword| {
        if (std.ascii.eqlIgnoreCase(value, keyword)) {
            return true;
        }
    }
    return false;
}

/// Which side a box floats to. inline-start and inline-end are left and
/// right: text runs left to right.
pub const Float = enum(u2) {
    none,
    left,
    right,

    // Null for an invalid value, which drops the declaration.
    fn parse(value: []const u8) ?Float {
        const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
        if (std.ascii.eqlIgnoreCase(trimmed, "none") or resetsToNone(trimmed)) return .none;
        if (std.ascii.eqlIgnoreCase(trimmed, "left") or std.ascii.eqlIgnoreCase(trimmed, "inline-start")) return .left;
        if (std.ascii.eqlIgnoreCase(trimmed, "right") or std.ascii.eqlIgnoreCase(trimmed, "inline-end")) return .right;
        return null;
    }
};

/// Which floats before a box it goes below.
pub const Clear = enum(u2) {
    none,
    left,
    right,
    both,

    // Null for an invalid value, which drops the declaration.
    fn parse(value: []const u8) ?Clear {
        const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
        if (std.ascii.eqlIgnoreCase(trimmed, "none") or resetsToNone(trimmed)) return .none;
        if (std.ascii.eqlIgnoreCase(trimmed, "left") or std.ascii.eqlIgnoreCase(trimmed, "inline-start")) return .left;
        if (std.ascii.eqlIgnoreCase(trimmed, "right") or std.ascii.eqlIgnoreCase(trimmed, "inline-end")) return .right;
        if (std.ascii.eqlIgnoreCase(trimmed, "both")) return .both;
        return null;
    }
};

/// The properties that keep a block's children's margins inside it (see
/// layout.outerMargin) and nothing else here reads: containment and columns.
/// Own values.
const Enclosure = struct {
    const Declared = struct {
        // A shorthand comes before its longhands, so a later longhand wins
        const names = [_][]const u8{ "contain", "columns", "column-count", "column-width" };
        const reaches = [_]Reach.Field{};

        contained: ?bool = null,
        column_count: ?bool = null,
        column_width: ?bool = null,

        fn apply(self: *Declared, id: properties.Id, value: []const u8) void {
            switch (id) {
                // All but size and style make a formatting context
                .contain => self.contained = hasAny(value, isContext),
                .columns => {
                    self.column_count = hasAny(value, isCount);
                    self.column_width = hasAny(value, isColumnWidth);
                },
                .@"column-count" => self.column_count = hasAny(value, isCount),
                .@"column-width" => self.column_width = hasAny(value, isColumnWidth),
                else => {},
            }
        }
    };

    const Computed = packed struct(u8) {
        contained: bool = false,
        column_count: bool = false,
        column_width: bool = false,
        _: u5 = 0,
    };

    fn hasAny(value: []const u8, comptime matches: fn (grammar.Component) bool) bool {
        var it: grammar.Components = .init(value);
        while (it.next()) |component| {
            if (matches(component)) {
                return true;
            }
        }
        return false;
    }

    fn isContext(component: grammar.Component) bool {
        return component.isKeyword(&.{ "layout", "paint", "content", "strict" });
    }

    fn isCount(component: grammar.Component) bool {
        return component.token == .number;
    }

    fn isColumnWidth(component: grammar.Component) bool {
        return component.token == .dimension;
    }
};

/// The ::before and ::after of an element that are blocks in its flow, or a
/// flex column's items: what layout needs for the height they take. Read off the rules' other groups.
const Generated = struct {
    const Declared = struct {
        const names = [_][]const u8{};
        const reaches = [_]Reach.Field{};

        before_block: ?bool = null,
        before_hidden: ?bool = null,
        before_context: ?bool = null,
        before_content: ?GeneratedContent.Kind = null,
        before_out_of_flow: ?bool = null,
        before_floated: ?bool = null,
        before_clear_left: ?bool = null,
        before_clear_right: ?bool = null,
        before_border_box: ?bool = null,
        before_height: ?Length = null,
        before_min_height: ?Length = null,
        before_padding_top: ?Length = null,
        before_padding_bottom: ?Length = null,
        before_border_top: ?Length = null,
        before_border_bottom: ?Length = null,
        before_margin_top: ?Length = null,
        before_margin_bottom: ?Length = null,
        before_column_start: ?i8 = null,
        before_column_end: ?i8 = null,
        before_column_span: ?u8 = null,
        before_row_start: ?i8 = null,
        before_row_end: ?i8 = null,
        before_row_span: ?u8 = null,
        before_placed: ?bool = null,

        after_block: ?bool = null,
        after_hidden: ?bool = null,
        after_context: ?bool = null,
        after_content: ?GeneratedContent.Kind = null,
        after_out_of_flow: ?bool = null,
        after_floated: ?bool = null,
        after_clear_left: ?bool = null,
        after_clear_right: ?bool = null,
        after_border_box: ?bool = null,
        after_height: ?Length = null,
        after_min_height: ?Length = null,
        after_padding_top: ?Length = null,
        after_padding_bottom: ?Length = null,
        after_border_top: ?Length = null,
        after_border_bottom: ?Length = null,
        after_margin_top: ?Length = null,
        after_margin_bottom: ?Length = null,
        after_column_start: ?i8 = null,
        after_column_end: ?i8 = null,
        after_column_span: ?u8 = null,
        after_row_start: ?i8 = null,
        after_row_end: ?i8 = null,
        after_row_span: ?u8 = null,
        after_placed: ?bool = null,

        fn of(comptime side: []const u8, props: *const Declarations, content: ?GeneratedContent.Kind) Declared {
            var self: Declared = .{};
            const visibility = &props.visibility;
            const geometry = &props.geometry;
            if (visibility.keyword) |keyword| {
                const block, const context = switch (keyword) {
                    .block, .list_item, .block_ruby => .{ true, false },
                    .flow_root, .flow_root_list_item, .table, .flex, .grid, .webkit_box => .{ true, true },
                    else => .{ false, false },
                };
                @field(self, side ++ "_block") = block;
                @field(self, side ++ "_context") = context;
                @field(self, side ++ "_hidden") = keyword == .none or keyword == .contents;
            }
            @field(self, side ++ "_content") = content;
            if (visibility.position) |value| {
                @field(self, side ++ "_out_of_flow") = value.outOfFlow();
            }
            if (visibility.float) |float| {
                @field(self, side ++ "_floated") = float != .none;
            }
            if (geometry.box_sizing) |box_sizing| {
                @field(self, side ++ "_border_box") = box_sizing == .border_box;
            }
            inline for (.{ "clear_left", "clear_right", "height", "min_height", "padding_top", "padding_bottom", "margin_top", "margin_bottom" }) |field| {
                @field(self, side ++ "_" ++ field) = @field(geometry, field);
            }
            const grid = &props.grid;
            inline for (.{ "column_start", "column_end", "column_span", "row_start", "row_end", "row_span" }) |field| {
                @field(self, side ++ "_" ++ field) = @field(grid, field);
            }
            inline for (.{ "column_start_name", "column_end_name", "row_start_name", "row_end_name" }) |field| {
                if (@field(grid, field)) |area| {
                    @field(self, side ++ "_placed") = (@field(self, side ++ "_placed") orelse false) or area != 0;
                }
            }
            // A rule that sets a border's style without its width, or the
            // other way around, isn't put together with the one that does
            inline for (.{ "top", "bottom" }) |edge| {
                if (@field(props.border, edge ++ "_style")) |style| {
                    @field(self, side ++ "_border_" ++ edge) = if (style == .line) @field(props.border, edge ++ "_width") else .{};
                }
            }
            return self;
        }

        // An element's own style isn't its pseudo-elements'
        fn apply(_: *Declared, _: properties.Id, _: []const u8) void {}
    };

    // Whether neither is a block: only a display makes one, its content and
    // sizes don't matter without it. Few rules do, against the
    // `*::before { box-sizing: border-box }` of most pages.
    // pub: Group looks for it with @hasDecl
    pub fn isReset(own: Computed) bool {
        return own.before_block == false and own.after_block == false;
    }

    // Whether el's resets count without a block: a flex column's ::before and
    // ::after are items whatever their display. pub as isReset is.
    pub fn takesResets(p: *Computed, el: *Element, frame: *Frame) bool {
        if (isReset(p.*) and frame._style_manager.hasGeneratedItems(el) == false) {
            return false;
        }
        p.with_resets = true;
        return true;
    }

    const Computed = struct {
        // Whether the resets are in: without a block, only for what was a flex
        // column then (see takesResets)
        with_resets: bool = false,

        before_block: bool = false,
        before_hidden: bool = false,
        before_context: bool = false,
        before_content: GeneratedContent.Kind = .none,
        before_out_of_flow: bool = false,
        before_floated: bool = false,
        before_clear_left: bool = false,
        before_clear_right: bool = false,
        before_border_box: bool = false,
        before_height: Length = .{},
        before_min_height: Length = .{},
        before_padding_top: Length = .{},
        before_padding_bottom: Length = .{},
        before_border_top: Length = .{},
        before_border_bottom: Length = .{},
        before_margin_top: Length = .{ .unit = .px },
        before_margin_bottom: Length = .{ .unit = .px },
        // In a grid: its lines, and whether they're an area's, which isn't
        // followed
        before_column_start: i8 = 0,
        before_column_end: i8 = 0,
        before_column_span: u8 = 0,
        before_row_start: i8 = 0,
        before_row_end: i8 = 0,
        before_row_span: u8 = 0,
        before_placed: bool = false,

        after_block: bool = false,
        after_hidden: bool = false,
        after_context: bool = false,
        after_content: GeneratedContent.Kind = .none,
        after_out_of_flow: bool = false,
        after_floated: bool = false,
        after_clear_left: bool = false,
        after_clear_right: bool = false,
        after_border_box: bool = false,
        after_height: Length = .{},
        after_min_height: Length = .{},
        after_padding_top: Length = .{},
        after_padding_bottom: Length = .{},
        after_border_top: Length = .{},
        after_border_bottom: Length = .{},
        after_margin_top: Length = .{ .unit = .px },
        after_margin_bottom: Length = .{ .unit = .px },
        // In a grid: its lines, and whether they're an area's, which isn't
        // followed
        after_column_start: i8 = 0,
        after_column_end: i8 = 0,
        after_column_span: u8 = 0,
        after_row_start: i8 = 0,
        after_row_end: i8 = 0,
        after_row_span: u8 = 0,
        after_placed: bool = false,
    };
};

/// An element's ::before or ::after that is a block in its flow, or an item of
/// the flex column or grid it is.
pub const GeneratedBox = struct {
    // Its declared height, null for its content's
    height: ?f64,
    min_height: f64,
    border_box: bool,
    // Its paddings and borders. A percentage is of the element's inner width.
    edges: Percent,
    margin_top: f64,
    margin_bottom: f64,
    auto_margins: AutoBlockMargins,
    clear: Clear,
    // In a grid
    column: GridLines,
    row: GridLines,
    // Whether it holds a line of text
    text: bool,
    // Whether margins can't go through it whatever its height
    context: bool,

    /// Whether margins stop at it. They collapse through an empty one.
    pub fn stopsMargins(self: *const GeneratedBox) bool {
        return self.context or self.text or self.min_height > 0 or self.edges.px > 0 or self.edges.fraction > 0 or (self.height orelse 0) > 0;
    }
};

const GeneratedSide = enum { before, after };

pub fn generatedBox(self: *StyleManager, el: *Element, comptime side: GeneratedSide) ?GeneratedBox {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;
    if (self.generated.hasRules() == false) {
        return null;
    }
    const own = self.generatedProps(el);
    const name = @tagName(side);
    if (@field(own, name ++ "_block") == false or @field(own, name ++ "_floated")) {
        return null;
    }
    return self.generatedBoxOf(el, side, &own);
}

/// The first or last item of el, a flex column or a grid: its ::before or
/// ::after, whatever its display or float (CSS Flexbox 1 §4, CSS Grid 1 §6).
pub fn generatedItem(self: *StyleManager, el: *Element, comptime side: GeneratedSide) ?GeneratedBox {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;
    if (self.hasGeneratedItems(el) == false) {
        return null;
    }
    if (self.generated_content == false) {
        self.unlisted_columns = true;
        return null;
    }
    var own = self.generatedProps(el);
    if (own.with_resets == false) {
        // Read before it had items
        _ = self.generated.memo.remove(el);
        own = self.generatedProps(el);
    }
    if (@field(own, @tagName(side) ++ "_hidden")) {
        return null;
    }
    if (@field(own, @tagName(side) ++ "_placed") and self.visibilityProps(el).display == .grid) {
        // In an area: TODO
        return null;
    }
    return self.generatedBoxOf(el, side, &own);
}

/// Whether el is a flex column or a grid, whose ::before and ::after are items
pub fn hasGeneratedItems(self: *StyleManager, el: *Element) bool {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return false;
    const visibility = self.visibilityProps(el);
    return switch (visibility.display) {
        .flex => visibility.flex_column,
        .grid => true,
        .none, .other => false,
    };
}

fn generatedProps(self: *StyleManager, el: *Element) Generated.Computed {
    const fills = self.generated.fills;
    const own = self.generated.ownProps(self.arena.allocator(), el, self.frame);
    if (self.generated.fills != fills and own.with_resets) {
        if (self.generated_blocks) |*blocks| {
            blocks.put(self.arena.allocator(), el, {}) catch {
                self.generated_blocks = null;
            };
        }
    }
    return own;
}

fn generatedBoxOf(self: *StyleManager, el: *Element, comptime side: GeneratedSide, own: *const Generated.Computed) ?GeneratedBox {
    const name = @tagName(side);
    if (@field(own, name ++ "_content") == .none or @field(own, name ++ "_out_of_flow")) {
        return null;
    }
    var edges: Percent = .{ .fraction = 0 };
    inline for (.{ "_padding_top", "_padding_bottom", "_border_top", "_border_bottom" }) |field| {
        const length = @field(own, name ++ field);
        if (length.percentage()) |percent| {
            edges.fraction += percent.fraction;
            edges.px += percent.px;
        } else {
            edges.px += @max(0, length.resolve(self, el) orelse 0);
        }
    }
    const left = @field(own, name ++ "_clear_left");
    const right = @field(own, name ++ "_clear_right");
    const margin_top = @field(own, name ++ "_margin_top");
    const margin_bottom = @field(own, name ++ "_margin_bottom");
    return .{
        .height = @field(own, name ++ "_height").resolve(self, el),
        .min_height = @field(own, name ++ "_min_height").resolve(self, el) orelse 0,
        .border_box = @field(own, name ++ "_border_box"),
        .edges = edges,
        .margin_top = margin_top.resolve(self, el) orelse 0,
        .margin_bottom = margin_bottom.resolve(self, el) orelse 0,
        .auto_margins = .{ .top = margin_top.unit == .auto, .bottom = margin_bottom.unit == .auto },
        .clear = if (left and right) .both else if (left) .left else if (right) .right else .none,
        .column = .{
            .start = @field(own, name ++ "_column_start"),
            .end = @field(own, name ++ "_column_end"),
            .span = @field(own, name ++ "_column_span"),
        },
        .row = .{
            .start = @field(own, name ++ "_row_start"),
            .end = @field(own, name ++ "_row_end"),
            .span = @field(own, name ++ "_row_span"),
        },
        .text = @field(own, name ++ "_content") == .text,
        .context = @field(own, name ++ "_context"),
    };
}

/// The widths of a box's borders, and whether each has a style: without one
/// it has no width. Own values.
const Border = struct {
    const Declared = struct {
        // A shorthand comes before its longhands, so a later longhand wins
        const names = [_][]const u8{ "all", "border", "border-width", "border-style", "border-block", "border-inline", "border-block-width", "border-inline-width", "border-block-style", "border-inline-style", "border-top", "border-block-start", "border-right", "border-inline-end", "border-bottom", "border-block-end", "border-left", "border-inline-start", "border-top-width", "border-block-start-width", "border-right-width", "border-inline-end-width", "border-bottom-width", "border-block-end-width", "border-left-width", "border-inline-start-width", "border-top-style", "border-block-start-style", "border-right-style", "border-inline-end-style", "border-bottom-style", "border-block-end-style", "border-left-style", "border-inline-start-style" };
        const reaches = [_]Reach.Field{};

        top_style: ?Style = null,
        right_style: ?Style = null,
        bottom_style: ?Style = null,
        left_style: ?Style = null,
        top_width: ?Length = null,
        right_width: ?Length = null,
        bottom_width: ?Length = null,
        left_width: ?Length = null,

        fn apply(self: *Declared, id: properties.Id, value: []const u8) void {
            switch (id) {
                .border, .all => {
                    const line = Line.parse(value);
                    inline for (.{ "top", "right", "bottom", "left" }) |side| {
                        self.setLine(side, line);
                    }
                },
                .@"border-block" => {
                    const line = Line.parse(value);
                    self.setLine("top", line);
                    self.setLine("bottom", line);
                },
                .@"border-inline" => {
                    const line = Line.parse(value);
                    self.setLine("left", line);
                    self.setLine("right", line);
                },
                .@"border-width", .@"border-style" => {
                    var sides: [4]?grammar.Component = @splat(null);
                    var it: grammar.Components = .init(value);
                    for (&sides) |*side| {
                        side.* = it.next() orelse break;
                    }
                    const top = sides[0] orelse return;
                    const right = sides[1] orelse top;
                    const bottom = sides[2] orelse top;
                    const left = sides[3] orelse right;
                    if (id == .@"border-width") {
                        self.top_width, self.right_width = .{ width(top), width(right) };
                        self.bottom_width, self.left_width = .{ width(bottom), width(left) };
                    } else {
                        self.top_style, self.right_style = .{ styleOf(top), styleOf(right) };
                        self.bottom_style, self.left_style = .{ styleOf(bottom), styleOf(left) };
                    }
                },
                .@"border-block-width", .@"border-inline-width", .@"border-block-style", .@"border-inline-style" => {
                    var it: grammar.Components = .init(value);
                    const start = it.next() orelse return;
                    const end = it.next() orelse start;
                    switch (id) {
                        .@"border-block-width" => {
                            self.top_width, self.bottom_width = .{ width(start), width(end) };
                        },
                        .@"border-inline-width" => {
                            self.left_width, self.right_width = .{ width(start), width(end) };
                        },
                        .@"border-block-style" => {
                            self.top_style, self.bottom_style = .{ styleOf(start), styleOf(end) };
                        },
                        else => {
                            self.left_style, self.right_style = .{ styleOf(start), styleOf(end) };
                        },
                    }
                },
                .@"border-top", .@"border-block-start" => self.setLine("top", .parse(value)),
                .@"border-right", .@"border-inline-end" => self.setLine("right", .parse(value)),
                .@"border-bottom", .@"border-block-end" => self.setLine("bottom", .parse(value)),
                .@"border-left", .@"border-inline-start" => self.setLine("left", .parse(value)),
                .@"border-top-width", .@"border-block-start-width" => self.top_width = Line.parse(value).width,
                .@"border-top-style", .@"border-block-start-style" => self.top_style = Line.parse(value).style,
                .@"border-right-width", .@"border-inline-end-width" => self.right_width = Line.parse(value).width,
                .@"border-right-style", .@"border-inline-end-style" => self.right_style = Line.parse(value).style,
                .@"border-bottom-width", .@"border-block-end-width" => self.bottom_width = Line.parse(value).width,
                .@"border-bottom-style", .@"border-block-end-style" => self.bottom_style = Line.parse(value).style,
                .@"border-left-width", .@"border-inline-start-width" => self.left_width = Line.parse(value).width,
                .@"border-left-style", .@"border-inline-start-style" => self.left_style = Line.parse(value).style,
                else => {},
            }
        }

        fn setLine(self: *Declared, comptime side: []const u8, line: Line) void {
            @field(self, side ++ "_style") = line.style;
            @field(self, side ++ "_width") = line.width;
        }
    };

    // Whether no side has a style, so no border: a rule can then only take
    // one away or size it (`border: 0`, on every element of many pages)
    // pub: Group looks for it with @hasDecl
    pub fn isReset(own: Computed) bool {
        return own.top_style == .none and own.right_style == .none and own.bottom_style == .none and own.left_style == .none;
    }

    // The UA's, which any declaration beats. Before the rules, not in finish:
    // a reset only counts against a style. pub as isReset is.
    pub fn startFromUa(p: *Computed, el: *Element) void {
        const ua = uaBorder(el) orelse return;
        p.* = .{ .top_style = .line, .right_style = .line, .bottom_style = .line, .left_style = .line };
        const line: Length = .{ .value = ua.width, .unit = .px };
        p.top_width, p.right_width = .{ line, line };
        p.bottom_width, p.left_width = .{ .{ .value = ua.bottom, .unit = .px }, line };
    }

    // What's reverted takes the UA's
    pub fn finish(p: *Computed, el: *Element, _: *Frame, _: *const Priorities(Declared)) void {
        inline for (.{ "top", "right", "bottom", "left" }) |side| {
            if (@field(p, side ++ "_style") == .ua) {
                @field(p, side ++ "_style") = if (uaBorder(el) != null) .line else .none;
            }
            if (@field(p, side ++ "_width").unit == .auto) {
                const ua = uaBorder(el);
                @field(p, side ++ "_width") = if (ua) |u|
                    .{ .value = if (comptime std.mem.eql(u8, side, "bottom")) u.bottom else u.width, .unit = .px }
                else
                    medium;
            }
        }
    }

    const Style = enum(u2) {
        none,
        line,
        ua, // revert: until finish
    };

    const medium: Length = .{ .value = 3, .unit = .px };
    // A reverted width: until finish
    const ua_width: Length = .{};

    const Computed = struct {
        top_style: Style = .none,
        right_style: Style = .none,
        bottom_style: Style = .none,
        left_style: Style = .none,
        top_width: Length = medium,
        right_width: Length = medium,
        bottom_width: Length = medium,
        left_width: Length = medium,
    };

    // A side's `<width> || <style> || <color>`, in any order
    const Line = struct {
        style: Style = .none,
        width: Length = medium,

        fn parse(value: []const u8) Line {
            if (isRevert(std.mem.trim(u8, value, &std.ascii.whitespace))) {
                return .{ .style = .ua, .width = ua_width };
            }
            var line: Line = .{};
            var it: grammar.Components = .init(value);
            while (it.next()) |component| {
                if (styleOf(component) == .line) {
                    line.style = .line;
                } else if (component.isLength(.non_negative) or component.isKeyword(&.{ "thin", "thick" })) {
                    line.width = width(component);
                }
            }
            return line;
        }
    };

    fn width(component: grammar.Component) Length {
        if (component.isKeyword(&.{"thin"})) return .{ .value = 1, .unit = .px };
        if (component.isKeyword(&.{"thick"})) return .{ .value = 5, .unit = .px };
        if (isRevert(component.text)) return ua_width;
        const length = Length.parseEdge(component.text);
        return if (length.unit == .auto) medium else length;
    }

    fn styleOf(component: grammar.Component) Style {
        if (isRevert(component.text)) return .ua;
        return if (component.isKeyword(&.{ "solid", "dashed", "dotted", "double", "groove", "ridge", "inset", "outset" })) .line else .none;
    }
};

/// How far transform's translations and the translate property move the box.
/// Own values. They're read on every position read, like a vertical inset:
/// nothing laid out holds them, but the hit bands and the origins do.
const Transform = struct {
    const Declared = struct {
        const names = [_][]const u8{ "transform", "translate" };

        const reaches = [_]Reach.Field{
            .{ .field = "transform_x", .reach = .hit, .properties = &.{"transform"} },
            .{ .field = "transform_y", .reach = .hit, .properties = &.{"transform"} },
            .{ .field = "translate_x", .reach = .hit, .properties = &.{"translate"} },
            .{ .field = "translate_y", .reach = .hit, .properties = &.{"translate"} },
        };

        transform_x: ?Length = null,
        transform_y: ?Length = null,
        translate_x: ?Length = null,
        translate_y: ?Length = null,

        // What doesn't parse (none, the CSS-wide keywords) moves nothing
        fn apply(self: *Declared, id: properties.Id, value: []const u8) void {
            switch (id) {
                .transform => {
                    self.transform_x, self.transform_y = transformTranslation(value);
                },
                .translate => {
                    // x, then y and z, which default to 0
                    var parts = Arguments{ .value = value };
                    self.translate_x = translationLength(parts.next() orelse "0");
                    self.translate_y = translationLength(parts.next() orelse "0");
                },
                else => {},
            }
        }
    };

    const Computed = struct {
        transform_x: Length = .{ .unit = .px },
        transform_y: Length = .{ .unit = .px },
        translate_x: Length = .{ .unit = .px },
        translate_y: Length = .{ .unit = .px },

        fn isNone(self: Computed) bool {
            return self.transform_x.isNone() and self.transform_y.isNone() and self.translate_x.isNone() and self.translate_y.isNone();
        }
    };

    // What a transform's translate functions, and a matrix's, move
    // the box by: x and y, each what a Length holds (a later term it
    // can't, an em after a %, is dropped). The other functions (scale,
    // rotate, ...) are ignored: a box stays where its translation puts it.
    fn transformTranslation(value: []const u8) [2]Length {
        var x: Length = .{ .unit = .px };
        var y: Length = .{ .unit = .px };
        var rest = value;
        while (std.mem.findScalar(u8, rest, '(')) |open| {
            var name = std.mem.trim(u8, rest[0..open], &std.ascii.whitespace);
            if (std.mem.findLastAny(u8, name, &std.ascii.whitespace)) |space| {
                name = name[space + 1 ..];
            }
            // Its closing parenthesis, past any nested calc()
            var depth: usize = 0;
            var close: ?usize = null;
            for (rest[open..], open..) |c, i| {
                if (c == '(') depth += 1;
                if (c == ')') {
                    depth -= 1;
                    if (depth == 0) {
                        close = i;
                        break;
                    }
                }
            }
            const end = close orelse break;
            var parts = Arguments{ .value = rest[open + 1 .. end] };
            rest = rest[end + 1 ..];
            const eql = std.ascii.eqlIgnoreCase;
            if (eql(name, "translate") or eql(name, "translate3d")) {
                x = addLength(x, translationLength(parts.next() orelse "0"));
                y = addLength(y, translationLength(parts.next() orelse "0"));
            } else if (eql(name, "translatex")) {
                x = addLength(x, translationLength(parts.next() orelse "0"));
            } else if (eql(name, "translatey")) {
                y = addLength(y, translationLength(parts.next() orelse "0"));
            } else if (eql(name, "matrix")) {
                var args: [6][]const u8 = undefined;
                var n: usize = 0;
                while (parts.next()) |part| : (n += 1) {
                    if (n == 6) break;
                    args[n] = part;
                }
                if (n == 6) {
                    x = addLength(x, translationLength(args[4]));
                    y = addLength(y, translationLength(args[5]));
                }
            }
        }
        return .{ x, y };
    }

    // A translation's length: a unitless number is px (a matrix's)
    fn translationLength(text: []const u8) Length {
        const length = Length.parseEdge(text);
        if (length.unit != .auto) {
            return length;
        }
        const number = std.fmt.parseFloat(f32, std.mem.trim(u8, text, &std.ascii.whitespace)) catch 0;
        return .{ .value = if (std.math.isFinite(number)) number else 0, .unit = .px };
    }

    fn addLength(a: Length, b: Length) Length {
        if (b.unit == .px and b.value == 0) return a;
        if (a.unit == .px and a.value == 0) return b;
        if (a.unit == b.unit) {
            switch (a.unit) {
                .calc_percent, .calc_vw, .calc_vh, .calc_em, .calc_rem => {},
                else => return .{ .value = a.value + b.value, .unit = a.unit },
            }
        }
        if (Calc.fromLength(a)) |ca| {
            if (Calc.fromLength(b)) |cb| {
                if (ca.add(cb, 1)) |sum| {
                    const combined = sum.toLength();
                    if (combined.unit != .auto) return combined;
                }
            }
        }
        return a;
    }

    // A function's arguments, or translate's components: split at
    // commas and whitespace outside parentheses
    const Arguments = struct {
        value: []const u8,
        pos: usize = 0,

        fn next(self: *Arguments) ?[]const u8 {
            const v = self.value;
            const separator = struct {
                fn is(c: u8) bool {
                    return c == ',' or std.ascii.isWhitespace(c);
                }
            }.is;
            while (self.pos < v.len and separator(v[self.pos])) {
                self.pos += 1;
            }
            if (self.pos == v.len) {
                return null;
            }
            const start = self.pos;
            var depth: usize = 0;
            while (self.pos < v.len) : (self.pos += 1) {
                switch (v[self.pos]) {
                    '(' => depth += 1,
                    ')' => depth -|= 1,
                    else => |c| if (depth == 0 and separator(c)) break,
                }
            }
            return v[start..self.pos];
        }
    };
};

pub const Container = struct {
    pub const Declared = struct {
        // A shorthand comes before its longhands, so a later longhand wins
        const names = [_][]const u8{ "container", "container-type", "container-name" };
        const reaches = [_]Reach.Field{};

        kind: ?Kind = null,
        named: ?Names = null,

        /// Whether a declaration of `id` is kept; true for an untracked id.
        pub fn accepts(id: properties.Id, value: []const u8) bool {
            switch (id) {
                .container, .@"container-type", .@"container-name" => {},
                else => return true,
            }
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, &std.ascii.whitespace), "inherit")) {
                return true;
            }
            var declared: Declared = .{};
            declared.apply(id, value);
            return declared.kind != null or declared.named != null;
        }

        fn apply(self: *Declared, id: properties.Id, value: []const u8) void {
            const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
            // Not inherited and no UA rule sets them, so all but inherit
            // (which this memo of own values can't follow) mean initial
            const initial = for ([_][]const u8{ "initial", "unset", "revert", "revert-layer" }) |keyword| {
                if (std.ascii.eqlIgnoreCase(trimmed, keyword)) break true;
            } else false;
            switch (id) {
                .container => {
                    if (initial) {
                        self.* = .{ .kind = .normal, .named = .{} };
                        return;
                    }
                    const slash = std.mem.findScalar(u8, trimmed, '/');
                    const names_text = if (slash) |i| trimmed[0..i] else trimmed;
                    const kind: Kind = if (slash) |i| Kind.parse(trimmed[i + 1 ..]) orelse return else .normal;
                    self.named = Names.parse(names_text) orelse return;
                    self.kind = kind;
                },
                .@"container-type" => {
                    self.kind = if (initial) .normal else Kind.parse(trimmed) orelse return;
                },
                .@"container-name" => {
                    self.named = if (initial) .{} else Names.parse(trimmed) orelse return;
                },
                else => {},
            }
        }
    };

    const Computed = struct {
        kind: Kind = .normal,
        named: Names = .{},
    };

    pub const Kind = enum(u2) {
        normal,
        inline_size,
        size,

        fn parse(value: []const u8) ?Kind {
            const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
            if (std.ascii.eqlIgnoreCase(trimmed, "normal")) {
                return .normal;
            }
            var kind: ?Kind = null;
            var scroll_state = false;
            var it = std.mem.tokenizeAny(u8, trimmed, &std.ascii.whitespace);
            while (it.next()) |token| {
                if (std.ascii.eqlIgnoreCase(token, "scroll-state")) {
                    if (scroll_state) return null;
                    scroll_state = true;
                    continue;
                }
                const size: Kind = if (std.ascii.eqlIgnoreCase(token, "size"))
                    .size
                else if (std.ascii.eqlIgnoreCase(token, "inline-size"))
                    .inline_size
                else
                    return null;
                if (kind != null) return null;
                kind = size;
            }
            return kind orelse if (scroll_state) .normal else null;
        }

        fn contains(self: Kind, axes: ContainerQuery.Axes) bool {
            return switch (self) {
                .normal => axes.width == false and axes.height == false,
                .inline_size => axes.height == false,
                .size => true,
            };
        }
    };

    /// By hash: a computed value can't hold slices of its declarations.
    pub const Names = struct {
        hashes: [4]u32 = @splat(0),
        len: u8 = 0,

        fn parse(value: []const u8) ?Names {
            var names: Names = .{};
            const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
            if (std.ascii.eqlIgnoreCase(trimmed, "none")) {
                return names;
            }
            var it = std.mem.tokenizeAny(u8, trimmed, &std.ascii.whitespace);
            while (it.next()) |name| {
                if (supports.singleIdent(name) == null or ContainerQuery.isContainerName(name) == false) {
                    return null;
                }
                if (names.len < names.hashes.len) {
                    names.hashes[names.len] = ContainerQuery.hashName(name);
                    names.len += 1;
                }
            }
            return if (names.len == 0) null else names;
        }

        fn containsHash(self: Names, h: u32) bool {
            return std.mem.findScalar(u32, self.hashes[0..self.len], h) != null;
        }
    };
};

/// Where a box sits: its position and whether it floats.
/// A grid container's tracks, and where an item sits among them. The rows' sizes
/// aren't read. The gaps are a flex container's too.
pub const Grid = struct {
    pub const Declared = struct {
        // A shorthand comes before its longhands, so a later longhand wins
        const names = [_][]const u8{ "grid", "grid-template", "grid-template-columns", "grid-template-areas", "grid-auto-flow", "grid-area", "grid-column", "grid-column-start", "grid-column-end", "gap", "grid-gap", "row-gap", "grid-row-gap", "column-gap", "grid-column-gap", "align-content", "place-content", "place-items", "justify-items", "place-self", "justify-self", "flex", "flex-basis", "flex-grow", "flex-shrink", "order", "grid-template-rows", "grid-auto-rows", "grid-row", "grid-row-start", "grid-row-end" };
        const reaches = [_]Reach.Field{};

        tracks: ?u8 = null,
        // Whether it has a repeat(auto-fill) or (auto-fit), and the latter
        fills: ?bool = null,
        fits: ?bool = null,
        // Whether GridTemplate has the columns' sizes
        sized: ?bool = null,
        area_columns: ?u8 = null,
        area_rows: ?u8 = null,
        rows: ?u8 = null,
        // Whether GridTemplate has sizes for them
        sized_rows: ?bool = null,
        sized_auto_rows: ?bool = null,
        flow_column: ?bool = null,
        dense: ?bool = null,
        column_start: ?i8 = null,
        column_end: ?i8 = null,
        column_span: ?u8 = null,
        row_start: ?i8 = null,
        row_end: ?i8 = null,
        row_span: ?u8 = null,
        // What its lines name, see GridTemplate.nameHash: with a number, that one
        // of the lines with that name
        column_start_name: ?u28 = null,
        column_end_name: ?u28 = null,
        row_start_name: ?u28 = null,
        row_end_name: ?u28 = null,
        row_gap: ?Length = null,
        column_gap: ?Length = null,
        align_content: ?Justify = null,
        justify_items: ?InlineAlignment = null,
        justify_self: ?InlineAlignment = null,
        flex_basis: ?Length = null,
        flex_grow: ?FlexFactor = null,
        flex_shrink: ?FlexFactor = null,
        order: ?i32 = null,

        // Whether it can put an item elsewhere than after the one before it
        // (see layout.hasOrder)
        fn places(self: *const Declared) bool {
            inline for (.{ "fits", "area_columns", "dense", "sized_rows", "sized_auto_rows", "column_start", "column_end", "column_span", "row_start", "row_end", "row_span" }) |field| {
                if (@field(self, field)) |value| {
                    if (if (@TypeOf(value) == bool) value else value != 0) {
                        return true;
                    }
                }
            }
            return (self.rows orelse 0) > 1 or (self.column_start_name orelse 0) != 0 or (self.row_start_name orelse 0) != 0 or
                (self.column_end_name orelse 0) != 0 or (self.row_end_name orelse 0) != 0;
        }

        fn apply(self: *Declared, id: properties.Id, value: []const u8) void {
            switch (id) {
                .flex => {
                    const flex: Geometry.Declared.Flex = .parse(value);
                    self.setBasis(flex.basis);
                    self.flex_grow = .of(flex.grow);
                    self.flex_shrink = .of(flex.shrink);
                },
                .@"flex-basis" => self.setBasis(.parseBasis(value)),
                .@"flex-grow" => if (Geometry.Declared.flexFactor(value)) |factor| {
                    self.flex_grow = .of(factor);
                },
                .@"flex-shrink" => if (Geometry.Declared.flexFactor(value)) |factor| {
                    self.flex_shrink = .of(factor);
                },
                .order => self.order = parseOrder(value),
                .@"align-content" => self.align_content = .parseRows(value),
                .@"place-content" => self.align_content = .parseRows(placeParts(value)[0]),
                .@"place-items" => self.justify_items = .parse(placeParts(value)[1]),
                .@"place-self" => self.justify_self = .parse(placeParts(value)[1]),
                .@"justify-items" => self.justify_items = .parse(value),
                .@"justify-self" => self.justify_self = .parse(value),
                // row [column]
                .gap, .@"grid-gap" => {
                    var it: Geometry.Declared.Components = .{ .value = value };
                    const row = it.next() orelse return;
                    self.row_gap = .parse(row);
                    self.column_gap = .parse(it.next() orelse row);
                },
                .@"row-gap", .@"grid-row-gap" => self.row_gap = .parse(value),
                .@"column-gap", .@"grid-column-gap" => self.column_gap = .parse(value),
                // [rows / columns], or one side auto-flow: `auto-flow /
                // columns` flows by row, `rows / auto-flow` by column
                .grid, .@"grid-template" => {
                    self.setColumns("none");
                    self.setRows("none");
                    self.flow_column = false;
                    self.dense = hasKeyword(value, "dense");
                    const template: GridTemplate.Shorthand = .parse(value);
                    self.setAreas(template.rows);
                    if (hasKeyword(template.rows, "auto-flow") == false) {
                        self.setRows(template.rows);
                    }
                    if (id == .grid) {
                        self.sized_auto_rows = GridTemplate.AutoTracks.autoFlow(template.rows).isSizedRows();
                    }
                    const columns = template.columns orelse return;
                    if (hasKeyword(columns, "auto-flow")) {
                        self.flow_column = true;
                    } else {
                        self.setColumns(columns);
                    }
                },
                .@"grid-template-columns" => self.setColumns(value),
                .@"grid-template-rows" => self.setRows(value),
                .@"grid-auto-rows" => self.sized_auto_rows = GridTemplate.AutoTracks.parse(value).isSizedRows(),
                .@"grid-template-areas" => self.setAreas(value),
                .@"grid-auto-flow" => {
                    self.flow_column = hasKeyword(value, "column");
                    self.dense = hasKeyword(value, "dense");
                },
                // row-start / column-start / row-end / column-end
                .@"grid-area" => {
                    var it = std.mem.splitScalar(u8, value, '/');
                    const row = it.next() orelse "auto";
                    const column = it.next();
                    self.setLines("row", row, it.next());
                    // Its row's name when it has no other
                    self.setLines("column", column orelse Line.named(row), it.next());
                },
                inline .@"grid-row", .@"grid-column" => |shorthand| {
                    var it = std.mem.splitScalar(u8, value, '/');
                    const start = it.next() orelse "auto";
                    self.setLines(if (shorthand == .@"grid-row") "row" else "column", start, it.next());
                },
                .@"grid-row-start" => self.setLine("row", "start", value),
                .@"grid-row-end" => self.setLine("row", "end", value),
                .@"grid-column-start" => self.setLine("column", "start", value),
                .@"grid-column-end" => self.setLine("column", "end", value),
                else => {},
            }
        }

        /// pub: Declarations looks for it with @hasDecl
        pub fn accepts(id: properties.Id, value: []const u8) bool {
            if (id != .order or parseOrder(value) != null) {
                return true;
            }
            const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
            // Valid, though it isn't read: a calc()
            return std.ascii.eqlIgnoreCase(trimmed, "inherit") or std.mem.findScalar(u8, trimmed, '(') != null;
        }

        // An <integer>, clamped as Chrome does; null for anything else. inherit
        // isn't read either.
        fn parseOrder(value: []const u8) ?i32 {
            const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
            for ([_][]const u8{ "initial", "unset", "revert", "revert-layer" }) |keyword| {
                if (std.ascii.eqlIgnoreCase(trimmed, keyword)) {
                    return 0;
                }
            }
            const negative = std.mem.startsWith(u8, trimmed, "-");
            const digits = if (negative or std.mem.startsWith(u8, trimmed, "+")) trimmed[1..] else trimmed;
            // parseInt also takes 1_000
            if (digits.len == 0 or std.mem.findNone(u8, digits, "0123456789") != null) {
                return null;
            }
            return std.fmt.parseInt(i32, trimmed, 10) catch if (negative) std.math.minInt(i32) else std.math.maxInt(i32);
        }

        // Read only when Geometry's flex_sized_basis says there's one: the
        // others, `flex: 1` most of all, aren't worth tracking a rule for
        fn setBasis(self: *Declared, basis: Length) void {
            if (basis.isZero() == false and basis.unit != .auto) {
                self.flex_basis = basis;
            }
        }

        fn setColumns(self: *Declared, value: []const u8) void {
            const columns: GridTemplate.Tracks = .parse(value);
            self.tracks = if (columns.len == 0) trackCount(value, true) else columns.count();
            self.fills = columns.fill_len != 0;
            self.fits = columns.fits;
            self.sized = columns.isSized();
        }

        fn setRows(self: *Declared, value: []const u8) void {
            const rows: GridTemplate.Tracks = .parse(value);
            // Those with areas are counted by them
            self.rows = if (std.mem.findAny(u8, value, "\"'") != null) 0 else if (rows.len == 0) trackCount(value, true) else rows.count() +| rows.fill_len;
            self.sized_rows = rows.isSizedRows();
        }

        fn setAreas(self: *Declared, value: []const u8) void {
            const areas: GridTemplate.Areas = .parse(value);
            self.area_columns = areas.columns;
            self.area_rows = areas.rows;
        }

        // Without an end, a named start is both
        fn setLines(self: *Declared, comptime axis: []const u8, start_value: []const u8, end_value: ?[]const u8) void {
            const start = Line.parse(start_value);
            const end = Line.parse(end_value orelse Line.named(start_value));
            @field(self, axis ++ "_start_name") = start.name;
            @field(self, axis ++ "_end_name") = end.name;
            @field(self, axis ++ "_start") = start.number;
            @field(self, axis ++ "_end") = end.number;
            @field(self, axis ++ "_span") = @max(start.span, end.span);
        }

        fn setLine(self: *Declared, comptime axis: []const u8, comptime side: []const u8, value: []const u8) void {
            const line = Line.parse(value);
            @field(self, axis ++ "_" ++ side) = line.number;
            @field(self, axis ++ "_" ++ side ++ "_name") = line.name;
            const span = &@field(self, axis ++ "_span");
            if (line.span != 0 or span.* == null) {
                span.* = line.span;
            }
        }

        // One side of grid-column: a line number, `span n`, an area's name,
        // or auto (a name no area has is auto too)
        const Line = struct {
            number: i8 = 0,
            span: u8 = 0,
            name: u28 = 0,

            // `value` if it's a name, else auto
            fn named(value: []const u8) []const u8 {
                const line = parse(value);
                return if (line.name != 0 and line.number == 0) value else "auto";
            }

            fn isName(token: []const u8) bool {
                inline for (.{ "auto", "initial", "inherit", "unset", "revert", "revert-layer" }) |keyword| {
                    if (std.ascii.eqlIgnoreCase(token, keyword)) return false;
                }
                return true;
            }

            fn parse(value: []const u8) Line {
                var line: Line = .{};
                var is_span = false;
                var it = std.mem.tokenizeAny(u8, value, &std.ascii.whitespace);
                while (it.next()) |token| {
                    if (std.ascii.eqlIgnoreCase(token, "span")) {
                        is_span = true;
                        continue;
                    }
                    const n = std.fmt.parseInt(i32, token, 10) catch {
                        if (isName(token)) {
                            line.name = GridTemplate.nameHash(token);
                        }
                        continue;
                    };
                    if (is_span) {
                        line.span = @intCast(std.math.clamp(n, 1, 255));
                    } else {
                        line.number = @intCast(std.math.clamp(n, -127, 127));
                    }
                }
                if (is_span and line.span == 0) {
                    line.span = 1;
                }
                if (is_span) {
                    // TODO: a span to a line of that name
                    line.name = 0;
                }
                return line;
            }
        };

        fn hasKeyword(value: []const u8, keyword: []const u8) bool {
            var it = std.mem.tokenizeAny(u8, value, &std.ascii.whitespace);
            while (it.next()) |token| {
                if (std.ascii.eqlIgnoreCase(token, keyword)) {
                    return true;
                }
            }
            return false;
        }

        // How many tracks a list has whose sizes GridTemplate.Tracks can't hold
        fn trackCount(value: []const u8, repeats: bool) u8 {
            var count: u8 = 0;
            var it: GridTemplate.TrackIterator = .{ .value = value };
            while (it.next()) |token| {
                if (std.ascii.eqlIgnoreCase(token, "none") or std.ascii.eqlIgnoreCase(token, "subgrid")) {
                    continue;
                }
                const args = GridTemplate.arguments(token, "repeat") orelse {
                    count +|= 1;
                    continue;
                };
                if (repeats == false) {
                    // repeat() doesn't nest
                    return 0;
                }
                const comma = std.mem.indexOfScalar(u8, args, ',') orelse continue;
                const times = std.fmt.parseInt(u8, std.mem.trim(u8, args[0..comma], &std.ascii.whitespace), 10) catch 2;
                count +|= times *| trackCount(args[comma + 1 ..], false);
            }
            return count;
        }
    };

    const Computed = packed struct(u381) {
        tracks: u8 = 0,
        fills: bool = false,
        fits: bool = false,
        sized: bool = false,
        area_columns: u8 = 0,
        area_rows: u8 = 0,
        rows: u8 = 0,
        sized_rows: bool = false,
        sized_auto_rows: bool = false,
        flow_column: bool = false,
        dense: bool = false,
        column_start: i8 = 0,
        column_end: i8 = 0,
        column_span: u8 = 0,
        row_start: i8 = 0,
        row_end: i8 = 0,
        row_span: u8 = 0,
        column_start_name: u28 = 0,
        column_end_name: u28 = 0,
        row_start_name: u28 = 0,
        row_end_name: u28 = 0,
        // `normal` is auto: no gap
        row_gap: Length = .{},
        column_gap: Length = .{},
        // `normal` stretches
        // .flex_start for `normal`: its auto rows stretch
        align_content: Justify = .flex_start,
        justify_items: InlineAlignment = .{ .to = .stretch },
        justify_self: InlineAlignment = .{ .to = .auto },
        // A flex item's: here and not with its width, which every box has
        flex_basis: Length = .{},
        flex_grow: FlexFactor = .of(0),
        flex_shrink: FlexFactor = .of(1),
        order: i32 = 0,
    };
};

/// A grid's template: its columns' sizes and its named areas. Apart from Grid,
/// which every flex and grid item reads: only a grid that declares one of the two
/// has a use for this.
pub const GridTemplate = struct {
    const Declared = struct {
        // A shorthand comes before its longhands, so a later longhand wins
        const names = [_][]const u8{ "grid", "grid-template", "grid-template-columns", "grid-template-areas", "grid-auto-columns", "grid-template-rows", "grid-auto-rows" };
        const reaches = [_]Reach.Field{};

        columns: ?Tracks = null,
        column_lines: ?LineNames = null,
        areas: ?Areas = null,
        // The first one, when it's a list
        auto_columns: ?Track = null,
        rows: ?Tracks = null,
        row_lines: ?LineNames = null,
        auto_rows: ?AutoTracks = null,

        fn apply(self: *Declared, id: properties.Id, value: []const u8) void {
            switch (id) {
                .grid, .@"grid-template" => {
                    const template: Shorthand = .parse(value);
                    self.areas = .parse(template.rows);
                    self.setColumns(template.columns orelse "none");
                    self.setRows(template.rows);
                    if (id == .grid) {
                        self.auto_columns = autoFlowTrack(template.columns orelse "");
                        self.auto_rows = .autoFlow(template.rows);
                    }
                },
                .@"grid-template-columns" => self.setColumns(value),
                .@"grid-template-areas" => self.areas = .parse(value),
                .@"grid-template-rows" => self.setRows(value),
                .@"grid-auto-rows" => self.auto_rows = .parse(value),
                .@"grid-auto-columns" => {
                    var it: TrackIterator = .{ .value = value };
                    self.auto_columns = Track.parse(it.next() orelse "") orelse .{};
                },
                else => {},
            }
        }

        fn setColumns(self: *Declared, value: []const u8) void {
            self.columns = .parse(value);
            self.column_lines = .parse(value);
        }

        fn setRows(self: *Declared, value: []const u8) void {
            self.rows = .parse(value);
            self.row_lines = .parse(value);
        }

        // The size after the grid shorthand's `auto-flow [dense]`, auto without
        fn autoFlowTrack(columns: []const u8) Track {
            var auto_flow = false;
            var it: TrackIterator = .{ .value = columns };
            while (it.next()) |token| {
                if (std.ascii.eqlIgnoreCase(token, "auto-flow")) {
                    auto_flow = true;
                } else if (std.ascii.eqlIgnoreCase(token, "dense") == false) {
                    return if (auto_flow) Track.parse(token) orelse .{} else .{};
                }
            }
            return .{};
        }
    };

    const Computed = struct {
        columns: Tracks = .{},
        column_lines: LineNames = .{},
        areas: Areas = .{},
        auto_columns: Track = .{},
        rows: Tracks = .{},
        row_lines: LineNames = .{},
        auto_rows: AutoTracks = .{},

        // The line, from 1 or from the end, that an item's `name` is for (CSS Grid
        // 1 §8.3): its area's, else the first one with that name, or the `number`th
        fn line(self: *const Computed, comptime axis: []const u8, comptime side: []const u8, names: *const LineNames, name: u28, number: i8) ?i8 {
            const is_start = comptime std.mem.eql(u8, side, "start");
            if (number != 0) {
                return names.find(name, number);
            }
            for (self.areas.items[0..self.areas.len]) |area| {
                const first, const last = if (comptime std.mem.eql(u8, axis, "column")) .{ area.first, area.last } else .{ area.row, area.last_row };
                if (area.name == name) {
                    return @intCast(if (is_start) @min(first, 125) + 1 else @min(last, 125) + 2);
                }
                // An area names its lines too
                if (hashMore(area.name, "-start") == name) {
                    return @intCast(@min(first, 125) + 1);
                }
                if (hashMore(area.name, "-end") == name) {
                    return @intCast(@min(last, 125) + 2);
                }
            }
            return names.find(hashMore(name, "-" ++ side), 1) orelse names.find(name, 1);
        }
    };

    // The [names] of a track list's lines
    const LineNames = struct {
        len: u8 = 0,
        // Whether it has more than `items` holds
        more: bool = false,
        items: [12]Name = @splat(.{}),

        const Name = packed struct(u32) {
            name: u24 = 0, // nameHash's low bits

            // From 1, or from the end (-1) after a repeat(auto-fill)
            line: i8 = 0,
        };

        fn parse(value: []const u8) LineNames {
            var self: LineNames = .{};
            if (std.mem.findScalar(u8, value, '[') == null) {
                return self;
            }
            var line: i32 = 1;
            var filled: ?u8 = null;
            self.append(value, &line, &filled, true);
            if (filled) |first| {
                // `line` is past the last track: counted from it
                for (self.items[first..self.len]) |*item| {
                    item.line = @intCast(@max(-127, item.line - line - 1));
                }
            }
            return self;
        }

        // `filled`: how many names come before the repeat(auto-fill)
        fn append(self: *LineNames, value: []const u8, line: *i32, filled: *?u8, repeats: bool) void {
            var it: TrackIterator = .{ .value = value };
            while (true) {
                while (it.pos < value.len and std.ascii.isWhitespace(value[it.pos])) {
                    it.pos += 1;
                }
                if (it.pos == value.len) {
                    return;
                }
                if (value[it.pos] == '[') {
                    const close = std.mem.findScalarPos(u8, value, it.pos, ']') orelse return;
                    var names = std.mem.tokenizeAny(u8, value[it.pos + 1 .. close], &std.ascii.whitespace);
                    while (names.next()) |name| {
                        if (self.len == self.items.len or line.* > 126) {
                            self.more = true;
                            break;
                        }
                        self.items[self.len] = .{ .name = @truncate(nameHash(name)), .line = @intCast(line.*) };
                        self.len += 1;
                    }
                    it.pos = close + 1;
                    continue;
                }
                const token = it.next() orelse return;
                const args = arguments(token, "repeat") orelse {
                    line.* += 1;
                    continue;
                };
                if (repeats == false) {
                    // repeat() doesn't nest: the list isn't valid (see Tracks)
                    return;
                }
                const comma = std.mem.findScalar(u8, args, ',') orelse return;
                const list = args[comma + 1 ..];
                if (std.fmt.parseInt(u8, std.mem.trim(u8, args[0..comma], &std.ascii.whitespace), 10)) |times| {
                    for (0..times) |_| {
                        if (self.more) break;
                        self.append(list, line, filled, false);
                    }
                } else |_| {
                    // Its own names are on as many lines as it's repeated: TODO
                    self.more = self.more or std.mem.findScalar(u8, list, '[') != null;
                    filled.* = self.len;
                }
            }
        }

        // The nth line with that name, from the last one below 0
        fn find(self: *const LineNames, name: u28, nth: i8) ?i8 {
            var left: i32 = @intCast(@abs(nth));
            for (0..self.len) |i| {
                const item = self.items[if (nth > 0) i else self.len - 1 - i];
                if (item.name == @as(u24, @truncate(name))) {
                    left -= 1;
                    if (left == 0) {
                        return item.line;
                    }
                }
            }
            return null;
        }
    };

    // A list of tracks: each entry so many times over, or all of them `times`
    const Tracks = TracksOf(8);
    // grid-auto-rows: seldom more than one
    const AutoTracks = TracksOf(3);

    fn TracksOf(comptime max_entries: usize) type {
        return struct {
            len: u8 = 0,
            times: u8 = 1,
            // The entries of a repeat(auto-fill) or (auto-fit), none without
            fill_at: u8 = 0,
            fill_len: u8 = 0,
            fits: bool = false,
            counts: [max_entries]u8 = @splat(0),
            entries: [max_entries]Track = @splat(.{}),

            const Self = @This();

            // Empty when there are none, or their sizes aren't known: subgrid, or too
            // many of different sizes
            fn parse(value: []const u8) Self {
                if (std.mem.findAny(u8, value, "\"'") != null) {
                    return withAreas(value);
                }
                var it: TrackIterator = .{ .value = value };
                const first = it.next() orelse return .{};
                var self: Self = .{};
                if (it.next() == null) {
                    if (arguments(first, "repeat")) |args| {
                        const comma = std.mem.findScalar(u8, args, ',') orelse return .{};
                        if (std.fmt.parseInt(u8, std.mem.trim(u8, args[0..comma], &std.ascii.whitespace), 10)) |times| {
                            if (self.append(args[comma + 1 ..], false) == false) {
                                return .{};
                            }
                            if (self.len == 1) {
                                self.counts[0] *|= times;
                            } else {
                                self.times = @max(1, times);
                            }
                            return self;
                        } else |_| {}
                    }
                }
                return if (self.append(value, true)) self else .{};
            }

            fn append(self: *Self, value: []const u8, repeats: bool) bool {
                var it: TrackIterator = .{ .value = value };
                while (it.next()) |token| {
                    if (arguments(token, "repeat")) |args| {
                        const comma = std.mem.findScalar(u8, args, ',') orelse return false;
                        const list = args[comma + 1 ..];
                        const keyword = std.mem.trim(u8, args[0..comma], &std.ascii.whitespace);
                        // repeat() doesn't nest
                        if (repeats == false) {
                            return false;
                        }
                        if (std.fmt.parseInt(u8, keyword, 10)) |times| {
                            for (0..times) |_| {
                                if (self.append(list, false) == false) return false;
                            }
                            continue;
                        } else |_| {}
                        self.fits = std.ascii.eqlIgnoreCase(keyword, "auto-fit");
                        if (self.fill_len != 0 or (self.fits == false and std.ascii.eqlIgnoreCase(keyword, "auto-fill") == false)) {
                            return false;
                        }
                        const at_entry = self.len;
                        var repeated: TrackIterator = .{ .value = list };
                        while (repeated.next()) |t| {
                            if (self.add(parseTrack(t) orelse return false, false) == false) return false;
                        }
                        self.fill_at = at_entry;
                        self.fill_len = self.len - at_entry;
                        continue;
                    }
                    if (self.add(parseTrack(token) orelse return false, self.len > self.fill_at + self.fill_len) == false) {
                        return false;
                    }
                }
                return true;
            }

            // `merges`: whether it can be one more of the last entry
            fn add(self: *Self, track: Track, merges: bool) bool {
                if (merges and self.len != 0 and std.meta.eql(self.entries[self.len - 1], track) and self.counts[self.len - 1] != 255) {
                    self.counts[self.len - 1] += 1;
                    return true;
                }
                if (self.len == max_entries) {
                    return false;
                }
                self.entries[self.len] = track;
                self.counts[self.len] = 1;
                self.len += 1;
                return true;
            }

            // One whose size isn't read, a clamp(), shares the width, no smaller than
            // the first px length in it
            fn parseTrack(token: []const u8) ?Track {
                if (Track.parse(token)) |track| {
                    return track;
                }
                if (std.mem.findScalar(u8, token, '(') == null) {
                    return null;
                }
                var track: Track = .{ .min = .{ .kind = .length, .length = .{ .unit = .px } }, .max = .{ .kind = .fr, .length = .{ .value = 1 } } };
                var it = std.mem.tokenizeAny(u8, token, " \t\n\r(),");
                while (it.next()) |part| {
                    if (std.ascii.endsWithIgnoreCase(part, "px")) {
                        track.min.length = .parse(part);
                        break;
                    }
                }
                return track;
            }

            // The size after each row's areas, auto without one
            fn withAreas(value: []const u8) Self {
                var rows: Self = .{};
                var rest = value;
                while (std.mem.findAny(u8, rest, "\"'")) |open| {
                    const close = std.mem.findScalarPos(u8, rest, open + 1, rest[open]) orelse break;
                    rest = rest[close + 1 ..];
                    const end = std.mem.findAny(u8, rest, "\"'") orelse rest.len;
                    var it: TrackIterator = .{ .value = rest[0..end] };
                    if (rows.add(Track.parse(it.next() orelse "auto") orelse .{}, true) == false) {
                        return .{};
                    }
                }
                return rows;
            }

            // Those after the grid shorthand's `auto-flow [dense]`, none without
            fn autoFlow(value: []const u8) Self {
                const keyword = std.ascii.findIgnoreCase(value, "auto-flow") orelse return .{};
                const rest = std.mem.trimStart(u8, value[keyword + "auto-flow".len ..], &std.ascii.whitespace);
                return parse(if (std.ascii.startsWithIgnoreCase(rest, "dense")) rest["dense".len..] else rest);
            }

            // Without those of a repeat(auto-fill)
            fn count(self: *const Self) u8 {
                return self.once() *| self.times;
            }

            fn once(self: *const Self) u8 {
                var total: u8 = 0;
                for (self.counts[0..self.len], 0..) |n, i| {
                    if (i < self.fill_at or i >= self.fill_at + self.fill_len) total +|= n;
                }
                return total;
            }

            // Track `i`, `fill` of them being the repeat(auto-fill)'s
            fn at(self: *const Self, i: u32, fill: u32) Track {
                var left = if (self.times > 1) i % @max(1, self.once()) else i;
                var entry: usize = 0;
                while (entry < self.len) : (entry += 1) {
                    if (entry == self.fill_at and self.fill_len != 0) {
                        if (left < fill) {
                            return self.entries[entry + left % self.fill_len];
                        }
                        left -= fill;
                        entry += self.fill_len;
                        if (entry >= self.len) break;
                    }
                    if (left < self.counts[entry]) {
                        return self.entries[entry];
                    }
                    left -= self.counts[entry];
                }
                return .{};
            }

            // The same with the list going on both ways, auto without one
            fn around(self: *const Self, i: i64) Track {
                const total = self.count();
                return if (total == 0) .{} else self.at(@intCast(@mod(i, total)), 0);
            }

            // Whether columns aren't what most grids have: ones that share the width
            // evenly, like repeat(3, 1fr)
            fn isSized(self: *const Self) bool {
                if (self.len == 0) {
                    return false;
                }
                const first = self.entries[0];
                if (self.fill_len != 0) {
                    // As many as their least width lets fit, so each has it
                    return self.len != 1 or first.max.kind != .fr or first.max.length.value < 1 or first.min.kind != .length;
                }
                if (first.max.kind != .fr or first.max.length.value * @as(f32, @floatFromInt(self.count())) < 1) {
                    return true;
                }
                for (self.entries[0..self.len]) |track| {
                    if (track.max != first.max or (track.min.kind != .auto and track.min.isZero() == false)) {
                        return true;
                    }
                }
                return false;
            }

            fn isSizedRows(self: *const Self) bool {
                for (self.entries[0..self.len]) |track| {
                    if (track.min.kind != .auto or track.max.kind != .auto) return true;
                }
                return false;
            }

            fn hasPercent(self: *const Self) bool {
                for (self.entries[0..self.len]) |track| {
                    if (track.min.length.percentage() != null or track.max.length.percentage() != null) return true;
                }
                return false;
            }
        };
    }

    // `rows / columns`, the rows holding the areas' strings
    const Shorthand = struct {
        rows: []const u8,
        columns: ?[]const u8,

        fn parse(value: []const u8) Shorthand {
            const slash = std.mem.findScalar(u8, value, '/') orelse return .{ .rows = value, .columns = null };
            return .{ .rows = value[0..slash], .columns = value[slash + 1 ..] };
        }
    };

    const Size = packed struct(u64) {
        // A .fr's factor is its value
        length: Length = .{},
        kind: enum(u4) { auto, min_content, max_content, length, fr, fit_content } = .auto,
        // min(100%, length): no more than the grid's
        within: bool = false,
        _: u23 = 0,

        fn parse(token: []const u8) ?Size {
            if (arguments(token, "min")) |args| {
                const comma = std.mem.findScalar(u8, args, ',') orelse return null;
                const a = std.mem.trim(u8, args[0..comma], &std.ascii.whitespace);
                const b = std.mem.trim(u8, args[comma + 1 ..], &std.ascii.whitespace);
                const other = if (std.mem.eql(u8, a, "100%")) b else if (std.mem.eql(u8, b, "100%")) a else return null;
                var size = parse(other) orelse return null;
                size.within = true;
                return if (size.kind == .length and size.length.percentage() == null) size else null;
            }
            inline for (.{ .{ "auto", .auto }, .{ "min-content", .min_content }, .{ "max-content", .max_content } }) |keyword| {
                if (std.ascii.eqlIgnoreCase(token, keyword[0])) {
                    return .{ .kind = keyword[1] };
                }
            }
            if (std.ascii.endsWithIgnoreCase(token, "fr")) {
                const factor = std.fmt.parseFloat(f32, token[0 .. token.len - 2]) catch return null;
                return if (factor >= 0 and std.math.isFinite(factor)) .{ .kind = .fr, .length = .{ .value = factor } } else null;
            }
            const length: Length = .parse(token);
            return switch (length.unit) {
                .auto, .content => null,
                else => .{ .kind = .length, .length = length },
            };
        }

        fn isZero(self: Size) bool {
            return self.kind == .length and self.length.isZero();
        }
    };

    const Track = struct {
        min: Size = .{},
        max: Size = .{},

        fn parse(token: []const u8) ?Track {
            if (arguments(token, "minmax")) |args| {
                var depth: usize = 0;
                const comma = for (args, 0..) |c, i| {
                    switch (c) {
                        '(' => depth += 1,
                        ')' => depth -|= 1,
                        ',' => if (depth == 0) break i,
                        else => {},
                    }
                } else return null;
                const min = Size.parse(std.mem.trim(u8, args[0..comma], &std.ascii.whitespace)) orelse return null;
                const max = Size.parse(std.mem.trim(u8, args[comma + 1 ..], &std.ascii.whitespace)) orelse return null;
                return if (min.kind == .fr) null else .{ .min = min, .max = max };
            }
            if (arguments(token, "fit-content")) |args| {
                var max = Size.parse(std.mem.trim(u8, args, &std.ascii.whitespace)) orelse return null;
                if (max.kind != .length) {
                    return null;
                }
                max.kind = .fit_content;
                return .{ .max = max };
            }
            const size = Size.parse(token) orelse return null;
            return .{ .min = if (size.kind == .fr) .{} else size, .max = size };
        }
    };

    pub const Areas = struct {
        len: u8 = 0,
        columns: u8 = 0,
        rows: u8 = 0,
        // Whether it has more than `items` holds
        more: bool = false,
        // The first ones: a grid seldom has more
        items: [8]Area = @splat(.{}),

        // 0-based, `last` included
        pub const Area = struct { name: u28 = 0, first: u8 = 0, last: u8 = 0, row: u8 = 0, last_row: u8 = 0 };

        // Each row's names in a string of its own
        fn parse(value: []const u8) Areas {
            var self: Areas = .{};
            var row: u8 = 0;
            var rest = value;
            while (std.mem.findAny(u8, rest, "\"'")) |open| : (row +|= 1) {
                const close = std.mem.findScalarPos(u8, rest, open + 1, rest[open]) orelse break;
                var column: u8 = 0;
                var it = std.mem.tokenizeAny(u8, rest[open + 1 .. close], &std.ascii.whitespace);
                while (it.next()) |cell| {
                    // Within what a GridLines's lines hold
                    if (column == 100) {
                        break;
                    }
                    if (cell[0] != '.') {
                        self.add(nameHash(cell), column, row);
                    }
                    column += 1;
                }
                self.columns = @max(self.columns, column);
                rest = rest[close + 1 ..];
                self.rows = row +| 1;
            }
            return self;
        }

        fn add(self: *Areas, name: u28, column: u8, row: u8) void {
            for (self.items[0..self.len]) |*area| {
                if (area.name == name) {
                    area.first = @min(area.first, column);
                    area.last = @max(area.last, column);
                    area.last_row = row;
                    return;
                }
            }
            if (self.len < self.items.len) {
                self.items[self.len] = .{ .name = name, .first = column, .last = column, .row = row, .last_row = row };
                self.len += 1;
            } else {
                self.more = true;
            }
        }

        fn find(self: *const Areas, name: u28) ?Area {
            if (name == 0) {
                return null;
            }
            for (self.items[0..self.len]) |area| {
                if (area.name == name) {
                    return area;
                }
            }
            return null;
        }
    };

    // An area's name, never 0: a computed value can't hold slices of its
    // declarations
    fn nameHash(name: []const u8) u28 {
        return hashMore(0xbf29ce4, name);
    }

    // FNV-1a: that of a name and a suffix, from the name's
    fn hashMore(hash: u28, name: []const u8) u28 {
        var result: u32 = hash;
        for (name) |c| {
            result = ((result ^ c) *% 0x01000193) & std.math.maxInt(u28);
        }
        return @intCast(@max(1, result));
    }

    // A track list's tracks as written, a function with its arguments. Skips
    // the lines' [names].
    const TrackIterator = struct {
        value: []const u8,
        pos: usize = 0,

        fn next(self: *TrackIterator) ?[]const u8 {
            const v = self.value;
            while (self.pos < v.len) {
                if (std.ascii.isWhitespace(v[self.pos])) {
                    self.pos += 1;
                } else if (v[self.pos] == '[') {
                    self.pos = (std.mem.findScalarPos(u8, v, self.pos, ']') orelse v.len - 1) + 1;
                } else {
                    break;
                }
            }
            if (self.pos == v.len) {
                return null;
            }
            const start = self.pos;
            var depth: usize = 0;
            while (self.pos < v.len) : (self.pos += 1) {
                switch (v[self.pos]) {
                    '(' => depth += 1,
                    ')' => {
                        depth -|= 1;
                        // Minified, the next one can follow it:
                        // minmax(0,1fr)200px
                        if (depth == 0) {
                            self.pos += 1;
                            break;
                        }
                    },
                    '[' => if (depth == 0) break,
                    else => |c| if (depth == 0 and std.ascii.isWhitespace(c)) break,
                }
            }
            return v[start..self.pos];
        }
    };

    // What's between the parentheses of `token`, a call of `name`
    fn arguments(token: []const u8, comptime name: []const u8) ?[]const u8 {
        if (std.ascii.startsWithIgnoreCase(token, name ++ "(") == false) {
            return null;
        }
        const inner = token[name.len + 1 ..];
        return if (std.mem.endsWith(u8, inner, ")")) inner[0 .. inner.len - 1] else inner;
    }
};

/// A flex-grow or flex-shrink factor, in the bits Grid.Computed has spare: a
/// float with 5 exponent and 9 mantissa bits, 0.00003 to 131,000. A factor above
/// 0 stays above it: layout divides by the sum of the factors of items that flex.
const FlexFactor = enum(u14) {
    zero = 0,
    _,

    // From and to an f32's bits. An f16 would do, but reading one is a function
    // call on x86.
    const shift = 23 - 9;
    const bias = (127 - 15) << 23;

    fn of(factor: f64) FlexFactor {
        if (factor <= 0) {
            return .zero;
        }
        const least: f64 = fromBits(1);
        const most: f64 = fromBits(std.math.maxInt(u14));
        const bits: u32 = @bitCast(@as(f32, @floatCast(std.math.clamp(factor, least, most))));
        return @fromBackingInt(@intCast((bits - bias + (1 << (shift - 1))) >> shift));
    }

    fn value(self: FlexFactor) f64 {
        return if (self == .zero) 0 else fromBits(@backingInt(self));
    }

    fn fromBits(bits: u14) f32 {
        return @bitCast((@as(u32, bits) << shift) + bias);
    }
};

/// Every group's share of one declaration block, so a sheet's block is folded
/// once. Field names match the StyleManager's group fields.
/// var() in the value of a property the cascade reads. A rule's declarations
/// are parsed once, for every element the rule matches, but a variable's
/// value depends on the element. So a block using one is kept as written, and
/// parsed each time it's cascaded for an element (the memos keep the result).
const Var = struct {
    /// A declaration as written
    const Declaration = struct { id: properties.Id, value: []const u8 };

    /// A rule's blocks: normal then !important, one per group, empty for a
    /// group that reads no var().
    const Blocks = [2][group_fields.len][]const Declaration;

    // What a value expands into. A longer one is invalid.
    const max_len = 512;
    const Buffer = [max_len]u8;

    // Variables defined from variables, and what stops a cycle
    const max_depth = 8;

    // What a value that doesn't resolve is parsed as (invalid at
    // computed-value time): the declaration still wins the cascade.
    const invalid = "unset";

    const Out = struct {
        buf: *Buffer,
        len: usize = 0,
        // For a property the cascade parses: a var() is a token of its own,
        // a space keeps it from its neighbours (var(--w)solid). Off for a
        // custom property's own value, which keeps its tokens as written.
        separate: bool = true,
        // In a custom property's value: a var() ended in an ident. What
        // comes next gets an empty comment before it if it would run into
        // it, as Chrome serializes them (foo/**/bar): known only once
        // something's written, a var() after it may be empty.
        pending_comment: bool = false,

        fn last(self: *const Out) ?u8 {
            return if (self.len == 0) null else self.buf[self.len - 1];
        }

        fn append(self: *Out, text: []const u8) bool {
            if (text.len == 0) {
                return true;
            }
            if (self.pending_comment) {
                self.pending_comment = false;
                if (glues(text) and self.append("/**/") == false) {
                    return false;
                }
            }
            if (text.len > self.buf.len - self.len) {
                return false;
            }
            @memcpy(self.buf[self.len..][0..text.len], text);
            self.len += text.len;
            return true;
        }

        // What an ident before it would run into: an ident or a number, a
        // %, a function's arguments
        fn glues(text: []const u8) bool {
            return switch (text[0]) {
                '%', '(' => true,
                '.' => text.len > 1 and std.ascii.isDigit(text[1]),
                else => isIdent(text[0]),
            };
        }
    };

    // What starts a token a var() before it would run into: an ident, a
    // number or a hash, a %, a function's arguments, a string, an escape.
    // A - or + only when it isn't an operator: calc(var(--a)- 20px), with
    // no space before the -, stays invalid.
    fn startsToken(rest: []const u8) bool {
        const c = rest[0];
        return switch (c) {
            '-', '+' => rest.len > 1 and std.ascii.isWhitespace(rest[1]) == false,
            '_', '#', '.', '%', '(', '"', '\'', '\\' => true,
            else => std.ascii.isAlphanumeric(c) or c >= 0x80,
        };
    }

    // What ends a token a var() after it would run into
    fn endsToken(c: u8) bool {
        return switch (c) {
            ')', '%', '"', '\'', ']' => true,
            else => false,
        };
    }

    fn isIdent(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80;
    }

    /// The element a block is cascaded for.
    const Resolver = struct {
        style_manager: *StyleManager,
        el: *Element,

        // `value` of property `id`, its variables replaced by their values
        fn resolve(self: Resolver, id: properties.Id, value: []const u8, buf: *Buffer) []const u8 {
            if (in(value) == false) {
                return value;
            }
            var out: Out = .{ .buf = buf };
            if (self.style_manager.expandVars(self.el, propertyReach(id), value, &out, 0) == false) {
                return invalid;
            }
            return std.mem.trim(u8, buf[0..out.len], &std.ascii.whitespace);
        }
    };

    // Asked of every declaration: most values are short and call no
    // function, which a plain loop finds out faster than a vectorized search.
    fn in(value: []const u8) bool {
        for (value) |c| {
            if (c == '(') {
                return find(value) != null;
            }
        }
        return false;
    }

    // Where the next var( starts
    fn find(value: []const u8) ?usize {
        var from: usize = 0;
        while (std.mem.findScalarPos(u8, value, from, '(')) |paren| : (from = paren + 1) {
            if (paren < 3 or std.ascii.eqlIgnoreCase(value[paren - 3 .. paren], "var") == false) {
                continue;
            }
            const start = paren - 3;
            // not the end of another function's name
            if (start == 0 or (std.ascii.isAlphanumeric(value[start - 1]) == false and value[start - 1] != '-' and value[start - 1] != '_')) {
                return start;
            }
        }
        return null;
    }

    // The `)` of a function whose arguments start at `from`
    fn closing(value: []const u8, from: usize) ?usize {
        var depth: usize = 0;
        for (value[from..], from..) |c, i| {
            switch (c) {
                '(' => depth += 1,
                ')' => {
                    if (depth == 0) {
                        return i;
                    }
                    depth -= 1;
                },
                else => {},
            }
        }
        return null;
    }

    // The declarations of `block` a group reads, when one of them uses var().
    fn blockOf(comptime Declared: type, allocator: Allocator, block: []const Declaration) !?[]const Declaration {
        var count: usize = 0;
        var uses_var = false;
        for (block) |declaration| {
            if (Slots(Declared).tracks(declaration.id)) {
                count += 1;
                uses_var = uses_var or in(declaration.value);
            }
        }
        if (uses_var == false) {
            return null;
        }
        if (count == block.len) {
            return block;
        }
        const own = try allocator.alloc(Declaration, count);
        var i: usize = 0;
        for (block) |declaration| {
            if (Slots(Declared).tracks(declaration.id)) {
                own[i] = declaration;
                i += 1;
            }
        }
        return own;
    }
};

const Declarations = struct {
    // Once each: two groups can read the same property (`flex`)
    const names = blk: {
        @setEvalBranchQuota(100_000);
        const all = Visibility.Declared.names ++ Geometry.Declared.names ++ TouchAction.Declared.names ++ Text.Declared.names ++ TextWrap.Declared.names ++ Grid.Declared.names ++ GridTemplate.Declared.names ++ Container.Declared.names ++ Transform.Declared.names ++ Enclosure.Declared.names ++ Border.Declared.names;
        var unique: [all.len][]const u8 = undefined;
        var len: usize = 0;
        for ([_]bool{ false, true }) |sourced| {
            next: for (all) |name| {
                if (foldsInSourceOrder(name) != sourced) {
                    continue;
                }
                for (unique[0..len]) |seen| {
                    if (std.mem.eql(u8, seen, name)) {
                        continue :next;
                    }
                }
                unique[len] = name;
                len += 1;
            }
        }
        break :blk unique[0..len].*;
    };

    visibility: Visibility.Declared = .{},
    // Before geometry, which reads it: ownValuesChanged refills in this order
    border: Border.Declared = .{},
    geometry: Geometry.Declared = .{},
    touch_action: TouchAction.Declared = .{},
    text: Text.Declared = .{},
    text_wrap: TextWrap.Declared = .{},
    grid: Grid.Declared = .{},
    grid_template: GridTemplate.Declared = .{},
    container: Container.Declared = .{},
    transform: Transform.Declared = .{},
    enclosure: Enclosure.Declared = .{},
    // The groups apply reached, a bit per index in group_fields: the others
    // declare nothing, and there are many fields to look through
    applied: u16 = 0,

    // The groups reading each property, a bit per index in group_fields:
    // most are read by one
    const readers = blk: {
        @setEvalBranchQuota(100_000);
        var result: [properties.known_count]u16 = @splat(0);
        for (group_fields, 0..) |field, i| {
            for (@FieldType(Declarations, field).names) |name| {
                result[@backingInt(@field(properties.Id, name))] |= 1 << i;
            }
        }
        break :blk result;
    };

    fn apply(self: *Declarations, id: properties.Id, value: []const u8) void {
        const groups = readers[@backingInt(id)];
        self.applied |= groups;
        inline for (group_fields, 0..) |field, i| {
            if (groups & (1 << i) != 0) {
                @field(self, field).apply(id, value);
            }
        }
    }

    fn isRelevant(self: *const Declarations) bool {
        inline for (0..group_fields.len) |i| {
            if (self.declaresGroup(i)) {
                return true;
            }
        }
        return false;
    }

    // Whether it declares something of the group at index `i` in group_fields
    inline fn declaresGroup(self: *const Declarations, comptime i: usize) bool {
        return self.applied & (1 << i) != 0 and declaresAny(&@field(self, group_fields[i]));
    }
};

// All but `applied`, the last one
const group_fields = blk: {
    const names = @typeInfo(Declarations).@"struct".field_names;
    std.debug.assert(std.mem.eql(u8, names[names.len - 1], "applied"));
    break :blk names[0 .. names.len - 1].*;
};

// Every group with a memo: `generated`'s values are read off a rule's others,
// for the few rules that need it (see addGeneratedRule)
const memo_fields = blk: {
    var names: [group_fields.len + 1][]const u8 = undefined;
    for (group_fields, 0..) |field, i| {
        names[i] = field;
    }
    names[group_fields.len] = "generated";
    break :blk names;
};

// Each group's memo, by its index in group_fields
const group_memos = blk: {
    var memos: [group_fields.len]Memo = undefined;
    for (group_fields, 0..) |field, i| {
        memos[i] = @field(Memo, field);
    }
    break :blk memos;
};

// The groups holding what a rule sets in `group`: a geometry entry knows
// whether its element has a border (see Geometry.finish)
fn groupMemos(group: Memo) Memos {
    var memos: Memos = .initOne(group);
    if (group == .border) {
        memos.insert(.geometry);
    }
    return memos;
}

// The groups `declared` sets a value in
fn declaredGroups(declared: *const Declarations) Memos {
    var groups: Memos = .empty;
    inline for (group_fields, 0..) |field, i| {
        if (declared.declaresGroup(i)) {
            groups = groups.unionWith(groupMemos(@field(Memo, field)));
        }
    }
    return groups;
}

// `declared`: a pointer to a group's Declared, which is too large to copy
fn declaresAny(declared: anytype) bool {
    inline for (@typeInfo(@TypeOf(declared.*)).@"struct".field_names) |field| {
        if (@field(declared, field) != null) {
            return true;
        }
    }
    return false;
}

/// Per property, the priority of the declaration winning so far; 0 while
/// none has.
fn Priorities(comptime Declared: type) type {
    return std.enums.EnumArray(std.meta.FieldEnum(Declared), u64);
}

// lazy_rules map is property id -> LazyRules, loosely:
//    --color => [(:root, "#ff0"), (.card, "#000")]
// So when code says "getComputedStyle(el).getPropertyValue("--color")
// We end up with a relatively small number of rules. `content` is one more id.
const LazyRules = struct {
    rules: std.ArrayList(LazyRule) = .empty,
    parsed: ?[]const ParsedRule = null, // lazily parsed

    fn append(self: *LazyRules, arena: Allocator, selector_text: []const u8, value: []const u8, priority: u64, container: u16, tree: u16) !void {
        // An appended rule joins rules that may already be parsed
        self.parsed = null;
        try self.rules.append(arena, .{
            .value = value,
            .priority = priority,
            .selector_text = selector_text,
            .container = container,
            .tree = tree,
        });
    }

    fn stampRules(self: *LazyRules, sm: *const StyleManager) void {
        for (self.rules.items) |*rule| {
            rule.priority |= sm.layerRank(rule.priority) << RANK_SHIFT;
        }
    }

    // Drops the document's rules from doc order `cut` on. Its trees' rules,
    // which can come after them, stay.
    fn truncate(self: *LazyRules, cut: u32) void {
        var kept: usize = 0;
        for (self.rules.items) |rule| {
            if (rule.tree == 0 and docOrder(rule.priority) >= cut) {
                continue;
            }
            self.rules.items[kept] = rule;
            kept += 1;
        }
        if (kept != self.rules.items.len) {
            self.rules.shrinkRetainingCapacity(kept);
            self.parsed = null;
        }
    }
};

const ContainerRule = struct {
    parent: u16,
    queries: []const ContainerQuery.Query,
};

const LazyRule = struct {
    selector_text: []const u8,
    value: []const u8,
    priority: u64,
    container: u16,
    tree: u16,
};

/// Some frameworks define hundreds+ of custom properties, 99% of which are
/// never accessed via JS. So we don't parse them until something asks for it.
const ParsedRule = struct {
    selector: Selector.Selector,
    value: []const u8,
    priority: u64, // packed the same way as a group Rule.priority
    // The selector is `:root`, where most variables are declared: expandVar
    // walks every ancestor, and needn't match it on each.
    root: bool,
    container: u16,
    tree: u16,
};

/// A lazy declaration on its way from a rule block into lazy_rules.
const LazyDeclaration = struct {
    id: properties.Id,
    value: []const u8,
    important: bool,
};

/// The lazy declarations of one rule block.
const LazyDeclarations = struct {
    // Custom properties and `content`, one per id
    declared: []LazyDeclaration = &.{},
    animation: LazyAnimation = .{},

    fn isEmpty(self: *const LazyDeclarations) bool {
        return self.declared.len == 0 and self.animation.isEmpty();
    }

    fn declares(self: *const LazyDeclarations, id: properties.Id) bool {
        for (self.declared) |declaration| {
            if (declaration.id == id) {
                return true;
            }
        }
        return false;
    }

    fn dropContent(self: *LazyDeclarations) void {
        for (self.declared, 0..) |declaration, i| {
            if (declaration.id == .content) {
                // Each id goes to its own rules: the order doesn't matter
                self.declared[i] = self.declared[self.declared.len - 1];
                self.declared.len -= 1;
                return;
            }
        }
    }
};

/// A block's animation declarations, normal and !important ones apart. The
/// last of a property wins, and a shorthand drops the longhands before it.
const LazyAnimation = struct {
    normal: std.enums.EnumArray(Animation.Property, ?[]const u8) = .initFill(null),
    important: std.enums.EnumArray(Animation.Property, ?[]const u8) = .initFill(null),

    fn declare(self: *LazyAnimation, property: Animation.Property, value: []const u8, important: bool) void {
        const values = if (important) &self.important else &self.normal;
        if (property == .shorthand) {
            values.* = .initFill(null);
        }
        values.set(property, value);
    }

    fn isEmpty(self: *const LazyAnimation) bool {
        for (self.normal.values, self.important.values) |normal, important| {
            if (normal != null or important != null) {
                return false;
            }
        }
        return true;
    }
};

const Layer = struct {
    // dotted path from the root
    path: []const u8,

    // Number of path components
    depth: u16,

    // Index of the parent layer in `layers` (NO_LAYER for top level)
    parent: u16,

    /// Position in the final cascade order, lowest priority first.
    rank: u32 = 0,
};

/// This sentinel has two meanings. AS a rule's layer, it's the highest priority
/// (rules outside of a layer are highest priority). As a Layer.parent, it means
// no paren (top-level layer)
const NO_LAYER: u16 = std.math.maxInt(u16);

const UNLAYERED_RANK: u32 = std.math.maxInt(u11);

/// Protect against hostile input. Must be < UNLAYERED_RANK so that it fits in
// its 11 bits of VisibleRule.priority
const MAX_LAYERS: usize = 1024;

// Group Rule.priority field offsets
// (important:1 | context:1 | layer_rank:11 | spec:30 | doc:21).
const SPEC_SHIFT: u6 = 21;
const RANK_SHIFT: u6 = 51;
const RANK_MASK: u64 = @as(u64, UNLAYERED_RANK) << RANK_SHIFT;
const IMPORTANT_BIT: u64 = 1 << 63;

// Above layers: between a shadow tree's :host rule and the rules of the tree
// around its host, the outer one wins a normal declaration and the inner one
// an important one. Set on a normal rule but a :host one, and the reverse for
// important ones (contextBit).
const CONTEXT_BIT: u64 = 1 << 62;

// - 1 since the INLINE_* sentinels are _always_ higher
const MAX_DOC_ORDER: u32 = std.math.maxInt(u21) - 1;

fn docOrder(priority: u64) u32 {
    return @as(u21, @truncate(priority));
}

const CheckVisibilityOptions = struct {
    check_visibility: bool = false,
    check_opacity: bool = false,
    check_skipped: bool = false, //content-visiblity's skipped content
};

// Inline styles win over the stylesheets of the same importance, and the
// cascade goes: normal rules < normal inline < important rules < important
// inline. Each sentinel is the top of its tier: doc_order saturates one below
// its field max, so a real rule can never pack to all-ones.
const INLINE_PRIORITY: u64 = IMPORTANT_BIT - 1;
const INLINE_IMPORTANT_PRIORITY: u64 = std.math.maxInt(u64);

// `frame` must be el's owner frame (el.ownerFrame): that is the map where a
// parsed inline style lives. Without one the attribute text is folded in
// place; layout materializes the object itself when it needs it.
fn inlineDeclared(comptime Declared: type, el: *Element, frame: *Frame) Slots(Declared) {
    if (!el._flags.has_inline_style) {
        // Neither a style object nor a style attribute; skip both lookups.
        return .{};
    }
    if (el.existingStyle(frame)) |style| {
        return extractDeclared(Declared, style.asCSSStyleDeclaration().declarationBlock(), frame);
    }
    const attr = el.getAttributeInterned("style") orelse return .{};
    return foldDeclarations(Declared, CssParser.parseDeclarationsList(attr), frame);
}

/// For the maps keyed by property id. Ids are small and dense, so a multiply
/// spreads them; the default hashes their bytes with Wyhash, which costs a
/// custom property about as much as hashing its name. The map takes the slot
/// from the low bits and the fingerprint from the top 7, so both need mixing.
const IdContext = struct {
    pub fn hash(_: IdContext, id: properties.Id) u64 {
        const h = @as(u64, @backingInt(id)) *% 0x9e3779b97f4a7c15;
        return h ^ (h >> 32);
    }

    pub fn eql(_: IdContext, a: properties.Id, b: properties.Id) bool {
        return a == b;
    }
};

/// Custom properties and `content`: kept as declared, and resolved only when
/// a script reads one.
fn isLazy(id: properties.Id) bool {
    return id == .content or properties.knownName(id) == null;
}

// Must agree with CSSStyleDeclaration.applyDeclarations, which is what the
// materialized object is built from: a normal declaration never overrides an
// earlier !important one, and an empty value removes the property. The tracked
// properties are matched case-insensitively.
fn foldDeclarations(comptime Declared: type, declarations: CssParser.DeclarationsIterator, frame: *const Frame) Slots(Declared) {
    var slots: Slots(Declared) = .{};
    var it = declarations;
    while (it.next()) |declaration| {
        // Custom properties, `content` and the animation properties have no
        // slot: they're read from the parsed object.
        const id = trackedId(declaration.name) orelse continue;
        if (Cascade.keepsDeclaration(id, declaration.value, frame)) {
            slots.apply(id, declaration.value, declaration.important);
        }
    }
    return slots;
}

// The border shorthands overlap without one holding the other (border-top,
// border-width), and `all` sets every property: the last one written wins. Of
// what `all` sets, only properties.resetByAll's read it, for the UA's.
fn foldsInSourceOrder(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "border") or std.mem.startsWith(u8, name, "padding") or std.mem.eql(u8, name, "all") or std.mem.eql(u8, name, "box-sizing");
}

/// One block's winning value per property in `Declared.names`, folded in
/// declaration order.
fn Slots(comptime Declared: type) type {
    return struct {
        const Self = @This();

        // The slots holding a value: most blocks declare none of these
        // properties, or one or two, and the rest is never written or read.
        set: std.StaticBitSet(Declared.names.len) = .empty,
        slots: [Declared.names.len]Slot = undefined,

        // Whether a value applied used var(): it may have been replaced since
        uses_var: bool = false,

        // When each slot from first_sourced on was last written, see inOrder
        source_order: [Declared.names.len - first_sourced]u8 = undefined,
        sourced: u8 = 0,
        last_sourced: u8 = 0,
        // Whether theirs isn't the order of `names`
        reorder: bool = false,

        // Those come last in `names`
        const first_sourced = for (Declared.names, 0..) |name, i| {
            if (foldsInSourceOrder(name)) break i;
        } else Declared.names.len;

        comptime {
            for (Declared.names[first_sourced..]) |name| {
                std.debug.assert(foldsInSourceOrder(name));
            }
        }

        const ids = blk: {
            var result: [Declared.names.len]properties.Id = undefined;
            for (Declared.names, &result) |name, *id| {
                id.* = @field(properties.Id, name);
            }
            break :blk result;
        };

        // Each known property's slot, or `untracked`.
        const untracked = std.math.maxInt(u8);
        const slot_of = blk: {
            std.debug.assert(Declared.names.len < untracked);
            var result: [properties.known_count]u8 = @splat(untracked);
            for (ids, 0..) |id, i| {
                // A name listed twice would only reach the last
                std.debug.assert(result[@backingInt(id)] == untracked);
                result[@backingInt(id)] = i;
            }
            break :blk result;
        };

        fn apply(self: *Self, id: properties.Id, value: []const u8, important: bool) void {
            if (properties.axisShorthand(id)) |longhands| {
                const values = CssParser.splitAxisPair(value) orelse return;
                self.apply(longhands.x, values.x, important);
                self.apply(longhands.y, values.y, important);
                return;
            }
            const index = @backingInt(id);
            if (index >= slot_of.len) {
                // a custom property
                return;
            }
            const slot = slot_of[index];
            if (slot == untracked) {
                return;
            }
            const uses_var = Var.in(value);
            if (comptime @hasDecl(Declared, "accepts")) {
                // An invalid value is dropped, so an earlier one in the same
                // block still holds
                if (value.len != 0 and uses_var == false and Declared.accepts(id, value) == false) {
                    return;
                }
            }
            if (self.set.isSet(slot) == false) {
                self.slots[slot] = .{};
            }
            const applied = self.slots[slot].apply(value, important);
            self.set.setValue(slot, self.slots[slot].value != null);
            if (comptime first_sourced < Declared.names.len) {
                if (applied and slot >= first_sourced) {
                    // Most blocks write them in the order of `names`
                    self.reorder = self.reorder or important or slot < self.last_sourced;
                    self.last_sourced = @intCast(slot);
                    self.source_order[slot - first_sourced] = self.sourced;
                    self.sourced +|= 1;
                }
            }
            self.uses_var = self.uses_var or uses_var;
            if (value.len != 0) {
                self.dropSides(id, important);
            }
        }

        // The values fold in the order of `names`, a shorthand before its
        // longhands: the sides a four-side shorthand was written after
        // (`margin-left: 5px; margin: 0`) would win over it.
        fn dropSides(self: *Self, id: properties.Id, important: bool) void {
            const shorthand = properties.boxShorthand(id) orelse return;
            for (shorthand.sides) |side| {
                const slot = slot_of[@backingInt(side)];
                if (slot != untracked and self.set.isSet(slot) and (important or self.slots[slot].important == false)) {
                    self.set.unset(slot);
                }
            }
        }

        // The slots holding a value, in the order they fold: that of `names`,
        // but for those of foldsInSourceOrder, the last ones.
        fn inOrder(self: *const Self) Ordered {
            var ordered: Ordered = .{ .set = self.set };
            if (comptime first_sourced < Declared.names.len) {
                if (self.reorder) {
                    self.orderSourced(&ordered);
                }
            }
            return ordered;
        }

        noinline fn orderSourced(self: *const Self, ordered: *Ordered) void {
            for (first_sourced..Declared.names.len) |slot| {
                if (self.set.isSet(slot)) {
                    ordered.set.unset(slot);
                    ordered.borders[ordered.len] = @intCast(slot);
                    ordered.len += 1;
                }
            }
            std.sort.insertion(u8, ordered.borders[0..ordered.len], self, foldsBefore);
        }

        fn foldsBefore(self: *const Self, a: u8, b: u8) bool {
            if (self.slots[a].important != self.slots[b].important) {
                return self.slots[b].important;
            }
            return self.source_order[a - first_sourced] < self.source_order[b - first_sourced];
        }

        const Ordered = struct {
            set: std.StaticBitSet(Declared.names.len),
            borders: [Declared.names.len - first_sourced]u8 = undefined,
            len: u8 = 0,
            index: u8 = 0,

            fn next(self: *Ordered) ?usize {
                if (self.set.toggleFirstSet()) |slot| {
                    return slot;
                }
                if (comptime first_sourced == Declared.names.len) {
                    return null;
                }
                if (self.index == self.len) {
                    return null;
                }
                defer self.index += 1;
                return self.borders[self.index];
            }
        };

        fn isEmpty(self: *const Self) bool {
            return self.set.count() == 0;
        }

        fn anyImportant(self: *const Self) bool {
            var it = self.set.iterator(.{});
            while (it.next()) |slot| {
                if (self.slots[slot].important) {
                    return true;
                }
            }
            return false;
        }

        // The values as written: one using var() parses as whatever its
        // property makes of an invalid value. See resolved and unresolved.
        fn props(self: *const Self, comptime importance: Importance) Declared {
            var p: Declared = .{};
            var it = self.inOrder();
            while (it.next()) |slot| {
                const s = self.slots[slot];
                switch (importance) {
                    .any => {},
                    .normal => if (s.important) continue,
                    .important => if (s.important == false) continue,
                }
                p.apply(ids[slot], s.value.?);
            }
            return p;
        }

        // props for an element: its variables replace each var().
        fn resolved(self: *const Self, comptime importance: Importance, resolver: Var.Resolver) Declared {
            if (self.uses_var == false) {
                return self.props(importance);
            }
            var p: Declared = .{};
            var it = self.inOrder();
            while (it.next()) |slot| {
                const s = self.slots[slot];
                switch (importance) {
                    .any => {},
                    .normal => if (s.important) continue,
                    .important => if (s.important == false) continue,
                }
                var buf: Var.Buffer = undefined;
                p.apply(ids[slot], resolver.resolve(ids[slot], s.value.?, &buf));
            }
            return p;
        }

        // The declarations as written, when one of them uses var(): they
        // fold in order, so the others can't be parsed apart.
        fn unresolved(self: *const Self, allocator: Allocator, comptime importance: Importance) ![]const Var.Declaration {
            if (self.uses_var == false) {
                return &.{};
            }
            var count: usize = 0;
            var uses_var = false;
            var it = self.inOrder();
            while (it.next()) |slot| {
                const s = self.slots[slot];
                if (s.important != (importance == .important)) {
                    continue;
                }
                count += 1;
                uses_var = uses_var or Var.in(s.value.?);
            }
            if (uses_var == false) {
                return &.{};
            }
            const block = try allocator.alloc(Var.Declaration, count);
            var i: usize = 0;
            it = self.inOrder();
            while (it.next()) |slot| {
                const s = self.slots[slot];
                if (s.important != (importance == .important)) {
                    continue;
                }
                block[i] = .{ .id = ids[slot], .value = s.value.? };
                i += 1;
            }
            return block;
        }

        fn tracks(id: properties.Id) bool {
            if (properties.axisShorthand(id)) |longhands| {
                return tracks(longhands.x) or tracks(longhands.y);
            }
            const index = @backingInt(id);
            return index < slot_of.len and slot_of[index] != untracked;
        }
    };
}

const Importance = enum { any, normal, important };

/// This is an optimized version of properties.idOf. It's the same thing, except
/// limited to keys that the cascade reads. That sounds like a micro-optimization
/// right? But it actually shows up in profiling.
const tracked_ids = blk: {
    @setEvalBranchQuota(1_000_000);
    const Tracked = Slots(Declarations);
    var kvs: []const struct { []const u8, properties.Id } = &.{};
    for (0..properties.known_count) |i| {
        const id: properties.Id = @fromBackingInt(i);
        if (Tracked.slot_of[i] != Tracked.untracked or properties.axisShorthand(id) != null or id == .content or Animation.Property.fromId(id) != null) {
            kvs = kvs ++ .{.{ properties.knownName(id).?, id }};
        }
    }
    break :blk std.StaticStringMap(properties.Id).initComptime(kvs);
};

/// The id of a property the cascade reads, by its name in any case, or null.
fn trackedId(name: []const u8) ?properties.Id {
    var buf: [tracked_ids.max_len]u8 = undefined;
    if (name.len > buf.len) {
        return null;
    }
    return tracked_ids.get(std.ascii.lowerString(&buf, name));
}

const Slot = struct {
    value: ?[]const u8 = null,
    important: bool = false,

    // False when it loses to the !important one it holds
    fn apply(self: *Slot, value: []const u8, important: bool) bool {
        if (self.important and !important) {
            return false;
        }
        if (value.len == 0) {
            self.* = .{};
            return true;
        }
        self.value = value;
        self.important = important;
        return true;
    }
};

/// Resolved value of an element's inline `style=` declaration of `id`,
/// or null when the element has no such declaration. Reads the element's parsed
/// inline style (the same source `el.style` exposes), so `getComputedStyle` and
/// `el.style` agree on inline values instead of resolving them independently.
/// Null too when a tracked property's normal declaration loses to an
/// !important stylesheet rule.
pub fn inlineStyleValue(self: *StyleManager, el: *Element, id: properties.Id) ?[]const u8 {
    self.assertOwns(el);
    const style = el.inlineStyle(self.frame) orelse return null;
    const declaration = style.asCSSStyleDeclaration();
    const value = declaration.declaredValue(id, self.frame) orelse return null;
    if (declaration.declaredImportant(id) == false and self.importantRuleWins(el, id, value)) {
        return null;
    }
    return value;
}

/// The value `el` itself declares for `id`, null when nothing does: its
/// inline style's, like inlineStyleValue, the one that wins the cascade of
/// every sheet, its var() substituted.
pub fn cascadedValue(self: *StyleManager, allocator: Allocator, el: *Element, id: properties.Id) ?[]const u8 {
    // A shorthand stored as its longhands is read back from them, which only
    // the inline style does so far.
    if (properties.boxShorthand(id) != null or properties.axisShorthand(id) != null) {
        return self.inlineStyleValue(el, id);
    }
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;
    const declared = self.cascade.declared(el, id, self) orelse return null;
    const value = self.substituted(allocator, el, id, declared) orelse return null;
    if (declared.base != 0 and id == .@"background-image") {
        // Its relative url()s are its sheet's: getComputedStyle resolves
        // what's left against the document's.
        return image.computed(allocator, value, self.sheet_bases.items[declared.base - 1]);
    }
    return value;
}

fn substituted(self: *StyleManager, allocator: Allocator, el: *Element, id: properties.Id, declared: Cascade.Declared) ?[]const u8 {
    if (declared.shorthand == null and Var.in(declared.value) == false) {
        return declared.value;
    }
    var buf: Var.Buffer = undefined;
    var expanded = declared.value;
    if (Var.in(declared.value)) {
        var out: Var.Out = .{ .buf = &buf };
        // No memo keeps the result: the variables it reads reach nothing
        if (self.expandVars(el, .empty, declared.value, &out, 0) == false) {
            return Var.invalid;
        }
        expanded = std.mem.trim(u8, buf[0..out.len], &std.ascii.whitespace);
    }
    if (declared.shorthand) |shorthand| {
        if (shorthands.isLayered(shorthand)) {
            // Already in `allocator`
            const value = shorthands.layeredLonghand(allocator, shorthand, id, expanded) catch return null;
            return value orelse Var.invalid;
        }
    }
    // Invalid once substituted, the declaration still wins: as `unset`
    const as = declared.as orelse id;
    const value = if (declared.shorthand) |shorthand|
        shorthands.longhand(shorthand, as, expanded) orelse return Var.invalid
    else if (grammar.accepts(as, expanded, Cascade.grammarMode(as, self.frame)))
        expanded
    else
        return Var.invalid;
    return allocator.dupe(u8, value) catch null;
}

// Folds the one declaration the way the inline style is folded for layout, so
// a shorthand checks its longhands and a value we don't parse checks nothing.
fn importantRuleWins(self: *StyleManager, el: *Element, id: properties.Id, value: []const u8) bool {
    self.rebuildIfDirty() catch return false;
    var slots: Slots(Declarations) = .{};
    slots.apply(id, value, false);
    const declared = slots.props(.any);
    inline for (group_fields) |field| {
        if (@field(self, field).importantRuleWins(&@field(declared, field), el, self.frame)) {
            return true;
        }
    }
    return false;
}

/// The id of custom property `name` as `el` can see it, null when nothing
/// declares it for `el`: no rule, and no style attribute on its flat-tree
/// ancestors. Unlike numbering it, a miss leaves the page's names as they are.
pub fn customPropertyId(self: *StyleManager, el: *Element, name: []const u8) ?properties.Id {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;

    // The rebuild numbered every sheet's custom names
    const custom_names = &self.frame.page_group.css_custom_names;
    if (custom_names.lookup(name)) |id| {
        return id;
    }

    // A style attribute's are numbered once it's parsed
    var current: ?*Element = el;
    while (current) |elem| : (current = elem.asNode().flatTreeParentElement(self.frame)) {
        if (elem.inlineStyle(self.frame) == null) {
            continue;
        }
        if (custom_names.lookup(name)) |id| {
            return id;
        }
    }
    return null;
}

/// Computed value of custom property `id` on `el`, or null when nothing
/// declares it, or when a var() it uses doesn't resolve. Its var()s are
/// substituted where it's declared, the value then inherits as is.
pub fn customPropertyValue(self: *StyleManager, allocator: Allocator, el: *Element, id: properties.Id) ?[]const u8 {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;

    // Only the rules declaring this name; usually a handful, often none. An
    // element can still shadow them with an inline declaration, so a miss here
    // means walking for inline styles, not returning early.
    const rules = self.parsedRules(self.lazy_rules.getPtr(id)) catch |err| blk: {
        log.err(.browser, "StyleManager customProperty", .{ .err = err });
        break :blk &.{};
    };

    var current: ?*Element = el;
    while (current) |elem| : (current = elem.asNode().flatTreeParentElement(self.frame)) {
        const winner = self.lazyWinner(elem, id, rules, null) orelse continue;
        if (Var.in(winner.value) == false) {
            return winner.value;
        }
        var buf: Var.Buffer = undefined;
        var out: Var.Out = .{ .buf = &buf, .separate = false };
        if (self.expandVars(elem, .empty, winner.value, &out, 0) == false) {
            return null;
        }
        return allocator.dupe(u8, buf[0..out.len]) catch null;
    }
    return null;
}

// Appends `value` to `out`, each var() replaced by its variable's value on
// `el`, or its fallback. `reach`: the memos of the property this is for.
// False for an invalid value: a variable nothing declares, a cycle.
fn expandVars(self: *StyleManager, el: *Element, reach: Memos, value: []const u8, out: *Var.Out, depth: u8) bool {
    var rest = value;
    while (Var.find(rest)) |start| {
        const args_start = start + "var(".len;
        const end = Var.closing(rest, args_start) orelse return false;
        const args = rest[args_start..end];
        // a name has no comma: the first one starts the fallback
        const comma = std.mem.findScalar(u8, args, ',');
        const name = std.mem.trim(u8, args[0 .. comma orelse args.len], &std.ascii.whitespace);
        if (out.append(rest[0..start]) == false) {
            return false;
        }
        // Minified, glued to what's before: rgb(1,2,3)var(--w), 10%var(--g)
        if (out.separate and start > 0 and Var.endsToken(rest[start - 1])) {
            if (out.append(" ") == false) {
                return false;
            }
        }
        const mark = out.len;
        const pending = out.pending_comment;
        if (self.expandVar(el, reach, name, out, depth) == false) {
            out.len = mark;
            out.pending_comment = pending;
            const fallback = args[(comma orelse return false) + 1 ..];
            if (self.expandVars(el, reach, std.mem.trim(u8, fallback, &std.ascii.whitespace), out, depth) == false) {
                return false;
            }
        }
        rest = rest[end + 1 ..];
        // A var() ends a token: var(--w)solid is a width, then solid. In a
        // custom property's value, see Out.pending_comment.
        if (out.separate == false) {
            if (out.last()) |c| {
                if (Var.isIdent(c)) out.pending_comment = true;
            }
        } else if (rest.len > 0 and Var.startsToken(rest)) {
            if (out.append(" ") == false) {
                return false;
            }
        }
    }
    return out.append(rest);
}

// Appends the value of the custom property `name` on `el`: the nearest
// declaration up the flat tree, its own variables resolved where it's declared.
fn expandVar(self: *StyleManager, el: *Element, reach: Memos, name: []const u8, out: *Var.Out, depth: u8) bool {
    if (depth == Var.max_depth or name.len < 3 or std.mem.startsWith(u8, name, "--") == false) {
        return false;
    }
    const page = self.frame.page;
    // Numbered even when nothing declares it: what declares it later then
    // finds what it reaches.
    const id = (page.group.css_custom_names.intern(page.arena, name) catch return false) orelse return false;
    const rules = self.parsedRules(self.lazy_rules.getPtr(id)) catch return false;
    self.varRead(id, reach, rules);

    var current: ?*Element = el;
    while (current) |elem| : (current = elem.asNode().flatTreeParentElement(self.frame)) {
        const declared = self.varDeclared(elem, id, name, rules) orelse continue;
        if (inheritsKeyword(declared)) {
            continue;
        }
        if (std.ascii.eqlIgnoreCase(declared, "initial")) {
            return false;
        }
        if (Var.in(declared)) {
            return self.expandVars(elem, reach, declared, out, depth + 1);
        }
        return out.append(declared);
    }
    return false;
}

// lazyWinner for expandVar: a style attribute is read as written, where
// lazyWinner parses it into the element's style object.
fn varDeclared(self: *StyleManager, el: *Element, id: properties.Id, name: []const u8, rules: []const ParsedRule) ?[]const u8 {
    // Hot: every var() lookup asks each ancestor. Without shadow roots, a loop
    // that doesn't check trees.
    const winner = if (self.elementTrees(el)) |trees|
        self.ruleDeclared(true, el, trees, rules)
    else
        self.ruleDeclared(false, el, undefined, rules);
    const value = winner.value;
    const priority = winner.priority;
    if (el._flags.has_inline_style == false) {
        return value;
    }
    var slot: Slot = .{};
    if (el.existingStyle(self.frame)) |style| {
        if (style.asCSSStyleDeclaration().storedDeclaration(id)) |declared| {
            slot = .{ .value = declared.value, .important = declared.important };
        }
    } else if (el.getAttributeInterned("style")) |attr| {
        // Parsed only when it can declare it: every element under el asks
        if (std.mem.find(u8, attr, name) != null) {
            var it = CssParser.parseDeclarationsList(attr);
            while (it.next()) |declaration| {
                if (std.mem.eql(u8, declaration.name, name)) {
                    _ = slot.apply(declaration.value, declaration.important);
                }
            }
        }
    }
    const inline_value = slot.value orelse return value;
    const inline_priority = if (slot.important) INLINE_IMPORTANT_PRIORITY else INLINE_PRIORITY;
    return if (inline_priority > priority) inline_value else value;
}

const RuleDeclared = struct {
    value: ?[]const u8 = null,
    priority: u64 = 0,
};

// varDeclared's winning rule. `trees` only when `scoped`.
fn ruleDeclared(self: *StyleManager, comptime scoped: bool, el: *Element, trees: Trees, rules: []const ParsedRule) RuleDeclared {
    const nth = self.nthCache();
    const is_root = if (el.asNode()._parent) |parent| parent._type == .document else false;
    const document_ctx: SelectorList.Context = .{ .scope = self.frame.document.asNode() };
    var winner: RuleDeclared = .{};
    for (rules) |rule| {
        if (rule.priority <= winner.priority) {
            continue;
        }
        if (scoped and trees.has(rule.tree) == false) {
            continue;
        }
        const ctx = if (scoped) trees.context(rule.tree, rule.selector, document_ctx.scope) else document_ctx;
        const matches = if (rule.root) is_root else matchesSelector(el, rule.selector, ctx, nth, self.frame);
        if (matches == false) {
            continue;
        }
        if (rule.container != 0 and self.containerRuleMatches(el, rule.container) == false) {
            continue;
        }
        winner = .{ .value = rule.value, .priority = rule.priority };
    }
    return winner;
}

// A property reaching `reach` read custom property `id`, which `rules`
// declare: from here on a change to its value on an element reaches those
// memos, for everything under the element.
fn varRead(self: *StyleManager, id: properties.Id, reach: Memos, rules: []const ParsedRule) void {
    if (reach.count() == 0) {
        // Read for getComputedStyle only: a change to it invalidates nothing
        return;
    }
    const index = @backingInt(id) - properties.known_count;
    if (index < self.var_reach.items.len and reach.subsetOf(self.var_reach.items[index])) {
        return;
    }
    self.trackVar(index, reach, rules) catch |err| {
        log.err(.browser, "StyleManager var", .{ .err = err });
        // Its changes can't be scoped: start over
        self.dirty = true;
        self.unsynced = true;
    };
}

fn trackVar(self: *StyleManager, index: usize, reach: Memos, rules: []const ParsedRule) !void {
    const allocator = self.arena.allocator();
    if (index >= self.var_reach.items.len) {
        try self.var_reach.appendNTimes(allocator, .empty, index + 1 - self.var_reach.items.len);
    }
    const wider = self.var_reach.items[index].unionWith(reach);
    self.var_reach.items[index] = wider;
    for (rules) |rule| {
        try self.trackVarSelector(rule.selector, wider);
    }
}

// What addTrackedRule collects of a rule's selector, for one that declares a
// custom property reaching `reach`.
fn trackVarSelector(self: *StyleManager, selector: Selector.Selector, reach: Memos) !void {
    // Like parsedRules: these are never matched
    _ = getBucketKey(selector.rightmost()) orelse return;
    const deep = siblingsReachDescendants(selector);
    try self.collectAttributeNames(selector, false, deep, BoxReach.ofMemos(reach) != .none);
    self.siblings.addNext(nextReach(selector), deep);
    try self.collectClassReach(selector, .subtree, true, selector.rightmost(), .{ .boxes = .ofMemos(reach), .groups = reach, .values = false });
}

/// Declared `content` of `el`, or null when nothing declares it. It doesn't
/// inherit, so only `el`'s own declarations count.
pub fn contentValue(self: *StyleManager, el: *Element) ?[]const u8 {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return null;

    const rules = self.parsedRules(self.lazy_rules.getPtr(.content)) catch |err| blk: {
        log.err(.browser, "StyleManager content", .{ .err = err });
        break :blk &.{};
    };
    var before: ?u16 = null;
    while (self.lazyWinner(el, .content, rules, before)) |winner| {
        if (std.ascii.eqlIgnoreCase(winner.value, "revert-layer") == false) {
            return winner.value;
        }
        // Back to the layers before the winner's. Chrome and Firefox drop the
        // later layers' declarations too, even under an important one.
        before = winner.layer;
    }
    return null;
}

/// The animation longhands `el` ends up with. One rule can set the name and
/// another the duration, so each longhand takes its own winner, the shorthand's
/// or its own declaration's.
pub fn animation(self: *StyleManager, el: *Element) Animation {
    self.assertOwns(el);
    self.rebuildIfDirty() catch return .{};

    // The style attribute, folded like a rule block: in order, the -webkit-
    // names aliased, and a shorthand dropping the longhands before it.
    var inline_declared: LazyAnimation = .{};
    if (el.inlineStyle(self.frame)) |style| {
        var it = style.asCSSStyleDeclaration().declarationBlock().iterator(&self.frame.page_group.css_custom_names);
        while (it.next()) |declaration| {
            const animation_property = Animation.Property.fromId(declaration.id) orelse continue;
            const value = declaration.value;
            if (std.ascii.eqlIgnoreCase(value, "revert-layer")) {
                // Back to the rules, every one of them in an earlier layer
                continue;
            }
            inline_declared.declare(animation_property, value, declaration.important);
        }
    }

    var result: Animation = .{};
    const shorthand = self.animationWinner(el, .shorthand, &inline_declared);
    for (std.enums.values(Animation.Longhand)) |longhand| {
        const own = self.animationWinner(el, switch (longhand) {
            .name => .name,
            .duration => .duration,
            .delay => .delay,
            .iteration_count => .iteration_count,
        }, &inline_declared);
        // Equal priorities are one block, where the longhand came last: a
        // shorthand after it dropped it.
        if (own) |winner| {
            if (shorthand == null or winner.priority >= shorthand.?.priority) {
                result.sources.set(longhand, .{ .list = winner.value });
                continue;
            }
        }
        if (shorthand) |winner| {
            result.sources.set(longhand, .{ .shorthand = winner.value });
        }
    }
    return result;
}

/// `inline_declared` is `el`'s style attribute: lazyWinner reads it by the
/// standard name alone, missing the -webkit- names and the shorthand's order.
fn animationWinner(self: *StyleManager, el: *Element, property: Animation.Property, inline_declared: *const LazyAnimation) ?LazyWinner {
    // Nothing beats an !important inline declaration
    if (inline_declared.important.get(property)) |value| {
        return .{ .value = value, .layer = INLINE_LAYER, .priority = INLINE_IMPORTANT_PRIORITY };
    }

    const rules = self.parsedRules(self.animation_rules.getPtr(property)) catch |err| blk: {
        log.err(.browser, "StyleManager animation", .{ .err = err });
        break :blk &.{};
    };
    var winner: ?LazyWinner = null;
    // Stopping at INLINE_LAYER keeps lazyWinner off the style attribute
    var before: ?u16 = INLINE_LAYER;
    while (self.lazyWinner(el, property.standardId(), rules, before)) |candidate| {
        if (std.ascii.eqlIgnoreCase(candidate.value, "revert-layer") == false) {
            winner = candidate;
            break;
        }
        before = candidate.layer;
    }

    // A normal inline declaration beats every normal rule
    if (inline_declared.normal.get(property)) |value| {
        if (winner == null or winner.?.priority < INLINE_PRIORITY) {
            return .{ .value = value, .layer = INLINE_LAYER, .priority = INLINE_PRIORITY };
        }
    }
    return winner;
}

/// Only frame/css_animations.zig reads the animation rules and @keyframes,
/// and only with the experimental feature on: without it, they aren't kept.
/// The feature is set per session, so a page's rules never miss a change.
fn animationsEnabled(self: *const StyleManager) bool {
    return self.frame._session.experimental_features.animation;
}

fn animationRuleCount(self: *const StyleManager) usize {
    var n: usize = 0;
    for (self.animation_rules.values) |rules| {
        n += rules.rules.items.len;
    }
    return n;
}

/// Whether a @keyframes rule has `name`.
pub fn hasKeyframes(self: *StyleManager, name: []const u8) bool {
    if (self.rebuildForKeyframes() == false) {
        return false;
    }
    return self.keyframes.contains(name);
}

pub fn hasAnyKeyframes(self: *StyleManager) bool {
    if (self.rebuildForKeyframes() == false) {
        return false;
    }
    return self.keyframes.count() > 0;
}

/// False when no sheet can hold keyframes. The animation check asks on every
/// page: one without keyframes would pay a rebuild nothing else may need.
fn rebuildForKeyframes(self: *StyleManager) bool {
    if (self.rulesPending() and !self.sheetsMentionKeyframes()) {
        return false;
    }
    self.rebuildIfDirty() catch return false;
    return true;
}

/// The sheets `parseSheet` reads, searched as text.
fn sheetsMentionKeyframes(self: *StyleManager) bool {
    if (self.keyframes_mentioned) |mentioned| {
        return mentioned;
    }
    const mentioned = self.searchSheetsForKeyframes() catch true;
    self.keyframes_mentioned = mentioned;
    return mentioned;
}

fn searchSheetsForKeyframes(self: *StyleManager) !bool {
    const document = self.frame.document;
    if (document._style_sheets) |sheets| {
        if (try self.listMentionsKeyframes(sheets._sheets.items)) {
            return true;
        }
    }
    if (try self.listMentionsKeyframes(document._adopted_style_sheets.items())) {
        return true;
    }
    var trees = self.cascadeTrees();
    while (trees.next()) |shadow| {
        if (shadow._style_sheets) |sheets| {
            if (try self.listMentionsKeyframes(sheets._sheets.items)) {
                return true;
            }
        }
        if (try self.listMentionsKeyframes(shadow._adopted_style_sheets.items())) {
            return true;
        }
    }
    return false;
}

fn listMentionsKeyframes(self: *StyleManager, sheets: []const *CSSStyleSheet) !bool {
    for (sheets) |sheet| {
        if (!self.sheetApplies(sheet)) {
            continue;
        }
        try sheet.ensureParsed(self.frame);
        if (storeMentionsKeyframes(&sheet._store)) {
            return true;
        }
    }
    return false;
}

fn storeMentionsKeyframes(store: *const RuleStore) bool {
    for (store.entries()) |*entry| {
        if (entry._kind != .style and std.ascii.findIgnoreCase(entry.text(), "keyframes") != null) {
            return true;
        }
        // A grouping rule's text is only its prelude
        if (entry._children) |children| {
            if (storeMentionsKeyframes(children)) {
                return true;
            }
        }
    }
    return false;
}

const LazyWinner = struct {
    value: []const u8,
    // Where it is in the layer order; see layerOrder.
    layer: u16,
    priority: u64,
};

/// The style attribute cascades after every layer, unlayered rules included.
const INLINE_LAYER: u16 = UNLAYERED_RANK + 1;

/// The layer a packed priority's rule is in: its rank, which an important
/// declaration packs reversed.
fn layerOrder(priority: u64) u16 {
    const rank: u16 = @intCast((priority & RANK_MASK) >> RANK_SHIFT);
    if (priority & IMPORTANT_BIT != 0) {
        return @intCast(UNLAYERED_RANK - rank);
    }
    return rank;
}

/// The declaration of a lazy property that wins on `el`, from the matching
/// rules and its inline style. With `before`, only those from earlier layers.
fn lazyWinner(self: *StyleManager, el: *Element, id: properties.Id, rules: []const ParsedRule, before: ?u16) ?LazyWinner {
    const limit = before orelse std.math.maxInt(u16);
    // Without shadow roots, a loop that doesn't check trees
    var winner = if (self.elementTrees(el)) |trees|
        self.lazyRuleWinner(true, el, trees, rules, limit)
    else
        self.lazyRuleWinner(false, el, undefined, rules, limit);
    const priority: u64 = if (winner) |w| w.priority else 0;

    if (limit > INLINE_LAYER) {
        if (el.inlineStyle(self.frame)) |style| {
            const declaration = style.asCSSStyleDeclaration();
            if (declaration.storedDeclaration(id)) |declared| {
                const inline_priority = if (declared.important) INLINE_IMPORTANT_PRIORITY else INLINE_PRIORITY;
                if (inline_priority > priority) {
                    winner = .{ .value = declared.value, .layer = INLINE_LAYER, .priority = inline_priority };
                }
            }
        }
    }
    return winner;
}

// lazyWinner among the rules. `trees` only when `scoped`.
fn lazyRuleWinner(self: *StyleManager, comptime scoped: bool, el: *Element, trees: Trees, rules: []const ParsedRule, limit: u16) ?LazyWinner {
    const nth = self.nthCache();
    const document_ctx: SelectorList.Context = .{ .scope = self.frame.document.asNode() };
    var winner: ?LazyWinner = null;
    var priority: u64 = 0;
    for (rules) |rule| {
        if (rule.priority <= priority) {
            continue;
        }
        if (scoped and trees.has(rule.tree) == false) {
            continue;
        }
        const layer = layerOrder(rule.priority);
        if (layer >= limit) {
            continue;
        }
        const ctx = if (scoped) trees.context(rule.tree, rule.selector, document_ctx.scope) else document_ctx;
        if (matchesSelector(el, rule.selector, ctx, nth, self.frame) == false) {
            continue;
        }
        if (rule.container != 0 and self.containerRuleMatches(el, rule.container) == false) {
            continue;
        }
        winner = .{ .value = rule.value, .layer = layer, .priority = rule.priority };
        priority = rule.priority;
    }
    return winner;
}

/// Gets the parsed rules of a lazy property; `maybe_property` is null when
/// nothing declares it
fn parsedRules(self: *StyleManager, maybe_property: ?*LazyRules) ![]const ParsedRule {
    const property = maybe_property orelse return &.{};
    if (property.parsed) |parsed| {
        // the property exists, and we already parsed it.
        return parsed;
    }

    const arena = self.arena.allocator();
    var parsed: std.ArrayList(ParsedRule) = .empty;

    for (property.rules.items) |rule| {
        for (try self.selectors.parse(rule.selector_text)) |selector| {
            {
                // we don't use buckets for custom properties (are property name
                // lookup is more efficient), but we still want to skip dynamic
                // pseudo-classes just like visibility does
                _ = getBucketKey(selector.rightmost()) orelse continue;
            }

            const first = selector.first();
            try parsed.append(arena, .{
                .selector = selector,
                .value = rule.value,
                .priority = rule.priority | (@as(u64, computeSpecificity(selector)) << SPEC_SHIFT) | contextBit(selector, rule.priority & IMPORTANT_BIT != 0),
                .root = selector.segments().len == 0 and first.parts.len == 1 and first.parts[0] == .pseudo_class and first.parts[0].pseudo_class == .root,
                .container = rule.container,
                .tree = rule.tree,
            });
        }
    }

    property.parsed = parsed.items;
    return parsed.items;
}

/// Bounds the relative values computedFontSize resolves through (em, %,
/// larger, calc(), rem), each continuing from the parent or the root.
const MAX_FONT_RELATIVE_HOPS = 32;

/// The font-size an element inherits when nothing declares one and when an
/// element is part of a frameless document.
pub const DEFAULT_FONT_SIZE = 16;

/// Computed font-size in CSS pixels, as layout measures text: from inline
/// styles and font-related attributes, up the parent chain.
/// Reading sheets here would make the root's font size differ from 16px:
/// calc() folds a rem next to another relative term at DEFAULT_FONT_SIZE
/// (see Calc), so that needs revisiting then.
pub fn computedFontSize(self: *StyleManager, element: ?*Element) f64 {
    self.assertOwns(element);
    return self.computedFontSizeAt(InlineFontSize{}, element, 0);
}

/// The font-size getComputedStyle reports. Layout still measures text at
/// computedFontSize.
pub fn cascadedFontSize(self: *StyleManager, allocator: Allocator, element: *Element) f64 {
    self.assertOwns(element);
    return self.computedFontSizeAt(CascadedFontSize{ .allocator = allocator }, element, 0);
}

// Where computedFontSizeAt reads what an element declares. Layout's walk is
// hot: its source has no state, so it has nothing to pass or branch on.
const InlineFontSize = struct {
    fn declared(_: InlineFontSize, style_manager: *StyleManager, el: *Element) ?[]const u8 {
        return style_manager.inlineStyleValue(el, .@"font-size");
    }
};

const CascadedFontSize = struct {
    allocator: Allocator,

    fn declared(self: CascadedFontSize, style_manager: *StyleManager, el: *Element) ?[]const u8 {
        return style_manager.cascadedValue(self.allocator, el, .@"font-size");
    }
};

// Inheriting is free: only a relative value's hop spends `hops`
fn computedFontSizeAt(self: *StyleManager, source: anytype, element: ?*Element, hops: u8) f64 {
    if (hops >= MAX_FONT_RELATIVE_HOPS) {
        return DEFAULT_FONT_SIZE;
    }
    var current = element;
    while (current) |el| {
        const parent = el.asNode().flatTreeParentElement(self.frame);
        if (source.declared(self, el)) |raw| {
            if (self.parseFontSize(source, raw, parent, hops + 1)) |size| {
                return size;
            }
        }
        if (el.getAttributeSafe(comptime .wrap("font-size"))) |raw| {
            if (self.parseFontSize(source, raw, parent, hops + 1)) |size| {
                return size;
            }
        }
        current = parent;
    }
    return DEFAULT_FONT_SIZE;
}

/// el's computed font-weight, the number its text is set in: what the sheets
/// and its style declare (the font shorthand too), bolder and lighter of its
/// parent's, and the UA style sheet's bold elements.
pub fn computedFontWeight(self: *StyleManager, allocator: Allocator, element: *Element) u16 {
    self.assertOwns(element);
    // Up to the nearest number, keeping the bolder and lighter on the way,
    // then back down through them. Past the first few they change nothing:
    // three bolder or lighter take any weight to 900 or 100.
    var relative: [16]FontWeight = undefined;
    var count: usize = 0;
    var weight: u16 = FontWeight.normal;
    var current: ?*Element = element;
    while (current) |el| : (current = el.asNode().flatTreeParentElement(self.frame)) {
        const own = self.ownFontWeight(allocator, el);
        switch (own) {
            .inherit => {},
            .absolute => |value| {
                weight = value;
                break;
            },
            .bolder, .lighter => if (count < relative.len) {
                relative[count] = own;
                count += 1;
            },
        }
    }
    while (count > 0) {
        count -= 1;
        weight = relative[count].resolve(weight);
    }
    return weight;
}

fn ownFontWeight(self: *StyleManager, allocator: Allocator, el: *Element) FontWeight {
    if (self.cascadedValue(allocator, el, .@"font-weight")) |raw| {
        if (FontWeight.parse(raw)) |weight| {
            return weight;
        }
        const value = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (!std.ascii.eqlIgnoreCase(value, "revert") and !std.ascii.eqlIgnoreCase(value, "revert-layer")) {
            // inherit, unset, or invalid once its var()s are substituted
            return .inherit;
        }
    }
    return FontWeight.uaDefault(el);
}

pub const FontWeight = union(enum) {
    inherit,
    absolute: u16,
    bolder,
    lighter,

    const normal = 400;

    // Null for a keyword parse doesn't settle (inherit, unset, revert) and an
    // invalid value
    fn parse(raw: []const u8) ?FontWeight {
        const value = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (std.ascii.eqlIgnoreCase(value, "normal") or std.ascii.eqlIgnoreCase(value, "initial")) return .{ .absolute = normal };
        if (std.ascii.eqlIgnoreCase(value, "bold")) return .{ .absolute = 700 };
        if (std.ascii.eqlIgnoreCase(value, "bolder")) return .bolder;
        if (std.ascii.eqlIgnoreCase(value, "lighter")) return .lighter;
        const number = std.fmt.parseFloat(f64, value) catch return null;
        if (!(number >= 1 and number <= 1000)) return null;
        return .{ .absolute = @intFromFloat(@round(number)) };
    }

    // The UA style sheet's: b and strong are bolder than their parent, and a
    // form control has its own font
    fn uaDefault(el: *const Element) FontWeight {
        // getTag is namespace-blind: an svg <b> gets nothing
        if (el._type != .html) {
            return .inherit;
        }
        return switch (el.getTag()) {
            .b, .strong, .optgroup => .bolder,
            .h1, .h2, .h3, .h4, .h5, .h6, .th => .{ .absolute = 700 },
            .button, .input, .select, .textarea, .option => .{ .absolute = normal },
            else => .inherit,
        };
    }

    // CSS Fonts 4 §2.2's table
    fn resolve(self: FontWeight, parent: u16) u16 {
        return switch (self) {
            .inherit => parent,
            .absolute => |value| value,
            .bolder => if (parent < 350) 400 else if (parent < 550) 700 else @max(900, parent),
            .lighter => if (parent < 550) @min(100, parent) else if (parent < 750) 400 else 700,
        };
    }
};

/// `inherit`, or `unset` on an inherited property.
fn inheritsKeyword(value: []const u8) bool {
    return std.ascii.eqlIgnoreCase(value, "inherit") or std.ascii.eqlIgnoreCase(value, "unset");
}

/// An inherited boolean property's declared value: inner null for an explicit
/// inherit, outer null for an invalid value, which the cascade drops. No UA
/// style sets these properties, so revert also rolls back to inheriting.
fn parseInheritedFlag(value: []const u8, comptime on: []const []const u8, comptime off: []const []const u8) ??bool {
    if (inheritsKeyword(value) or std.ascii.eqlIgnoreCase(value, "revert") or std.ascii.eqlIgnoreCase(value, "revert-layer")) {
        return @as(?bool, null);
    }
    inline for (on) |keyword| {
        if (std.ascii.eqlIgnoreCase(value, keyword)) return true;
    }
    inline for (off) |keyword| {
        if (std.ascii.eqlIgnoreCase(value, keyword)) return false;
    }
    return null;
}

// Absolute-size keywords, in pixels as Chrome maps them.
const font_size_keywords = std.StaticStringMapWithEql(f64, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
    .{ "xx-small", 9 },
    .{ "x-small", 10 },
    .{ "small", 13 },
    .{ "medium", 16 },
    .{ "large", 18 },
    .{ "x-large", 24 },
    .{ "xx-large", 32 },
    .{ "xxx-large", 48 },
});

fn parseFontSize(self: *StyleManager, source: anytype, raw: []const u8, parent: ?*Element, hops: u8) ?f64 {
    const value = std.mem.trim(u8, raw, " \t\r\n\x0c");
    if (inheritsKeyword(value)) {
        return self.computedFontSizeAt(source, parent, hops);
    }
    if (std.ascii.eqlIgnoreCase(value, "initial")) {
        return DEFAULT_FONT_SIZE;
    }
    if (font_size_keywords.get(value)) |size| {
        return size;
    }
    if (std.ascii.eqlIgnoreCase(value, "smaller")) {
        return self.computedFontSizeAt(source, parent, hops) / 1.2;
    }
    if (std.ascii.eqlIgnoreCase(value, "larger")) {
        return self.computedFontSizeAt(source, parent, hops) * 1.2;
    }
    if (Calc.isCalc(value)) {
        var parser: Calc.Parser = .{ .tokenizer = .{ .input = value } };
        const calc = parser.calc() orelse return null;
        if (parser.nextToken() != null or calc.number) {
            return null;
        }
        const terms = calc.terms;
        var size = terms[@backingInt(Calc.Term.px)];
        // A percentage is of the parent's size, like an em
        const em = terms[@backingInt(Calc.Term.em)] + terms[@backingInt(Calc.Term.percent)] / 100.0;
        if (em != 0) {
            size += em * self.computedFontSizeAt(source, parent, hops);
        }
        if (terms[@backingInt(Calc.Term.rem)] != 0) {
            size += terms[@backingInt(Calc.Term.rem)] * self.rootFontSize(source, parent, hops);
        }
        size += terms[@backingInt(Calc.Term.vw)] * self.viewportUnit(.width);
        size += terms[@backingInt(Calc.Term.vh)] * self.viewportUnit(.height);
        // calc() is clamped to the property's range, never invalid for it
        return if (std.math.isFinite(size)) @max(size, 0) else null;
    }

    const parsed = units.parse(value) catch return null;
    const factor = units.absoluteLengthFactor(parsed.unit) orelse switch (parsed.unit) {
        .percentage => self.computedFontSizeAt(source, parent, hops) / 100.0,
        .em => self.computedFontSizeAt(source, parent, hops),
        .ex => self.computedFontSizeAt(source, parent, hops) / 2.0,
        .ch => self.computedFontSizeAt(source, parent, hops) * units.ch_factor,
        .rem => self.rootFontSize(source, parent, hops),
        .rex => self.rootFontSize(source, parent, hops) / 2.0,
        .rch => self.rootFontSize(source, parent, hops) * units.ch_factor,
        .vw => self.viewportUnit(.width),
        .vh => self.viewportUnit(.height),
        .vmin => @min(self.viewportUnit(.width), self.viewportUnit(.height)),
        .vmax => @max(self.viewportUnit(.width), self.viewportUnit(.height)),
        else => return null,
    };
    const size = parsed.value * factor;
    return if (size >= 0 and std.math.isFinite(size)) size else null;
}

// What a rem is on an element whose parent is `parent`: the root's own
// resolves against the initial size.
fn rootFontSize(self: *StyleManager, source: anytype, parent: ?*Element, hops: u8) f64 {
    if (parent == null) {
        return DEFAULT_FONT_SIZE;
    }
    return self.computedFontSizeAt(source, self.frame.document.getDocumentElement(), hops);
}

/// The px in a vw or a vh
pub fn viewportUnit(self: *StyleManager, axis: enum { width, height }) f64 {
    const viewport = self.getViewport();
    return @as(f64, @floatFromInt(switch (axis) {
        .width => viewport.width,
        .height => viewport.height,
    })) / 100.0;
}

const testing = @import("../testing.zig");

test "StyleManager: important cascade across external sheets, inline styles and layers" {
    try testing.htmlRunner("css/important_cascade.html", .{ .load_resources = .{ .stylesheet = true } });
}

test "StyleManager: custom properties" {
    try testing.htmlRunner("css/custom_properties.html", .{});
}

test "StyleManager: text-transform" {
    try testing.htmlRunner("css/text_transform.html", .{});
}

test "StyleManager: stylesheet :scope is the root element" {
    try testing.htmlRunner("css/scope_pseudo.html", .{});
}

test "StyleManager: :focus, :focus-within and :target on the subject" {
    try testing.htmlRunner("css/focus_within.html", .{});
    try testing.htmlRunner("css/focus_subject.html", .{});
    try testing.htmlRunner("css/target_subject.html", .{});
}

test "StyleManager: position" {
    try testing.htmlRunner("css/position.html", .{});
}

test "StyleManager: :focus-within on the subject" {
    try testing.htmlRunner("css/focus_within.html", .{});
}

test "StyleManager: var()" {
    try testing.htmlRunner("css/var.html", .{});
}

test "StyleManager: memo: a custom property reaches the memos that read it through var()" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div><p class=\"w c\"></p></div><div><p class=\"w\"></p></div>");
    const div = body.firstChild().?.as(Element);
    const p = div.asNode().firstChild().?.as(Element);
    const other = div.asNode().nextSibling().?.firstChild().?.as(Element);

    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(":root { --w: 10px; --c: red } .w { width: var(--w) } .c { color: var(--c) }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const sheet = style_el._sheet orelse return error.NoSheet;
    const style = (try div.getOrCreateStyle(frame)).asCSSStyleDeclaration();

    try testing.expectEqual(10, sm.declaredSize(p, .width));
    try testing.expectEqual(10, sm.declaredSize(other, .width));
    const version = frame.page_group.style_version;
    const fills = sm.geometry.fills;

    // Only a colour reads --c, and no memo reads a colour
    sm.layout_memo.setCacheLayout(p, .box_width, 100);
    try style.setProperty("--c", "blue", null, frame);
    try testing.expect(sm.geometry.memo.contains(p));
    try testing.expectEqual(@as(?f64, 100), sm.layout_memo.getCachedLayout(p, .box_width));
    _ = try sheet.insertRule("div { --c: green; --unread: 1px }", 3, frame);
    try testing.expectEqual(false, sm.dirty);
    try testing.expect(sm.geometry.memo.contains(p));
    try testing.expectEqual(@as(?f64, 100), sm.layout_memo.getCachedLayout(p, .box_width));
    try testing.expectEqual(version, frame.page_group.style_version);

    // A width reads --w: what's under the element it changed on
    try style.setProperty("--w", "20px", null, frame);
    try testing.expectEqual(false, sm.geometry.memo.contains(p));
    try testing.expect(sm.geometry.memo.contains(other));
    try testing.expectEqual(null, sm.layout_memo.getCachedLayout(p, .box_width));
    try testing.expectEqual(20, sm.declaredSize(p, .width));
    try testing.expectEqual(10, sm.declaredSize(other, .width));
    try testing.expectEqual(fills + 1, sm.geometry.fills);
    try testing.expectEqual(version, frame.page_group.style_version);

    // The value it has
    try style.setProperty("--w", "20px", null, frame);
    try testing.expect(sm.geometry.memo.contains(p));

    // A rule declaring it reaches every memo, like any tracked rule
    _ = try sheet.insertRule("div { --w: 30px }", 4, frame);
    try testing.expectEqual(false, sm.dirty);
    try testing.expect(frame.page_group.style_version != version);
    try testing.expectEqual(20, sm.declaredSize(p, .width));
    try testing.expectEqual(30, sm.declaredSize(other, .width));
}

test "StyleManager: Var: expansion" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div style=\"--a: 1px; --b: var(--a) var(--a); --self: var(--self); --up: var(--c)\"><p style=\"--c: 3px; --a: 2px\"></p></div>");
    const p = body.firstChild().?.firstChild().?.as(Element);

    const cases = [_]struct { []const u8, []const u8 }{
        .{ "10px", "10px" },
        .{ "var(--a)", "2px" },
        .{ "VAR( --a )", "2px" },
        .{ "calc(var(--a) * 2)", "calc(2px * 2)" },
        // resolved where it's declared: the div's --a, not p's
        .{ "var(--b)", "1px 1px" },
        // --c isn't declared on the div
        .{ "var(--up)", Var.invalid },
        .{ "var(--up, 4px)", "4px" },
        .{ "var(--nope)", Var.invalid },
        .{ "var(--nope, 5px)", "5px" },
        .{ "var(--nope,)", "" },
        .{ "var(--nope, var(--c))", "3px" },
        .{ "var(--nope, var(--nope, 6px))", "6px" },
        .{ "var(--nope, rgb(1, 2, 3))", "rgb(1, 2, 3)" },
        .{ "var(--self)", Var.invalid },
        .{ "var(--a) var(--c)", "2px 3px" },
        .{ "var(--a", Var.invalid },
        .{ "var()", Var.invalid },
        .{ "var(a)", Var.invalid },
        // another function's name
        .{ "foovar(--a)", "foovar(--a)" },
        .{ "min(var(--a), 1px)", "min(2px, 1px)" },
        // a var() is a token of its own, glued or not
        .{ "var(--a)solid", "2px solid" },
        .{ "var(--a)-5px", "2px -5px" },
        .{ "var(--a)+5px", "2px +5px" },
        .{ "var(--a)%", "2px %" },
        .{ "var(--a)\"Arial\"", "2px \"Arial\"" },
        .{ "rgb(1,2,3)var(--a) solid", "rgb(1,2,3) 2px solid" },
        .{ "10%var(--a)", "10% 2px" },
        // an operator stays where it is: no whitespace before the -, invalid
        .{ "calc(var(--a)- 1px)", "calc(2px- 1px)" },
        .{ "calc(var(--a) - 1px)", "calc(2px - 1px)" },
    };
    const resolver: Var.Resolver = .{ .style_manager = sm, .el = p };
    for (cases) |case| {
        var buf: Var.Buffer = undefined;
        try testing.expectString(case[1], resolver.resolve(.width, case[0], &buf));
    }

    // What doesn't fit the buffer is invalid
    var long: [Var.max_len + 16]u8 = undefined;
    @memset(&long, ' ');
    @memcpy(long[0.."var(--a)".len], "var(--a)");
    var buf: Var.Buffer = undefined;
    try testing.expectString(Var.invalid, resolver.resolve(.width, &long, &buf));
}

test "StyleManager: inline style writes" {
    try testing.htmlRunner("css/inline_style_writes.html", .{});
}

test "StyleManager: parser inserts after a read" {
    try testing.htmlRunner("css/parser_inserts.html", .{});
}

test "StyleManager: animation events" {
    try testing.htmlRunner("css/animation_events.html", .{ .experimental_features = .{ .animation = true } });
}

test "StyleManager: hasKeyframes rebuilds only when a sheet mentions keyframes" {
    testing.test_session.experimental_features.animation = true;
    defer testing.test_session.experimental_features = .{};
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);

    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(".a { color: red }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    try testing.expectEqual(true, sm.dirty);
    try testing.expectEqual(false, sm.hasAnyKeyframes());
    try testing.expectEqual(true, sm.dirty);

    try style_el.asNode().setTextContent("@keyframes fade { to { opacity: 0 } }", frame);
    try testing.expectEqual(true, sm.hasKeyframes("fade"));
    try testing.expectEqual(false, sm.dirty);

    const sheet = style_el._sheet orelse return error.NoSheet;
    _ = try sheet.insertRule("@-webkit-keyframes spin { to { opacity: 1 } }", 0, frame);
    try testing.expectEqual(true, sm.dirty);
    try testing.expectEqual(true, sm.hasKeyframes("spin"));
}

test "StyleManager: text-transform without rules skips the memo" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const div = try frame.window._document.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<p style="text-transform: uppercase"><b><i></i></b><button></button></p>
    );
    const p = div.asNode().firstChild().?.as(Element);
    const b = p.asNode().firstChild().?.as(Element);
    const i = b.asNode().firstChild().?.as(Element);
    const button = b.asNode().nextSibling().?.as(Element);

    // Inherited from the inline declaration; only <p> needs the cascade.
    try testing.expectEqual(TextTransform.uppercase, sm.textTransform(i));
    try testing.expectEqual(1, sm.text.memo.count());
    try testing.expectEqual(TextTransform.none, sm.textTransform(div));
    // The UA default still applies without the cascade.
    try testing.expectEqual(TextTransform.none, sm.textTransform(button));
    try testing.expectEqual(1, sm.text.memo.count());
}

test "StyleManager: computeSpecificity: element selector" {
    // div -> (0, 0, 1)
    const selector = Selector.Selector.init(.{ .parts = &.{.{ .tag = .div }} }, &.{});
    try testing.expectEqual(1, computeSpecificity(selector));
}

test "StyleManager: computeSpecificity: class selector" {
    // .foo -> (0, 1, 0)
    const selector = Selector.Selector.init(.{ .parts = &.{.{ .class = "foo" }} }, &.{});
    try testing.expectEqual(1 << 10, computeSpecificity(selector));
}

test "StyleManager: computeSpecificity: id selector" {
    // #bar -> (1, 0, 0)
    const selector = Selector.Selector.init(.{ .parts = &.{.{ .id = "bar" }} }, &.{});
    try testing.expectEqual(1 << 20, computeSpecificity(selector));
}

test "StyleManager: computeSpecificity: combined selector" {
    // div.foo#bar -> (1, 1, 1)
    const selector = Selector.Selector.init(.{ .parts = &.{
        .{ .tag = .div },
        .{ .class = "foo" },
        .{ .id = "bar" },
    } }, &.{});
    try testing.expectEqual((1 << 20) | (1 << 10) | 1, computeSpecificity(selector));
}

test "StyleManager: computeSpecificity: universal selector" {
    // * -> (0, 0, 0)
    const selector = Selector.Selector.init(.{ .parts = &.{.universal} }, &.{});
    try testing.expectEqual(0, computeSpecificity(selector));
}

test "StyleManager: computeSpecificity: multiple classes" {
    // .a.b.c -> (0, 3, 0)
    const selector = Selector.Selector.init(.{ .parts = &.{
        .{ .class = "a" },
        .{ .class = "b" },
        .{ .class = "c" },
    } }, &.{});
    try testing.expectEqual(3 << 10, computeSpecificity(selector));
}

test "StyleManager: computeSpecificity: descendant combinator" {
    // div span -> (0, 0, 2)
    const selector = Selector.Selector.init(.{ .parts = &.{.{ .tag = .div }} }, &.{
        .init(.descendant, .{ .parts = &.{.{ .tag = .span }} }),
    });
    try testing.expectEqual(2, computeSpecificity(selector));
}

test "StyleManager: computeSpecificity: :where() has zero specificity" {
    // :where(.foo) -> (0, 0, 0) regardless of what's inside
    const inner_selector = Selector.Selector.init(.{ .parts = &.{.{ .class = "foo" }} }, &.{});
    const selector = Selector.Selector.init(.{ .parts = &.{
        .{ .pseudo_class = .{ .where = &.{inner_selector} } },
    } }, &.{});
    try testing.expectEqual(0, computeSpecificity(selector));
}

test "StyleManager: placeSelector: keys inside a single-argument :where/:is" {
    const arena = testing.arena_allocator;
    const Case = struct { []const u8, Placement };
    const cases = [_]Case{
        .{ ":where(.a)", .{ .subject = .{ .class = "a" } } },
        .{ ".btn :where(.label)", .{ .subject = .{ .class = "label" } } },
        .{ ":where(.label):where([data-size=small])", .{ .subject = .{ .class = "label" } } },
        .{ ".x :where(.a .b)", .{ .subject = .{ .class = "b" } } },
        .{ ":is(div)", .{ .subject = .{ .tag = .div } } },
        .{ "div:where(#main)", .{ .subject = .{ .id = "main" } } },
        .{ "#main:where(.a)", .{ .subject = .{ .id = "main" } } },
        .{ ":where(:where(.a))", .{ .subject = .{ .class = "a" } } },
        .{ ":where(.a) > [x]", .{ .parent = .{ .class = "a" } } },
        // unwrapped: the argument's own `>` gives the parent key
        .{ ":where(.gap > :not(:last-child))", .{ .parent = .{ .class = "gap" } } },
        .{ ":where([data-x])", .other },
        .{ ":where(.a, .b)", .other },
        .{ ":not(.a)", .other },
        // :focus, :focus-within and :target on the subject are filed, keyed
        // like any other compound
        .{ ":where(.a:focus)", .{ .subject = .{ .class = "a" } } },
        .{ ":where(.a):focus", .{ .subject = .{ .class = "a" } } },
        .{ "input:focus", .{ .subject = .{ .tag = .input } } },
        .{ "#here:target", .{ .subject = .{ .id = "here" } } },
        .{ ":target", .other },
        .{ ":where(.a:focus-within)", .{ .subject = .{ .class = "a" } } },
        .{ "#wide:focus-within", .{ .subject = .{ .id = "wide" } } },
        .{ "div:focus-within", .{ .subject = .{ .tag = .div } } },
        .{ ":focus-within", .other },
        .{ "div > :focus-within", .{ .parent = .{ .tag = .div } } },
    };
    for (cases) |case| {
        const selectors = try SelectorParser.parseList(arena, case[0]);
        try testing.expectEqual(case[1], placeSelector(unwrapWhere(selectors[0])).?);
    }
}

test "StyleManager: :has only counts the authored relative selector" {
    const cases = .{
        .{ ".tip:has(> *)", 1 << 10 },
        .{ "div:has(+ .chip, ~ #chosen)", (1 << 20) + 1 },
        .{ ":is(:has(:scope), :where(#chosen))", 1 << 10 },
    };
    inline for (cases) |case| {
        const selectors = try SelectorParser.parseList(testing.arena_allocator, case[0]);
        try testing.expectEqual(@as(u32, case[1]), computeSpecificity(selectors[0]));
    }
}

test "StyleManager: computeSpecificity: :not() takes inner specificity" {
    // :not(.foo) -> (0, 1, 0) - takes specificity of .foo
    const inner_selector = Selector.Selector.init(.{ .parts = &.{.{ .class = "foo" }} }, &.{});
    const selector = Selector.Selector.init(.{ .parts = &.{
        .{ .pseudo_class = .{ .not = &.{inner_selector} } },
    } }, &.{});
    try testing.expectEqual(1 << 10, computeSpecificity(selector));
}

test "StyleManager: computeSpecificity: :is() takes most specific inner" {
    // :is(.foo, #bar) -> (1, 0, 0) - takes the most specific (#bar)
    const class_selector = Selector.Selector.init(.{ .parts = &.{.{ .class = "foo" }} }, &.{});
    const id_selector = Selector.Selector.init(.{ .parts = &.{.{ .id = "bar" }} }, &.{});
    const selector = Selector.Selector.init(.{ .parts = &.{
        .{ .pseudo_class = .{ .is = &.{ class_selector, id_selector } } },
    } }, &.{});
    try testing.expectEqual(1 << 20, computeSpecificity(selector));
}

test "StyleManager: computeSpecificity: never-matching attribute keeps attribute weight" {
    // :is([a^=""], div) -> (0, 1, 0): :is() takes its most specific argument,
    // matching or not
    const never_selector = Selector.Selector.init(.{ .parts = &.{.never} }, &.{});
    const tag_selector = Selector.Selector.init(.{ .parts = &.{.{ .tag = .div }} }, &.{});
    const selector = Selector.Selector.init(.{ .parts = &.{
        .{ .pseudo_class = .{ .is = &.{ never_selector, tag_selector } } },
    } }, &.{});
    try testing.expectEqual(1 << 10, computeSpecificity(selector));
}

test "StyleManager: computeSpecificity: pseudo-class (general)" {
    // :hover -> (0, 1, 0) - pseudo-classes count as class-level
    const selector = Selector.Selector.init(.{ .parts = &.{
        .{ .pseudo_class = .hover },
    } }, &.{});
    try testing.expectEqual(1 << 10, computeSpecificity(selector));
}

test "StyleManager: document order tie-breaking" {
    // When specificity is equal, higher doc_order (later in document) wins
    const beats = struct {
        fn f(spec: u32, doc_order: u32, best_spec: u32, best_doc_order: u32) bool {
            return spec > best_spec or (spec == best_spec and doc_order > best_doc_order);
        }
    }.f;

    // Higher specificity always wins regardless of doc_order
    try testing.expect(beats(2, 0, 1, 10));
    try testing.expect(!beats(1, 10, 2, 0));

    // Equal specificity: higher doc_order wins
    try testing.expect(beats(1, 5, 1, 3)); // doc_order 5 > 3
    try testing.expect(!beats(1, 3, 1, 5)); // doc_order 3 < 5

    // Equal specificity and doc_order: no win
    try testing.expect(!beats(1, 5, 1, 5));
}

test "StyleManager: packed priority bounds" {
    // The five fields fill the u64 exactly, without overlap.
    try testing.expectEqual(IMPORTANT_BIT, CONTEXT_BIT << 1);
    try testing.expectEqual(CONTEXT_BIT, @as(u64, 1) << (RANK_SHIFT + 11));
    try testing.expectEqual(RANK_SHIFT, @as(u32, SPEC_SHIFT) + 30);
    try testing.expectEqual(SPEC_SHIFT, 21);

    // The maximum packable rule priority (unlayered rank, fully-clamped
    // specificity, saturated doc_order) stays below its tier's inline sentinel,
    // and every important rule above INLINE_PRIORITY.
    const max_packed = CONTEXT_BIT | (@as(u64, UNLAYERED_RANK) << RANK_SHIFT) |
        (@as(u64, std.math.maxInt(u30)) << SPEC_SHIFT) |
        MAX_DOC_ORDER;
    try testing.expect(max_packed < INLINE_PRIORITY);
    try testing.expect(IMPORTANT_BIT > INLINE_PRIORITY);
    try testing.expect((IMPORTANT_BIT | max_packed) < INLINE_IMPORTANT_PRIORITY);

    // Real layer ranks fit the 11 rank bits below the unlayered sentinel.
    try testing.expect(MAX_LAYERS < UNLAYERED_RANK);
}

test "StyleManager: inlineDeclared: scan matches the parsed style object" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const div = try frame.window._document.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<i style="display:none"></i>
        \\<i style="color:red; DISPLAY : none !important ; display:block"></i>
        \\<i style="display:block;display:none"></i>
        \\<i style="display: none; display: /* c */ block"></i>
        \\<i style="visibility:hidden !important; display:none; visibility:visible"></i>
        \\<i style="opacity: 0; pointer-events: none"></i>
        \\<i style="pointer-events: none !important; pointer-events: auto; opacity: 1"></i>
        \\<i style="visibility:hidden"></i>
        \\<i style="display:"></i>
        \\<i></i>
        \\<i style="overflow: auto"></i>
        \\<i style="overflow: hidden scroll"></i>
        \\<i style="overflow: hidden; overflow-y: auto"></i>
        \\<i style="overflow-y: auto; overflow: hidden"></i>
        \\<i style="overflow-y: auto !important; overflow: hidden"></i>
        \\<i style="overflow-x: overlay"></i>
        \\<i style="overflow:"></i>
        \\<i style="width: 100px; height: 1in"></i>
        \\<i style="height: 10vh; height: auto"></i>
        \\<i style="width: 50%; height: -5px"></i>
        \\<i style="width: 2em !important; width: 10vw"></i>
        \\<i style="display: flex"></i>
        \\<i style="display: inline-grid"></i>
        \\<i style="width: max-content; position: absolute; float: left"></i>
        \\<i style="width: fit-content(10px); position: relative; float: none"></i>
    );
    const expected = [_]Declarations{
        .{ .visibility = .{ .keyword = .none } },
        .{ .visibility = .{ .keyword = .none } },
        .{ .visibility = .{ .keyword = .none } },
        .{ .visibility = .{ .keyword = .block } },
        .{ .visibility = .{ .keyword = .none, .visibility_hidden = true } },
        .{ .visibility = .{ .opacity_zero = true, .pointer_events_none = true } },
        .{ .visibility = .{ .opacity_zero = false, .pointer_events_none = true } },
        .{ .visibility = .{ .visibility_hidden = true } },
        .{},
        .{},
        .{ .geometry = .{ .overflow_x_scrolls = true, .overflow_x_clips = true, .overflow_y_scrolls = true, .overflow_y_clips = true, .overflow_x_couples = true, .overflow_y_couples = true } },
        .{ .geometry = .{ .overflow_x_scrolls = false, .overflow_x_clips = true, .overflow_y_scrolls = true, .overflow_y_clips = true, .overflow_x_couples = true, .overflow_y_couples = true } },
        .{ .geometry = .{ .overflow_x_scrolls = false, .overflow_x_clips = true, .overflow_y_scrolls = true, .overflow_y_clips = true, .overflow_x_couples = true, .overflow_y_couples = true } },
        .{ .geometry = .{ .overflow_x_scrolls = false, .overflow_x_clips = true, .overflow_y_scrolls = false, .overflow_y_clips = true, .overflow_x_couples = true, .overflow_y_couples = true } },
        .{ .geometry = .{ .overflow_x_scrolls = false, .overflow_x_clips = true, .overflow_y_scrolls = true, .overflow_y_clips = true, .overflow_x_couples = true, .overflow_y_couples = true } },
        .{ .geometry = .{ .overflow_x_scrolls = true, .overflow_x_clips = true, .overflow_x_couples = true } },
        .{},
        .{ .geometry = .{ .width = .{ .value = 100, .unit = .px }, .height = .{ .value = 96, .unit = .px } } },
        .{ .geometry = .{ .height = .{} } },
        .{ .geometry = .{ .width = .{ .value = 50, .unit = .percent } } },
        .{ .geometry = .{ .width = .{ .value = 2, .unit = .em } } },
        .{ .visibility = .{ .keyword = .flex } },
        .{ .visibility = .{ .keyword = .inline_grid } },
        .{ .geometry = .{ .width = .{ .unit = .content } }, .visibility = .{ .position = .absolute, .float = .left } },
        .{ .visibility = .{ .position = .relative, .float = .none } },
    };

    var i: usize = 0;
    var child = div.asNode().firstChild();
    while (child) |node| : (child = node.nextSibling()) {
        const el = node.is(Element) orelse continue;
        // std's expectEqual: testing's can't compare an optional struct
        var scanned = inlineDeclared(Declarations, el, frame).props(.any);
        // What it declares is in the groups it says it applied
        inline for (group_fields, 0..) |field, group| {
            try testing.expectEqual(declaresAny(&@field(scanned, field)), scanned.declaresGroup(group));
        }
        scanned.applied = 0;
        try std.testing.expectEqual(expected[i], scanned);
        try std.testing.expectEqual(expected[i].visibility, inlineDeclared(Visibility.Declared, el, frame).props(.any));
        try std.testing.expectEqual(expected[i].geometry, inlineDeclared(Geometry.Declared, el, frame).props(.any));
        // scanning never creates the style object
        try testing.expectEqual(null, el.existingStyle(frame));
        var materialized = extractDeclared(Declarations, (try el.getOrCreateStyle(frame)).asCSSStyleDeclaration().declarationBlock(), frame).props(.any);
        materialized.applied = 0;
        try std.testing.expectEqual(expected[i], materialized);
        i += 1;
    }
    try testing.expectEqual(expected.len, i);
}

test "StyleManager: memo: white-space resolves from the nearest declaring ancestor" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const div = try frame.window._document.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<p style="white-space: pre"><b><i></i></b></p>
    );
    const p = div.asNode().firstChild().?.as(Element);
    const b = p.asNode().firstChild().?.as(Element);
    const i = b.asNode().firstChild().?.as(Element);

    // Without rules, only the inline style's element and its ancestors are
    // cascaded and memoized
    try testing.expectEqual(text_measure.WhiteSpace{ .collapse = false, .newlines = true, .wrap = false }, sm.whiteSpace(i));
    try testing.expectEqual(2, sm.text_wrap.memo.count());
    try testing.expectEqual(text_measure.WhiteSpace{}, sm.whiteSpace(div));

    // Resolved entries: a write reaches what inherits from it
    try p.setStyle("white-space: normal", frame);
    try testing.expectEqual(text_measure.WhiteSpace{}, sm.whiteSpace(i));
    try b.setStyle("white-space-collapse: preserve-breaks", frame);
    try testing.expectEqual(text_measure.WhiteSpace{ .newlines = true }, sm.whiteSpace(i));
    try testing.expectEqual(true, sm.text_wrap.memo.contains(b));
    try p.setStyle("text-wrap-mode: nowrap", frame);
    try testing.expectEqual(text_measure.WhiteSpace{ .newlines = true, .wrap = false }, sm.whiteSpace(i));
}

test "StyleManager: memo: reuse and invalidation" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const div = try frame.window._document.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<p><b style="color: red">x</b></p>
    );
    const p = div.asNode().firstChild().?.as(Element);
    const b = p.asNode().firstChild().?.as(Element);

    // The walk memoizes the element and every ancestor
    try testing.expectEqual(false, sm.isHidden(b, .{}));
    try testing.expectEqual(3, sm.visibility.memo.count());
    try testing.expectEqual(0, sm.geometry.memo.count());
    try testing.expectEqual(false, sm.isHidden(b, .{}));
    try testing.expectEqual(3, sm.visibility.memo.count());

    // Probes never create the style object
    try testing.expectEqual(null, b.existingStyle(frame));

    // An attribute change anywhere invalidates the memo
    try p.setAttributeSafe(comptime .wrap("hidden"), .wrap(""), frame);
    try testing.expectEqual(true, sm.isHidden(b, .{}));
    try testing.expectEqual(false, sm.hasDisplayNone(b));
    try testing.expectEqual(true, sm.hasDisplayNone(p));
    try testing.expectEqual(false, sm.hasAuthorDisplayNone(p));

    p.removeAttributeSafe(comptime .wrap("hidden"), frame);
    try testing.expectEqual(false, sm.isHidden(b, .{}));

    try b.setStyle("display: none; pointer-events: none", frame);
    try testing.expectEqual(true, sm.hasAuthorDisplayNone(b));
    try testing.expectEqual(true, sm.hasPointerEventsNone(b));
    try testing.expectEqual(false, sm.hasPointerEventsNone(p));

    try b.setStyle("display: flex; visibility: hidden", frame);
    try testing.expectEqual(.flex, sm.display(b));
    try testing.expectEqual(false, sm.isHidden(b, .{}));
    try testing.expectEqual(true, sm.isHidden(b, .{ .check_visibility = true }));
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(b));
    try testing.expectEqual(false, sm.hasPointerEventsNone(b));

    try b.setStyle("overflow: hidden auto", frame);
    try testing.expectEqual(Element.ScrollAxes{ .x = false, .y = true }, sm.overflowAxes(b));
    try testing.expectEqual(Element.ScrollAxes{}, sm.overflowAxes(p));

    // Setting the shorthand resets both longhands, whatever declared them.
    try b.setStyle("overflow: hidden; overflow-y: scroll", frame);
    try testing.expectEqual(Element.ScrollAxes{ .x = false, .y = true }, sm.overflowAxes(b));
    try (try b.getOrCreateStyle(frame)).asCSSStyleDeclaration().setProperty("overflow", "hidden", null, frame);
    try testing.expectEqual(Element.ScrollAxes{}, sm.overflowAxes(b));

    // overscroll-behavior expands the same way; only `auto` chains outward.
    try b.setStyle("overscroll-behavior: contain auto", frame);
    try testing.expectEqual(Element.ScrollAxes{ .x = true, .y = false }, sm.overscrollContainAxes(b));
    try testing.expectEqual(Element.ScrollAxes{}, sm.overscrollContainAxes(p));
    try b.setStyle("overscroll-behavior-y: none", frame);
    try testing.expectEqual(Element.ScrollAxes{ .x = false, .y = true }, sm.overscrollContainAxes(b));
    try b.setStyle("overscroll-behavior: contain; overscroll-behavior-x: auto", frame);
    try testing.expectEqual(Element.ScrollAxes{ .x = false, .y = true }, sm.overscrollContainAxes(b));

    try b.setStyle("touch-action: pan-y pinch-zoom", frame);
    try testing.expectEqual(Element.ScrollAxes{ .x = true, .y = false }, sm.touchPanBlockedAxes(b));
    try b.setStyle("touch-action: none", frame);
    try testing.expectEqual(Element.ScrollAxes{ .x = true, .y = true }, sm.touchPanBlockedAxes(b));
    try b.setStyle("touch-action: manipulation", frame);
    try testing.expectEqual(Element.ScrollAxes{}, sm.touchPanBlockedAxes(b));
    try testing.expectEqual(Element.ScrollAxes{}, sm.touchPanBlockedAxes(p));
    // An ancestor's touch-action narrows its descendants'.
    try p.setStyle("touch-action: pan-x", frame);
    try testing.expectEqual(Element.ScrollAxes{ .x = false, .y = true }, sm.touchPanBlockedAxes(b));

    // A stylesheet change resets the memo
    sm.sheetModified();
    try testing.expectEqual(false, sm.isHidden(p, .{}));
    try testing.expectEqual(2, sm.visibility.memo.count());
}

test "StyleManager: FlexFactor" {
    for ([_]f64{ 0, 0.25, 0.5, 1, 1.5, 2, 3, 12, 100, 1024 }) |factor| {
        try testing.expectEqual(factor, FlexFactor.of(factor).value());
    }
    for ([_]f64{ 0.001, 0.1, 0.3333, 1.618, 33.33, 999, 9999, 99999 }) |factor| {
        try testing.expectDelta(factor, FlexFactor.of(factor).value(), factor * 0.001);
    }
    // Too small or too large to hold
    try testing.expectEqual(true, FlexFactor.of(1e-30).value() > 0);
    try testing.expectEqual(true, FlexFactor.of(1e30).value() > 130_000);
    try testing.expectEqual(FlexFactor.of(1e30), FlexFactor.of(std.math.inf(f64)));
}

test "StyleManager: memo: an inline write it doesn't cascade keeps it" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div></div>");
    const div = body.firstChild().?.as(Element);
    const style = (try div.getOrCreateStyle(frame)).asCSSStyleDeclaration();

    // A carousel moves each slide with a transform, many times a second
    const version = frame.page_group.style_version;
    try style.setProperty("transform", "translateX(-50px)", null, frame);
    try style.setProperty("z-index", "2", null, frame);
    _ = try style.removeProperty("transform", frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expectString("z-index: 2;", div.getAttributeSafe(comptime .wrap("style")).?);

    // Once a selector reads the style attribute, any write can change a match
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent("[style*=rotate] { display: none }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    try testing.expectEqual(false, sm.hasDisplayNone(div));
    try style.setProperty("transform", "rotate(5deg)", null, frame);
    try testing.expectEqual(true, sm.hasDisplayNone(div));
}

test "StyleManager: memo: an inline write only a [style] compound can match drops it" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);

    const Case = struct { css: []const u8, reader: []const u8, other: []const u8, reader_hidden: bool = true };
    for ([_]Case{
        .{ .css = ".a[style*=rotate] { display: none }", .reader = "<p class=a></p>", .other = "<p class=b></p>" },
        .{ .css = "[style*=rotate][data-x=y] { display: none }", .reader = "<p data-x=y></p>", .other = "<p data-x=z></p>" },
        .{ .css = "p:empty[style*=rotate] { display: none }", .reader = "<p></p>", .other = "<p>x</p>" },
        .{ .css = "p:is(.a[style*=rotate], .c) { display: none }", .reader = "<p class=a></p>", .other = "<p class=b></p>" },
        // the argument has only [style]: the enclosing compound narrows it
        .{ .css = ".a:not([style*=rotate]) { display: none }", .reader = "<p class=a></p>", .other = "<p class=b></p>", .reader_hidden = false },
    }) |case| {
        const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
        try style_el.asNode().setTextContent(case.css, frame);
        try Frame.parse.htmlAsChildren(frame, body, case.reader);
        const reader = body.lastChild().?.as(Element);
        try Frame.parse.htmlAsChildren(frame, body, case.other);
        const other = body.lastChild().?.as(Element);
        _ = try body.appendChild(style_el.asNode(), frame);

        try testing.expectEqual(!case.reader_hidden, sm.hasDisplayNone(reader));
        try testing.expectEqual(false, sm.hasDisplayNone(other));

        const version = frame.page_group.style_version;
        const style = (try other.getOrCreateStyle(frame)).asCSSStyleDeclaration();
        try style.setProperty("transform", "rotate(5deg)", null, frame);
        try other.setAttribute(comptime .wrap("style"), .wrap("transform: rotate(6deg)"), frame);
        try testing.expectEqual(version, frame.page_group.style_version);
        try testing.expectEqual(false, sm.hasDisplayNone(other));

        const reader_style = (try reader.getOrCreateStyle(frame)).asCSSStyleDeclaration();
        try reader_style.setProperty("transform", "rotate(5deg)", null, frame);
        try testing.expectEqual(case.reader_hidden, sm.hasDisplayNone(reader));

        while (body.firstChild()) |child| {
            _ = try body.removeChild(child, frame);
        }
    }
}

test "StyleManager: memo: a [style] compound's other parts are read at the write" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<p>x</p>");
    const p = body.firstChild().?.as(Element);
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent("p:empty[style*=rotate], .a[style*=scale] { display: none }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    try testing.expectEqual(false, sm.hasDisplayNone(p));

    // Neither matches yet: the write keeps the memo, what comes after drops it
    const style = (try p.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    try style.setProperty("transform", "rotate(5deg) scale(2)", null, frame);
    try testing.expectEqual(false, sm.hasDisplayNone(p));
    try p.setAttribute(comptime .wrap("class"), comptime .wrap("a"), frame);
    try testing.expectEqual(true, sm.hasDisplayNone(p));
    try p.setAttribute(comptime .wrap("class"), comptime .wrap("b"), frame);
    try testing.expectEqual(false, sm.hasDisplayNone(p));
    _ = try p.asNode().removeChild(p.asNode().firstChild().?, frame);
    try testing.expectEqual(true, sm.hasDisplayNone(p));
}

test "StyleManager: memo: validity pseudo-classes read only listed attributes" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    // One control per validity path. fill_check panics on any attribute
    // read that pseudoClassAttributes doesn't list.
    try Frame.parse.htmlAsChildren(frame, body,
        \\<form id=f><fieldset>
        \\<input required pattern="\d+" minlength=2 maxlength=4 value=abc>
        \\<input type=email multiple value="a@b, c">
        \\<input type=url value=x>
        \\<input type=number min=1 max=5 step=2 value=4>
        \\<input type=range min=1 max=5>
        \\<input type=date min=2020-01-01 max=2020-12-31 value=2019-01-01>
        \\<input type=time step=60 value=10:00:30>
        \\<input type=month value=2020-01><input type=week value=2020-W01>
        \\<input type=datetime-local value=2020-01-01T00:00>
        \\<input type=checkbox required><input type=radio name=r required>
        \\<input type=file required><input type=hidden required>
        \\<input readonly required><input disabled required>
        \\<input list=l><datalist id=l><option value=1></datalist>
        \\<textarea required minlength=2 maxlength=4>a</textarea>
        \\<select required><option value="">-</option><option>a</option></select>
        \\<select multiple required><option selected>a</option></select>
        \\<button>b</button><button type=reset>r</button><output></output>
        \\</fieldset></form>
        \\<input form=f required>
    );
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(":invalid, :out-of-range { display: none } :valid, :in-range { visibility: hidden }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);

    // Too long and too short only apply once the user edited the value
    const first = (try doc.querySelector(comptime .wrap("input"), frame)).?;
    try first.as(Element.Html.Input).setUserValue("abcde", frame);
    const textarea = (try doc.querySelector(comptime .wrap("textarea"), frame)).?;
    try textarea.as(Element.Html.TextArea).setUserValue("abcde", frame);

    var it: TreeWalker.Full = .init(body, .{});
    while (it.next()) |node| {
        const el = node.is(Element) orelse continue;
        _ = sm.hasDisplayNone(el);
        _ = sm.hasVisibilityHiddenInherited(el);
    }

    // A listed name flips :invalid
    try testing.expectEqual(true, sm.hasDisplayNone(first));
    try first.setAttribute(comptime .wrap("pattern"), comptime .wrap("[a-z]+"), frame);
    try first.setAttribute(comptime .wrap("maxlength"), comptime .wrap("8"), frame);
    try testing.expectEqual(false, sm.hasDisplayNone(first));
}

test "StyleManager: memo: attribute writes no selector reads keep it" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div data-open><p class=a></p></div>");
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent("div:not([data-open]) .a { display: none } :has(> [aria-busy=true]) { visibility: hidden } :disabled { display: none }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const div = body.firstChild().?.as(Element);
    const p = div.asNode().firstChild().?.as(Element);
    try testing.expectEqual(false, sm.hasDisplayNone(p));

    // A foreign element's attribute keeps its case: names match ignoring it
    try testing.expectEqual(false, sm.readsAttribute("viewBox"));
    try testing.expectEqual(true, sm.readsAttribute("Data-Open"));
    try testing.expectEqual(true, sm.readsAttribute("HIDDEN"));

    // Unread names and same-value writes keep the memo
    const version = frame.page_group.style_version;
    try div.setAttribute(comptime .wrap("data-track"), comptime .wrap("1"), frame);
    try div.setAttribute(comptime .wrap("aria-label"), comptime .wrap("x"), frame);
    try div.setAttribute(comptime .wrap("title"), comptime .wrap("x"), frame);
    try div.setAttribute(comptime .wrap("href"), comptime .wrap("/x"), frame);
    try div.removeAttribute(comptime .wrap("data-track"), frame);
    try div.setAttribute(comptime .wrap("data-open"), comptime .wrap(""), frame);
    try testing.expectEqual(version, frame.page_group.style_version);

    // Names read inside :not() and :has() drop it
    try div.removeAttribute(comptime .wrap("data-open"), frame);
    try testing.expectEqual(true, sm.hasDisplayNone(p));
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(div));
    try p.setAttribute(comptime .wrap("aria-busy"), comptime .wrap("true"), frame);
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(div));

    // Names a pseudo-class reads: :disabled reads disabled
    try p.setAttribute(comptime .wrap("disabled"), comptime .wrap(""), frame);
    try testing.expect(frame.page_group.style_version != version);

    // Names the engine reads whatever the rules
    const before = frame.page_group.style_version;
    try div.setAttribute(comptime .wrap("hidden"), comptime .wrap(""), frame);
    try testing.expect(frame.page_group.style_version != before);
    try testing.expectEqual(true, sm.hasDisplayNone(div));
}

test "StyleManager: memo: a tree change drops only what it can reach" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div><p></p></div><section></section>");
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent("p + i { visibility: hidden } :has(> b) { visibility: hidden }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const div = body.firstChild().?;
    const p = div.firstChild().?.as(Element);
    const section = div.nextSibling().?;

    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(p));
    const version = frame.page_group.style_version;
    const layout_version = sm.layoutVersion();
    const cascades = sm.visibility.cascades;

    // An insertion into section keeps p's entry, but moves the layout memos
    const in_section = try doc.createElement("i", null, frame);
    _ = try section.appendChild(in_section.asNode(), frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expect(sm.layoutVersion() != layout_version);
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(p));
    try testing.expectEqual(cascades, sm.visibility.cascades);

    // Appended after p: `+` reads the previous sibling, so only what's
    // appended can change; div and p keep their entries
    const after_p = try doc.createElement("i", null, frame);
    _ = try div.appendChild(after_p.asNode(), frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(after_p));
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(p));
    try testing.expectEqual(cascades + 1, sm.visibility.cascades);

    // Inserted before p: p's previous sibling changed, p goes, div stays
    const before_p = try doc.createElement("i", null, frame);
    _ = try div.insertBefore(before_p.asNode(), p.asNode(), frame);
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(p));
    try testing.expectEqual(cascades + 2, sm.visibility.cascades);
    // A text node isn't a sibling to any selector: nothing changes
    _ = try div.insertBefore(try doc.createTextNode("x"), p.asNode(), frame);
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(p));
    try testing.expectEqual(cascades + 2, sm.visibility.cascades);

    // A removed element inherited from its old ancestors
    _ = try div.removeChild(p.asNode(), frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    const before_read = sm.visibility.cascades;
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(p));
    try testing.expectEqual(before_read + 1, sm.visibility.cascades);

    // A :has() subject moving in reaches the ancestors: everything goes
    const b = try doc.createElement("b", null, frame);
    _ = try section.appendChild(b.asNode(), frame);
    try testing.expect(frame.page_group.style_version != version);
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(in_section));
}

test "StyleManager: memo: form controls and :has() subjects widen a tree change" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<p></p><main><ul><li></li></ul></main><section><form><div></div></form></section>");
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(
        \\.ctl:invalid ~ .msg, :disabled { display: none }
        \\.card:has(> img) { visibility: hidden }
    , frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const p = body.firstChild().?.as(Element);
    const main = p.asNode().nextSibling().?;
    const ul = main.firstChild().?;
    const section = main.nextSibling().?;
    const form = section.firstChild().?;
    var tw = TreeWalker.Full.Elements.init(body, .{});
    while (tw.next()) |el| {
        _ = sm.hasVisibilityHiddenInherited(el);
    }
    try testing.expectEqual(1, sm.has.depth);
    try testing.expectEqual(false, sm.has.unbounded);
    const version = frame.page_group.style_version;

    // A row with a control and an image, outside any form: the image's
    // anchor is the row, which moves with it, so nothing above is touched
    const li = try doc.createElement("li", null, frame);
    try Frame.parse.htmlAsChildren(frame, li.asNode(), "<input class=ctl required><img>");
    _ = try ul.appendChild(li.asNode(), frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expectEqual(true, sm.visibility.memo.contains(p));
    try testing.expectEqual(true, sm.visibility.memo.contains(main.as(Element)));

    // An image on its own: ul anchors on it, so ul's parent's subtree
    const img = try doc.createElement("img", null, frame);
    _ = try ul.appendChild(img.asNode(), frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expectEqual(true, sm.visibility.memo.contains(p));
    try testing.expectEqual(false, sm.visibility.memo.contains(main.as(Element)));

    // A control in a form: the form's parent's subtree
    _ = sm.hasVisibilityHiddenInherited(main.as(Element));
    const input = try doc.createElement("input", null, frame);
    _ = try form.firstChild().?.appendChild(input.asNode(), frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expectEqual(false, sm.visibility.memo.contains(section.as(Element)));
    try testing.expectEqual(true, sm.visibility.memo.contains(p));

    // A radio's group can be anywhere in its form owner: everything
    tw = TreeWalker.Full.Elements.init(body, .{});
    while (tw.next()) |el| {
        _ = sm.hasVisibilityHiddenInherited(el);
    }
    const radio = try doc.createElement("input", null, frame);
    try radio.setAttribute(comptime .wrap("type"), comptime .wrap("radio"), frame);
    _ = try ul.appendChild(radio.asNode(), frame);
    try testing.expect(frame.page_group.style_version != version);
}

test "StyleManager: memo: a class change drops what its selectors reach" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div><p></p></div><section><i></i></section>");
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(
        \\.a { visibility: hidden }
        \\.anc .x, .sib + i, :not(.neg) > b { display: none }
        \\li:nth-child(odd of .of) { display: none }
        \\.h:has(.k > .kk) { display: none }
        \\.hh:has(:is(.ka .kb)) { display: none }
    , frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const div = body.firstChild().?.as(Element);
    const p = div.asNode().firstChild().?.as(Element);
    const section = div.asNode().nextSibling().?.as(Element);
    const i = section.asNode().firstChild().?.as(Element);

    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(p));
    try testing.expectEqual(ClassReach.subtree, sm.class_reach.get("a").?.reach);
    try testing.expectEqual(ClassReach.subtree, sm.class_reach.get("anc").?.reach);
    try testing.expectEqual(ClassReach.subtree, sm.class_reach.get("x").?.reach);
    try testing.expectEqual(ClassReach.parent_subtree, sm.class_reach.get("sib").?.reach);
    try testing.expectEqual(ClassReach.subtree, sm.class_reach.get("neg").?.reach);
    try testing.expectEqual(ClassReach.parent_subtree, sm.class_reach.get("of").?.reach);
    try testing.expectEqual(ClassReach.subtree, sm.class_reach.get("h").?.reach);
    try testing.expectEqual(ClassReach.full, sm.class_reach.get("k").?.reach);
    try testing.expectEqual(ClassReach.full, sm.class_reach.get("kk").?.reach);
    try testing.expectEqual(ClassReach.full, sm.class_reach.get("ka").?.reach);
    try testing.expectEqual(ClassReach.full, sm.class_reach.get("kb").?.reach);
    try testing.expectEqual(null, sm.class_reach.get("hook"));

    _ = sm.hasVisibilityHiddenInherited(i);
    const version = frame.page_group.style_version;
    const layout_version = sm.layoutVersion();
    const cascades = sm.visibility.cascades;

    // No selector names it: nothing moves
    try section.setAttribute(comptime .wrap("class"), comptime .wrap("hook"), frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expectEqual(layout_version, sm.layoutVersion());

    // Its subtree only: p keeps its entry. And only its styles: no box
    // moves with a visibility.
    try section.setAttribute(comptime .wrap("class"), comptime .wrap("hook a"), frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expectEqual(layout_version, sm.layoutVersion());
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(i));
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(p));
    try testing.expectEqual(cascades + 2, sm.visibility.cascades);

    // Reordering the same classes changes nothing
    try section.setAttribute(comptime .wrap("class"), comptime .wrap("a  hook"), frame);
    try testing.expectEqual(cascades + 2, sm.visibility.cascades);

    // In a :has() argument: everything
    try i.setAttribute(comptime .wrap("class"), comptime .wrap("k"), frame);
    try testing.expect(frame.page_group.style_version != version);
}

test "StyleManager: a selector no element can match isn't tracked" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div class='menu live' data-open><p class=item></p><b class=y></b></div>");
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(
        \\.menu:active .item { display: none }
        \\[data-open]:active > .item { display: none }
        \\:is(.menu:active, .menu:visited) ~ p { display: none }
        \\.live:not(:active) .y { display: none }
    , frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const div = body.firstChild().?;
    const item = div.firstChild().?.as(Element);
    const y = item.asNode().nextSibling().?.as(Element);

    try testing.expectEqual(false, sm.hasDisplayNone(item));
    try testing.expectEqual(true, sm.hasDisplayNone(y));

    // Only the last rule is filed, and only what it reads is watched
    try testing.expectEqual(true, sm.visibility.document.parent.isEmpty());
    try testing.expectEqual(0, sm.visibility.document.other_rules.len);
    try testing.expectEqual(null, sm.class_reach.get("menu"));
    try testing.expectEqual(null, sm.class_reach.get("item"));
    try testing.expectEqual(false, sm.attribute_names.contains("data-open"));
    try testing.expectEqual(false, sm.siblings.following.any);
    try testing.expectEqual(ClassReach.subtree, sm.class_reach.get("live").?.reach);
}

test "StyleManager: memo: a focus move drops what :focus and :focus-within reach" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div><span><input></span><p class=a></p></div><section><input><b></b></section><aside><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u></aside>");
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(".a { visibility: hidden }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const div = body.firstChild().?;
    const first = div.firstChild().?.firstChild().?.as(Element);
    const p = div.firstChild().?.nextSibling().?.as(Element);
    const section = div.nextSibling().?;
    const second = section.firstChild().?.as(Element);
    const b = second.asNode().nextSibling().?.as(Element);
    const aside = section.nextSibling().?;
    const u = aside.firstChild().?.as(Element);
    try testing.expectEqual(false, sm.hasDisplayNone(p));
    try testing.expectEqual(null, sm.focus_reach);
    try testing.expectEqual(null, sm.focus_within_reach);

    // Nothing reads focus: a noop
    var version = frame.page_group.style_version;
    try first.focus(frame);
    try testing.expectEqual(first, doc._active_element.?);
    try first.blur(frame);
    try testing.expectEqual(version, frame.page_group.style_version);

    const reading = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try reading.asNode().setTextContent("div:focus-within .a { display: none } input:focus + b { display: none }", frame);
    _ = try body.appendChild(reading.asNode(), frame);
    try testing.expectEqual(false, sm.hasDisplayNone(p));
    try testing.expectEqual(ClassReach.parent_subtree, sm.focus_reach.?);
    try testing.expectEqual(ClassReach.subtree, sm.focus_within_reach.?);

    // From no focus, every ancestor's :focus-within flips
    version = frame.page_group.style_version;
    try first.focus(frame);
    try testing.expect(frame.page_group.style_version != version);
    try testing.expectEqual(true, sm.hasDisplayNone(p));
    try testing.expectEqual(false, sm.hasDisplayNone(b));

    // Between two elements: their sides of the tree, up to <body>
    var child = aside.firstChild();
    while (child) |c| : (child = c.nextSibling()) {
        try testing.expectEqual(false, sm.hasDisplayNone(c.as(Element)));
    }
    version = frame.page_group.style_version;
    try second.focus(frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expectEqual(false, sm.hasDisplayNone(p));
    try testing.expectEqual(true, sm.hasDisplayNone(b));
    try testing.expectEqual(true, sm.visibility.memo.contains(u));

    // Inside :has(), anything can anchor on it
    const anchored = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try anchored.asNode().setTextContent("aside:has(~ section :focus) u { display: none }", frame);
    _ = try body.appendChild(anchored.asNode(), frame);
    try testing.expectEqual(false, sm.hasDisplayNone(u));
    try testing.expectEqual(ClassReach.full, sm.focus_reach.?);
    version = frame.page_group.style_version;
    try first.focus(frame);
    try testing.expect(frame.page_group.style_version != version);
}

test "StyleManager: memo: a tree change reaches every sibling only when one can match" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body,
        \\<ul><li></li><li></li><li></li></ul>
        \\<div><div class=row></div><div class=row></div><div class=row></div><div class=row></div></div>
        \\<p><b class=lead></b><b class=mark></b><i class=row></i></p>
        \\<h1><em class=lead></em><em></em><q></q></h1>
        \\<aside><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u></aside>
    );
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent("li:nth-child(2) { display: none } .mark ~ div.row { display: none } li:nth-last-child(2) { display: none }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const ul = body.firstChild().?;
    const list = ul.nextSibling().?.nextSibling().?;
    const p = list.nextSibling().?.nextSibling().?;
    const li = ul.firstChild().?.as(Element);
    const last_row = list.lastChild().?.as(Element);
    const i = p.lastChild().?.as(Element);
    const q = p.nextSibling().?.nextSibling().?.lastChild().?.as(Element);

    const read = struct {
        fn all(root: *Node, style_manager: *StyleManager) void {
            var tw = TreeWalker.Full.Elements.init(root, .{});
            while (tw.next()) |el| {
                _ = style_manager.hasDisplayNone(el);
            }
        }
    }.all;
    read(body, sm);
    try testing.expectEqual(false, sm.hasDisplayNone(li));
    try testing.expectEqual(false, sm.hasDisplayNone(last_row));

    // :nth-child() by its compound's key, `~` by its left compound's
    const siblings = &sm.siblings;
    try testing.expectEqual(false, siblings.later.any);
    try testing.expectEqual(true, siblings.later.keys.tags.contains(.li));
    try testing.expectEqual(false, siblings.following.any);
    try testing.expectEqual(true, siblings.following.keys.names.contains("mark"));
    try testing.expectEqual(false, siblings.earlier.any);
    try testing.expectEqual(true, siblings.earlier.keys.tags.contains(.li));
    const version = frame.page_group.style_version;

    // Not a .mark, before rows that can't be the <li>: only what's inserted
    var walked = sm.walked;
    _ = try list.insertBefore((try doc.createElement("div", null, frame)).asNode(), list.firstChild(), frame);
    try testing.expectEqual(1, sm.walked - walked);
    try testing.expectEqual(true, sm.visibility.memo.contains(last_row));
    try testing.expectEqual(false, sm.hasDisplayNone(last_row));

    // A .mark: every row after it
    const mark = try doc.createElement("div", null, frame);
    try mark.setAttribute(comptime .wrap("class"), comptime .wrap("mark"), frame);
    _ = try list.insertBefore(mark.asNode(), list.firstChild(), frame);
    try testing.expectEqual(true, sm.hasDisplayNone(last_row));
    mark.remove(frame);
    try testing.expectEqual(false, sm.hasDisplayNone(last_row));

    // Before <li>s: each is one further from the start
    read(body, sm);
    walked = sm.walked;
    _ = try ul.insertBefore((try doc.createElement("li", null, frame)).asNode(), ul.firstChild(), frame);
    try testing.expect(sm.walked - walked >= 4);
    try testing.expectEqual(true, sm.hasDisplayNone(li));

    // ... and after them, from the end
    const last_li = ul.lastChild().?.as(Element);
    try testing.expectEqual(false, sm.hasDisplayNone(last_li));
    _ = try ul.appendChild((try doc.createElement("li", null, frame)).asNode(), frame);
    try testing.expectEqual(true, sm.hasDisplayNone(last_li));
    try testing.expectEqual(version, frame.page_group.style_version);

    // `a:first-child ~ b`: a's match reads its own siblings, so anything
    // entering before it reaches b, past the one sibling :first-child reaches
    const first = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try first.asNode().setTextContent(".lead:first-child ~ q { display: none }", frame);
    _ = try body.appendChild(first.asNode(), frame);
    read(body, sm);
    try testing.expectEqual(true, sm.hasDisplayNone(q));
    try testing.expectEqual(true, siblings.following.any);
    const h1 = q.asNode()._parent.?;
    _ = try h1.insertBefore((try doc.createElement("s", null, frame)).asNode(), h1.firstChild(), frame);
    try testing.expectEqual(false, sm.hasDisplayNone(q));
    first.asNode().as(Element).remove(frame);
    read(body, sm);
    try testing.expectEqual(false, siblings.following.any);

    // `x + a ~ b` too: anything entering between x and a
    const chained = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try chained.asNode().setTextContent(".lead + .mark ~ i.row { display: none }", frame);
    _ = try body.appendChild(chained.asNode(), frame);
    read(body, sm);
    try testing.expectEqual(true, sm.hasDisplayNone(i));
    try testing.expectEqual(true, siblings.following.any);
    _ = try p.insertBefore((try doc.createElement("s", null, frame)).asNode(), p.firstChild().?.nextSibling(), frame);
    try testing.expectEqual(false, sm.hasDisplayNone(i));

    // Inside :not(), the compound isn't the one a sibling has to match
    const negated = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try negated.asNode().setTextContent(":not(b:nth-last-child(2)) > q { display: none }", frame);
    _ = try body.appendChild(negated.asNode(), frame);
    read(body, sm);
    try testing.expectEqual(true, siblings.earlier.any);
}

test "StyleManager: memo: a change under a flex row drops its widths only" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body,
        \\<div class=row><div class=it></div><div class=it></div></div>
        \\<aside><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u></aside>
    );
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(".row { display: flex; width: 100px } .it { width: 80px; height: 10px }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const row = body.firstChild().?;
    const first = row.firstChild().?.as(Element);
    const u = row.nextSibling().?.nextSibling().?.firstChild().?.as(Element);

    // Everything read: the two items shrink to share the row
    _ = try doc.hitTestVertical(0, frame);
    try testing.expectEqual(50, layout.boxWidth(first, frame));
    try testing.expect(sm.layout_memo.getCachedLayout(u, .box_height) != null);
    const version = sm.layoutVersion();

    var walked: [2]usize = undefined;
    for (&walked) |*count| {
        const item = try doc.createElement("div", null, frame);
        try item.setAttribute(comptime .wrap("class"), comptime .wrap("it"), frame);
        const before = sm.walked;
        _ = try row.appendChild(item.asNode(), frame);
        count.* = sm.walked - before;
    }
    // No width was read in between: the row's subtree is walked once
    try testing.expect(walked[0] >= 4);
    try testing.expectEqual(1, walked[1]);

    // The memo is kept, without the widths a fourth item changes
    try testing.expectEqual(version, sm.layoutVersion());
    try testing.expectEqual(version, sm.layout_memo.version);
    try testing.expect(sm.layout_memo.getCachedLayout(u, .box_height) != null);
    try testing.expectEqual(25, layout.boxWidth(first, frame));
}

test "StyleManager: hit bands: a hit test skips the subtrees the point is outside of" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try body.as(Element).setAttribute(comptime .wrap("style"), comptime .wrap("margin: 0"), frame);
    try Frame.parse.htmlAsChildren(frame, body,
        \\<div style="height: 100px"><i style="display: block; height: 10px"></i></div>
        \\<div style="height: 100px"><b style="display: block; position: absolute; top: 10px; height: 20px"></b></div>
        \\<div style="height: 100px" inert><p style="margin: 0; height: 50px"></p></div>
    );
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(".low { position: absolute; top: 340px }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const first = body.firstChild().?.as(Element);
    const i = first.asNode().firstChild().?.as(Element);
    const second = first.asNode().nextSibling().?.nextSibling().?.as(Element);
    const b = second.asNode().firstChild().?.as(Element);
    const third = second.asNode().nextSibling().?.nextSibling().?.as(Element);
    const p = third.asNode().firstChild().?.as(Element);

    // The first walk records, the next ones use what it recorded: a
    // positioned box counts in its ancestors' bands, wherever it sits
    try testing.expectEqual(false, sm.hit_bands.complete);
    try testing.expectEqual(b, (try doc.hitTestVertical(15, frame)).?);
    try testing.expectEqual(true, sm.hit_bands.complete);
    try testing.expectEqual(StyleManager.HitBand{ .lo = 0, .hi = 100 }, sm.getHitBand(first).?);
    try testing.expectEqual(StyleManager.HitBand{ .lo = 10, .hi = 200 }, sm.getHitBand(second).?);
    try testing.expectEqual(StyleManager.HitBand{ .lo = 200, .hi = 300 }, sm.getHitBand(third).?);
    const version = sm.hit_bands.version;
    try testing.expectEqual(b, (try doc.hitTestVertical(15, frame)).?);
    try testing.expectEqual(i, (try doc.hitTestVertical(5, frame)).?);
    try testing.expectEqual(second, (try doc.hitTestVertical(150, frame)).?);
    try testing.expectEqual(body.as(Element), (try doc.hitTestVertical(220, frame)).?);
    try testing.expectEqual(version, sm.hit_bands.version);

    // inert isn't recorded: the boxes under it are
    try third.removeAttribute(comptime .wrap("inert"), frame);
    try testing.expectEqual(p, (try doc.hitTestVertical(220, frame)).?);
    try testing.expectEqual(version, sm.hit_bands.version);

    // Changes that move a box: an inline write, a class, the tree
    try b.setAttribute(comptime .wrap("style"), try String.init(testing.arena_allocator, "display: block; position: absolute; top: 310px; height: 20px", .{}), frame);
    try testing.expectEqual(first, (try doc.hitTestVertical(15, frame)).?);
    try testing.expectEqual(b, (try doc.hitTestVertical(315, frame)).?);
    try i.setAttribute(comptime .wrap("class"), comptime .wrap("low"), frame);
    try testing.expectEqual(first, (try doc.hitTestVertical(5, frame)).?);
    try testing.expectEqual(i, (try doc.hitTestVertical(345, frame)).?);
    i.remove(frame);
    try testing.expect((try doc.hitTestVertical(345, frame)) != i);
    try testing.expectEqual(true, sm.hit_bands.complete);
}

test "StyleManager: hit bands: the same point again doesn't walk" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try body.as(Element).setAttribute(comptime .wrap("style"), comptime .wrap("margin: 0"), frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div style='width: 100px; height: 50px'></div><p style='margin: 0; height: 50px'></p>");
    const div = body.firstChild().?.as(Element);
    const p = body.lastChild().?.as(Element);

    // Recorded, then walked with the bands, then neither
    try testing.expectEqual(div, (try doc.hitTest(10, 10, frame)).?);
    try testing.expectEqual(div, (try doc.hitTest(10, 20, frame)).?);
    try testing.expectEqual(2, sm.hit_walks);
    try testing.expectEqual(div, (try doc.hitTest(10, 20, frame)).?);
    try testing.expectEqual(2, sm.hit_walks);
    // Another axis, another point
    try testing.expectEqual(div, (try doc.hitTestVertical(20, frame)).?);
    try testing.expectEqual(p, (try doc.hitTest(10, 60, frame)).?);
    try testing.expectEqual(4, sm.hit_walks);

    // Writes no version tracks: a transform, inert, any attribute
    try testing.expectEqual(div, (try doc.hitTest(10, 20, frame)).?);
    const version = sm.hit_bands.version;
    const style = (try div.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    try style.setProperty("transform", "translateX(500px)", null, frame);
    try testing.expectEqual(body.as(Element), (try doc.hitTest(10, 20, frame)).?);
    try testing.expectEqual(div, (try doc.hitTest(510, 20, frame)).?);
    try div.setAttribute(comptime .wrap("inert"), comptime .wrap(""), frame);
    try testing.expectEqual(body.as(Element), (try doc.hitTest(510, 20, frame)).?);
    try testing.expectEqual(version, sm.hit_bands.version);
    try testing.expectEqual(8, sm.hit_walks);

    // A box moved: the bands go, and the point with them
    try testing.expectEqual(p, (try doc.hitTest(10, 60, frame)).?);
    try style.setProperty("height", "5px", null, frame);
    try testing.expectEqual(null, try doc.hitTest(10, 60, frame));
}

test "StyleManager: hit bands: a z-index write keeps the layout memo and the bands" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(".under { z-index: -1 }", frame);
    _ = try html.insertBefore(style_el.asNode(), body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div style='position: absolute; top: 0; left: 0; width: 100px; height: 50px'><i></i></div>" ++
        "<p style='width: 100px; height: 50px'></p>");
    const div = body.firstChild().?.as(Element);
    const p = body.lastChild().?.as(Element);

    // A positioned box paints above the flow
    try testing.expectEqual(div, (try doc.hitTest(10, 10, frame)).?);
    try testing.expectEqual(div, (try doc.hitTest(10, 20, frame)).?);
    try testing.expectEqual(true, sm.hit_bands.complete);
    const layout_bumps = sm.layout_bumps;
    const version = sm.hit_bands.version;
    const walks = sm.hit_walks;

    // Below it with a negative z-index, its subtree too
    const style = (try div.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    try style.setProperty("z-index", "-1", null, frame);
    try testing.expectEqual(p, (try doc.hitTest(10, 20, frame)).?);
    try style.setProperty("z-index", "3", null, frame);
    try testing.expectEqual(div, (try doc.hitTest(10, 20, frame)).?);
    try style.setProperty("z-index", "-2", null, frame);
    try testing.expectEqual(p, (try doc.hitTest(10, 20, frame)).?);
    try style.setProperty("z-index", "auto", null, frame);
    try testing.expectEqual(div, (try doc.hitTest(10, 20, frame)).?);
    try style.setProperty("z-index", "-1", null, frame);
    _ = try style.removeProperty("z-index", frame);
    try testing.expectEqual(div, (try doc.hitTest(10, 20, frame)).?);

    // Each write dropped the last hit, and nothing else
    try testing.expectEqual(walks + 5, sm.hit_walks);
    try testing.expectEqual(layout_bumps, sm.layout_bumps);
    try testing.expectEqual(version, sm.hit_bands.version);
    try testing.expectEqual(version, sm.hitVersion());
    try testing.expectEqual(true, sm.hit_bands.complete);

    // Through a rule
    try div.setAttribute(comptime .wrap("class"), comptime .wrap("under"), frame);
    try testing.expectEqual(p, (try doc.hitTest(10, 20, frame)).?);

    // It does nothing on a box that isn't positioned: in the flow, the div
    // comes after the body
    try style.setProperty("position", "static", null, frame);
    try testing.expectEqual(div, (try doc.hitTest(10, 20, frame)).?);
}

test "StyleManager: hit: z-index orders positioned boxes, context by context" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent("div { position: absolute; width: 0; height: 0 } button { position: absolute; left: 0; top: 0; width: 100px; height: 100px }", frame);
    _ = try html.insertBefore(style_el.asNode(), body, frame);
    // #4029: overlapping buttons, each in a zero-size positioned div
    try Frame.parse.htmlAsChildren(frame, body, "<div><button id=cover></button></div><div><button id=under></button></div>");
    const cover_div = body.firstChild().?.as(Element);
    const under_div = body.lastChild().?.as(Element);
    const cover = cover_div.asNode().firstChild().?.as(Element);
    const under = under_div.asNode().firstChild().?.as(Element);
    const cover_style = (try cover.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    const under_style = (try under.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    const parent_style = (try under_div.getOrCreateStyle(frame)).asCSSStyleDeclaration();

    // auto: tree order
    try testing.expectEqual(under, (try doc.hitTest(50, 20, frame)).?);
    // Equal: tree order too
    try cover_style.setProperty("z-index", "2", null, frame);
    try under_style.setProperty("z-index", "2", null, frame);
    try testing.expectEqual(under, (try doc.hitTest(50, 20, frame)).?);
    // Higher wins, even earlier in the tree
    try under_style.setProperty("z-index", "1", null, frame);
    try testing.expectEqual(cover, (try doc.hitTest(50, 20, frame)).?);
    try testing.expectEqual(cover, (try doc.hitTestVertical(20, frame)).?);
    // Unless it can't be hit
    try cover_style.setProperty("pointer-events", "none", null, frame);
    try testing.expectEqual(under, (try doc.hitTest(50, 20, frame)).?);
    _ = try cover_style.removeProperty("pointer-events", frame);

    // A z-index inside another's context only orders that subtree: the
    // parent's 0 is under the cover's 1
    try cover_style.setProperty("z-index", "1", null, frame);
    try under_style.setProperty("z-index", "999", null, frame);
    try parent_style.setProperty("z-index", "0", null, frame);
    try testing.expectEqual(cover, (try doc.hitTest(50, 20, frame)).?);
    // Two contexts on one level: tree order, whatever they hold
    try parent_style.setProperty("z-index", "1", null, frame);
    const cover_parent_style = (try cover_div.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    try cover_parent_style.setProperty("z-index", "1", null, frame);
    try cover_style.setProperty("z-index", "99", null, frame);
    try under_style.setProperty("z-index", "-5", null, frame);
    try testing.expectEqual(under, (try doc.hitTest(50, 20, frame)).?);
    _ = try cover_parent_style.removeProperty("z-index", frame);
    try cover_style.setProperty("z-index", "1", null, frame);
    try under_style.setProperty("z-index", "999", null, frame);
    // auto makes no context
    try parent_style.setProperty("z-index", "auto", null, frame);
    try testing.expectEqual(under, (try doc.hitTest(50, 20, frame)).?);

    // 0 shares auto's level, so tree order. Neither paints below the flow,
    // a negative one does
    try cover_style.setProperty("z-index", "auto", null, frame);
    try under_style.setProperty("z-index", "0", null, frame);
    try testing.expectEqual(under, (try doc.hitTest(50, 20, frame)).?);
    try under_style.setProperty("z-index", "-1", null, frame);
    try testing.expectEqual(cover, (try doc.hitTest(50, 20, frame)).?);
    try cover_style.setProperty("z-index", "-2", null, frame);
    try testing.expectEqual(under, (try doc.hitTest(50, 20, frame)).?);

    // Values past i32 clamp, and then tie
    try cover_style.setProperty("z-index", "99999999999", null, frame);
    try under_style.setProperty("z-index", "2147483647", null, frame);
    try testing.expectEqual(under, (try doc.hitTest(50, 20, frame)).?);
    try cover_style.setProperty("z-index", "+99999999999999999999999", null, frame);
    try testing.expectEqual(under, (try doc.hitTest(50, 20, frame)).?);
}

test "StyleManager: hit: z-index orders boxes inside a stacking context" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(
        \\#modal { position: absolute; left: 0; top: 0; width: 200px; height: 200px; z-index: 1000 }
        \\#modal div { width: 100px; height: 100px }
        \\.abs { position: absolute; left: 0; top: 0 }
        \\#page { width: 300px; height: 300px }
    , frame);
    _ = try html.insertBefore(style_el.asNode(), body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div id=modal><div id=b class=abs></div><div id=c class=abs></div><div id=footer></div></div><div id=page></div>");
    const modal = body.firstChild().?.as(Element);
    const b = modal.asNode().firstChild().?.as(Element);
    const c = b.asNode().nextSibling().?.as(Element);
    const footer = modal.asNode().lastChild().?.as(Element);
    const b_style = (try b.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    const c_style = (try c.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    const modal_style = (try modal.getOrCreateStyle(frame)).asCSSStyleDeclaration();

    // The modal, over the later page, holds them all
    try testing.expectEqual(c, (try doc.hitTest(50, 20, frame)).?);
    try testing.expectEqual(modal, (try doc.hitTest(150, 150, frame)).?);

    // In it, the higher z-index wins, even earlier in the tree
    try b_style.setProperty("z-index", "15", null, frame);
    try c_style.setProperty("z-index", "10", null, frame);
    try testing.expectEqual(b, (try doc.hitTest(50, 20, frame)).?);
    try c_style.setProperty("z-index", "20", null, frame);
    try testing.expectEqual(c, (try doc.hitTest(50, 20, frame)).?);

    // A positioned box paints over the in-flow one after it (the absolute
    // ones take no room, so the footer is under them)
    _ = try b_style.removeProperty("z-index", frame);
    _ = try c_style.removeProperty("z-index", frame);
    try testing.expectEqual(c, (try doc.hitTest(50, 20, frame)).?);
    // Below it with a negative z-index, but still over the modal's own box
    // and the page under the modal
    try b_style.setProperty("z-index", "-1", null, frame);
    try c_style.setProperty("z-index", "-1", null, frame);
    try testing.expectEqual(footer, (try doc.hitTest(50, 20, frame)).?);
    try (try footer.getOrCreateStyle(frame)).asCSSStyleDeclaration().setProperty("display", "none", null, frame);
    try testing.expectEqual(c, (try doc.hitTest(50, 20, frame)).?);

    // Without a z-index, the modal makes no context: the negative ones go
    // below the flow, under the page and the modal, which paints above it
    try modal_style.setProperty("z-index", "auto", null, frame);
    try testing.expectEqual(modal, (try doc.hitTest(50, 20, frame)).?);
}

test "StyleManager: hit: z-index from a rule" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent("p { position: absolute; top: 0; width: 100px; height: 100px } .top { z-index: 5 }", frame);
    _ = try html.insertBefore(style_el.asNode(), body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<p class=top></p><p></p>");
    const top = body.firstChild().?.as(Element);
    const later = body.lastChild().?.as(Element);

    try testing.expectEqual(top, (try doc.hitTest(50, 20, frame)).?);
    try testing.expectEqual(true, frame._style_manager.z_index_rules);
    try top.setAttribute(comptime .wrap("class"), comptime .wrap(""), frame);
    try testing.expectEqual(later, (try doc.hitTest(50, 20, frame)).?);
    try later.setAttribute(comptime .wrap("class"), comptime .wrap("top"), frame);
    try testing.expectEqual(later, (try doc.hitTest(50, 20, frame)).?);

    // An inline value that isn't an integer is dropped: the rule's 5 stays
    try top.setAttribute(comptime .wrap("class"), comptime .wrap("top"), frame);
    try later.setAttribute(comptime .wrap("class"), comptime .wrap(""), frame);
    const style = (try top.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    for ([_][]const u8{ "1_0", "+", "1.5", "0x1", "-" }) |invalid| {
        try style.setProperty("z-index", invalid, null, frame);
        try testing.expectEqual(top, (try doc.hitTest(50, 20, frame)).?);
    }
    // unset is auto
    try style.setProperty("z-index", "unset", null, frame);
    try testing.expectEqual(later, (try doc.hitTest(50, 20, frame)).?);
}

test "StyleManager: hit bands: a class no rule moves a box with keeps the layout memo and the bands" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try body.as(Element).setAttribute(comptime .wrap("style"), comptime .wrap("margin: 0"), frame);
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(".off { pointer-events: none; opacity: 0.5 } .gone { visibility: hidden } .gone i { z-index: 2 }" ++
        " .down { position: relative; top: 30px } .tall { height: 80px !important } .mixed { opacity: 0 } p.mixed { width: 40px }", frame);
    _ = try html.insertBefore(style_el.asNode(), body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div style='width: 100px; height: 50px'><i></i></div>" ++
        "<p style='margin: 0; width: 100px; height: 50px'></p>");
    const div = body.firstChild().?.as(Element);
    const p = body.lastChild().?.as(Element);
    const class: String = comptime .wrap("class");

    try testing.expectEqual(div, (try doc.hitTest(10, 10, frame)).?);
    try testing.expectEqual(p, (try doc.hitTest(10, 60, frame)).?);
    try testing.expectEqual(true, sm.hit_bands.complete);
    const layout_bumps = sm.layout_bumps;
    const version = sm.hitVersion();
    const entries = sm.layout_memo.map.count();

    try testing.expectEqual(BoxReach.none, sm.class_reach.get("off").?.boxes);
    try testing.expectEqual(BoxReach.none, sm.class_reach.get("gone").?.boxes);
    try testing.expectEqual(BoxReach.layout, sm.class_reach.get("down").?.boxes);
    try testing.expectEqual(BoxReach.layout, sm.class_reach.get("tall").?.boxes);
    // every rule it's in counts
    try testing.expectEqual(BoxReach.layout, sm.class_reach.get("mixed").?.boxes);

    // The styles go, so the hit sees them: the boxes stay
    try div.setAttribute(class, comptime .wrap("off"), frame);
    try testing.expectEqual(body.as(Element), (try doc.hitTest(10, 10, frame)).?);
    try div.setAttribute(class, comptime .wrap("gone"), frame);
    try testing.expectEqual(body.as(Element), (try doc.hitTest(10, 10, frame)).?);
    try div.setAttribute(class, comptime .wrap(""), frame);
    try testing.expectEqual(div, (try doc.hitTest(10, 10, frame)).?);
    try testing.expectEqual(p, (try doc.hitTest(10, 60, frame)).?);

    try testing.expectEqual(layout_bumps, sm.layout_bumps);
    try testing.expectEqual(version, sm.hitVersion());
    try testing.expectEqual(version, sm.hit_bands.version);
    try testing.expectEqual(true, sm.hit_bands.complete);
    try testing.expectEqual(entries, sm.layout_memo.map.count());

    // One that moves a box right after one that doesn't, nothing read between
    try div.setAttribute(class, comptime .wrap("off"), frame);
    try div.setAttribute(class, comptime .wrap("tall"), frame);
    try testing.expectEqual(div, (try doc.hitTest(10, 60, frame)).?);
    try testing.expectEqual(p, (try doc.hitTest(10, 90, frame)).?);
    try testing.expect(version != sm.hitVersion());

    try div.setAttribute(class, comptime .wrap("down"), frame);
    try testing.expectEqual(div, (try doc.hitTest(10, 70, frame)).?);
}

test "StyleManager: memo: a class change keeps what its values didn't change" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try body.as(Element).setAttribute(comptime .wrap("style"), comptime .wrap("margin: 0"), frame);
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(".a { height: 50px } .b { height: 50px } .flat { margin-top: 0 } .c { height: 60px }" ++
        " .w { height: 60px; width: 40px } .faded { opacity: 0 } .k i { height: 5px }", frame);
    _ = try html.insertBefore(style_el.asNode(), body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div class=a><i></i></div><p style='margin: 0'></p>");
    const div = body.firstChild().?.as(Element);
    const p = body.lastChild().?.as(Element);
    const class: String = comptime .wrap("class");

    try testing.expectEqual(50, layout.boxHeight(div, frame));
    try testing.expectEqual(50, layout.boxTop(p, frame));
    const width = layout.boxWidth(div, frame);
    const layout_bumps = sm.layout_bumps;
    const version = sm.hitVersion();
    const entries = sm.layout_memo.map.count();

    // Another rule, the same values: nothing goes
    try div.setAttribute(class, comptime .wrap("b"), frame);
    // A declared margin-top: 0 is the initial value
    try div.setAttribute(class, comptime .wrap("b flat"), frame);
    // Only an opacity: a hit reads it
    try div.setAttribute(class, comptime .wrap("b faded"), frame);
    try testing.expectEqual(true, sm.isHidden(div, .{ .check_opacity = true }));
    try div.setAttribute(class, comptime .wrap("b"), frame);
    try testing.expectEqual(layout_bumps, sm.layout_bumps);
    try testing.expectEqual(version, sm.hitVersion());
    try testing.expectEqual(entries, sm.layout_memo.map.count());
    try testing.expectEqual(@as(?f64, width), sm.layout_memo.getCachedLayout(div, .box_width));
    try testing.expectEqual(@as(?f64, 50), sm.layout_memo.getCachedLayout(div, .box_height));

    // A height: the widths stay, what follows moves
    try div.setAttribute(class, comptime .wrap("c"), frame);
    try testing.expectEqual(layout_bumps, sm.layout_bumps);
    try testing.expectEqual(@as(?f64, width), sm.layout_memo.getCachedLayout(div, .box_width));
    try testing.expectEqual(60, layout.boxHeight(div, frame));
    try testing.expectEqual(60, layout.boxTop(p, frame));

    // A width moves the box
    try div.setAttribute(class, comptime .wrap("w"), frame);
    try testing.expectEqual(40, layout.boxWidth(div, frame));

    // A class in a compound left of the subject: what's under it can change
    try testing.expectEqual(false, sm.class_reach.get("k").?.own_values);
    try div.setAttribute(class, comptime .wrap("w k"), frame);
    try testing.expectEqual(5, layout.boxHeight(div.asNode().firstChild().?.as(Element), frame));
}

test "StyleManager: a viewport change drops the layout" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;
    const browser = frame.page.session.browser;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try body.as(Element).setAttribute(comptime .wrap("style"), comptime .wrap("margin: 0"), frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div style='height: 50vh'></div><p style='margin: 0; height: 10px'></p>");
    const p = body.lastChild().?.as(Element);

    browser.setViewportOverride(.{ .width = 400, .height = 800, .scale = 1 });
    defer browser.setViewportOverride(null);
    try testing.expectEqual(400, layout.boxTop(p, frame));
    try testing.expectEqual(410, doc.extent().height);
    try testing.expectEqual(p, (try doc.hitTestVertical(405, frame)).?);
    try testing.expectEqual(true, sm.hit_bands.complete);

    browser.setViewportOverride(.{ .width = 400, .height = 200, .scale = 1 });
    try testing.expectEqual(100, layout.boxTop(p, frame));
    try testing.expectEqual(110, doc.extent().height);
    try testing.expectEqual(p, (try doc.hitTestVertical(105, frame)).?);
}

test "StyleManager: a viewport change applies the @media rules it now matches" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;
    const browser = frame.page.session.browser;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div class=\"wide\"></div><div class=\"narrow\"></div><div class=\"sheet\"></div><div class=\"other\"></div>");
    const wide = body.firstChild().?.as(Element);
    const narrow = wide.asNode().nextSibling().?.as(Element);
    const sheet = narrow.asNode().nextSibling().?.as(Element);
    const other = sheet.asNode().nextSibling().?.as(Element);

    const style = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style.asNode().setTextContent("@media (max-width: 600px) { .wide { display: none } } @media (min-width: 601px) { .narrow { display: none } } @media print { .other { display: none } }", frame);
    _ = try body.appendChild(style.asNode(), frame);
    // A sheet that applies only while its media attribute matches
    const scoped = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try scoped.asElement().setAttribute(comptime .wrap("media"), .wrap("(max-width: 600px)"), frame);
    try scoped.asNode().setTextContent(".sheet { display: none }", frame);
    _ = try body.appendChild(scoped.asNode(), frame);

    browser.setViewportOverride(.{ .width = 1000, .height = 800, .scale = 1 });
    defer browser.setViewportOverride(null);
    try testing.expectEqual(false, sm.isHidden(wide, .{}));
    try testing.expectEqual(true, sm.isHidden(narrow, .{}));
    try testing.expectEqual(false, sm.isHidden(sheet, .{}));

    browser.setViewportOverride(.{ .width = 500, .height = 800, .scale = 1 });
    try testing.expectEqual(true, sm.isHidden(wide, .{}));
    try testing.expectEqual(false, sm.isHidden(narrow, .{}));
    try testing.expectEqual(true, sm.isHidden(sheet, .{}));
    try testing.expectEqual(false, sm.isHidden(other, .{}));

    // A change no query notices keeps the rules
    browser.setViewportOverride(.{ .width = 400, .height = 300, .scale = 1 });
    try testing.expectEqual(false, sm.dirty);
    try testing.expectEqual(true, sm.isHidden(wide, .{}));

    browser.setViewportOverride(.{ .width = 1000, .height = 800, .scale = 1 });
    try testing.expectEqual(false, sm.isHidden(wide, .{}));
    try testing.expectEqual(true, sm.isHidden(narrow, .{}));
    try testing.expectEqual(false, sm.isHidden(sheet, .{}));
}

test "StyleManager: a box sized by its insets follows the viewport" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const browser = frame.page.session.browser;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div style='position: fixed; top: 10px; bottom: 20px'></div>");
    const overlay = body.firstChild().?.as(Element);

    browser.setViewportOverride(.{ .width = 400, .height = 800, .scale = 1 });
    defer browser.setViewportOverride(null);
    try testing.expectEqual(770, layout.boxHeight(overlay, frame));
    try testing.expectEqual(770, layout.boxHeight(overlay, frame));

    browser.setViewportOverride(.{ .width = 400, .height = 200, .scale = 1 });
    try testing.expectEqual(170, layout.boxHeight(overlay, frame));
}

test "StyleManager: a box pinned on both sides follows its inline insets" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div style='position: relative; width: 400px'><div style='position: absolute; left: 0; right: 0'></div></div>");
    const box = body.firstChild().?.firstChild().?.as(Element);
    const style = (try box.getOrCreateStyle(frame)).asCSSStyleDeclaration();

    try testing.expectEqual(400, layout.boxWidth(box, frame));
    try style.setProperty("left", "100px", null, frame);
    try testing.expectEqual(300, layout.boxWidth(box, frame));

    // Unpinned: it shrinks to its content, and a left then only moves it
    try style.setProperty("right", "auto", null, frame);
    const shrunk = layout.boxWidth(box, frame);
    try testing.expect(shrunk < 300);
    try style.setProperty("left", "50px", null, frame);
    try testing.expectEqual(@as(?f64, shrunk), sm.layout_memo.getCachedLayout(box, .box_width));
    try testing.expectEqual(shrunk, layout.boxWidth(box, frame));
}

test "StyleManager: the root's width follows the viewport" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const browser = frame.page.session.browser;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div><p style='width: 50%'></p></div>");
    const div = body.firstChild().?.as(Element);
    const p = div.asNode().firstChild().?.as(Element);

    // Less body's 8px margins
    try testing.expectEqual(1904, layout.boxWidth(body.as(Element), frame));

    browser.setViewportOverride(.{ .width = 400, .height = 800, .scale = 1 });
    defer browser.setViewportOverride(null);
    try testing.expectEqual(400, layout.boxWidth(html.as(Element), frame));
    try testing.expectEqual(384, layout.boxWidth(body.as(Element), frame));
    try testing.expectEqual(384, layout.boxWidth(div, frame));
    try testing.expectEqual(192, layout.boxWidth(p, frame));

    browser.setViewportOverride(.{ .width = 300, .height = 800, .scale = 1 });
    try testing.expectEqual(284, layout.boxWidth(body.as(Element), frame));
    try testing.expectEqual(142, layout.boxWidth(p, frame));
}

test "StyleManager: hit bands: a scoped change drops them" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body,
        \\<div style="height: 400px"><section><input></section><section class=s><input><p class=a></p></section><p class=a></p></div>
        \\<aside><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u></aside>
    );
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(".a { height: 20px } .tall { height: 60px } .s:focus-within > .a { height: 50px }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const box = body.firstChild().?;
    const first = box.firstChild().?;
    const second = first.nextSibling().?;
    const last = second.nextSibling().?.as(Element);
    try first.firstChild().?.as(Element).focus(frame);

    const steps = [_]enum { insert, class, focus }{ .insert, .class, .focus };
    for (steps) |step| {
        // Recorded, with last where it is now
        const before = layout.boxTop(last, frame);
        try testing.expectEqual(last, (try doc.hitTestVertical(before + 1, frame)).?);
        try testing.expectEqual(true, sm.hit_bands.complete);
        const style_version = frame.page_group.style_version;

        switch (step) {
            .insert => {
                const p = try doc.createElement("p", null, frame);
                try p.setAttribute(comptime .wrap("class"), comptime .wrap("a"), frame);
                _ = try box.insertBefore(p.asNode(), first, frame);
            },
            .class => try box.firstChild().?.as(Element).setAttribute(comptime .wrap("class"), comptime .wrap("a tall"), frame),
            .focus => try second.firstChild().?.as(Element).focus(frame),
        }

        // Scoped: the styles around it are kept
        try testing.expectEqual(style_version, frame.page_group.style_version);
        const after = layout.boxTop(last, frame);
        try testing.expect(after >= before + 20);
        try testing.expectEqual(last, (try doc.hitTestVertical(after + 1, frame)).?);
    }
}

test "StyleManager: memo: a class that is only an ancestor's drops the subjects under it" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body,
        \\<main><section><p class=fb></p><b></b><span></span></section><section><p class=fb><i></i></p><b></b></section></main>
        \\<aside><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u><u></u></aside>
    );
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(
        \\.val .fb { display: none }
        \\.own { display: none }
        \\[class*=zz] span { display: none }
        \\.sib ~ section b { display: none }
        \\.mix .fb { display: none } .mix { display: none }
        \\.mixed { display: none } .mixed .fb { display: none }
        \\p:is(.pick) { display: none }
    , frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const main = body.firstChild().?.as(Element);
    const first = main.asNode().firstChild().?.as(Element);
    const second = main.asNode().lastChild().?.as(Element);
    const fb = first.asNode().firstChild().?.as(Element);
    const b = fb.asNode().nextSibling().?.as(Element);
    const span = b.asNode().nextSibling().?.as(Element);
    const second_fb = second.asNode().firstChild().?.as(Element);
    const second_b = second.asNode().lastChild().?.as(Element);

    const read = struct {
        fn all(root: *Node, style_manager: *StyleManager) void {
            var tw = TreeWalker.Full.Elements.init(root, .{});
            while (tw.next()) |el| {
                _ = style_manager.hasDisplayNone(el);
            }
        }
    }.all;
    read(body, sm);
    try testing.expectEqual(false, sm.hasDisplayNone(fb));

    // Only a class no subject carries narrows to the subjects
    const any = ClassUse.any_subject;
    try testing.expect(sm.class_reach.get("val").?.subjects != any);
    try testing.expect(sm.class_reach.get("sib").?.subjects != any);
    try testing.expect(sm.class_attribute.?.subjects != any);
    try testing.expectEqual(any, sm.class_reach.get("own").?.subjects);
    try testing.expectEqual(any, sm.class_reach.get("fb").?.subjects);
    try testing.expectEqual(any, sm.class_reach.get("mix").?.subjects);
    try testing.expectEqual(any, sm.class_reach.get("mixed").?.subjects);
    // ... inside :is() too, on the subject
    try testing.expectEqual(any, sm.class_reach.get("pick").?.subjects);
    const version = frame.page_group.style_version;

    // The two .fb and what's in them, not the rest of <main>
    var walked = sm.walked;
    try main.setAttribute(comptime .wrap("class"), comptime .wrap("val"), frame);
    try testing.expectEqual(3, sm.walked - walked);
    try testing.expectEqual(true, sm.visibility.memo.contains(b));
    try testing.expectEqual(true, sm.hasDisplayNone(fb));
    try testing.expectEqual(true, sm.hasDisplayNone(second_fb));

    // A class no selector knows, in a string every [class...] matches as
    // before: nothing
    read(body, sm);
    walked = sm.walked;
    try main.setAttribute(comptime .wrap("class"), comptime .wrap("val other"), frame);
    try testing.expectEqual(0, sm.walked - walked);

    // ... and one it matches now: its subjects
    try main.setAttribute(comptime .wrap("class"), comptime .wrap("val zzz"), frame);
    try testing.expectEqual(1, sm.walked - walked);
    try testing.expectEqual(true, sm.hasDisplayNone(span));

    // From a sibling: the subjects under the parent
    read(body, sm);
    walked = sm.walked;
    try first.setAttribute(comptime .wrap("class"), comptime .wrap("sib"), frame);
    try testing.expectEqual(2, sm.walked - walked);
    try testing.expectEqual(false, sm.hasDisplayNone(b));
    try testing.expectEqual(true, sm.hasDisplayNone(second_b));

    // The element's own: everything that inherits from it
    read(body, sm);
    walked = sm.walked;
    try second.setAttribute(comptime .wrap("class"), comptime .wrap("own"), frame);
    try testing.expectEqual(4, sm.walked - walked);
    try testing.expectEqual(true, sm.hasDisplayNone(second));
    try testing.expectEqual(version, frame.page_group.style_version);
}

test "StyleManager: memo: a class attribute selector repeated is listed once" {
    const arena = testing.arena_allocator;
    for ([_]bool{ true, false }) |repeated| {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        const sm = &frame._style_manager;

        const doc = frame.document;
        const html = (try doc.createElement("html", null, frame)).asNode();
        _ = try doc.asNode().appendChild(html, frame);
        const body = (try doc.createElement("body", null, frame)).asNode();
        _ = try html.appendChild(body, frame);
        try Frame.parse.htmlAsChildren(frame, body, "<div class=a><p></p></div>");
        const div = body.firstChild().?.as(Element);

        // Like Tailwind Typography's .prose rules, or as many different ones
        var sheet: std.ArrayList(u8) = .empty;
        for (0..300) |i| {
            if (repeated) {
                try sheet.print(arena, ".r{d} :not([class~=not-prose]) {{ display: none }}\n", .{i});
            } else {
                try sheet.print(arena, ".r{d} :not([class~=not-prose{d}]) {{ display: none }}\n", .{ i, i });
            }
        }
        const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
        try style_el.asNode().setTextContent(sheet.items, frame);
        _ = try body.appendChild(style_el.asNode(), frame);
        try testing.expectEqual(false, sm.hasDisplayNone(div));

        try testing.expectEqual(!repeated, sm.class_attribute_unlisted);
        try testing.expectEqual(@as(usize, if (repeated) 1 else max_class_attribute_selectors), sm.class_attribute_selectors.items.len);
        // A class none of them reads: listed, it matches each as before
        try testing.expectEqual(!repeated, sm.classAttributeMatchChanged(div, "a", "b"));
        try testing.expectEqual(true, sm.classAttributeMatchChanged(div, "a", "a not-prose"));
    }
}

test "StyleManager: memo: a class attribute selector reaches where it sits" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div><p></p></div><main><section></section><i></i></main>");
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent("[class] + i { visibility: hidden }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const div = body.firstChild().?.as(Element);
    const p = div.asNode().firstChild().?.as(Element);
    const main = div.asNode().nextSibling().?;
    const section = main.firstChild().?.as(Element);
    const i = section.asNode().nextSibling().?.as(Element);
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(i));
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(p));
    // More cached than the walk visits, or dropping costs more than a reset
    _ = sm.hasVisibilityHiddenInherited(section);
    try testing.expectEqual(ClassReach.parent_subtree, sm.class_attribute.?.reach);
    const version = frame.page_group.style_version;

    // Present but empty is a change for [class]: i, a later sibling, sees it
    try section.setAttribute(comptime .wrap("class"), comptime .wrap(""), frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(i));
    try testing.expectEqual(true, sm.visibility.memo.contains(p));
    try section.removeAttribute(comptime .wrap("class"), frame);
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(i));
}

test "StyleManager: memo: changes in a detached tree keep it" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<p></p>");
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(".x i { visibility: hidden } [data-off] { display: none }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const p = body.firstChild().?.as(Element);
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(p));
    const version = frame.page_group.style_version;
    const layout_version = sm.layoutVersion();
    sm.layout_memo.setCacheLayout(p, .box_width, 10);

    // A component built off-DOM: attributes, children, text, inline style,
    // innerHTML
    const card = try doc.createElement("div", null, frame);
    try card.setAttribute(comptime .wrap("class"), comptime .wrap("x"), frame);
    const i = try doc.createElement("i", null, frame);
    _ = try card.asNode().appendChild(i.asNode(), frame);
    try i.asNode().setTextContent("text", frame);
    const style = (try i.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    try style.setProperty("width", "10px", null, frame);
    const extra = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, extra.asNode(), "<b data-off></b>");
    _ = try card.asNode().appendChild(extra.asNode(), frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expectEqual(layout_version, sm.layoutVersion());

    // Once a detached element is read, a change in its tree drops that
    // tree's entries, and only those
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(i));
    try testing.expectEqual(true, sm.visibility.memo.contains(i));
    sm.layout_memo.setCacheLayout(i, .box_width, 50);
    try card.removeAttribute(comptime .wrap("class"), frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expectEqual(layout_version, sm.layoutVersion());
    try testing.expectEqual(false, sm.visibility.memo.contains(i));
    try testing.expectEqual(false, sm.visibility.memo.contains(card));
    try testing.expectEqual(true, sm.visibility.memo.contains(p));
    try testing.expectEqual(null, sm.layout_memo.getCachedLayout(i, .box_width));
    try testing.expectEqual(@as(?f64, 10), sm.layout_memo.getCachedLayout(p, .box_width));
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(i));

    // Taken out of its detached tree, it no longer inherits from it
    try card.setAttribute(comptime .wrap("class"), comptime .wrap("x"), frame);
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(i));
    _ = try card.asNode().removeChild(i.asNode(), frame);
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(i));
    _ = try card.asNode().insertBefore(i.asNode(), card.asNode().firstChild(), frame);
    try testing.expectEqual(version, frame.page_group.style_version);

    // Inserted, it's read from the cascade again
    _ = try body.appendChild(card.asNode(), frame);
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(i));
    try testing.expectEqual(true, sm.visibility.memo.contains(i));
    try testing.expectEqual(true, sm.hasDisplayNone(extra.asNode().firstChild().?.as(Element)));
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(p));

    // Removed, its entries go with it
    _ = try body.removeChild(card.asNode(), frame);
    try testing.expectEqual(false, sm.visibility.memo.contains(i));
}

test "StyleManager: memo: a style attribute write drops what its declarations reach" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div><p></p></div>");
    const div = body.firstChild().?.as(Element);
    const p = div.asNode().firstChild().?.as(Element);
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(p));
    _ = sm.geometryProps(div);
    const version = frame.page_group.style_version;
    var layout_version = sm.layoutVersion();

    // No memo reads a custom property or a transform
    try div.setAttribute(comptime .wrap("style"), .wrap("--x: 1; transform: translateX(3px)"), frame);
    try testing.expectEqual(layout_version, sm.layoutVersion());
    try testing.expectEqual(true, sm.geometry.memo.contains(div));

    // A width: the element's geometry and the layout, not visibility
    try div.setAttribute(comptime .wrap("style"), .wrap("--x: 1; transform: translateX(3px); width: 10px"), frame);
    try testing.expectEqual(false, sm.geometry.memo.contains(div));
    try testing.expect(sm.layoutVersion() != layout_version);
    try testing.expectEqual(true, sm.visibility.memo.contains(p));

    // The same width, written differently: only the custom property changed
    _ = sm.geometryProps(div);
    layout_version = sm.layoutVersion();
    try div.setAttribute(comptime .wrap("style"), .wrap("WIDTH:10px ; --x: 2; transform: translateX(3px)"), frame);
    try testing.expectEqual(layout_version, sm.layoutVersion());
    try testing.expectEqual(true, sm.geometry.memo.contains(div));

    // A shorthand and its longhand, reordered: same declarations, but they
    // fold by position
    try div.setAttribute(comptime .wrap("style"), .wrap("margin: 0; margin-left: 50px"), frame);
    _ = sm.geometryProps(div);
    layout_version = sm.layoutVersion();
    try div.setAttribute(comptime .wrap("style"), .wrap("margin-left: 50px; margin: 0"), frame);
    try testing.expectEqual(false, sm.geometry.memo.contains(div));
    try testing.expect(sm.layoutVersion() != layout_version);

    // Visibility is inherited: the element's subtree goes
    try div.setAttribute(comptime .wrap("style"), .wrap("visibility: hidden"), frame);
    try testing.expectEqual(false, sm.visibility.memo.contains(p));
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(p));
    try div.removeAttribute(comptime .wrap("style"), frame);
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(p));
    try testing.expectEqual(version, frame.page_group.style_version);
}

test "StyleManager: memo: :first-child alone reaches the next element" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<ul><li></li><li></li></ul><p></p>");
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent("li:first-child { visibility: hidden }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const ul = body.firstChild().?;
    const first = ul.firstChild().?.as(Element);
    const second = first.asNode().nextSibling().?.as(Element);
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(first));
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(second));
    try testing.expectEqual(SiblingReads{ .next = 1 }, sm.siblings);

    const version = frame.page_group.style_version;
    const li = try doc.createElement("li", null, frame);
    _ = try ul.insertBefore(li.asNode(), first.asNode(), frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(first));
    // only the next one: second kept its entry
    try testing.expectEqual(true, sm.visibility.memo.contains(second));
}

test "StyleManager: siblingsReachDescendants" {
    const arena = testing.arena_allocator;
    const cases = [_]struct { []const u8, bool }{
        .{ ".row:first-child", false },
        .{ ".list > .row:first-child", false },
        .{ ".a + .b", false },
        .{ ":first-child + b + u", false },
        .{ ".x > :not(:last-child)", false },
        .{ ".a .b", false },
        .{ ".row:first-child .title", true },
        .{ ".row:last-child > .title", true },
        .{ ".a + .b .c", true },
        .{ ".a ~ .b > .c", true },
        .{ ":is(.a:first-child .b)", true },
        .{ ".x:not(.a + .b .c)", true },
        .{ ".x:has(> :first-child)", true },
        .{ ".x:has(> .y)", false },
    };
    for (cases) |case| {
        const selectors = try SelectorParser.parseList(arena, case[0]);
        try testing.expectEqual(case[1], siblingsReachDescendants(selectors[0]));
    }
}

test "StyleManager: memo: a sibling's own match changing keeps the styles under it" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try body.as(Element).setAttribute(comptime .wrap("style"), comptime .wrap("margin: 0"), frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div><p><i></i></p><p><i></i></p></div>");
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent("p:first-child { margin-top: 5px } i { width: 7px }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const div = body.firstChild().?;
    const first = div.firstChild().?.as(Element);
    const inner = first.asNode().firstChild().?.as(Element);
    try sm.rebuildIfDirty();
    try testing.expectEqual(Length{ .value = 5, .unit = .px }, sm.geometryProps(first).margin_top);
    try testing.expectEqual(Length{ .value = 7, .unit = .px }, sm.geometryProps(inner).width);
    try testing.expectEqual(SiblingReads{ .next = 1 }, sm.siblings);

    const version = frame.page_group.style_version;
    const p = try doc.createElement("p", null, frame);
    _ = try div.insertBefore(p.asNode(), first.asNode(), frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expectEqual(false, sm.geometry.memo.contains(first));
    try testing.expectEqual(true, sm.geometry.memo.contains(inner));
    // The UA's, now that the rule doesn't match
    try testing.expectEqual(Length{ .value = 1, .unit = .em }, sm.geometryProps(first).margin_top);

    // A match under the sibling reads across the gap: its subtree goes
    try style_el.asNode().setTextContent("p:first-child i { width: 7px }", frame);
    try sm.rebuildIfDirty();
    try testing.expectEqual(Length{}, sm.geometryProps(inner).width);
    try testing.expectEqual(SiblingReads{ .next = 1, .next_subtrees = 1 }, sm.siblings);
    // past what's cached, dropping would cost more than starting over
    for ([_]*Node{ html, body, div, p.asNode() }) |node| {
        _ = sm.geometryProps(node.as(Element));
    }
    const rebuilt = frame.page_group.style_version;
    _ = try div.removeChild(p.asNode(), frame);
    try testing.expectEqual(rebuilt, frame.page_group.style_version);
    try testing.expectEqual(false, sm.geometry.memo.contains(inner));
    try testing.expectEqual(Length{ .value = 7, .unit = .px }, sm.geometryProps(inner).width);
}

test "StyleManager: memo: a `+` chain reaches a sibling per hop" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div><i></i><b></b><u></u><s></s></div>");
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent("i + b + u { visibility: hidden }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const div = body.firstChild().?;
    const b = div.firstChild().?.nextSibling().?;
    const u = b.nextSibling().?.as(Element);
    const s = u.asNode().nextSibling().?.as(Element);
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(u));
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(s));
    try testing.expectEqual(SiblingReads{ .next = 2 }, sm.siblings);

    const version = frame.page_group.style_version;
    const span = try doc.createElement("span", null, frame);
    _ = try div.insertBefore(span.asNode(), b, frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    // two hops from the gap: u's entry went, s kept its own
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(u));
    try testing.expectEqual(true, sm.visibility.memo.contains(s));

    // :first-child counts as a hop
    try style_el.asNode().setTextContent(":first-child + b + u { visibility: hidden }", frame);
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(u));
    try testing.expectEqual(SiblingReads{ .next = 3 }, sm.siblings);
}

test "StyleManager: memo: tree changes between two reads walk once" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<main><ul class=hide><li></li><li></li><li></li></ul></main><p></p>");
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    // An li moving reaches ul's match, so main's subtree: a drop batching skips
    try style_el.asNode().setTextContent(".hide i { visibility: hidden } ul:has(> li) { visibility: visible }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const main = body.firstChild().?;
    const ul = main.firstChild().?;
    const p = main.nextSibling().?.as(Element);
    var it = ul.childrenIterator();
    while (it.next()) |li| {
        _ = sm.hasVisibilityHiddenInherited(li.as(Element));
    }
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(p));
    // Read while detached: its entry is stale once it's under .hide
    const detached = try doc.createElement("i", null, frame);
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(detached));

    // The first change walks main, ul and its items, the next ones only what
    // they insert, which can bring entries along
    const version = frame.page_group.style_version;
    var walked = sm.walked;
    _ = try ul.appendChild((try doc.createElement("li", null, frame)).asNode(), frame);
    try testing.expectEqual(walked + 6, sm.walked);
    walked = sm.walked;
    _ = try ul.appendChild((try doc.createElement("li", null, frame)).asNode(), frame);
    _ = try ul.removeChild(ul.firstChild().?, frame);
    _ = try ul.lastChild().?.appendChild(detached.asNode(), frame);
    try testing.expectEqual(walked + 2, sm.walked);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(detached));

    // Reads fill the memo again: the next change walks ul again
    it = ul.childrenIterator();
    while (it.next()) |li| {
        _ = sm.hasVisibilityHiddenInherited(li.as(Element));
    }
    walked = sm.walked;
    _ = try ul.appendChild((try doc.createElement("li", null, frame)).asNode(), frame);
    try testing.expect(sm.walked > walked + 1);
    try testing.expectEqual(version, frame.page_group.style_version);
}

test "StyleManager: memo: a tree change moves only its own frame's layout" {
    const page = try testing.pageTest("input_mouse_frames.html", .{});
    defer page.close();
    const main = page.frame().?;
    const child = main.child_frames.items[0];
    const main_version = main._style_manager.layoutVersion();
    const child_version = child._style_manager.layoutVersion();

    const div = try child.document.createElement("div", null, child);
    _ = try child.document.getBody().?.asNode().appendChild(div.asNode(), child);
    try testing.expect(child._style_manager.layoutVersion() != child_version);
    try testing.expectEqual(main_version, main._style_manager.layoutVersion());

    // A parent's script mutating the child's DOM passes the parent's frame:
    // the bump still goes to the node's own
    const span = try child.document.createElement("span", null, child);
    _ = try div.asNode().appendChild(span.asNode(), main);
    try testing.expectEqual(main_version, main._style_manager.layoutVersion());
}

test "StyleManager: memo: an inline write drops only the memos that read it" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div><p></p></div>");
    const div = body.firstChild().?.as(Element);
    const p = div.asNode().firstChild().?.as(Element);
    const style = (try div.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    const version = frame.page_group.style_version;

    // A fading slide: its visibility, inherited below it, but no width
    sm.layout_memo.setCacheLayout(div, .box_width, 100);
    try testing.expectEqual(false, sm.isHidden(p, .{ .check_opacity = true }));
    try style.setProperty("opacity", "0", null, frame);
    try testing.expectEqual(true, sm.isHidden(p, .{ .check_opacity = true }));
    try testing.expectEqual(@as(?f64, 100), sm.layout_memo.getCachedLayout(div, .box_width));

    // display reaches both
    try style.setProperty("display", "none", null, frame);
    try testing.expectEqual(true, sm.hasDisplayNone(div));
    try testing.expectEqual(null, sm.layout_memo.getCachedLayout(div, .box_width));

    // A shorthand reaches what its longhands do: overflow-x clips the width
    sm.layout_memo.setCacheLayout(div, .box_width, 100);
    try testing.expectEqual(false, sm.clipsOverflowX(div));
    try testing.expectEqual(false, sm.clipsOverflowX(p));
    try style.setProperty("overflow", "hidden", null, frame);
    try testing.expectEqual(true, sm.clipsOverflowX(div));
    try testing.expectEqual(null, sm.layout_memo.getCachedLayout(div, .box_width));
    try testing.expectEqual(true, sm.visibility.memo.contains(div));
    // geometry isn't inherited: only the written element's entry goes
    try testing.expect(sm.geometry.memo.contains(p));
    try testing.expectEqual(false, sm.clipsOverflowX(p));

    // A vertical inset only moves a positioned box, applied on every read
    sm.layout_memo.setCacheLayout(div, .box_width, 100);
    try style.setProperty("top", "4px", null, frame);
    try testing.expectEqual(@as(?f64, 100), sm.layout_memo.getCachedLayout(div, .box_width));

    // So does a horizontal one, the other side auto
    try style.setProperty("left", "4px", null, frame);
    try testing.expectEqual(@as(?f64, 100), sm.layout_memo.getCachedLayout(div, .box_width));

    // No memo reads a custom property
    sm.layout_memo.setCacheLayout(div, .box_width, 100);
    try style.setProperty("--offset", "4px", null, frame);
    try testing.expectString("4px", sm.customPropertyValue(testing.arena_allocator, p, sm.customPropertyId(p, "--offset").?).?);
    try testing.expectEqual(@as(?f64, 100), sm.layout_memo.getCachedLayout(div, .box_width));

    // None of it touched another frame's memos
    try testing.expectEqual(version, frame.page_group.style_version);
}

test "StyleManager: memo: an inherited inline write drops the element's subtree" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div><p style=\"color: red\"><b style=\"color: red\"></b></p><p><i></i></p></div><section><span></span></section>");
    const div = body.firstChild().?.as(Element);
    const p1 = div.asNode().firstChild().?.as(Element);
    const b = p1.asNode().firstChild().?.as(Element);
    const p2 = p1.asNode().nextSibling().?.as(Element);
    const i = p2.asNode().firstChild().?.as(Element);
    const span = div.asNode().nextSibling().?.firstChild().?.as(Element);
    const style = (try div.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    const version = frame.page_group.style_version;

    // p2's subtree is never read
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(b));
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(span));
    try testing.expectEqual(false, sm.inFixedBox(b));
    try testing.expectEqual(false, sm.visibility.memo.contains(p2));

    // div and what's cached under it; the walk stops at p2, not at i
    sm.walked = 0;
    try style.setProperty("visibility", "hidden", null, frame);
    try testing.expectEqual(4, sm.walked);
    try testing.expectEqual(false, sm.visibility.memo.contains(div));
    try testing.expectEqual(false, sm.visibility.memo.contains(b));
    try testing.expectEqual(true, sm.visibility.memo.contains(body.as(Element)));
    try testing.expectEqual(true, sm.visibility.memo.contains(span));
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(b));
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(i));

    try style.setProperty("position", "fixed", null, frame);
    try testing.expectEqual(true, sm.inFixedBox(b));

    // An uncached element: nothing under it is cached
    sm.walked = 0;
    try (try span.getOrCreateStyle(frame)).asCSSStyleDeclaration().setProperty("position", "fixed", null, frame);
    try testing.expectEqual(1, sm.walked);

    // Text entries hold the element's own values: only its entry goes
    try testing.expectEqual(.inherit, sm.ownTextTransform(b));
    try testing.expectEqual(.inherit, sm.ownTextTransform(p1));
    try testing.expectEqual(.inherit, sm.ownTextTransform(div));
    try style.setProperty("text-transform", "uppercase", null, frame);
    try testing.expectEqual(false, sm.text.memo.contains(div));
    try testing.expectEqual(true, sm.text.memo.contains(b));
    try testing.expectEqual(.uppercase, sm.textTransform(b));

    try testing.expectEqual(version, frame.page_group.style_version);
}

test "StyleManager: memo: an inherited inline write reaches the flat tree" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    const host = try doc.createElement("div", null, frame);
    _ = try body.appendChild(host.asNode(), frame);
    const shadow = try host.attachShadow(.{ .mode = .open }, frame);
    try Frame.parse.htmlAsChildren(frame, shadow.asNode(), "<h2><slot><b>unused fallback</b></slot></h2>");
    try Frame.parse.htmlAsChildren(frame, host.asNode(), "<p>one</p><span slot=\"none\">orphan</span>");
    const h2 = shadow.asNode().firstChild().?.as(Element);
    const slot = h2.asNode().firstChild().?.as(Element);
    const fallback = slot.asNode().firstChild().?.as(Element);
    const p = host.asNode().firstChild().?.as(Element);
    const orphan = p.asNode().nextSibling().?.as(Element);

    // p inherits through the slot; the unused fallback and the orphan, outside
    // the flat tree, from their DOM parents
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(p));
    _ = sm.hasVisibilityHiddenInherited(fallback);
    _ = sm.hasVisibilityHiddenInherited(orphan);
    for ([_]*Element{ h2, slot, fallback, p, orphan }) |el| {
        try testing.expectEqual(true, sm.visibility.memo.contains(el));
    }

    try (try h2.getOrCreateStyle(frame)).asCSSStyleDeclaration().setProperty("visibility", "hidden", null, frame);
    try testing.expectEqual(false, sm.visibility.memo.contains(p));
    try testing.expectEqual(false, sm.visibility.memo.contains(fallback));
    try testing.expectEqual(true, sm.visibility.memo.contains(orphan));
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(p));

    try (try host.getOrCreateStyle(frame)).asCSSStyleDeclaration().setProperty("pointer-events", "none", null, frame);
    for ([_]*Element{ h2, slot, p, orphan }) |el| {
        try testing.expectEqual(false, sm.visibility.memo.contains(el));
    }
    try testing.expectEqual(true, sm.hasPointerEventsNone(p));
}

test "StyleManager: records: slots are unique across the page's StyleManagers" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const div = try frame.window._document.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), "<b style=\"visibility: hidden\"></b><i></i>");
    const b = div.asNode().firstChild().?.as(Element);
    const i = b.asNode().nextSibling().?.as(Element);

    // As another frame's StyleManager, which shares the page's counter
    var other = try StyleManager.init(frame);
    defer other.deinit();
    try testing.expectEqual(false, other.hasVisibilityHiddenInherited(i));
    try testing.expectEqual(true, other.visibility.memo.contains(i));

    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(b));
    try testing.expect(b._style_slot != i._style_slot);
    try testing.expectEqual(false, sm.visibility.memo.contains(i));
    try testing.expectEqual(false, other.visibility.memo.contains(b));
}

test "StyleManager: records: an adopted element gives up its slot" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;
    const doc = frame.window._document;

    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), "<b style=\"visibility: hidden\"></b>");
    const b = div.asNode().firstChild().?.as(Element);
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(b));
    const was = b._style_slot;
    try testing.expect(was != 0 and div._style_slot != 0);

    const other = (try frame._factory.document(Node.Document.HTMLDocument{ ._proto = undefined })).asDocument();
    try frame.adoptNodeTree(div.asNode(), doc, other);
    try testing.expectEqual(0, b._style_slot);
    try testing.expectEqual(0, div._style_slot);

    // Back: a new slot, nothing from the old one
    try frame.adoptNodeTree(div.asNode(), other, doc);
    try testing.expectEqual(false, sm.visibility.memo.contains(b));
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(b));
    try testing.expect(b._style_slot > was);
}

test "StyleManager: records: a removed element's slot goes to the next one" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;
    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);

    try Frame.parse.htmlAsChildren(frame, body, "<div><b style=\"visibility: hidden\"></b></div><p></p>");
    const div = body.firstChild().?.as(Element);
    const b = div.asNode().firstChild().?.as(Element);
    const p = body.lastChild().?.as(Element);
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(b));
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(p));
    sm.layout_memo.setCacheLayout(b, .box_width, 50);
    const div_slot = div._style_slot;
    const b_slot = b._style_slot;
    try testing.expect(div_slot != 0 and b_slot != 0 and p._style_slot != 0);
    const next = frame.page_group.next_style_slot;

    // The whole subtree gives its slots back, and p keeps its own
    _ = try body.removeChild(div.asNode(), frame);
    try testing.expectEqual(0, div._style_slot);
    try testing.expectEqual(0, b._style_slot);
    try testing.expect(p._style_slot != 0);
    try testing.expectEqual(2, frame.page_group.free_style_slots.items.len);

    // The next elements read take them, with nothing of the old ones
    const span = try doc.createElement("span", null, frame);
    _ = try body.appendChild(span.asNode(), frame);
    try testing.expectEqual(null, sm.layout_memo.getCachedLayout(span, .box_width));
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(span));
    try testing.expect(span._style_slot == div_slot or span._style_slot == b_slot);
    try testing.expectEqual(null, sm.layout_memo.getCachedLayout(span, .box_width));
    try testing.expectEqual(next, frame.page_group.next_style_slot);

    // Read while detached, the removed ones claim new slots
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(b));
    try testing.expect(b._style_slot != 0 and b._style_slot != span._style_slot);
}

test "StyleManager: records: a group allocates the chunks it reaches" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const div = try frame.window._document.createElement("div", null, frame);
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(testing.allocator);
    for (0..300) |_| {
        try html.appendSlice(testing.allocator, "<p style=\"text-transform: uppercase\"></p>");
    }
    try Frame.parse.htmlAsChildren(frame, div.asNode(), html.items);

    var it = div.asNode().childrenIterator();
    var last: *Element = undefined;
    while (it.next()) |child| {
        last = child.as(Element);
        _ = sm.hasVisibilityHiddenInherited(last);
    }
    try testing.expectEqual(301, sm.visibility.memo.count());
    try testing.expectEqual(2, sm.visibility.memo.chunks.items.len);

    // Only the last p's chunk
    try testing.expectEqual(.uppercase, sm.ownTextTransform(last));
    try testing.expectEqual(1, sm.text.memo.count());
    try testing.expectEqual(2, sm.text.memo.chunks.items.len);
    try testing.expectEqual(null, sm.text.memo.chunks.items[0]);

    // A style change clears them all at once
    frame.page_group.style_version += 1;
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(last));
    try testing.expectEqual(2, sm.visibility.memo.count());
    try testing.expectEqual(false, sm.visibility.memo.contains(div.asNode().firstChild().?.as(Element)));
}

test "StyleManager: records: geometry packs its lengths' units with the flags" {
    try testing.expectEqual(104, @sizeOf(Records(Geometry.Stored).Entry));

    // Each field apart from its neighbours
    const names = Geometry.Stored.names;
    const types = Geometry.Stored.types;
    inline for (names, types, 0..) |name, T, n| {
        var computed: Geometry.Computed = .{};
        if (T == Length) {
            @field(computed, name) = .{ .value = @floatFromInt(n + 1), .unit = .percent };
        } else if (T == ZIndex) {
            @field(computed, name) = .of(-@as(i64, n));
        } else if (T == Ratio) {
            @field(computed, name) = .{ .width = @floatFromInt(n + 1), .height = 3 };
        } else if (T == Geometry.BoxSizing) {
            @field(computed, name) = .inherit;
        } else {
            @field(computed, name) = true;
        }
        try testing.expectEqual(computed, Geometry.Stored.pack(computed).unpack());
    }

    // All at once, every unit
    var computed: Geometry.Computed = .{};
    const unit_values = std.enums.values(Length.Unit);
    inline for (names, types, 0..) |name, T, n| {
        if (T == Length) {
            @field(computed, name) = .{ .value = -@as(f32, @floatFromInt(n)) / 3, .unit = unit_values[n % unit_values.len] };
        } else if (T == ZIndex) {
            @field(computed, name) = .of(n);
        } else if (T == Ratio) {
            @field(computed, name) = .{ .width = @as(f32, @floatFromInt(n)) / 7, .height = 2 };
        } else if (T == Geometry.BoxSizing) {
            @field(computed, name) = .border_box;
        } else {
            @field(computed, name) = n % 2 == 0;
        }
    }
    try testing.expectEqual(computed, Geometry.Stored.pack(computed).unpack());
}

test "StyleManager: calc() reduces to px and one relative term" {
    const Case = struct { []const u8, Length.Unit, f64, f64 };
    // unit, then the relative coefficient (or the plain value) and the px
    const cases = [_]Case{
        .{ "calc(10px + 2px)", .px, 12, 0 },
        .{ "calc(1in - 2 * 8px)", .px, 80, 0 },
        .{ "calc(2rem)", .rem, 2, 0 },
        .{ "calc(1rem + 4px)", .calc_rem, 1, 4 },
        .{ "calc(2rem - 1rem - 1rem + 4px)", .px, 4, 0 },
        .{ "calc(50%)", .percent, 50, 0 },
        .{ "calc(100% / 3)", .percent, 100.0 / 3.0, 0 },
        .{ "CALC(100% - 2rem)", .calc_percent, 100, -32 },
        .{ "calc( 100vh - (64px + 1rem) )", .calc_vh, 100, -80 },
        .{ "calc(2 * (10vw + 5px))", .calc_vw, 20, 10 },
        .{ "calc(1em + calc(4px / 2))", .calc_em, 1, 2 },
        .{ "calc(-50% + 10px)", .calc_percent, -50, 10 },
        .{ "calc(100% - 100%)", .px, 0, 0 },
        // min(), max() and clamp() of one unit
        .{ "min(10px, 20px)", .px, 10, 0 },
        .{ "MAX(10%, 20%, 15%)", .percent, 20, 0 },
        .{ "min(1px, 2px, 3px, 4px, 5px, 6px, 7px, 8px, 9px, 0.5px)", .px, 0.5, 0 },
        .{ "clamp(10px, 15px, 20px)", .px, 15, 0 },
        .{ "clamp(10px, 5px, 20px)", .px, 10, 0 }, // the value below the min
        .{ "clamp(100px, 50px, 20px)", .px, 100, 0 }, // a max below the min: the min
        .{ "min(max(5px, 10px), 8px)", .px, 8, 0 },
        .{ "calc(min(1px, 2px) + 3px)", .px, 4, 0 },
        .{ "min(100% - 20px)", .calc_percent, 100, -20 }, // one argument, a sum
        .{ "max(0px, 10%)", .percent, 10, 0 }, // a 0 is any unit's
        .{ "min(2rem, 1rem)", .rem, 1, 0 },
        // round(), mod(), rem(), abs(), sign(), hypot() of one unit; sqrt(), pow(), exp(), log() of numbers
        .{ "round(47px, 10px)", .px, 50, 0 },
        .{ "round(45px, 10px)", .px, 50, 0 }, // halfway: up
        .{ "round(-45px, 10px)", .px, -40, 0 },
        .{ "round(up, 41px, 10px)", .px, 50, 0 },
        .{ "round(down, 49%, 10%)", .percent, 40, 0 },
        .{ "round(to-zero, -47px, 10px)", .px, -40, 0 },
        .{ "ROUND(UP, 41px, 10px)", .px, 50, 0 },
        .{ "round(up, 41px, -10px)", .px, 50, 0 }, // the step's sign doesn't count
        .{ "round(down, 49px, -10px)", .px, 40, 0 },
        .{ "round(down, 50%, 1px)", .percent, 50, 0 }, // a px step of another unit: unrounded
        .{ "round(up, 100% - 20px, 1px)", .calc_percent, 100, -20 },
        .{ "calc(round(2.5em, 1px) + 4px)", .calc_em, 2.5, 4 },
        .{ "calc(round(2.6) * 10px)", .px, 30, 0 },
        .{ "mod(47px, 10px)", .px, 7, 0 },
        .{ "mod(-47px, 10px)", .px, 3, 0 }, // the divisor's sign
        .{ "rem(-47px, 10px)", .px, -7, 0 }, // the dividend's sign
        .{ "abs(-30px)", .px, 30, 0 },
        .{ "abs(-2vw)", .vw, 2, 0 },
        .{ "calc(sign(-5px) * -40px)", .px, 40, 0 },
        .{ "calc(sign(0px) * 40px + 1px)", .px, 1, 0 },
        .{ "hypot(30px, 40px)", .px, 50, 0 },
        .{ "hypot(-3em)", .em, 3, 0 },
        .{ "calc(sqrt(16) * 10px)", .px, 40, 0 },
        .{ "calc(pow(2, 3) * 1px)", .px, 8, 0 },
        .{ "calc(log(8, 2) * 1px)", .px, 3, 0 },
        .{ "calc(exp(0) * 5px)", .px, 5, 0 },
        .{ "calc(1rem + round(13px, 5px))", .calc_rem, 1, 15 },
    };
    for (cases) |case| {
        const text, const unit, const coefficient, const px = case;
        const length = Length.parse(text);
        try testing.expectEqual(unit, length.unit);
        switch (unit) {
            .calc_percent, .calc_vw, .calc_vh, .calc_em, .calc_rem => {
                const terms = Calc.unpack(length.value);
                try testing.expectDelta(coefficient, terms.coefficient, 0.05);
                try testing.expectEqual(px, terms.px);
            },
            else => try testing.expectDelta(coefficient, length.value, 0.0001),
        }
    }

    // The relative term never rounds up
    try testing.expectEqual(33.3125, Calc.unpack(Length.parse("calc(33.3333% - 20px)").value).coefficient);
    try testing.expectEqual(-33.3125, Calc.unpack(Length.parse("calc(20px - 33.3333%)").value).coefficient);
    try testing.expectEqual(66.625, Calc.unpack(Length.parse("calc(66.6667% - 20px)").value).coefficient);

    // What doesn't reduce is auto
    for ([_][]const u8{
        "calc(100% - 2em)", // two relative terms
        "calc(100%-2px)", // no whitespace around the operator
        "round(47px)", // a length's step is needed
        "round(47px, 10%)", // two units, the step's not px
        "round(50%, 0px)", // a 0 step
        "mod(50%, 7px)", // two units
        "round(sideways, 4px, 2px)",
        "mod(5px, 0px)", // a 0 divisor
        "sqrt(16px)", // of a length
        "pow(2, 3)", // a number, not a length
        "hypot(1px, 1%)",
        "abs()",
        "calc(10px * 2px)",
        "calc(10px / 0)",
        "calc(10px + 2)",
        "calc(3)",
        "calc(var(--x) * 2)",
        "calc(min(10px, 5%))",
        "min(10px, 5%)", // two units
        "max(1em, 1rem)",
        "min()",
        "min(10px, )",
        "min(10px, 0)", // a number and a length
        "clamp(1px, 2px)",
        "clamp(1px, 2px, 3px, 4px)",
        "min(10px 20px)",
        "calc(10px",
        "calc(10px))",
        "calc(10px) 5px",
        "calc(100000px + 10%)", // past f16
    }) |text| {
        try testing.expectEqual(Length{}, Length.parse(text));
    }
}

test "StyleManager: records: the layout memo keeps each kind apart" {
    try testing.expectEqual(96, @sizeOf(Records(LayoutMemo.Entry).Entry));

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const div = try frame.window._document.createElement("div", null, frame);
    try testing.expectEqual(null, sm.layout_memo.getCachedLayout(div, .box_width));
    sm.layout_memo.setCacheLayout(div, .box_width, 120);
    sm.layout_memo.setCacheLayout(div, .row_fit, 0.5);
    try testing.expectEqual(120, sm.layout_memo.getCachedLayout(div, .box_width));
    try testing.expectEqual(0.5, sm.layout_memo.getCachedLayout(div, .row_fit));
    try testing.expectEqual(null, sm.layout_memo.getCachedLayout(div, .content_width));
    try testing.expectEqual(1, sm.layout_memo.map.count());

    // A layout change clears them all at once
    sm.layout_bumps += 1;
    try testing.expectEqual(null, sm.layout_memo.getCachedLayout(div, .box_width));
    sm.layout_memo.setCacheLayout(div, .content_width, 80);
    try testing.expectEqual(80, sm.layout_memo.getCachedLayout(div, .content_width));
    try testing.expectEqual(null, sm.layout_memo.getCachedLayout(div, .row_fit));
}

test "StyleManager: records: the generation wraps" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const div = try frame.window._document.createElement("div", null, frame);
    _ = sm.hasVisibilityHiddenInherited(div);
    const memo = &sm.visibility.memo;
    // stamped 2^32 - 1 clears ago
    memo.generation = std.math.maxInt(u32);
    memo.chunks.items[0].?[div._style_slot].stamp = 1;
    memo.clear();
    try testing.expectEqual(1, memo.generation);
    try testing.expectEqual(false, memo.contains(div));
}

test "StyleManager: memo: a kept origin moves with the scroll under a fixed box" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try body.as(Element).setAttribute(comptime .wrap("style"), comptime .wrap("margin: 0"), frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div style='height: 5000px'></div><div style='position: fixed; top: 10px; left: 5px'><p id=a style='margin: 0; height: 20px'></p><p id=b style='margin: 0; height: 20px'></p></div>");
    const a = doc.getElementById("a").?;
    const b = doc.getElementById("b").?;

    try testing.expectEqual(layout.Origin{ .x = 5, .y = 10 }, layout.boxOrigin(a, frame, frame));
    // From the fixed box's kept origin
    try testing.expectEqual(layout.Origin{ .x = 5, .y = 30 }, layout.boxOrigin(b, frame, frame));

    frame.window.scrollTo(.{ .x = 0 }, 100) catch {};
    try testing.expectEqual(layout.Origin{ .x = 5, .y = 130 }, layout.boxOrigin(b, frame, frame));
    try testing.expectEqual(layout.boxTop(b, frame), layout.boxOrigin(b, frame, frame).y);
}

test "StyleManager: memo: a box widened by its content rewraps its text" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    // Sized by its content, which wraps at the viewport: the text, wider
    // than that, takes two lines at the box's width
    var words: std.ArrayList(u8) = .empty;
    for (0..30) |_| {
        try words.appendSlice(testing.arena_allocator, "word word ");
    }
    const markup = try std.fmt.allocPrint(testing.arena_allocator, "<div id=s style='display:inline-block'><p id=t>{s}</p></div><div id=after></div>", .{words.items});
    try Frame.parse.htmlAsChildren(frame, body, markup);
    const text = doc.getElementById("t").?;
    const after = doc.getElementById("after").?;

    const two_lines = layout.boxHeight(text, frame);
    const top = layout.boxTop(after, frame);
    try testing.expectEqual(true, two_lines > 20);

    // A child wider than the text: the box and its text widen, one line
    const wide = try doc.createElement("div", null, frame);
    const style = (try wide.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    try style.setProperty("width", "4000px", null, frame);
    _ = try doc.getElementById("s").?.asNode().appendChild(wide.asNode(), frame);
    const layout_version = sm.layoutVersion();
    const one_line = layout.boxHeight(text, frame);
    try testing.expectEqual(20, one_line);
    try testing.expectEqual(top - (two_lines - one_line) + layout.boxHeight(wide, frame), layout.boxTop(after, frame));
    // ... through the targeted drop, not a full one
    try testing.expectEqual(layout_version, sm.layoutVersion());
}

test "StyleManager: memo: a height read stops at layout's depth" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div id=deep></div><div id=flat><div style='height: 20px'></div></div>");

    const deep = doc.getElementById("deep").?;
    var parent = deep.asNode();
    for (0..600) |_| {
        const el = try doc.createElement("div", null, frame);
        _ = try parent.appendChild(el.asNode(), frame);
        parent = el.asNode();
    }

    // Cut, not a stack overflow, and not kept
    testing.expectLog(&.{.browser});
    if (comptime lp.IS_DEBUG) {
        if (sm.oracle.enabled) {
            // its answer from nothing is cut too
            testing.expectLog(&.{.browser});
        }
    }
    _ = layout.boxHeight(deep, frame);
    try testing.expectEqual(0, sm.height_depth);
    try testing.expectEqual(false, sm.height_cut);
    try testing.expectEqual(null, sm.layout_memo.getCachedHeights(deep).box);

    // The next read is whole
    try testing.expectEqual(20, layout.boxHeight(doc.getElementById("flat").?, frame));
}

test "StyleManager: memo: reading a grid's tops in order replays one row at most" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try body.as(Element).setAttribute(comptime .wrap("style"), comptime .wrap("margin: 0"), frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div id=g style='display:grid; grid-template-columns: repeat(3, 1fr)'></div>");
    const grid = doc.getElementById("g").?;
    var els: [30]*Element = undefined;
    for (&els, 0..) |*el, i| {
        el.* = try doc.createElement("div", null, frame);
        const style = (try el.*.getOrCreateStyle(frame)).asCSSStyleDeclaration();
        // rows of 10, 20 and 30px
        try style.setProperty("height", if (i % 3 == 0) "10px" else if (i % 3 == 1) "20px" else "30px", null, frame);
        _ = try grid.asNode().appendChild(el.*.asNode(), frame);
    }

    _ = layout.boxTop(grid, frame);
    sm.offset_steps = 0;
    for (els, 0..) |el, i| {
        try testing.expectEqual(@as(f64, @floatFromInt(i / 3 * 30)), layout.boxTop(el, frame));
    }
    // Each read resumes at its row's first item: no more than a row's worth
    try testing.expectEqual(true, sm.offset_steps <= els.len * 3);
    try testing.expectEqual(300, layout.boxHeight(grid, frame));

    // Each item's column is cached with its offset: its left walks nothing
    sm.offset_steps = 0;
    const third = layout.boxWidth(grid, frame) / 3;
    for (els, 0..) |el, i| {
        try testing.expectEqual(grid.horizontalPosition(frame) + third * @as(f64, @floatFromInt(i % 3)), el.horizontalPosition(frame));
        try testing.expectEqual(third, layout.boxWidth(el, frame));
    }
    try testing.expectEqual(0, sm.offset_steps);

    // A height write moves the rows below it, not the ones above
    const style = (try els[4].getOrCreateStyle(frame)).asCSSStyleDeclaration();
    try style.setProperty("height", "50px", null, frame);
    try testing.expectEqual(30, layout.boxTop(els[5], frame));
    try testing.expectEqual(80, layout.boxTop(els[6], frame));
    try testing.expectEqual(290, layout.boxTop(els[29], frame));
    try testing.expectEqual(320, layout.boxHeight(grid, frame));
}

test "StyleManager: memo: reading tops in order stacks each sibling once" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try body.as(Element).setAttribute(comptime .wrap("style"), comptime .wrap("margin: 0"), frame);
    // blocks, a line of inline boxes (as tall as its tallest), a hidden block
    // and an out-of-flow box, with text between
    try Frame.parse.htmlAsChildren(frame, body,
        \\<div id=p><div style="height:10px"></div> <div style="height:20px"></div>text<span style="display:inline-block;height:7px"></span> <span style="display:inline-block;height:30px"></span><span style="display:inline-block;height:9px"></span><div style="height:40px"></div><div style="display:none;height:99px"></div><span style="display:inline-block;height:6px"></span><div style="position:absolute;height:99px"></div><div style="height:50px"></div><div style="height:60px"></div></div>
    );
    const p = doc.getElementById("p").?;
    var els: [11]*Element = undefined;
    var count: usize = 0;
    var it = p.asNode().childrenIterator();
    while (it.next()) |node| {
        const el = node.is(Element) orelse continue;
        els[count] = el;
        count += 1;
    }
    try testing.expectEqual(els.len, count);
    const expected = [els.len]f64{ 0, 10, 30, 30, 30, 60, 100, 100, 100, 106, 156 };

    // Last first: one walk from the first child places them all
    _ = layout.boxTop(p, frame);
    sm.offsets_placed = 0;
    try testing.expectEqual(156, layout.boxTop(els[10], frame));
    try testing.expectEqual(els.len, sm.offsets_placed);
    for (els, expected) |el, top| {
        try testing.expectEqual(top, layout.boxTop(el, frame));
    }
    try testing.expectEqual(els.len, sm.offsets_placed);

    // In order, from nothing: each read continues from the sibling before it
    sm.layout_bumps += 1;
    _ = layout.boxTop(p, frame);
    sm.offsets_placed = 0;
    for (els, expected) |el, top| {
        try testing.expectEqual(top, layout.boxTop(el, frame));
    }
    try testing.expectEqual(els.len, sm.offsets_placed);

    // A height write keeps the offsets up to its element: the read after it
    // continues from there, and one further down from the nearest block
    // before it that is still placed.
    sm.offsets_placed = 0;
    const style = (try els[1].getOrCreateStyle(frame)).asCSSStyleDeclaration();
    try style.setProperty("height", "25px", null, frame);
    try testing.expectEqual(35, layout.boxTop(els[2], frame));
    try testing.expectEqual(1, sm.offsets_placed);
    try testing.expectEqual(161, layout.boxTop(els[10], frame));
    try testing.expectEqual(9, sm.offsets_placed);
    try testing.expectEqual(111, layout.boxTop(els[9], frame));
    try testing.expectEqual(65, layout.boxTop(els[5], frame));
    try testing.expectEqual(9, sm.offsets_placed);

    // A row's children all sit at its top
    const p_style = (try p.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    try p_style.setProperty("display", "flex", null, frame);
    _ = layout.boxTop(p, frame);
    sm.offsets_placed = 0;
    for (els) |el| {
        try testing.expectEqual(0, layout.boxTop(el, frame));
    }
    try testing.expectEqual(0, sm.offsets_placed);
}

test "StyleManager: memo: reading lefts in order measures each sibling once" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try body.as(Element).setAttribute(comptime .wrap("style"), comptime .wrap("margin: 0"), frame);
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent("i { display: inline-block; width: 10px } .w { width: 25px }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const p = (try doc.createElement("p", null, frame)).asNode();
    _ = try body.appendChild(p, frame);
    var els: [8]*Element = undefined;
    for (&els) |*el| {
        el.* = try doc.createElement("i", null, frame);
        _ = try p.appendChild(el.*.asNode(), frame);
    }

    for (els, 0..) |el, i| {
        try testing.expectEqual(@as(f64, @floatFromInt(i * 10)), el.horizontalPosition(frame));
    }
    try testing.expectEqual(els.len - 1, sm.line_steps);

    // Again from the first: behind the cursor, so a new walk, then in order
    sm.line_steps = 0;
    for (els, 0..) |el, i| {
        try testing.expectEqual(@as(f64, @floatFromInt(i * 10)), el.horizontalPosition(frame));
    }
    try testing.expectEqual(els.len - 1, sm.line_steps);

    // The same one again is where the cursor is. Then last to first: every
    // read walks from the first child
    sm.line_steps = 0;
    try testing.expectEqual(70, els[7].horizontalPosition(frame));
    try testing.expectEqual(0, sm.line_steps);
    try testing.expectEqual(60, els[6].horizontalPosition(frame));
    try testing.expectEqual(50, els[5].horizontalPosition(frame));
    try testing.expectEqual(6 + 5, sm.line_steps);

    // A box before the cursor grows: nothing goes on from it
    try testing.expectEqual(70, els[7].horizontalPosition(frame));
    try els[2].setAttribute(comptime .wrap("class"), comptime .wrap("w"), frame);
    try testing.expectEqual(85, els[7].horizontalPosition(frame));
    const style = (try els[0].getOrCreateStyle(frame)).asCSSStyleDeclaration();
    try style.setProperty("width", "40px", null, frame);
    try testing.expectEqual(115, els[7].horizontalPosition(frame));
    // ... or leaves, or gets text before it
    els[1].remove(frame);
    try testing.expectEqual(105, els[7].horizontalPosition(frame));
    const text = try doc.createTextNode("word");
    _ = try p.insertBefore(text, els[3].asNode(), frame);
    const after_text = els[7].horizontalPosition(frame);
    try testing.expect(after_text > 105);
    try text.setTextContent("a longer word", frame);
    try testing.expect(els[7].horizontalPosition(frame) > after_text);

    // Out of the document, where a change bumps nothing
    _ = try body.removeChild(p, frame);
    const detached = els[7].horizontalPosition(frame);
    try els[4].setAttribute(comptime .wrap("class"), comptime .wrap("w"), frame);
    try testing.expectEqual(detached + 15, els[7].horizontalPosition(frame));
}

test "StyleManager: memo: an offset cut from the placed ones doesn't come back" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try body.as(Element).setAttribute(comptime .wrap("style"), comptime .wrap("margin: 0"), frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div><p style='margin: 0; height: 10px'></p><section></section><p style='margin: 0; height: 10px'></p></div>");
    const box = body.firstChild().?;
    const first = box.firstChild().?;
    const middle = first.nextSibling().?;
    const last = middle.nextSibling().?.as(Element);

    // An empty box is 5px tall
    try testing.expectEqual(15, layout.boxTop(last, frame));
    // Text makes the middle one taller: the last is no longer placed
    _ = try middle.appendChild(try doc.createTextNode("text"), frame);
    // An element before them takes index 0, and the middle one is placed
    // again, at the last one's old index
    _ = try box.insertBefore((try doc.createElement("div", null, frame)).asNode(), first, frame);
    const below = layout.boxTop(middle.as(Element), frame) + layout.boxHeight(middle.as(Element), frame);
    try testing.expect(below > 20);
    try testing.expectEqual(below, layout.boxTop(last, frame));

    // The same through a height write
    const style = (try middle.as(Element).getOrCreateStyle(frame)).asCSSStyleDeclaration();
    try style.setProperty("height", "50px", null, frame);
    _ = try box.insertBefore((try doc.createElement("div", null, frame)).asNode(), first, frame);
    try testing.expectEqual(20, layout.boxTop(middle.as(Element), frame));
    try testing.expectEqual(70, layout.boxTop(last, frame));
}

// Random tree and class changes with reads in between: what the layout memo
// keeps must be what a memo filled from nothing computes.
test "StyleManager: margins: a chain of first children deeper than the stack" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try body.as(Element).setAttribute(comptime .wrap("style"), comptime .wrap("margin: 0"), frame);

    const outer = try doc.createElement("div", null, frame);
    var inner = outer;
    for (0..20_000) |_| {
        const el = try doc.createElement("div", null, frame);
        _ = try inner.asNode().appendChild(el.asNode(), frame);
        inner = el;
    }
    _ = try body.appendChild(outer.asNode(), frame);
    try testing.expectEqual(0, layout.boxTop(outer, frame));

    // Out of them all
    const style = (try inner.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    try style.setProperty("margin-top", "30px", null, frame);
    try testing.expectEqual(30, layout.boxTop(outer, frame));
    try testing.expectEqual(30, layout.boxTop(body.as(Element), frame));
}

test "StyleManager: border resets are only matched on an element with a border style" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;
    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const style = (try doc.createElement("style", null, frame)).asNode();
    try style.setTextContent("div { border: 0 } .a { border-width: 9px } .line { border: 2px solid } .off { border-style: none }", frame);
    _ = try html.appendChild(style, frame);
    const plain = try doc.createElement("div", null, frame);
    _ = try html.appendChild(plain.asNode(), frame);
    const line = try doc.createElement("div", null, frame);
    try line.setAttributeSafe(comptime .wrap("class"), .wrap("line"), frame);
    _ = try html.appendChild(line.asNode(), frame);

    const work = &@TypeOf(sm.border).work;
    // Rules are built by the first read
    try testing.expectEqual(0, sm.borderWidth(plain, .top));
    try testing.expectEqual(1, sm.border.resets.document.subject.tag.count());
    work.* = .{};
    sm.border.memo.clear();
    sm.geometry.memo.clear();
    try testing.expectEqual(0, sm.borderWidth(plain, .top));
    try testing.expectEqual(0, work.matches);
    // `.line` beats `div`
    try testing.expectEqual(2, sm.borderWidth(line, .top));

    try line.setAttributeSafe(comptime .wrap("class"), .wrap("line a"), frame);
    try testing.expectEqual(2, sm.borderWidth(line, .top));
    try line.setAttributeSafe(comptime .wrap("class"), .wrap("line off"), frame);
    try testing.expectEqual(0, sm.borderWidth(line, .top));
}

test "StyleManager: memo: tree, class and focus changes keep only boxes that didn't move" {
    const layout = @import("layout.zig");

    const sheets = [_][]const u8{
        // The nearest siblings only
        \\.blk { height: 10px } .tall { height: 30px } .box { height: 100px }
        \\.hid { display: none } .ib { display: inline-block; height: 7px }
        \\.abs { position: absolute; top: 3px } .wide { width: 200px }
        \\.blk + .blk { height: 12px } .on > .blk { height: 16px }
        \\.on + div { height: 18px } .on span { display: block; height: 4px }
        \\div:focus-within > .blk { height: 22px }
        ,
        // Every sibling, :empty, flex rows and boxes sized by their content.
        // Positioned boxes paint below the flow, or in contexts above it,
        // nested in one another.
        \\.blk { height: 10px } .tall { height: 30px } .box { height: 100px }
        \\.hid { display: none } .ib { display: inline-block }
        \\.abs { position: absolute; top: 3px; z-index: -1 } .wide { width: 200px }
        \\.on.abs { z-index: 3 } .wide.abs { z-index: 2 }
        \\.tall ~ .blk { height: 9px } div:nth-child(2n) { height: 14px }
        \\.on:empty { height: 40px } :empty + .blk { height: 21px }
        \\.row { display: flex } .on > span { display: block; height: 4px }
        \\div:focus-within ~ .tall { height: 33px } :focus > span { height: 6px }
        \\:focus + div { height: 13px }
        ,
        // Classes that set what another one does, or what it was already
        \\.blk { height: 10px } .same { height: 10px } .tall { height: 30px; margin-top: 0 }
        \\.box { min-height: 100px } .on { margin-top: 0 } .wide { width: 200px; opacity: 0 }
        \\.abs { position: absolute; top: 3px; left: 4px } .ib { position: absolute; right: 2px }
        \\.row { display: flex; visibility: hidden } .hid { display: none; top: 1px }
        \\.abs.on { left: 0; right: 0 } .blk + .same { height: 11px }
        ,
        // Rows that align their items, whose heights move the ones before them
        \\.blk { height: 10px } .tall { height: 30px } .box { min-height: 60px }
        \\.row { display: flex; align-items: center } .on.row { flex-wrap: wrap }
        \\.wide { width: 200px; align-self: flex-end } .ib { margin: auto }
        \\.same { align-items: flex-end; margin-top: 3px } .on.same { align-self: safe center }
        \\.abs { position: absolute } .hid { display: none } .tall + .blk { height: 18px }
        ,
        // Margins that go out of their parents, and what keeps them in
        \\.blk { height: 10px; margin: 7px 0 9px } .tall { height: 30px; margin-top: 20px }
        \\.box { min-height: 60px; margin-bottom: 5px } .on { margin: 15px 0 } .same { padding-top: 1px }
        \\.wide { padding-bottom: 1px; width: 200px } .row { display: flex; margin-top: 4px }
        \\.ib { float: left; height: 12px } .abs { position: absolute } .hid { display: none }
        \\.on > .tall { margin-bottom: 25px } .blk + .blk { margin-top: 31px }
        ,
        \\.blk { height: 10px; margin: -7px 0 9px } .tall { margin: 20px 0 -6px } .box { display: flow-root }
        \\.on { margin: 15px 0; contain: layout } .same { height: 50%; margin-bottom: 8px }
        \\.wide { min-height: 25px; margin-bottom: 12px } .row { display: contents } .ib { display: inline-block; height: 12px }
        \\.abs { display: flow-root; margin: 3px 0 } .hid { display: none } :empty { margin-top: 11px }
        \\div:focus-within > .blk { margin-top: 40px } .on span { display: block; margin: 6px 0 }
        ,
        // Floats in and around display: contents boxes
        \\.blk { height: 10px } .tall { height: 30px; clear: left } .box { display: flow-root; width: 300px }
        \\.row { display: contents } .same { display: contents } .ib { float: left; width: 50px; height: 12px }
        \\.wide { float: right; width: 200px; height: 20px } .on { clear: both; height: 6px }
        \\.abs { position: absolute; top: 3px } .hid { display: none } .row > span { display: block; height: 4px }
        ,
        // Wrapping rows narrower than their items, which shrink to them
        \\.blk { height: 10px } .tall { height: 30px; min-width: 150px } .box { width: 260px; padding-left: 30px }
        \\.row { display: flex; flex-wrap: wrap; width: 120px } .on.row { width: auto } .same { flex-shrink: 0 }
        \\.wide { width: 200px } .on { margin-left: 15px } .ib { width: 70px; height: 12px } .wide > .blk { width: 180px }
        \\.abs { position: absolute } .hid { display: none } .same.row { flex-wrap: nowrap } .on + .wide { min-width: 0 }
        ,
        // Rows and columns whose items have a flex-basis, with and without a
        // declared size of their own
        \\.blk { height: 10px; flex: 1 1 50px } .tall { height: 90px; flex-basis: 40px; flex-shrink: 2.5 } .box { width: 200px; height: 150px }
        \\.row { display: flex } .on.row { flex-direction: column } .same { flex: 0 0 30%; min-width: 0 }
        \\.wide { width: 200px; flex-basis: 120px } .on { flex: 3 } .ib { width: 70px; height: 12px } .same.row { flex-wrap: wrap }
        \\.abs { position: absolute } .hid { display: none } .on + .tall { flex: none } .wide > .ib { flex-basis: content }
        ,
        // Wrapping rows whose items are in display: contents boxes
        \\.blk { height: 10px; width: 60px } .tall { height: 30px; width: 90px; align-self: center } .box { width: 260px; padding-left: 10px }
        \\.row { display: flex; flex-wrap: wrap; gap: 3px 5px } .same { display: contents } .ib { display: contents }
        \\.wide { width: 200px; margin-top: 4px } .on { flex: 1 1 40px } .abs { position: absolute } .hid { display: none }
        \\.box > .row { justify-content: center } .same > .same { display: block; width: 45px }
        ,
        // Rows from the right, wrapping or not, in and out of rtl boxes
        \\.blk { height: 10px; width: 60px } .tall { height: 30px; width: 90px; margin-right: auto } .box { width: 260px; padding-left: 10px; direction: rtl }
        \\.row { display: flex; gap: 3px 5px } .on.row { flex-flow: row-reverse wrap } .same { display: contents } .ib { direction: ltr }
        \\.wide { width: 200px; margin-left: 4px; justify-content: end } .on { flex: 0 1 40px; justify-content: left }
        \\.abs { position: absolute } .hid { display: none } .box > .row { justify-content: center } .on + .row { flex-direction: row-reverse }
        ,
        // Borders: in sizes, around margins, and under positioned boxes
        \\.blk { height: 10px; border: 1px solid } .tall { height: 30px; margin-top: 9px } .box { padding: 2px; border-bottom: 3px solid; width: 50%; box-sizing: border-box }
        \\.row { display: flex; border-left: 4px solid } .on { border: solid; border-width: 5px 0 1px; margin: 7px 0 } .same { height: 50%; border-top: 2px solid }
        \\.wide { position: relative; height: 90px; border: 6px solid } .on.wide { border-style: none } .ib { display: inline-block; height: 12px; border-right: 2px solid }
        \\.abs { position: absolute; top: 10%; left: 3px; bottom: 5px } .hid { display: none } .on + .row { border: 0 }
        ,
        // Lines through display: contents boxes, some of them positioned
        \\.blk { height: 10px } .tall { height: 30px; font-size: 30px } .box { width: 260px; padding-left: 10px }
        \\.row, .same { display: contents } .ib { display: inline-block; width: 40px; height: 12px } .on { display: inline-block; width: 25px; margin-left: 5px }
        \\.wide { float: left; width: 20px; height: 8px } .abs { position: absolute } .hid { display: none } .row > .row { position: absolute; left: 9px }
        \\.same > .same { position: relative; top: 3px; left: 7px; transform: translate(4px, 2px) } .on + .blk { display: contents; white-space: pre }
        ,
        // Tables: the cells of every row share the columns' widths
        \\.box, .row { display: table; width: 400px } .row { width: auto } :is(.box, .row) > div { display: table-row } :is(.box, .row) > div > div { display: table-cell }
        \\.blk { height: 10px; width: 60px } .tall { width: 90px; height: 30px } .ib { width: 25%; padding: 1px 4px } .wide { min-width: 80px }
        \\.on { padding: 3px } .same { display: inline-block; width: 70px } .abs { position: absolute } .hid { display: none } .on + div { width: 45px }
        ,
        // ::before and ::after boxes: around margins, floats and wrapped text
        \\.blk { height: 10px; margin: 7px 0 9px } .tall::before { content: ""; display: block; height: 30px } .box { width: 200px }
        \\.box::after { content: ""; display: block; padding-bottom: 25% } .on::before, .on::after { content: ""; display: table }
        \\.wide::before { content: ""; display: block; margin: 5px 0 3px; border-top: 2px solid } .same > .tall::before { display: none }
        \\.ib { float: left; width: 50px; height: 12px } .row { display: flex } .abs { position: absolute; top: 3px } .hid { display: none }
        \\.on > .blk::after { content: "x"; display: block; clear: both } .same + .same::before { content: ""; display: block; height: 6px }
        ,
        // ::before and ::after as the items of flex columns
        \\.blk { height: 10px; margin: 2px 0 } .tall { height: 90px } .tall::before { content: ""; height: 30px } .box { width: 200px; height: 150px }
        \\.row, .box, .on { display: flex; flex-direction: column; gap: 4px } .box { justify-content: space-between } .row::after { content: ""; padding-bottom: 25% }
        \\.on::before { content: "x"; margin-bottom: auto } .on::after { content: ""; float: left; margin-top: 3px } .same > .on::before { display: none }
        \\.wide { width: 300px; min-height: 60px; justify-content: center } .ib { flex: 1; min-height: 5px } .same { display: contents }
        \\.abs { position: absolute; top: 3px } .hid { display: none } .on + .row { height: 80px } .same + .box::after { content: ""; height: 6px }
        ,
        // Flex columns whose items and text are in display: contents boxes
        \\.box { display: flex; flex-direction: column; width: 90px; height: 160px; gap: 4px } .same { display: contents } .on { display: contents; font-size: 20px }
        \\.row { display: flex; flex-direction: column; justify-content: space-between; min-height: 60px } .blk { height: 10px; margin: 2px 0 } .tall { height: 90px }
        \\.ib { flex: 1; min-height: 5px } .same > .box { flex: 1 } .on + .row { height: 80px } .wide { width: 30px } .abs { position: absolute } .hid { display: none }
        ,
        // Grids with columns of different sizes, some of them their content's
        \\.blk { height: 10px } .tall { height: 30px; width: 90px } .box { display: grid; width: 400px; grid-template: "a b" / auto 1fr; gap: 3px 5px }
        \\.row { display: grid; grid-template-columns: 60px minmax(0, 2fr) 25% } .on.row { grid-template-columns: fit-content(80px) auto } .same { grid-area: b }
        \\.wide { grid-column: span 2; min-width: 120px } .on { padding: 0 7px } .ib { justify-self: start } .same + .on { grid-area: a }
        \\.abs { position: absolute } .hid { display: none } .on > .row { grid-template-columns: 50px 1fr; width: 200px } .blk + .same { grid-column: 1 }
        ,
        // Grids whose items go to rows, areas and implicit columns
        \\.blk { height: 10px } .tall { height: 30px; grid-row: span 2 } .box { display: grid; width: 300px; grid-template-columns: 1fr 1fr; gap: 3px 5px }
        \\.row { display: grid; grid-template-areas: "a b" "a c"; grid-auto-columns: 20px } .on.row { grid-auto-flow: column dense; grid-template-rows: auto auto }
        \\.same { grid-area: 1 / 1 } .wide { grid-column: span 3 } .ib { display: contents } .on { grid-row: 2; margin: 2px 0 } .same + .on { grid-area: c }
        \\.abs { position: absolute } .hid { display: none } .box::after { content: ""; grid-row: 1; height: 7px } .on > .box { display: inline-grid } .blk + .same { order: -1 }
        ,
        // Grids whose rows have sizes, in heights that come from around them
        \\.blk { min-height: 10px } .tall { height: 30px; grid-row: span 2 } .box { display: grid; height: 200px; grid-template-rows: auto 1fr 20%; gap: 3px 5px }
        \\.row { display: grid; min-height: 90px; grid-auto-rows: minmax(15px, auto) 2fr } .on.row { height: 50%; grid-template-rows: 1fr fit-content(12px) }
        \\.same { display: flex; height: 120px } .wide { min-height: 0; grid-column: 2 } .ib { display: contents } .on { margin: 2px 0 } .same + .on { display: flex; flex-direction: column; height: 150px }
        \\.abs { position: absolute; top: 2px; bottom: 9px } .hid { display: none } .on > .box { flex: 1; height: auto } .wide > .row { max-height: 40px } .blk + .same { height: 25% }
        ,
        // Grids that align and stretch their items, with heights and without
        \\.blk { min-height: 10px } .tall { height: 30px; align-self: center } .box { display: grid; grid-template-columns: 1fr 1fr; align-items: end; gap: 3px 5px }
        \\.row { display: grid; grid-template-columns: 1fr 1fr 1fr } .on.row { height: 120px; align-content: center } .wide { min-height: 60px; margin: auto 0 } .wide.row { place-content: space-between }
        \\.same { display: grid; height: 90px; place-items: center } .ib { height: 50% } .on { align-self: stretch; margin: 2px 0 } .same > .on { height: 100%; display: flex; flex-direction: column }
        \\.abs { position: absolute } .hid { display: none } .on > .blk { flex: 1 } .box > .same { height: auto } .box > .row { display: contents } .blk + .box { height: 25% }
        ,
        // Grids with as many columns as fit, without the empty ones, and names for
        // their lines
        \\.blk { height: 10px } .tall { height: 30px; grid-column: main } .box { display: grid; width: 300px; grid-template-columns: repeat(auto-fit, minmax(70px, 1fr)); gap: 3px 5px }
        \\.row { display: grid; grid-template-columns: [full-start] 20px [main-start] 1fr [main-end] 20px [full-end] } .on.row { width: 250px; grid-template-columns: 30px repeat(auto-fill, 40px 20px) }
        \\.same { display: grid; grid-template-columns: 15px repeat(10, 1fr) } .wide { grid-column: full } .ib { display: contents } .on { grid-column-end: span 2; margin: 2px 0 } .same + .on { width: 40px }
        \\.abs { position: absolute } .hid { display: none } .box.box::after { content: ""; height: 7px } .on > .box { width: auto; grid-template-columns: repeat(auto-fit, 60px) }
        ,
        // Grids whose items, text, ::before and ::after are in one flow of cells
        \\.blk { height: 10px } .tall { height: 30px; width: 90px } .same { display: contents } .on { display: contents; font-size: 20px }
        \\.box { display: grid; width: 200px; grid-template-columns: 1fr 1fr 1fr; gap: 3px 5px } .row { display: grid; grid-template-columns: max-content 1fr }
        \\.box::before { content: ""; height: 8px } .row::after { content: "x"; padding-top: 4px } .same + .row::before { content: ""; display: table }
        \\.wide { grid-column: span 2 } .ib { justify-self: start; height: 5px } .on > .box { grid-column: 2 } .abs { position: absolute } .hid { display: none }
        ,
        // Grids that place their items in their areas, from the left or the right
        \\.blk { height: 10px; width: 60px } .tall { height: 30px; justify-self: end } .box { display: grid; width: 260px; justify-items: center; padding-left: 10px }
        \\.row { display: grid; grid-template-columns: 1fr 1fr; gap: 3px 5px } .on.row { grid-template-columns: 90px max-content } .on { direction: rtl } .same { display: contents }
        \\.wide { width: 200px; justify-self: safe center } .ib { width: 50%; height: 5px; justify-self: self-start } .box > .box { grid-template-columns: 120px }
        \\.abs { position: absolute } .hid { display: none } .on > .blk { margin-left: auto } .on + .tall { grid-column: 2; margin: 0 4px } .blk + .blk { justify-self: right }
        ,
        // Grids with a column for each item, their vertical margins in the row
        \\.blk { height: 10px; margin: 3px 0 } .tall { height: 30px; width: 90px } .box { display: grid; width: 260px; grid-auto-flow: column; gap: 2px 4px; justify-content: center }
        \\.row { display: grid; grid: auto / auto-flow 1fr } .on.row { grid-auto-columns: 40px } .on { direction: rtl; margin-top: 6px } .same { display: contents }
        \\.wide { display: grid; grid-template-columns: 1fr 1fr } .ib { justify-self: end; height: 5px; margin-bottom: 7px } .box > .box { justify-content: normal; width: auto } .on > .box { grid-template-columns: repeat(auto-fill, minmax(70px, 1fr)) }
        \\.abs { position: absolute } .hid { display: none } .box::after { content: "x" } .on + .tall { grid-column: span 2 } .blk + .row { justify-content: space-between }
        ,
        // Rows whose growing and shrinking items are in display: contents boxes
        \\.blk { height: 10px; width: 60px } .tall { height: 30px; width: 150px } .same { display: contents } .on { display: contents; font-size: 20px }
        \\.box { display: flex; width: 200px; gap: 3px 5px } .row { display: flex; justify-content: space-between } .same > .box { flex-direction: row-reverse }
        \\.wide { flex: 1; height: 8px } .ib { width: 90px; flex-shrink: 0 } .on > .blk { margin-left: auto } .same + .row { align-items: center; float: left }
        \\.abs { position: absolute } .hid { display: none }
        ,
        // Containers whose items have an order, their children coming and going
        \\.blk { height: 10px; order: -1 } .tall { height: 30px; width: 80px; order: 2 } .same { display: contents } .ib { order: 1; flex: 1; min-height: 5px }
        \\.box { display: flex; flex-wrap: wrap; width: 200px; gap: 3px 5px; order: 1 } .row { display: flex; flex-direction: column; justify-content: center }
        \\.on { display: grid; grid-template-columns: 60px 1fr max-content; order: -2 } .wide { width: 120px; height: 8px } .on.box { flex-wrap: nowrap }
        \\.abs { position: absolute; order: -3 } .hid { display: none } .same > .row { height: 90px } .box > .on { width: 90px }
        ,
        // Tables with fixed columns, by turns, and cells without a row
        \\.box, .row { display: table; table-layout: fixed; width: 300px } .row { width: 100% } .on.row, .same > .box { width: auto } .on > .row { table-layout: auto }
        \\.box > div { display: table-row } .box > div > div, .row > div { display: table-cell } .blk { height: 10px; width: 60px } .tall { width: 350px; height: 30px }
        \\.ib { width: 25%; padding: 1px 4px } .wide { min-width: 80px; height: 20px } .on { padding: 3px } .same { display: flex; width: 200px } .same > div { flex: 1 }
        \\.abs { position: absolute } .hid { display: none } .on + div { width: 45px }
        ,
        // The UA's margins and paddings (see ua_tags), and declarations that
        // beat them
        \\.blk { height: 10px } .tall { height: 30px; margin-top: 0 } .box { padding: 1px 0 }
        \\.on { margin: 0 } .same { padding-left: 0 } .wide { width: 200px; margin-left: auto }
        \\.row { display: flex } .ib { display: inline-block; height: 12px } .abs { position: absolute }
        \\.hid { display: none } .on + .blk { margin-bottom: 0 }
        ,
    };
    const classes = [_][]const u8{ "blk", "tall", "box", "hid", "ib", "abs", "wide", "on", "row", "same" };
    // New elements on the last sheet: these have UA margins or paddings,
    // lists inside lists lose theirs
    const ua_tags = [_][]const u8{ "div", "span", "p", "ul", "ol", "li", "dl", "dd", "h1", "blockquote", "hr", "pre" };

    for (sheets, 0..) |sheet, seed| {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        const sm = &frame._style_manager;
        const arena = testing.arena_allocator;

        const doc = frame.document;
        const html = (try doc.createElement("html", null, frame)).asNode();
        _ = try doc.asNode().appendChild(html, frame);
        const body = (try doc.createElement("body", null, frame)).asNode();
        _ = try html.appendChild(body, frame);
        const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
        try style_el.asNode().setTextContent(sheet, frame);
        _ = try body.appendChild(style_el.asNode(), frame);
        const root = (try doc.createElement("div", null, frame)).asNode();
        _ = try body.appendChild(root, frame);

        var prng: std.Random.DefaultPrng = .init(seed + 1);
        const random = prng.random();

        // Every element made, in or out of the tree
        var els: std.ArrayList(*Element) = .empty;
        try els.append(arena, root.as(Element));
        var kept: usize = 0;

        const Measured = struct { top: f64, left: f64, height: f64, width: f64, content: f64, scroll: f64 };
        const measure = struct {
            fn all(list: []const *Element, out: *std.ArrayList(Measured), owner: *Frame) !void {
                out.clearRetainingCapacity();
                for (list) |el| {
                    if (el.asNode().isConnected() == false) {
                        continue;
                    }
                    // One walk for both, from the parent's kept origin: the
                    // same sums, grouped differently
                    const origin = layout.boxOrigin(el, owner, owner);
                    try std.testing.expectApproxEqAbs(layout.boxTop(el, owner), origin.y, 1e-9);
                    try std.testing.expectApproxEqAbs(el.horizontalPosition(owner), origin.x, 1e-9);
                    try out.append(testing.arena_allocator, .{
                        .top = layout.boxTop(el, owner),
                        .left = el.horizontalPosition(owner),
                        .height = layout.boxHeight(el, owner),
                        .width = layout.boxWidth(el, owner),
                        .content = layout.contentWidth(el, .clipped, owner),
                        .scroll = layout.contentHeight(el, owner),
                    });
                }
            }
        }.all;
        var got: std.ArrayList(Measured) = .empty;
        var want: std.ArrayList(Measured) = .empty;

        for (0..300) |step| {
            const target = els.items[random.uintLessThan(usize, els.items.len)];
            const node = target.asNode();
            switch (random.uintLessThan(u8, 11)) {
                // A new element, appended or inserted before a child
                0, 1, 2 => if (node.isConnected() and els.items.len < 120) {
                    const tag = if (seed == sheets.len - 1) ua_tags[random.uintLessThan(usize, ua_tags.len)] else if (random.boolean()) "div" else "span";
                    const el = try doc.createElement(tag, null, frame);
                    if (random.boolean()) {
                        const class = classes[random.uintLessThan(usize, classes.len)];
                        try el.setAttribute(comptime .wrap("class"), try String.init(arena, class, .{}), frame);
                    }
                    try els.append(arena, el);
                    const before = if (random.boolean()) node.firstChild() else null;
                    _ = try node.insertBefore(el.asNode(), before, frame);
                },
                // Removed, to come back later
                3 => if (node != root and node.isConnected()) {
                    target.remove(frame);
                },
                // Moved, or brought back
                4, 5 => {
                    const to = els.items[random.uintLessThan(usize, els.items.len)].asNode();
                    if (node != root and to.isConnected() and node.contains(to) == false) {
                        const before = if (random.boolean()) to.firstChild() else null;
                        if (before != node) {
                            _ = try to.insertBefore(node, before, frame);
                        }
                    }
                },
                6, 7, 8 => if (node != root) {
                    const class = if (random.uintLessThan(u8, 4) == 0) "" else classes[random.uintLessThan(usize, classes.len)];
                    try target.setAttribute(comptime .wrap("class"), try String.init(arena, class, .{}), frame);
                },
                // Focus moves, sometimes to nothing
                9 => if (node.isConnected()) {
                    doc.setActiveElement(if (random.uintLessThan(u8, 5) == 0) null else target, frame);
                },
                else => if (node.isConnected()) {
                    if (node.firstChild()) |first| {
                        if (first._type == .cdata) {
                            _ = try node.removeChild(first, frame);
                        } else {
                            _ = try node.insertBefore(try doc.createTextNode("text"), first, frame);
                        }
                    } else {
                        _ = try node.appendChild(try doc.createTextNode("text"), frame);
                    }
                },
            }

            // A few reads, so the memo holds some boxes and not others
            for (0..random.uintLessThan(u8, 4)) |_| {
                const el = els.items[random.uintLessThan(usize, els.items.len)];
                if (el.asNode().isConnected()) {
                    switch (random.uintLessThan(u8, 4)) {
                        0 => _ = layout.boxTop(el, frame),
                        1 => _ = layout.boxWidth(el, frame),
                        // Leaves a line cursor for a step to make stale
                        2 => _ = el.horizontalPosition(frame),
                        else => _ = layout.boxHeight(el, frame),
                    }
                }
            }
            if (random.uintLessThan(u8, 3) != 0) {
                continue;
            }

            // Hit tests that skip by the bands they have, which the steps
            // had to drop if a box moved, against ones that walk everything
            var hits: [64]?*Element = undefined;
            for (&hits, 0..) |*hit, n| {
                hit.* = try doc.hitTestVertical(@floatFromInt(n * 8), frame);
            }
            for (hits, 0..) |hit, n| {
                const y: f64 = @floatFromInt(n * 8);
                sm.hit_bands.complete = false;
                const walked = try doc.hitTestVertical(y, frame);
                if (walked != hit) {
                    std.debug.print("sheet {d} step {d} y {d}: stale bands\n", .{ seed, step, y });
                    return error.StaleBands;
                }
                // ... and by the bands that walk recorded
                try testing.expectEqual(true, sm.hit_bands.complete);
                try testing.expectEqual(walked, try doc.hitTestVertical(y, frame));
            }

            // The walk places a box from what it read on the way down; each
            // box asked on its own must land in the same place
            const Placed = struct { el: *Element, order: PaintOrder, top: f64, left: f64, bottom: f64, right: f64 };
            var placed: std.ArrayList(Placed) = .empty;
            var tw = TreeWalker.Full.init(html, .{});
            while (tw.next()) |n| {
                const el = n.is(Element) orelse continue;
                var shown = true;
                var chain: std.ArrayList(*Element) = .empty;
                var up: ?*Element = el;
                while (up) |e| : (up = e.asNode().parentElement()) {
                    if (sm.hasDisplayNone(e)) {
                        shown = false;
                    }
                    try chain.append(arena, e);
                }
                if (shown == false or sm.isHitTestable(el) == false) {
                    continue;
                }
                var stacking: Stacking = .{};
                var i = chain.items.len;
                while (i > 0) {
                    i -= 1;
                    stacking = try .of(arena, stacking, chain.items[i], sm.hitFacts(chain.items[i]), sm);
                }
                const top = layout.boxTop(el, frame);
                const left = el.horizontalPosition(frame);
                try placed.append(arena, .{
                    .el = el,
                    .order = stacking.order(el, sm),
                    .top = top,
                    .left = left,
                    .bottom = top + layout.boxHeight(el, frame),
                    .right = left + el.boxAxis(frame, .width),
                });
            }
            for (0..24) |_| {
                const x: f64 = @floatFromInt(random.uintLessThan(u16, 320));
                const y: f64 = @floatFromInt(random.uintLessThan(u16, 400));
                // The box that paints over the others, the later on a tie
                var expected: ?*Element = null;
                var expected_order: PaintOrder = undefined;
                for (placed.items) |p| {
                    if (y >= p.top and y <= p.bottom and x >= p.left and x <= p.right) {
                        if (expected == null or p.order.covers(expected_order, frame)) {
                            expected = p.el;
                            expected_order = p.order;
                        }
                    }
                }
                const hit = try doc.hitTest(x, y, frame);
                if (hit != expected) {
                    std.debug.print("sheet {d} step {d} point {d},{d}: hit {?*} expected {?*}\n", .{ seed, step, x, y, hit, expected });
                    return error.WrongHit;
                }
            }

            const version = sm.layoutVersion();
            try measure(els.items, &got, frame);
            const extent = doc.extent();
            if (sm.layoutVersion() == version and sm.layout_memo.version == version) {
                kept += 1;
            }
            // From nothing: no style memo either
            frame.page_group.style_version += 1;
            try measure(els.items, &want, frame);
            for (got.items, want.items, 0..) |g, w, i| {
                if (std.meta.eql(g, w) == false) {
                    std.debug.print("sheet {d} step {d} box {d}: got {any} want {any}\n", .{ seed, step, i, g, w });
                    return error.StaleLayout;
                }
            }
            try testing.expectEqual(doc.extent(), extent);
            // Sometimes start the next steps from an empty memo
            if (random.boolean()) {
                sm.layout_bumps += 1;
            }
            // ... and sometimes with bands for them to make stale
            if (random.boolean()) {
                _ = try doc.hitTestVertical(0, frame);
            }
        }
        // The memo did survive changes, or this checked nothing
        try testing.expect(kept > 20);
    }
}

test "StyleManager: memo: a box turned display: contents holds no place of its parent's flow" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(".c { display: contents }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div><span class=c><span id=inner><div style='margin-top: 11px'></div></span></span><div id=after></div></div>");
    const inner = doc.getElementById("inner").?;
    const after = doc.getElementById("after").?;

    // The walk places after at position 2 of the div's flow, the span's
    // child being inside inner's box
    _ = try doc.hitTestVertical(0, frame);
    // Now that child is the div's at position 2, and after moves to 3:
    // dropping the offsets from the contents span on, inner's child mustn't
    // count as one of the placed ones
    try inner.setAttribute(comptime .wrap("class"), try String.init(testing.arena_allocator, "c", .{}), frame);
    _ = try doc.hitTestVertical(0, frame);
    const kept = layout.boxTop(after, frame);
    frame.page_group.style_version += 1;
    try testing.expectEqual(layout.boxTop(after, frame), kept);
}

test "StyleManager: memo: a change after a display: contents child drops the places of its children" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try body.as(Element).setAttribute(comptime .wrap("style"), comptime .wrap("margin: 0"), frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div><div><span style='display: contents' id=wrap><div id=child></div></span><b id=gone></b></div></div>");
    const wrap = doc.getElementById("wrap").?;
    const child = doc.getElementById("child").?;

    // The flow is wrap, child, gone at positions 0, 1, 2
    try testing.expectEqual(0, layout.boxTop(child, frame));
    _ = layout.boxTop(doc.getElementById("gone").?, frame);
    // The places from 1 on go: that's child's, inside wrap, not the next
    // sibling's
    doc.getElementById("gone").?.remove(frame);
    // An element before child takes position 1, which its read places:
    // child, now at 2, mustn't hold the offset it had at 1
    const line = try doc.createElement("b", null, frame);
    _ = try wrap.asNode().insertBefore(line.asNode(), child.asNode(), frame);
    _ = layout.boxTop(line, frame);
    const kept = layout.boxTop(child, frame);
    frame.page_group.style_version += 1;
    try testing.expectEqual(layout.boxTop(child, frame), kept);
    try testing.expect(kept > 0);
}

test "StyleManager: memo: a height write moves only what's stacked below it" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try body.as(Element).setAttribute(comptime .wrap("style"), comptime .wrap("margin: 0"), frame);
    try Frame.parse.htmlAsChildren(frame, body,
        \\<div id=a><div id=b><div id=c><div id=d style="height:10px"></div> <div id=e style="height:20px"></div></div><div id=f><div id=g style="height:30px"></div></div><div id=h style="height:40px"></div></div><div id=i style="height:50px"><div id=k style="position:absolute"></div></div></div>
    );
    const ids = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i" };
    var els: [ids.len]*Element = undefined;
    for (ids, &els) |id, *el| {
        el.* = doc.getElementById(id).?;
    }
    const a, const b, const c, const d, const e, const f, const g, const h, const i = els;

    const tops = struct {
        fn of(all: []const *Element, owner: *Frame) [ids.len]f64 {
            var out: [ids.len]f64 = undefined;
            for (all, &out) |el, *top| {
                top.* = layout.boxTop(el, owner);
            }
            return out;
        }
    }.of;

    try testing.expectEqual([_]f64{ 0, 0, 0, 0, 10, 30, 30, 60, 100 }, tops(&els, frame));
    try testing.expectEqual(150, doc.extent().height);
    const layout_bumps = sm.layout_bumps;
    const version = frame.page_group.style_version;

    // c grows: its following siblings (f, h) move, and so does b's (i), since
    // b and a are as tall as their content. Nothing before them moves, nor
    // inside c and f.
    const c_style = (try c.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    try c_style.setProperty("height", "100px", null, frame);
    for ([_]*Element{ b, c, d, e, g }) |el| {
        try testing.expect(sm.layout_memo.getCachedOffset(el, el.asNode().parentElement().?) != null);
    }
    for ([_]*Element{ f, h, i }) |el| {
        try testing.expectEqual(null, sm.layout_memo.getCachedOffset(el, el.asNode().parentElement().?));
    }
    for ([_]*Element{ d, e, f, g, h, i }) |el| {
        try testing.expect(sm.layout_memo.getCachedLayout(el, .box_height) != null);
    }
    for ([_]*Element{ a, b, c }) |el| {
        try testing.expectEqual(null, sm.layout_memo.getCachedLayout(el, .box_height));
    }
    try testing.expectEqual([_]f64{ 0, 0, 0, 0, 10, 100, 100, 130, 170 }, tops(&els, frame));
    try testing.expectEqual(220, doc.extent().height);

    // A declared height stops it: with b's set, d moves e, and nothing past b
    const b_style = (try b.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    try b_style.setProperty("height", "200px", null, frame);
    try testing.expectEqual([_]f64{ 0, 0, 0, 0, 10, 100, 100, 130, 200 }, tops(&els, frame));
    try testing.expectEqual(250, doc.extent().height);
    _ = try c_style.removeProperty("height", frame);
    try testing.expectEqual(null, sm.layout_memo.getCachedOffset(f, b));
    try testing.expect(sm.layout_memo.getCachedOffset(i, a) != null);
    try testing.expect(sm.layout_memo.getCachedLayout(a, .box_height) != null);
    try testing.expectEqual([_]f64{ 0, 0, 0, 0, 10, 30, 30, 60, 200 }, tops(&els, frame));
    try testing.expectEqual(250, doc.extent().height);

    // An out-of-flow box takes no room: its height moves nothing
    const k = doc.getElementById("k").?;
    try testing.expectEqual(200, layout.boxTop(k, frame));
    try testing.expectEqual(0, layout.contentHeight(i, frame));
    const k_style = (try k.getOrCreateStyle(frame)).asCSSStyleDeclaration();
    try k_style.setProperty("height", "30px", null, frame);
    try testing.expect(sm.layout_memo.getCachedOffset(k, i) != null);
    try testing.expect(sm.layout_memo.getCachedLayout(i, .content_height) != null);
    try testing.expectEqual(30, layout.boxHeight(k, frame));

    // None of it dropped the whole layout memo
    try testing.expectEqual(layout_bumps, sm.layout_bumps);
    try testing.expectEqual(version, frame.page_group.style_version);
}

test "StyleManager: memo: inherited values, any query order" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const div = try frame.window._document.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<p><b style="pointer-events: none"><i style="visibility: hidden"><s style="opacity: 0"><u></u></s></i></b></p>
    );
    const p = div.asNode().firstChild().?.as(Element);
    const b = p.asNode().firstChild().?.as(Element);
    const i = b.asNode().firstChild().?.as(Element);
    const s = i.asNode().firstChild().?.as(Element);
    const u = s.asNode().firstChild().?.as(Element);

    // The deepest first stores every ancestor, each resolved against its parent
    try testing.expectEqual(true, sm.hasPointerEventsNone(u));
    try testing.expectEqual(6, sm.visibility.memo.count());
    try testing.expectEqual(Visibility.Computed{ .visibility_hidden = true, .pointer_events_none = true, .in_opacity_zero = true }, sm.visibility.memo.get(u).?);
    try testing.expectEqual(Visibility.Computed{ .visibility_hidden = true, .pointer_events_none = true }, sm.visibility.memo.get(i).?);
    try testing.expectEqual(Visibility.Computed{ .box = .block_level }, sm.visibility.memo.get(p).?);

    try testing.expectEqual(false, sm.isHidden(u, .{}));
    try testing.expectEqual(true, sm.isHidden(u, .{ .check_visibility = true }));
    try testing.expectEqual(true, sm.isHidden(u, .{ .check_opacity = true }));
    try testing.expectEqual(true, sm.isHidden(s, .{ .check_opacity = true }));
    try testing.expectEqual(false, sm.isHidden(i, .{ .check_opacity = true }));
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(i));
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(b));
    try testing.expectEqual(true, sm.hasPointerEventsNone(b));
    try testing.expectEqual(false, sm.hasPointerEventsNone(p));

    // A DOM change drops the memo; a middle element first, then below and above it
    try p.setStyle("display: none", frame);
    try testing.expectEqual(true, sm.isHidden(i, .{}));
    try testing.expectEqual(true, sm.isHidden(u, .{}));
    // display itself isn't inherited
    try testing.expectEqual(false, sm.hasDisplayNone(u));
    try testing.expectEqual(true, sm.hasDisplayNone(p));
    try testing.expectEqual(true, sm.hasPointerEventsNone(u));
    try testing.expectEqual(false, sm.hasPointerEventsNone(p));
    try testing.expectEqual(true, sm.isHidden(p, .{}));
    try testing.expectEqual(false, sm.isHidden(div, .{}));

    try p.setStyle("", frame);
    try testing.expectEqual(false, sm.isHidden(u, .{}));
    try testing.expectEqual(true, sm.hasPointerEventsNone(s));
}

test "StyleManager: memo: a descendant overrides inherited visibility and pointer-events" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const div = try frame.window._document.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<b style="visibility: hidden; pointer-events: none"><i style="visibility: visible; pointer-events: auto"><s><u style="visibility: inherit; pointer-events: unset"></u></s></i></b>
    );
    const b = div.asNode().firstChild().?.as(Element);
    const i = b.asNode().firstChild().?.as(Element);
    const s = i.asNode().firstChild().?.as(Element);
    const u = s.asNode().firstChild().?.as(Element);

    // Deepest first resolves the whole path in one walk; top-down hits the
    // memo one level up each time
    for ([_][4]*Element{ .{ u, s, i, b }, .{ b, i, s, u } }) |order| {
        frame.page_group.style_version += 1; // drop the memo
        for (order) |el| {
            try testing.expectEqual(el == b, sm.isHidden(el, .{ .check_visibility = true }));
            try testing.expectEqual(el == b, sm.hasPointerEventsNone(el));
        }
    }

    try i.setStyle("", frame);
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(u));
    try testing.expectEqual(true, sm.hasPointerEventsNone(u));

    // inherit wins the cascade like any value, over a weaker declaration
    try b.setStyle("visibility: inherit !important; visibility: hidden; pointer-events: inherit !important; pointer-events: none", frame);
    try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(u));
    try testing.expectEqual(false, sm.hasPointerEventsNone(b));

    // An invalid value is dropped, so the parent's value still inherits
    try b.setStyle("visibility: hidden; pointer-events: none", frame);
    try u.setStyle("visibility: bogus; pointer-events: bogus", frame);
    try testing.expectEqual(true, sm.hasVisibilityHiddenInherited(u));
    try testing.expectEqual(true, sm.hasPointerEventsNone(u));
}

test "StyleManager: revert on visibility and pointer-events inherits" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div class=\"x\"></div><div class=\"x\"></div>");
    const a = body.firstChild().?.as(Element);
    const b = a.asNode().nextSibling().?.as(Element);

    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(".x { visibility: hidden; pointer-events: none }", frame);
    _ = try body.insertBefore(style_el.asNode(), a.asNode(), frame);

    // No UA style sets either property, so the inline revert beats the class
    // and inherits the body's values, instead of being dropped as invalid.
    try a.setStyle("visibility: revert; pointer-events: revert", frame);
    try b.setStyle("visibility: REVERT-LAYER; pointer-events: revert-layer", frame);
    for ([_]*Element{ a, b }) |el| {
        try testing.expectEqual(false, sm.hasVisibilityHiddenInherited(el));
        try testing.expectEqual(false, sm.hasPointerEventsNone(el));
    }
}

// Every element of a deep chain probed in document order, the shape of an
// interactivity pass. Walking all ancestors per probe would cascade each
// element once per descendant; the memo cascades it once.
test "StyleManager: memo: probing a deep tree stays linear" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const DEPTH = 1000;
    const top = try buildDivChain(frame, DEPTH);

    frame.page_group.style_version += 1; // drop the memo
    const before = sm.visibility.cascades;
    var current: ?*Element = top;
    while (current) |el| {
        const child = if (el.asNode().firstChild()) |c| c.as(Element) else null;
        // only the deepest one declares it
        try testing.expectEqual(child == null, sm.hasPointerEventsNone(el));
        current = child;
    }
    try testing.expectEqual(DEPTH, sm.visibility.cascades - before);
}

fn buildDivChain(frame: *Frame, depth: usize) !*Element {
    const doc = frame.window._document;
    // Bottom-up: appending under a deep parent walks its ancestors
    var top = try doc.createElement("div", null, frame);
    try top.setStyle("pointer-events: none", frame);
    for (1..depth) |_| {
        const div = try doc.createElement("div", null, frame);
        _ = try div.asNode().appendChild(top.asNode(), frame);
        top = div;
    }
    return top;
}

test "StyleManager: ruleInserted: append joins the buckets without a rebuild" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    // No whitespace between the elements: they must be adjacent siblings
    try Frame.parse.htmlAsChildren(frame, body, "<div class=\"a\"></div><div class=\"b\"></div><div class=\"c\"></div>");
    const a = body.firstChild().?.as(Element);
    const b = a.asNode().nextSibling().?.as(Element);
    const c = b.asNode().nextSibling().?.as(Element);

    // The fragment parser skips a <style>'s ready work, which is what creates
    // and registers its sheet; a connected insert runs it.
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(".a { display: none }", frame);
    _ = try body.insertBefore(style_el.asNode(), a.asNode(), frame);
    const sheet = style_el._sheet orelse return error.NoSheet;

    try testing.expectEqual(true, sm.isHidden(a, .{}));
    try testing.expectEqual(false, sm.isHidden(b, .{}));
    try testing.expectEqual(false, sm.dirty);

    // Appended to the last sheet: no rebuild, but the memo is stale
    _ = try sheet.insertRule(".b { display: none }", 1, frame);
    try testing.expectEqual(false, sm.dirty);
    try testing.expectEqual(true, sm.isHidden(b, .{}));
    try testing.expectEqual(false, sm.isHidden(c, .{}));

    // A later append wins over the earlier one at equal specificity
    _ = try sheet.insertRule(".b { display: block }", 2, frame);
    try testing.expectEqual(false, sm.dirty);
    try testing.expectEqual(false, sm.isHidden(b, .{}));

    // Inserting in the middle rebuilds; the cascade must agree either way
    _ = try sheet.insertRule(".c { display: none }", 0, frame);
    try testing.expectEqual(true, sm.dirty);
    try testing.expectEqual(true, sm.isHidden(c, .{}));
    try testing.expectEqual(false, sm.isHidden(b, .{}));
    try testing.expectEqual(false, sm.dirty);

    // At-rules always rebuild
    _ = try sheet.insertRule("@media (min-width: 1px) { .c { display: block } }", 4, frame);
    try testing.expectEqual(true, sm.dirty);
    try testing.expectEqual(false, sm.isHidden(c, .{}));
}

test "StyleManager: sheetAdded: a sheet after the others joins without a rebuild" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div class=\"a\"></div><div class=\"b\"></div><div class=\"c\"></div>");
    const a = body.firstChild().?.as(Element);
    const b = a.asNode().nextSibling().?.as(Element);
    const c = b.asNode().nextSibling().?.as(Element);

    const first = (try doc.createElement("style", null, frame)).asNode();
    try first.setTextContent(".a { display: none }", frame);
    _ = try body.insertBefore(first, a.asNode(), frame);
    // Nothing built yet: rebuilds
    try testing.expectEqual(true, sm.dirty);
    try testing.expectEqual(true, sm.isHidden(a, .{}));

    // After the first: pending, and its rules win at equal specificity
    const second = (try doc.createElement("style", null, frame)).asNode();
    try second.setTextContent(".b { display: none } .a { display: block }", frame);
    _ = try body.appendChild(second, frame);
    try testing.expectEqual(false, sm.dirty);
    try testing.expectEqual(1, sm.pending_sheets.items.len);
    try testing.expectEqual(false, sm.isHidden(a, .{}));
    try testing.expectEqual(true, sm.isHidden(b, .{}));
    try testing.expectEqual(0, sm.pending_sheets.items.len);
    try testing.expectEqual(false, sm.dirty);

    // Ahead of the others: rebuilds
    const ahead = (try doc.createElement("style", null, frame)).asNode();
    try ahead.setTextContent(".c { display: none } .b { display: block }", frame);
    _ = try body.insertBefore(ahead, first, frame);
    try testing.expectEqual(true, sm.dirty);
    try testing.expectEqual(true, sm.isHidden(c, .{}));
    try testing.expectEqual(true, sm.isHidden(b, .{}));

    // A layer rebuilds when it's added. Unlayered, .c wins over it.
    const layered = (try doc.createElement("style", null, frame)).asNode();
    try layered.setTextContent("@layer x { .c { display: block } .b { display: block } }", frame);
    _ = try body.appendChild(layered, frame);
    try testing.expectEqual(1, sm.pending_sheets.items.len);
    try testing.expectEqual(true, sm.isHidden(c, .{}));
    try testing.expectEqual(true, sm.isHidden(b, .{}));
    try testing.expectEqual(0, sm.pending_sheets.items.len);

    // A rule inserted in a pending sheet is added once, with the sheet
    const last = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    _ = try body.appendChild(last.asNode(), frame);
    const sheet = last._sheet orelse return error.NoSheet;
    _ = try sheet.insertRule(".b { display: block }", 0, frame);
    try testing.expectEqual(false, sm.dirty);
    const before = sm.next_doc_order;
    try testing.expectEqual(false, sm.isHidden(b, .{}));
    try testing.expectEqual(before + 1, sm.next_doc_order);
}

test "StyleManager: sheetReplacing: the last sheet's rules are replaced without a rebuild" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div class=\"a\"></div><div class=\"b\"></div>");
    const a = body.firstChild().?.as(Element);
    const b = a.asNode().nextSibling().?.as(Element);

    const first = (try doc.createElement("style", null, frame)).asNode();
    try first.setTextContent(".a { display: none }", frame);
    _ = try body.insertBefore(first, a.asNode(), frame);
    const last = (try doc.createElement("style", null, frame)).asNode();
    try last.setTextContent(".b { display: none } .a { content: \"one\" } .a { cursor: wait }", frame);
    _ = try body.appendChild(last, frame);
    try testing.expectEqual(true, sm.isHidden(b, .{}));
    try testing.expectString("\"one\"", sm.contentValue(a).?);
    try testing.expectString("wait", sm.cascadedValue(frame.local_arena, a, .cursor).?);

    // Its old rules go, bucketed, lazy or the full cascade's, and the new ones
    // come last
    try last.setTextContent(".a { display: block } .a { cursor: move }", frame);
    try testing.expectEqual(false, sm.dirty);
    try testing.expectEqual(3, sm.retired.items.len);
    try testing.expectEqual(false, sm.isHidden(a, .{}));
    try testing.expectEqual(false, sm.isHidden(b, .{}));
    try testing.expectEqual(null, sm.contentValue(a));
    try testing.expectString("move", sm.cascadedValue(frame.local_arena, a, .cursor).?);
    try testing.expectEqual(false, sm.dirty);

    try last.setTextContent(".b { display: none }", frame);
    try testing.expectEqual(false, sm.dirty);
    try testing.expectEqual(true, sm.isHidden(a, .{}));
    try testing.expectEqual(true, sm.isHidden(b, .{}));

    // An earlier sheet rebuilds, which frees what was retired
    try first.setTextContent(".a { display: inline }", frame);
    try testing.expectEqual(true, sm.dirty);
    try testing.expectEqual(false, sm.isHidden(a, .{}));
    try testing.expectEqual(0, sm.retired.items.len);

    // A sheet the document adopted, after its own
    const sheet = try CSSStyleSheet.init(frame);
    try sheet.replaceRules(".b { display: block }", frame);
    try doc._adopted_style_sheets.set(&.{sheet}, doc, frame);
    try testing.expectEqual(false, sm.isHidden(b, .{}));
    try sheet.replaceRules(".b { display: none }", frame);
    try testing.expectEqual(false, sm.dirty);
    try testing.expectEqual(1, sm.pending_sheets.items.len);
    try testing.expectEqual(true, sm.isHidden(b, .{}));

    // With nothing tracked it adds no rule, and `last`'s .b rule is back.
    // After the sheet that did, it's replaced without a rebuild just the same.
    try sheet.replaceRules(".b { outline: 1px solid }", frame);
    try testing.expectEqual(true, sm.isHidden(b, .{}));
    try sheet.replaceRules(".b { outline: 2px solid }", frame);
    try testing.expectEqual(false, sm.dirty);
    try testing.expectEqual(1, sm.pending_sheets.items.len);
    try testing.expectEqual(true, sm.isHidden(b, .{}));

    // Adopted twice, its rules are in the cascade twice: rebuilds
    try doc._adopted_style_sheets.set(&.{ sheet, sheet }, doc, frame);
    try testing.expectEqual(true, sm.isHidden(b, .{}));
    try sheet.replaceRules(".b { display: block }", frame);
    try testing.expectEqual(true, sm.dirty);
    try testing.expectEqual(false, sm.isHidden(b, .{}));
}

test "StyleManager: selectsOnlyPseudoElements" {
    for ([_][]const u8{ ".a::before", ".a:before", ".a:AFTER", ".a::before, .b:first-line", "a > b::marker", ".a:hover::after" }) |text| {
        try testing.expectEqual(true, selectsOnlyPseudoElements(text));
    }
    for ([_][]const u8{ ".a", ".a::before, .b", ".a, .b::before", ".a\\:before", "[data-x=\"::before\"]", ":is(.a, .b)::before, .c", ".a:beforeish", ".a:not(.b)" }) |text| {
        try testing.expectEqual(false, selectsOnlyPseudoElements(text));
    }
}

test "StyleManager: content rules no element matches aren't kept" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div class=\"probe\"></div>");
    const probe = body.firstChild().?.as(Element);

    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(
        \\.icon-a:before { content: "\f000" }
        \\.icon-b::before, .icon-c::after { content: "\f001" }
        \\.probe { content: "probe" }
    , frame);
    _ = try body.insertBefore(style_el.asNode(), probe.asNode(), frame);

    try testing.expectString("\"probe\"", sm.contentValue(probe).?);
    try testing.expectEqual(1, sm.lazy_rules.get(.content).?.rules.items.len);
}

test "StyleManager: animation rules no element matches aren't kept" {
    testing.test_session.experimental_features.animation = true;
    defer testing.test_session.experimental_features = .{};
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div class=\"probe\"></div>");
    const probe = body.firstChild().?.as(Element);

    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(
        \\.spinner::before { animation: spin 1s infinite }
        \\.dot-a:after, .dot-b::after { animation-name: pulse }
        \\.probe { animation: fade 1s }
    , frame);
    _ = try body.insertBefore(style_el.asNode(), probe.asNode(), frame);

    try testing.expectEqual(1, sm.animation(probe).count());
    try testing.expectEqual(1, sm.animation_rules.get(.shorthand).rules.items.len);
    try testing.expectEqual(0, sm.animation_rules.get(.name).rules.items.len);
}

test "StyleManager: animations aren't kept without the experimental feature" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div class=\"probe\"></div>");
    const probe = body.firstChild().?.as(Element);

    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(
        \\@keyframes fade { to { opacity: 0 } }
        \\.probe { animation: fade 1s; display: block }
    , frame);
    _ = try body.insertBefore(style_el.asNode(), probe.asNode(), frame);

    // The rebuild still cascades the rest of the block
    try testing.expectEqual(false, sm.hasDisplayNone(probe));
    try testing.expectEqual(0, sm.animation(probe).count());
    try testing.expectEqual(0, sm.animation_rules.get(.shorthand).rules.items.len);
    try testing.expectEqual(0, sm.keyframes.count());
}

test "StyleManager: ruleInserted: a rule for a block ::before drops the memos it changes" {
    const layout = @import("layout.zig");
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div class=\"a\"></div><div class=\"b\"></div>");
    const a = body.firstChild().?.as(Element);
    const b = a.asNode().nextSibling().?.as(Element);

    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(".a::before { content: \"\"; display: block; height: 20px }", frame);
    _ = try body.appendChild(style_el.asNode(), frame);
    const sheet = style_el._sheet orelse return error.NoSheet;
    try testing.expectEqual(20, layout.boxHeight(a, frame));
    const empty = layout.boxHeight(b, frame);

    const version = frame.page_group.style_version;
    _ = try sheet.insertRule(".b::before { content: \"b\" }", 1, frame);
    _ = try sheet.insertRule(".b::before { height: 30px }", 2, frame);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expectEqual(20, layout.boxHeight(a, frame));
    try testing.expectEqual(empty, layout.boxHeight(b, frame));

    _ = try sheet.insertRule(".a::before { height: 40px }", 3, frame);
    try testing.expectEqual(40, layout.boxHeight(a, frame));
    // Its content and height were already there
    _ = try sheet.insertRule(".b::before { display: block }", 4, frame);
    try testing.expectEqual(30, layout.boxHeight(b, frame));
}

test "StyleManager: ruleInserted: a content rule keeps the memos" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, "<div class=\"a\"></div>");
    const a = body.firstChild().?.as(Element);

    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(".a { content: \"first\" }", frame);
    _ = try body.insertBefore(style_el.asNode(), a.asNode(), frame);
    const sheet = style_el._sheet orelse return error.NoSheet;
    try testing.expectString("\"first\"", sm.contentValue(a).?);

    // CSS-in-JS inserts its rules one at a time, many of them pseudo-element
    // content
    const version = frame.page_group.style_version;
    _ = try sheet.insertRule(".a::before { content: \"\" }", 1, frame);
    _ = try sheet.insertRule(".a { content: \"second\" }", 2, frame);
    try testing.expectEqual(false, sm.dirty);
    try testing.expectEqual(version, frame.page_group.style_version);
    try testing.expectString("\"second\"", sm.contentValue(a).?);
}

// Child-combinator rules whose subject compound has no id, class or tag
// (Tailwind 3's `.space-x-N > :not([hidden]) ~ :not([hidden])`, Tailwind 4's
// `:where(.space-x-N > :not(:last-child))`, Bootstrap's `.row > *`) are filed
// under the parent compound. Counts the Geometry cascade's lookups: matches
// is what the parent buckets prune, probes is what they cost.
test "StyleManager: work: child-combinator rules keyed by parent" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;
    const GeometryGroup = @TypeOf(sm.geometry);

    const SPACE_RULES = 40;
    const css = comptime blk: {
        var text: []const u8 = ".row > * { width: 100% }\n";
        for (0..SPACE_RULES) |i| {
            text = text ++ std.fmt.comptimePrint(
                \\.space-x-{d} > :not([hidden]) ~ :not([hidden]) {{ margin-left: {d}px }}
                \\:where(.gap-x-{d} > :not(:last-child)) {{ margin-right: {d}px }}
                \\
            , .{ i, i, i, i });
        }
        break :blk text;
    };

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body,
        \\<div class="space-x-4"><span></span><span></span><span></span><span></span><span></span><span></span><span></span><span></span></div><div class="row"><div></div><div></div><div></div><div></div></div><div><div></div><div></div><div></div><div></div></div><div class="gap-x-4"><span></span><span></span><span></span><span></span></div>
    );
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(css, frame);
    _ = try body.insertBefore(style_el.asNode(), body.firstChild(), frame);

    // Each row's parent, then its children
    var elements: [24]*Element = undefined;
    var count: usize = 0;
    var it = style_el.asNode().nextSibling();
    while (it) |node| : (it = node.nextSibling()) {
        elements[count] = node.as(Element);
        count += 1;
        var child = node.firstChild();
        while (child) |c| : (child = c.nextSibling()) {
            elements[count] = c.as(Element);
            count += 1;
        }
    }
    try testing.expectEqual(elements.len, count);

    try sm.rebuildIfDirty();
    GeometryGroup.work = .{};
    for (elements) |el| {
        _ = sm.geometryProps(el);
    }
    const work = GeometryGroup.work;

    // The cascade the counts describe
    const spans = elements[1..9];
    try testing.expectEqual(Length{ .unit = .px }, sm.geometryProps(spans[0]).margin_left);
    try testing.expectEqual(Length{ .value = 4, .unit = .px }, sm.geometryProps(spans[1]).margin_left);
    try testing.expectEqual(Length{ .value = 100, .unit = .percent }, sm.geometryProps(elements[10]).width);
    try testing.expectEqual(Length{}, sm.geometryProps(elements[15]).width);
    const gap_spans = elements[20..24];
    try testing.expectEqual(Length{ .value = 4, .unit = .px }, sm.geometryProps(gap_spans[0]).margin_right);
    try testing.expectEqual(Length{ .unit = .px }, sm.geometryProps(gap_spans[3]).margin_right);

    // Filed in `other`, every element was matched against all 81 rules:
    // 24 * 81 = 1944 matches for 27 probes. Now each child of a keyed parent
    // matches its one rule, at the price of probing every element's parent:
    // the 4 rows' <body> tag, each child's parent tag plus its class if any.
    try testing.expectEqual(Work{
        .probes = (24 + 3) + (4 + 8 * 2 + 4 * 2 + 4 * 1 + 4 * 2),
        .matches = 8 + 4 + 4,
    }, work);
}

test "StyleManager: work: a `>` rule is skipped when the parent lacks its keys" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;
    const GeometryGroup = @TypeOf(sm.geometry);

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body,
        \\<ul class="a menu b"><li><span></span></li><li><span></span></li></ul><ul><li></li></ul><div id="top"><span></span></div><div><span></span></div>
    );
    const menu = body.firstChild().?;
    const plain_list = menu.nextSibling().?;
    const top = plain_list.nextSibling().?;
    const plain_div = top.nextSibling().?;

    // A foreign element named like a tag matches the tag selector
    const foreign = (try doc.createElementNS("urn:x", "li", frame)).asNode();
    _ = try body.appendChild(foreign, frame);
    const foreign_span = (try doc.createElement("span", null, frame)).asNode();
    _ = try foreign.appendChild(foreign_span, frame);

    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(
        \\li:nth-child(1) > span { height: 1px }
        \\li:nth-child(2) > span { height: 2px }
        \\li:nth-child(6) > span { height: 6px }
        \\ul.menu > li { width: 10px }
        \\#top > span { width: 3px }
    , frame);
    _ = try body.insertBefore(style_el.asNode(), body.firstChild(), frame);

    const first_item = menu.firstChild().?;
    const second_item = first_item.nextSibling().?;
    const elements = [_]*Element{
        first_item.firstChild().?.as(Element),
        second_item.firstChild().?.as(Element),
        first_item.as(Element),
        second_item.as(Element),
        plain_list.firstChild().?.as(Element),
        top.firstChild().?.as(Element),
        plain_div.firstChild().?.as(Element),
    };

    try sm.rebuildIfDirty();
    GeometryGroup.work = .{};
    for (elements) |el| {
        _ = sm.geometryProps(el);
    }
    const work = GeometryGroup.work;

    try testing.expectEqual(Length{ .value = 1, .unit = .px }, sm.geometryProps(elements[0]).height);
    try testing.expectEqual(Length{ .value = 2, .unit = .px }, sm.geometryProps(elements[1]).height);
    try testing.expectEqual(Length{ .value = 10, .unit = .px }, sm.geometryProps(elements[2]).width);
    try testing.expectEqual(Length{ .value = 10, .unit = .px }, sm.geometryProps(elements[3]).width);
    try testing.expectEqual(Length{}, sm.geometryProps(elements[4]).width);
    try testing.expectEqual(Length{ .value = 3, .unit = .px }, sm.geometryProps(elements[5]).width);
    try testing.expectEqual(Length{}, sm.geometryProps(elements[6]).width);
    try testing.expectEqual(Length{}, sm.geometryProps(elements[6]).height);
    // The 6th child of body
    try testing.expectEqual(Length{ .value = 6, .unit = .px }, sm.geometryProps(foreign_span.as(Element)).height);

    // Without the parent's keys every span matched its 4 rules and every li
    // its one: 4 * 4 + 3 = 19. Now a span under an li matches the li rules,
    // last first, until one sets its height: all 3 for the first li's, 2 for
    // the second's. The one under #top matches its own, the one under a
    // plain div none, and the li of a list without the class none.
    try testing.expectEqual(3 + 2 + 1 + 1 + 0 + 1 + 0, work.matches);
}

// Rules next to each other in a list that share everything left of their
// subject compound fail together where that part fails: one match, then the
// walk steps over the rest.
test "StyleManager: work: rules sharing a left part fail together" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;
    const GeometryGroup = @TypeOf(sm.geometry);

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body,
        \\<div class="sec"><p class="item"></p></div><div class="sec"><p class="item"></p></div>
    );
    const first = body.firstChild().?;
    const second = first.nextSibling().?;

    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(
        \\.sec + .sec .item:not(.x1) { width: 1px }
        \\.sec + .sec .item:not(.x2) { width: 2px }
        \\.sec + .sec .item:not(.x3) { width: 3px }
        \\.sec + .sec .item:not(.x4) { width: 4px }
        \\.sec ~ .sec .item:not(.x5) { height: 5px }
    , frame);
    _ = try body.insertBefore(style_el.asNode(), body.firstChild(), frame);
    try sm.rebuildIfDirty();

    // No .sec before the first one: its .item passes the ancestor filter and
    // every subject compound, and fails `.sec +` once for the four rules,
    // `.sec ~` once for the other.
    GeometryGroup.work = .{};
    const outside = sm.geometryProps(first.firstChild().?.as(Element));
    try testing.expectEqual(Length{}, outside.width);
    try testing.expectEqual(Length{}, outside.height);
    try testing.expectEqual(2, GeometryGroup.work.matches);

    // Under the second, the last rule of each left part wins and the ones
    // it beats aren't matched.
    GeometryGroup.work = .{};
    const inside = sm.geometryProps(second.firstChild().?.as(Element));
    try testing.expectEqual(Length{ .value = 4, .unit = .px }, inside.width);
    try testing.expectEqual(Length{ .value = 5, .unit = .px }, inside.height);
    try testing.expectEqual(2, GeometryGroup.work.matches);
}

test "StyleManager: sameLeft" {
    const arena = testing.arena_allocator;
    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ ".a .b", ".a .c", true },
        .{ ".a > .b", ".a > i:not(.x)", true },
        .{ ".a ~ .a .b + .b *", ".a ~ .a .b + .b span", true },
        .{ "[x*=\"1\"] li:nth-child(2) > a", "[x*=\"1\"] li:nth-child(2) > b", true },
        // nothing left of a lone compound
        .{ ".a", ".a", false },
        .{ ".a .b", ".a > .b", false },
        .{ ".a .b", ".c .b", false },
        .{ ".a .b .c", ".a .c", false },
        .{ "[x*=\"1\"] li:nth-child(2) > a", "[x*=\"2\"] li:nth-child(2) > a", false },
        .{ "[x*=\"1\"] li:nth-child(2) > a", "[x*=\"1\"] li:nth-child(3) > a", false },
        .{ ".a:not(.b .c) i", ".a:not(.b .d) i", false },
    };
    for (cases) |case| {
        const a = try SelectorParser.parseList(arena, case[0]);
        const b = try SelectorParser.parseList(arena, case[1]);
        try testing.expectEqual(case[2], sameLeft(a[0], b[0]));
    }
}

// A descendant rule whose ancestor compounds no ancestor's tag, id or classes
// can satisfy is skipped without a walk up the tree. The filters are dropped
// on every tree or class change, so a move or a new class is seen.
test "StyleManager: work: a descendant rule is skipped when no ancestor has its keys" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;
    const GeometryGroup = @TypeOf(sm.geometry);

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body,
        \\<div class="outer"><div class="inner"><span></span></div></div><div class="inner"><span></span></div><div><span></span></div><section id="app"><p><span></span></p></section>
    );
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    try style_el.asNode().setTextContent(
        \\.outer .inner span { width: 5px }
        \\#app p > span { height: 2px }
    , frame);
    _ = try body.insertBefore(style_el.asNode(), body.firstChild(), frame);

    const outer = style_el.asNode().nextSibling().?;
    const lone_inner = outer.nextSibling().?;
    const plain = lone_inner.nextSibling().?;
    const app = plain.nextSibling().?;
    const spans = [_]*Element{
        outer.firstChild().?.firstChild().?.as(Element),
        lone_inner.firstChild().?.as(Element),
        plain.firstChild().?.as(Element),
        app.firstChild().?.firstChild().?.as(Element),
    };

    try sm.rebuildIfDirty();
    GeometryGroup.work = .{};
    for (spans) |el| {
        _ = sm.geometryProps(el);
    }
    const work = GeometryGroup.work;

    try testing.expectEqual(Length{ .value = 5, .unit = .px }, sm.geometryProps(spans[0]).width);
    try testing.expectEqual(Length{}, sm.geometryProps(spans[1]).width);
    try testing.expectEqual(Length{}, sm.geometryProps(spans[2]).width);
    try testing.expectEqual(Length{ .value = 2, .unit = .px }, sm.geometryProps(spans[3]).height);
    try testing.expectEqual(Length{}, sm.geometryProps(spans[3]).width);

    // Without the filter each span matched both its tag's rules: 4 * 2 = 8.
    // Now only the first span matches the .outer rule, and only the last the
    // #app one (the second span's .inner isn't enough).
    try testing.expectEqual(2, work.matches);

    // Moved under .outer .inner
    _ = try outer.firstChild().?.appendChild(spans[2].asNode(), frame);
    try testing.expectEqual(Length{ .value = 5, .unit = .px }, sm.geometryProps(spans[2]).width);

    // An ancestor gaining the missing class
    try body.as(Element).setAttribute(comptime .wrap("class"), comptime .wrap("outer"), frame);
    try testing.expectEqual(Length{ .value = 5, .unit = .px }, sm.geometryProps(spans[1]).width);

    // and losing it
    try body.as(Element).setAttribute(comptime .wrap("class"), comptime .wrap("other"), frame);
    try testing.expectEqual(Length{}, sm.geometryProps(spans[1]).width);
    try outer.as(Element).setAttribute(comptime .wrap("class"), comptime .wrap("other"), frame);
    try testing.expectEqual(Length{}, sm.geometryProps(spans[0]).width);
    try testing.expectEqual(Length{}, sm.geometryProps(spans[2]).width);

    // An id
    try app.as(Element).setAttribute(comptime .wrap("id"), comptime .wrap("gone"), frame);
    try testing.expectEqual(Length{}, sm.geometryProps(spans[3]).height);
    try plain.as(Element).setAttribute(comptime .wrap("id"), comptime .wrap("app"), frame);
    _ = try plain.appendChild(app.firstChild().?, frame);
    try testing.expectEqual(Length{ .value = 2, .unit = .px }, sm.geometryProps(spans[3]).height);

    // An ancestor gaining the id, nothing moving
    const p_el = plain.firstChild().?;
    try testing.expectEqual(spans[3].asNode(), p_el.firstChild().?);
    try plain.as(Element).setAttribute(comptime .wrap("id"), comptime .wrap("gone"), frame);
    try testing.expectEqual(Length{}, sm.geometryProps(spans[3]).height);
    try plain.as(Element).setAttribute(comptime .wrap("id"), comptime .wrap("app"), frame);
    try testing.expectEqual(Length{ .value = 2, .unit = .px }, sm.geometryProps(spans[3]).height);

    // Filtered under one tree, then through a detached one into another
    try outer.as(Element).setAttribute(comptime .wrap("class"), comptime .wrap("outer"), frame);
    const holder = (try doc.createElement("div", null, frame)).asNode();
    const inner = outer.firstChild().?;
    try testing.expectEqual(Length{ .value = 5, .unit = .px }, sm.geometryProps(spans[0]).width);
    _ = try lone_inner.appendChild(spans[0].asNode(), frame);
    try testing.expectEqual(Length{}, sm.geometryProps(spans[0]).width);
    _ = try holder.appendChild(spans[0].asNode(), frame);
    _ = try inner.appendChild(holder, frame);
    try testing.expectEqual(Length{ .value = 5, .unit = .px }, sm.geometryProps(spans[0]).width);

    // What can't add a bit to a filter keeps them all
    const kept = sm.ancestors.memo.count();
    try testing.expect(kept != 0);
    try spans[1].setAttribute(comptime .wrap("style"), comptime .wrap("color: red"), frame);
    try body.as(Element).setAttribute(comptime .wrap("class"), comptime .wrap("other unused"), frame);
    _ = try body.appendChild((try doc.createElement("div", null, frame)).asNode(), frame);
    _ = try body.removeChild(plain, frame);
    try testing.expectEqual(kept, sm.ancestors.memo.count());
}

test "StyleManager: parent-keyed and :where rules keep their priority" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const sm = &frame._style_manager;

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try html.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body,
        \\<div class="a"><p></p><p class="x"></p><p></p><p></p></div><section class="a"><p></p></section>
    );
    const style_el = (try doc.createElement("style", null, frame)).as(Element.Html.Style);
    // `div > *` (0,0,1) beats the later :where (0,0,0); the :where beats
    // the earlier `*` (0,0,0) on document order; `.a > .x + *` keys on
    // `.a` past the `+`; `.a:active > *` can't match, and isn't filed.
    try style_el.asNode().setTextContent(
        \\* { width: 30px }
        \\div > * { width: 20px }
        \\:where(.a > *) { width: 10px }
        \\.a > .x + * { margin-left: 5px }
        \\.a:active > * { margin-right: 7px }
    , frame);
    _ = try body.insertBefore(style_el.asNode(), body.firstChild(), frame);

    const div = style_el.asNode().nextSibling().?.as(Element);
    const section = div.asNode().nextSibling().?.as(Element);
    const ps = div.asNode().firstChild().?;
    const x = ps.nextSibling().?;
    const after_x = x.nextSibling().?.as(Element);

    try sm.rebuildIfDirty();
    try testing.expectEqual(Length{ .value = 20, .unit = .px }, sm.geometryProps(ps.as(Element)).width);
    try testing.expectEqual(Length{ .value = 10, .unit = .px }, sm.geometryProps(section.asNode().firstChild().?.as(Element)).width);
    try testing.expectEqual(Length{ .value = 30, .unit = .px }, sm.geometryProps(section).width);
    try testing.expectEqual(Length{ .value = 5, .unit = .px }, sm.geometryProps(after_x).margin_left);
    try testing.expectEqual(Length{ .unit = .px }, sm.geometryProps(after_x.asNode().nextSibling().?.as(Element)).margin_left);
    try testing.expectEqual(Length{ .unit = .px }, sm.geometryProps(after_x).margin_right);

    // `*`
    try testing.expectEqual(1, sm.geometry.document.other_rules.len);
    try testing.expectEqual(1, sm.geometry.document.parent.tag.count());
    try testing.expectEqual(1, sm.geometry.document.parent.class.count());
    try testing.expectEqual(2, sm.geometry.document.parent.class.get("a").?.len);
}
