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

// Invalidation events. Every change that can make a cached read stale (live
// collections, the StyleManager memo, the layout observers) is reported here,
// saying what happened, and only here are the versions bumped, through the
// primitives at the bottom (domChanged, styleChanged, ...).
//
// Tree events fire from the leaves (Frame.removeNode, Frame._insertNodeRelative)
// right after the link/unlink and before anything that can run script, so
// script never reads a cache built before the mutation.

const std = @import("std");
const lp = @import("lightpanda");
const log = lp.log;

const Frame = @import("../Frame.zig");
const observers = @import("observers.zig");
const user_input = @import("user_input.zig");
const StyleManager = @import("../StyleManager.zig");

const Node = @import("../webapi/Node.zig");
const CData = @import("../webapi/CData.zig");
const Element = @import("../webapi/Element.zig");
const ShadowRoot = @import("../webapi/ShadowRoot.zig");

const String = lp.String;

/// What reported a style change, for Page.style_changes
pub const Cause = enum {
    class,
    style, // the style attribute, or an inline write
    attribute, // any other one a selector or the engine reads
    tree,
    parser,
    fragment, // innerHTML and the like, into a connected parent
    text,
    state, // value, checked, selectedness, :defined, an open popover
    hover,
    focus,
    image,
    document, // :target, designMode
    rules,
    shadow, // a shadow root attached, a slot's assignment
};

/// How a page's style changes of one cause were taken. Changes nothing reads
/// (an attribute no selector names, a detached tree's) aren't counted.
pub const Tally = struct {
    // The StyleManager dropped what the change reaches, or found nothing to
    scoped: u32 = 0,
    // The style stamp moved: every memo of the page goes
    full: u32 = 0,
    // ... of which those that found entries to drop. A stamp between two
    // reads costs nothing: the memos are empty.
    live: u32 = 0,
    // The entries those dropped, the frame's own
    lost: u64 = 0,
};

pub const Tallies = std.EnumArray(Cause, Tally);

// Counted only for a page whose line gets written (see report)
inline fn counting() bool {
    return (comptime lp.IS_DEBUG) and log.enabled(.frame, .debug);
}

fn scoped(frame: *Frame, cause: Cause) void {
    if (counting()) {
        frame.page.style_changes.getPtr(cause).scoped += 1;
    }
}

/// One debug line per page, when it's torn down: each cause that changed a
/// style, as scoped/full/live/lost (see Tally).
pub fn report(tallies: *const Tallies) void {
    if (counting() == false) {
        return;
    }
    var buf: [640]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    for (std.enums.values(Cause)) |cause| {
        const tally = tallies.get(cause);
        if (tally.scoped == 0 and tally.full == 0) {
            continue;
        }
        writer.print("{s}:{d}/{d}/{d}/{d} ", .{ @tagName(cause), tally.scoped, tally.full, tally.live, tally.lost }) catch break;
    }
    const counts = writer.buffered();
    if (counts.len != 0) {
        log.debug(.frame, "style changes", .{ .counts = counts });
    }
}

pub fn attributeSet(element: *Element, name: String, old: ?String, new: String, frame: *Frame) void {
    // By pointer: a short String's str() points into it
    attributeChanged(element, name, if (old) |*o| o.str() else null, new.str(), frame);
}

/// A style attribute write no selector can see (see Attribute.List.putInertStyle).
pub fn inertStyleSet(element: *Element, frame: *Frame) void {
    if (element.ownerFrame(frame)) |owner| {
        owner._style_manager.hitInputWritten();
        cascadeReads(owner, comptime .wrap("style"), frame);
    }
    if (detachedHandled(element.asNode(), frame) == false) {
        scoped(frame, .style);
        layoutObserversChanged(frame);
    }
}

/// An image's natural size changed (it loaded, failed or lost its source):
/// its box and its aspect ratio follow it.
pub fn imageSized(element: *Element, frame: *Frame) void {
    if (element.ownerFrame(frame) == null or detachedHandled(element.asNode(), frame)) {
        return;
    }
    renderingChanged(frame, .image);
}

pub fn attributeRemoved(element: *Element, name: String, old: String, frame: *Frame) void {
    attributeChanged(element, name, old.str(), null, frame);
}

