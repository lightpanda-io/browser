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

const RecyclingAllocator = @import("../RecyclingAllocator.zig");

const js = @import("js/js.zig");

const Page = @import("Page.zig");
const Session = @import("Session.zig");
const Factory = @import("Factory.zig");
const EventManagerBase = @import("EventManagerBase.zig");

const properties = @import("css/properties.zig");

const Blob = @import("webapi/Blob.zig");
const Node = @import("webapi/Node.zig");
const Window = @import("webapi/Window.zig");
const Element = @import("webapi/Element.zig");
const FileList = @import("webapi/FileList.zig");
const FontFaceSet = @import("webapi/css/FontFaceSet.zig");
const PointList = @import("webapi/svg/PointList.zig");
const StringList = @import("webapi/svg/StringList.zig");
const EventTarget = @import("webapi/EventTarget.zig");
const AnimatedRect = @import("webapi/svg/AnimatedRect.zig");
const AnimatedLength = @import("webapi/svg/AnimatedLength.zig");
const AnimatedNumber = @import("webapi/svg/AnimatedNumber.zig");
const AnimatedString = @import("webapi/svg/AnimatedString.zig");
const WorkerGlobalScope = @import("webapi/WorkerGlobalScope.zig");
const HTMLCollection = @import("webapi/collections/HTMLCollection.zig");
const AnimatedEnumeration = @import("webapi/svg/AnimatedEnumeration.zig");
const AnimatedTransformList = @import("webapi/svg/AnimatedTransformList.zig");
const AnimatedPreserveAspectRatio = @import("webapi/svg/AnimatedPreserveAspectRatio.zig");
const StreamConsumer = @import("webapi/net/body_consume.zig").StreamConsumer;

const Allocator = std.mem.Allocator;

// What the Pages whose documents can reach each other (an opener and its
// popups) share: the DOM arena and factory, the JS identity map and the side
// tables keyed by DOM objects. It lives until its last Page is gone, so an
// object it holds keeps a plain *PageGroup. A realm, which can die first, is
// kept through a handle (js/handle.zig) instead.
const PageGroup = @This();

session: *Session,

// Shared by all the realms that can reach each other. A job can queue one for
// another realm, and they run in the order they were queued.
microtask_queue: js.MicrotaskQueue,

// The Pages in this group (Page._group_node).
pages: std.DoublyLinkedList = .{},

// Popups closed by window.close(). Their Window can still be used by the
// other Pages' JS.
closed_pages: std.ArrayList(*Page) = .empty,

// Every live WorkerGlobalScope of the Pages in this group. A worker's
// event manager can hold listeners for a target that is freed eagerly here.
worker_scopes: std.DoublyLinkedList = .{},

// DOM version used to invalidate cached state of "live" collections. Ideally
// this would be on the Frame (and that's where it used to be). But getting the
// frame from a DOM mutation call is [relatively] expensive. You can't use
// the bridge-injected *Frame, because that's the frame where the JS is being
// executed, which might not be the *Frame that owns the node. We don't store
// *Frame in node (think of the memory!), so we have to iterate through its
// parents, find the Document, which has the frame.
// So the choice is between making every DOM mutation (which has to increase
// the dom_version) + every read (which has to check the version) slow, or
// putting this here, and having an DOM mutation in Frame 1 invalidate a
// cached lookup on Frame 2. We picked the latter.
dom_version: usize = 0,

// Parser inserts don't increment dom_version, but they still need to invalidate
// live collections, so we count them here, and expose the combined counters as
// collectionVersion().
parser_inserts: usize = 0,

// Moves for every change that can alter a selector match or cascaded value,
// non-tree state included, but not for attribute writes no selector reads
// nor tree changes whose entries the StyleManager dropped itself (see
// frame/change.zig); validates the StyleManager memo.
style_version: usize = 0,

// Moves for the changes only getComputedStyle's cascade sees. This moves
// none of the versions above.
cascade_version: usize = 0,

// Whether any of these documents ever defined a custom element.
has_custom_elements: bool = false,

// The next Element._style_slot to hand out.
next_style_slot: u32 = 1,

// ShadowRoot._order of the next one attached
next_shadow_root_order: u32 = 0,

// The slots of elements that left their document (see
// StyleManager.releaseSlot), handed out again before next_style_slot grows:
// the records are indexed by slot and never shrink.
free_style_slots: std.ArrayList(u32) = .empty,

// DOM object factory for these documents.
factory: Factory,

// Lives as long as this group. Document / Frame / Factory / DOM objects
// allocate out of this.
_arena: *lp.Arena,
arena: Allocator,

_recycling: RecyclingAllocator,
recycling: Allocator,

// Lazily-created per-node state, kept out of the nodes themselves because
// few nodes ever need it. Keyed by node pointer and held here, not by a
// Frame or Document: the state belongs to the node whichever realm touches
// it, and follows the node across documents (adoption) with no migration.
// Nodes live until this group does, so a key is never reused.