fn attributeChanged(element: *Element, name: String, old: ?[]const u8, new: ?[]const u8, frame: *Frame) void {
    if (liveCollectionsRead(element, name)) {
        frame.page_group.dom_version += 1;
    }
    // A frameless document (DOMParser, XHR) has no styles
    const owner = element.ownerFrame(frame) orelse return;
    owner._style_manager.hitInputWritten();
    owner._style_manager.ancestorTokensChanged(element, name, old, new);
    cascadeReads(owner, name, frame);
    if (owner._style_manager.readsAttribute(name.str()) == false and sizesButton(element, name) == false) {
        // no selector reads it, and neither does the engine
        return;
    }
    if (detachedHandled(element.asNode(), frame)) {
        return;
    }
    var cause: Cause = .attribute;
    if (name.eql(comptime .wrap("style"))) {
        cause = .style;
        if (owner._style_manager.styleAttributeChanged(element, old, new)) {
            scoped(frame, .style);
            layoutObserversChanged(frame);
            return;
        }
    } else if (name.eql(comptime .wrap("class"))) {
        cause = .class;
        if (owner._style_manager.classChanged(element, old, new)) {
            // the stylemanager handled the classChange (maybe it was a noop
            // maybe there was an optimized path). Whatever the case, we don't
            // need to signal a rendering change.
            scoped(frame, .class);
            layoutObserversChanged(frame);
            return;
        }
    }
    renderingChanged(frame, cause);
}

// A button input is as wide as its value (see Input.naturalSize). Not in
// StyleManager's always_read: every other element's value would drop the
// layout too.
fn sizesButton(element: *Element, name: String) bool {
    if (name.eql(comptime .wrap("value")) == false) {
        return false;
    }
    const input = element.is(Element.Html.Input) orelse return false;
    return switch (input._input_type) {
        .submit, .reset, .button => true,
        else => false,
    };
}

pub fn childInserted(parent: *Node, child: *Node, frame: *Frame) void {
    treeChanged(parent, child, child.previousSibling(), child.nextSibling(), .inserted, frame);
}

pub fn childRemoved(parent: *Node, child: *Node, previous_sibling: ?*Node, next_sibling: ?*Node, frame: *Frame) void {
    hoverDetached(parent, child, frame);
    user_input.captureDetached(child, frame);
    treeChanged(parent, child, previous_sibling, next_sibling, .removed, frame);
}

// The pointer is still over where the subtree was, so (like Chrome) its
// ancestors stay :hover: the hover moves to `parent`. Chrome then hit tests
// again at the next style update, we wait for the next pointer move. Only the
// removed subtree's matches change, and treeChanged already drops them.
fn hoverDetached(parent: *Node, child: *Node, frame: *Frame) void {
    const page = frame.page;
    const target = page.input_hover_target orelse return;
    if (child.isHostIncludingInclusiveAncestorOf(target.asNode()) == false) {
        return;
    }
    if (parent.is(Element)) |el| {
        page.input_hover_target = el;
    } else if (parent.is(ShadowRoot)) |shadow| {
        page.input_hover_target = shadow.getHost();
    } else {
        // <html> itself: nothing in this document stays hovered, nor does
        // the <iframe> holding it
        page.input_hover_target = null;
        hoverChanged(target, null, frame);
    }
}

fn treeChanged(parent: *Node, child: *Node, previous: ?*Node, next: ?*Node, op: StyleManager.TreeChange, frame: *Frame) void {
    frame.page_group.dom_version += 1;
    if (op == .inserted) {
        // Attached or not: a subtree moved into a detached one is one more
        // move away from being inserted back
        if (parent.ownerFrame(frame)) |owner| {
            owner._style_manager.ancestorsMoved(child);
        }
    }
    if (detachedHandled(parent, frame)) {
        // A removed child takes its entries along, out of parent's tree
        if (op == .inserted or detachedHandled(child, frame)) {
            return;
        }
        styleChanged(frame, .tree);
        return;
    }
    if (parent.ownerFrame(frame)) |owner| {
        if (owner._style_manager.treeChanged(parent, child, previous, next, op)) {
            scoped(frame, .tree);
        } else {
            // style manager wasn't able to restrict the change to a part of
            // the tree, we need to invalidate everything
            styleChanged(frame, .tree);
        }
    }
    if (parent.is(Element.Html.TextArea)) |textarea| {
        // Its text is its default value
        stateChanged(textarea.asElement(), .value, frame);
    }
    layoutObserversChanged(frame);
}

/// Not domChanged: live collections keep their cursors mid-parse, and the
/// parser's root memo stays valid (an insertion never changes an existing
/// node's root).
pub fn parserInserted(parent: *Node, child: *Node, frame: *Frame) void {
    frame.page_group.parser_inserts += 1;
    // The adoption agency moves elements the parser already inserted
    frame._style_manager.ancestorsMoved(child);
    // During a parse insert, only a fragment can be detached.
    if (frame._parse_mode == .fragment) {
        if (detachedHandled(parent, frame)) {
            return;
        }
        // fragmentParsed stamps the lot
    } else if (frame._style_manager.parserInserted(parent, child)) {
        scoped(frame, .parser);
        return;
    }
    styleChanged(frame, .parser);
}