// See Attribute.List for what this is. TL;DR: proper DOM Attribute Nodes are
// fat yet rarely needed. We only create them on-demand, but still need proper
// identity (a given attribute should return the same *Attribute), so we do
// a look here, keyed by (list, name). We don't store this in the Element or
// Attribute.List.Entry because that would require additional space per
// element / Attribute.List.Entry even though we'll create very few (if any)
// actual *Attributes.
attribute_lookup: Element.Attribute.List.Lookup = .empty,

// Canonical pool for attribute names that aren't in String.intern's.
// Every Attribute's entry's name is either a String intern or held here.
// This is both a memory optimization (deduping attribute names) and a performance
// optimization (since we can compare strings by just their pointer)
attribute_names: std.StringHashMapUnmanaged(void) = .empty,

// Namespace URIs of attributes, other than the ones Attribute.Namespace names.
// Attribute.Namespace is an index into this.
attribute_namespaces: std.StringArrayHashMapUnmanaged(void) = .empty,

// The custom property names (`--name`) declared in these documents.
css_custom_names: properties.CustomNames = .{},

// Same as attribute_lookup, but instead of individual attributes, this is for
// the return of elements.attributes.
attribute_named_node_map_lookup: std.AutoHashMapUnmanaged(usize, *Element.Attribute.NamedNodeMap) = .empty,

// Lazily-created style, classList, and dataset objects. Only stored for elements
// that actually access these features via JavaScript, saving 24 bytes per element.
element_styles: Element.StyleLookup = .empty,
// Computed-style views handed out by window.getComputedStyle. The computed
// variant is a stateless lazy view, so one per (element, pseudo-element)
// suffices — and Chrome returns the same object for repeated calls, so
// identity is also conformance.
element_computed_styles: Element.ComputedStyleLookup = .empty,
element_datasets: Element.DatasetLookup = .empty,
element_class_lists: Element.ClassListLookup = .empty,
element_rel_lists: Element.RelListLookup = .empty,
element_part_lists: Element.PartListLookup = .empty,
element_token_lists: Element.TokenListLookup = .empty,
element_shadow_roots: Element.ShadowRootLookup = .empty,
element_scroll_positions: Element.ScrollPositionLookup = .empty,
element_namespace_uris: Element.NamespaceUriLookup = .empty,
svg_animated_enumerations: AnimatedEnumeration.Lookup = .empty,
svg_animated_lengths: AnimatedLength.Lookup = .empty,
svg_animated_numbers: AnimatedNumber.Lookup = .empty,
svg_animated_preserve_aspect_ratios: AnimatedPreserveAspectRatio.Lookup = .empty,
svg_animated_rects: AnimatedRect.Lookup = .empty,
svg_animated_strings: AnimatedString.Lookup = .empty,
svg_animated_transform_lists: AnimatedTransformList.Lookup = .empty,
_svg_point_lists: PointList.Lookup = .empty,
_svg_string_lists: StringList.Lookup = .empty,

// The collections getElementsByTagName returned that JS still holds.
tag_name_collections: HTMLCollection.TagNameLookup = .empty,

// Same as above, but for Nodes (slot assigments apply to both Element AND
// Text nodes)
_assigned_slots: Node.AssignedSlotLookup = .empty,
_manual_slot_assignments: Node.AssignedSlotLookup = .empty,

// Origin map for same-origin context sharing. Entries live as long as this
// group.
origins: std.StringHashMapUnmanaged(*js.Origin) = .empty,

// Blob URL store for URL.createObjectURL.
blob_urls: Blob.UrlMap = .empty,

_file_lists: std.ArrayList(*FileList) = .empty,

_font_face_sets: std.ArrayList(*FontFaceSet) = .empty,

// Stream bodies still being read by text(), json() and the like.
_body_reads: std.DoublyLinkedList = .{},

// Identity tracking for the main world. All main-world contexts of the Pages
// in this group share it, ensuring object identity works across
// same-origin frames.
identity: js.Identity,

// Finalizer callbacks for Zig instances exposed to v8 from these documents.
// Keyed by Zig instance ptr. The backing FinalizerCallback.Identity structs
// come from Browser.fc_identity_pool so they outlive this group (and the
// Session) for v8 weak-callback safety.
finalizer_callbacks: std.AutoHashMapUnmanaged(usize, js.FinalizerCallback) = .empty,

// Event listener registration for every Frame of the Pages in this
// group. This used to be per-frame, but a listener belongs to the target, e.g.
// a Node, and the Node can be reached and live beyond its Frame.
event_listeners: EventManagerBase,

// Persisted v8 handles owned by this group. Handles that outlive it are
// reset on teardown; handles that can be released early are dropped
// individually. See js.GlobalTracker.
globals: js.GlobalTracker,