/// A fragment parse into `parent` finished (Frame.parse.fragment). Its
/// insertions went through parserInserted and the html5ever wrapper unwrap
/// relinks children outside the leaves, so the tree change is stamped here.
/// Matters when `parent` is live (innerHTML); a detached fragment's caller
/// inserts through the leaves anyway.
pub fn fragmentParsed(parent: *Node, frame: *Frame) void {
    if (detachedHandled(parent, frame)) {
        frame.page_group.dom_version += 1;
        return;
    }
    domChanged(frame, .fragment);
}

/// Text data can flip `:empty` but never a live collection, so only the style
/// stamp moves. Its box can grow or shrink, which only ResizeObserver reads.
pub fn textChanged(cdata: *CData, old: String, frame: *Frame) void {
    _ = old;
    if (detachedHandled(cdata.asNode(), frame) == false) {
        styleChanged(frame, .text);
        observers.layoutChanged(frame, .resize);
    }
}

pub const State = enum {
    // :placeholder-shown, :invalid, ...
    value,
    checked,
    indeterminate,
    defined,
    popover_open, // Moves boxes, so the layout observers look.
    selectedness, // Also bumps dom_version: selectedOptions is a live collection.
};

pub fn stateChanged(element: *Element, state: State, frame: *Frame) void {
    const handled = detachedHandled(element.asNode(), frame);
    switch (state) {
        .value, .checked, .indeterminate => if (handled == false) styleChanged(frame, .state),
        .defined => {
            if (joinsFormControls(element)) {
                frame.page_group.dom_version += 1;
            }
            if (handled == false) {
                styleChanged(frame, .state);
            }
        },
        .popover_open => if (handled == false) renderingChanged(frame, .state),
        .selectedness => if (handled) {
            frame.page_group.dom_version += 1;
        } else domChanged(frame, .state),
    }
}

// A form-associated upgrade makes the element a listed control, so
// form.elements (node_live isFormControl) now includes it. A customized
// built-in isn't an Html.Custom: its tag already decided.
fn joinsFormControls(element: *Element) bool {
    if (element.asNode()._parent == null) {
        // cannot be in a collection
        return false;
    }
    const custom = element.is(Element.Html.Custom) orelse return false;
    return custom.isFormAssociated();
}

pub fn hoverChanged(old: ?*Element, new: ?*Element, frame: *Frame) void {
    if (!frame.page.hover_selector_observed) return;
    if (old != null and new != null and old.?.ownerFrame(frame) == frame and new.?.ownerFrame(frame) == frame and
        frame._style_manager.hoverChanged(old.?, new.?))
    {
        // getComputedStyle also caches declarations the layout manager never tracks.
        frame.page_group.cascade_version += 1;
        scoped(frame, .hover);
        layoutObserversChanged(frame);
        return;
    }
    renderingChanged(frame, .hover);
}

pub fn focusChanged(old: ?*Element, new: ?*Element, frame: *Frame) void {
    // Both are in the document whose active element moved
    const element = new orelse old orelse return;
    // A frameless document (DOMParser, XHR) has no styles
    const owner = element.ownerFrame(frame) orelse return;
    // StyleManager only tracks this in the rules it tracks, so we have to
    // invalidate the entire cascade cache for this.
    frame.page_group.cascade_version += 1;
    if (owner._style_manager.focusChanged(old, new)) {
        scoped(frame, .focus);
    } else {
        styleChanged(frame, .focus);
    }
}

pub const DocumentState = enum {
    // :read-write
    design_mode,
    // :target, from the URL's fragment
    target,
};

pub fn documentStateChanged(state: DocumentState, frame: *Frame) void {
    _ = state;
    styleChanged(frame, .document);
}

/// The cascade's rules changed: a sheet was added, removed, edited or
/// rebuilt. An observed size can change without any element changing.
pub fn rulesChanged(frame: *Frame) void {
    styleChanged(frame, .rules);
    observers.scheduleResizeChecks(frame);
}

/// The host's children leave the flat tree until a slot takes them.
pub fn shadowAttached(host: *Element, frame: *Frame) void {
    if (detachedHandled(host.asNode(), frame) == false) {
        renderingChanged(frame, .shadow);
    }
}

/// A slotted node inherits from its slot.
pub fn slotAssignmentChanged(slot: *Element.Html.Slot, frame: *Frame) void {
    if (detachedHandled(slot.asNode(), frame) == false) {
        renderingChanged(frame, .shadow);
    }
}

// A change inside a detached tree can only ever reach cached styles of that
// tree. No selector, not even the powerful :has, can can cross that. Powerful
// opportunity to optimize here, as it significantly narrows what caches we
// need to invalidate.
fn detachedHandled(node: *Node, frame: *Frame) bool {
    if (node.isConnected()) {
        return false;
    }
    frame.page_group.cascade_version += 1;
    // A frameless document (DOMParser, XHR) has no StyleManager
    const owner = node.ownerFrame(frame) orelse return true;
    return owner._style_manager.detachedChanged(node);
}

// An attribute only getComputedStyle's cascade reads moves no other version.
fn cascadeReads(owner: *Frame, name: String, frame: *Frame) void {
    if (owner._style_manager.cascade.readsAttribute(name.str())) {
        frame.page_group.cascade_version += 1;
    }
}

// Whether the attribute write can impact a live collection (the thing that
// cares about dom_version). e.g. a NodeLive(.{.class = "x"}) cares about the
// class atribute, so if that's changed, we bump the dom_version.
// (The big win here is ignoring every data-*, aria-* and style write)
fn liveCollectionsRead(element: *Element, name: String) bool {
    if (element.asNode()._parent == null) {
        // cannot be in a collection
        return false;
    }
    inline for (.{ "class", "name", "id", "href", "form", "type" }) |read| {
        if (name.eql(comptime .wrap(read))) {
            return true;
        }
    }
    return false;
}

fn domChanged(frame: *Frame, cause: Cause) void {
    frame.page_group.dom_version += 1;
    renderingChanged(frame, cause);
}

/// A style change that is also our "rendering opportunity": re-evaluate the
/// layout observers. Both are no-ops unless something they track changed.
fn renderingChanged(frame: *Frame, cause: Cause) void {
    styleChanged(frame, cause);
    layoutObserversChanged(frame);
}

/// A change that can move a box without changing any selector match or
/// cascaded value, like an inline transform: only the layout observers look.
fn layoutObserversChanged(frame: *Frame) void {
    observers.layoutChanged(frame, .all);
}

/// Stamps the cascade: any change that can alter a selector match or cascade
/// result, including non-tree state that live collections never see.
fn styleChanged(frame: *Frame, cause: Cause) void {
    if (counting()) {
        const tally = frame.page.style_changes.getPtr(cause);
        tally.full += 1;
        const entries = frame._style_manager.memoEntries();
        if (entries != 0) {
            tally.live += 1;
            tally.lost += entries;
        }
    }
    frame.page_group.style_version += 1;
}

const testing = @import("../../testing.zig");
test "change: only attributes a live collection reads move dom_version" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const div = try doc.createElement("div", null, frame);
    _ = try html.appendChild(div.asNode(), frame);

    const version = frame.page_group.dom_version;
    try div.setAttribute(comptime .wrap("style"), comptime .wrap("color: red"), frame);
    try div.setAttribute(comptime .wrap("data-x"), comptime .wrap("1"), frame);
    try div.setAttribute(comptime .wrap("aria-label"), comptime .wrap("x"), frame);
    try div.removeAttribute(comptime .wrap("data-x"), frame);
    try testing.expectEqual(version, frame.page_group.dom_version);

    inline for (.{ "class", "name", "id", "href", "form", "type" }) |name| {
        const before = frame.page_group.dom_version;
        try div.setAttribute(comptime .wrap(name), comptime .wrap("v"), frame);
        try testing.expect(frame.page_group.dom_version != before);
    }

    // A parentless element is in no collection, whatever the name
    const fresh = try doc.createElement("a", null, frame);
    const detached = frame.page_group.dom_version;
    try fresh.setAttribute(comptime .wrap("class"), comptime .wrap("c"), frame);
    try fresh.setAttribute(comptime .wrap("href"), comptime .wrap("/x"), frame);
    try testing.expectEqual(detached, frame.page_group.dom_version);

    // and inserting it is the change collections see
    _ = try html.appendChild(fresh.asNode(), frame);
    try testing.expect(frame.page_group.dom_version != detached);

    // An open popover is no collection's business
    const popover = frame.page_group.dom_version;
    stateChanged(div, .popover_open, frame);
    try testing.expectEqual(popover, frame.page_group.dom_version);
}