// Allocated in its own arena, which deinit releases last.
pub fn init(session: *Session) !*PageGroup {
    const gpa = session.browser.app.allocator;
    const arena = try session.arena_factory.acquire("Page.arena");
    errdefer arena.release();

    const self = try arena.allocator().create(PageGroup);

    const microtask_queue = session.browser.env.newMicrotaskQueue();
    errdefer microtask_queue.deinit();

    self.* = .{
        .factory = undefined,
        .recycling = undefined,
        .session = session,
        .microtask_queue = microtask_queue,
        ._arena = arena,
        .arena = arena.allocator(),
        ._recycling = .init(arena.allocator()),
        .globals = .init(gpa),
        .identity = .{ .allocator = gpa },
        .event_listeners = .init(gpa),
    };
    self.recycling = self._recycling.allocator();
    return self;
}

// Whether another Page can reach this one's documents.
pub fn isShared(self: *const PageGroup) bool {
    const first = self.pages.first orelse return false;
    return first.next != null;
}

// Called by Page.deinit, once the Page's frames are gone. The last Page out
// tears the group down.
pub fn removePage(self: *PageGroup, page: *Page) void {
    self.pages.remove(&page._group_node);
    if (self.pages.first == null) {
        self.deinit();
    }
}

// A closed popup leaves the open Pages, but stays until the group goes.
pub fn parkPage(self: *PageGroup, page: *Page) !void {
    try self.closed_pages.append(self.arena, page);
    self.pages.remove(&page._group_node);
}

// The open top-level window named `name`, for window.open's target.
pub fn findWindowByName(self: *const PageGroup, name: []const u8) ?*Page {
    var node = self.pages.first;
    while (node) |n| : (node = n.next) {
        const page: *Page = @fieldParentPtr("_group_node", n);
        const window = page.frame.window;
        if (!window._closed and std.mem.eql(u8, window._name, name)) {
            return page;
        }
    }
    return null;
}

pub fn trackFontFaceSet(self: *PageGroup, fonts: *FontFaceSet) !void {
    try self._font_face_sets.append(self.arena, fonts);
}

// Clears the opener of every Page here that `opener` opened: its frame is
// being torn down.
pub fn forgetOpener(self: *const PageGroup, opener: *const Window) void {
    var node = self.pages.first;
    while (node) |n| : (node = n.next) {
        const page: *Page = @fieldParentPtr("_group_node", n);
        if (page.frame.window._opener == opener) {
            page.frame.window._opener = null;
        }
    }
}

fn deinit(self: *PageGroup) void {
    const page_pool = &self.session.browser.page_pool;
    for (self.closed_pages.items) |page| {
        page.deinitFrames();
        page_pool.destroy(page);
    }
    self.closed_pages = .empty;

    {
        var svg_point_lists = self._svg_point_lists.valueIterator();
        while (svg_point_lists.next()) |list| {
            list.*.deinit(self);
        }

        var svg_transform_lists = self.svg_animated_transform_lists.valueIterator();
        while (svg_transform_lists.next()) |list| {
            list.*.deinit(self);
        }
    }

    {
        if (comptime lp.IS_DEBUG) {
            std.debug.assert(self.blob_urls.count() == 0);
        }

        // Defensive cleanup
        var it = self.blob_urls.valueIterator();
        while (it.next()) |entry| {
            entry.blob.releaseRef(self);
        }
        self.blob_urls = .empty;
    }

    for (self._file_lists.items) |file_list| {
        for (file_list._files) |file| {
            file._proto.releaseRef(self);
        }
    }
    self._file_lists = .empty;

    for (self._font_face_sets.items) |fonts| {
        fonts.releaseRef(self);
    }
    self._font_face_sets = .empty;

    StreamConsumer.releasePending(self);

    const session = self.session;
    lp.metrics.js_heap_size_bytes.observe(session.browser.env.isolate.getHeapStatistics().total_physical_size);
    session.browser.reportJsHeap();
    defer session.browser.env.memoryPressureNotification(.moderate);

    self.identity.deinit();

    // Force cleanup all remaining finalized objects.
    {
        var it = self.finalizer_callbacks.valueIterator();
        while (it.next()) |fc| {
            fc.deinit(self);
        }
        self.finalizer_callbacks = .empty;
    }

    self.globals.deinit();
    self.event_listeners.deinit();

    if (comptime lp.IS_DEBUG) {
        std.debug.assert(self.origins.count() == 0);
    }
    // Defensive cleanup in case origins leaked.
    {
        const app = session.browser.app;
        var it = self.origins.valueIterator();
        while (it.next()) |value| {
            value.*.deinit(app);
        }
        self.origins = .empty;
    }

    self.factory.deinit();
    self.microtask_queue.deinit();
    self._arena.release();
}

// Called when an EventTarget is eagerly freed. Any listener it installed need
// to be freed.
pub fn removeTarget(self: *PageGroup, target: *EventTarget) void {
    self.event_listeners.removeTarget(target);
    var node = self.worker_scopes.first;
    while (node) |n| : (node = n.next) {
        const wgs: *WorkerGlobalScope = @alignCast(@fieldParentPtr("_page_node", n));
        wgs._event_manager.removeTarget(target);
    }
}

// For what needs a Page but has none of its own, like a document without a
// browsing context. Any Page of the group will do.
pub fn firstPage(self: *const PageGroup) *Page {
    return @fieldParentPtr("_group_node", self.pages.first.?);
}
