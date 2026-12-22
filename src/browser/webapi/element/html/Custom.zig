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

const js = @import("../../../js/js.zig");
const Factory = @import("../../../Factory.zig");
const Frame = @import("../../../Frame.zig");
const Reaction = @import("../../../CustomElementReactions.zig").Reaction;

const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");
const Document = @import("../../Document.zig");
const TreeWalker = @import("../../TreeWalker.zig");
const ElementInternals = @import("../../ElementInternals.zig");
const CustomElementDefinition = @import("../../CustomElementDefinition.zig");

const HtmlElement = @import("../Html.zig");
const Form = @import("Form.zig");

const log = lp.log;
const String = lp.String;

const Custom = @This();

pub const Proto = HtmlElement;
_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,
_tag_name: String,
_definition: ?*CustomElementDefinition,
_connected_callback_invoked: bool = false,
_disconnected_callback_invoked: bool = false,
_upgrade_failed: bool = false, // a failed upgrade is never retried
_upgrade_in_progress: bool = false,
_upgrade_candidate: bool = false, // listed in a frame's _undefined_custom_elements
_internals: ?*ElementInternals = null,
_form_owner: ?*Form = null, // form-associated element only
_form_disabled: bool = false, // form-associated element only

pub fn asElement(self: *Custom) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Custom) *Node {
    return self.asElement().asNode();
}

pub fn isFormAssociated(self: *const Custom) bool {
    const definition = self._definition orelse return false;
    return definition.form_associated;
}

// Barred from constraint validation: disabled, readonly, or inside a datalist.
pub fn willValidate(self: *Custom) bool {
    const element = self.asElement();
    if (element.isDisabled()) {
        return false;
    }
    if (element.hasAttributeSafe(comptime .wrap("readonly"))) {
        return false;
    }
    var node = element.asNode()._parent;
    while (node) |n| : (node = n._parent) {
        const el = n.is(Element) orelse continue;
        if (el.getTag() == .datalist) {
            return false;
        }
    }
    return true;
}

pub fn registerFormAssociated(self: *Custom, frame: *Frame) !void {
    // @frame.arena
    try frame._form_associated.append(frame.page_arena, self);
}

pub fn formStateChanged(self: *Custom, frame: *Frame) void {
    if (self.isFormAssociated() == false or self._upgrade_in_progress) {
        return;
    }
    const element = self.asElement();

    const owner = Form.ownerOf(element);
    if (owner != self._form_owner) {
        // new owner
        self._form_owner = owner;
        frame._ce_reactions.enqueueFormAssociated(frame, self, owner) catch |err| {
            log.warn(.bug, "ce_reactions enqueue fail", .{ .err = err });
        };
    }

    const disabled = element.isDisabled();
    if (disabled != self._form_disabled) {
        // disabled state changed
        self._form_disabled = disabled;
        frame._ce_reactions.enqueueFormDisabled(frame, self, disabled) catch |err| {
            log.warn(.bug, "ce_reactions enqueue fail", .{ .err = err });
        };
    }
}

// `child` was inserted or removed from `parent`. A form-associated element
// might have changed (e.g. maybe it moved under a disabled fieldset).
// Only called when the frame has form-associated elements.
pub fn formTreeChanged(parent: *Node, child: *Node, frame: *Frame) void {
    // a non-element can't be a container for our custom element
    const el = child.is(Element) orelse return;

    var has_form = false;
    if (child.firstChild() == null) {
        // common case since the parser inserts every element before its children
        if (el.is(Custom)) |custom| {
            custom.formStateChanged(frame);
        } else {
            has_form = el.getTag() == .form;
        }
    } else {
        var tw = TreeWalker.Full.Elements.init(child, .{});
        while (tw.next()) |descendant| {
            if (descendant.is(Custom)) |custom| {
                custom.formStateChanged(frame);
            } else if (descendant.getTag() == .form) {
                has_form = true;
            }
        }
    }

    if (has_form) {
        formAttributeTargetsChanged(frame);
    }

    formLegendMoved(parent, child, frame);
}

// `child` was inserted into or removed from `parent`. Legends moving around in
// a fieldset can alter the disabled state of its other descendants.
pub fn formLegendMoved(parent: *Node, child: *Node, frame: *Frame) void {
    const el = child.is(Element) orelse return;
    if (el.getTag() != .legend) {
        return;
    }
    const fieldset = parent.is(Element) orelse return;
    if (fieldset.getTag() == .fieldset) {
        formStateChangedInSubtree(fieldset.asNode(), frame);
    }
}

pub fn formAttributeChanged(element: *Element, name: String, frame: *Frame) void {
    if (name.eql(comptime .wrap("disabled"))) {
        if (element.getTag() == .fieldset) {
            formStateChangedInSubtree(element.asNode(), frame);
        } else if (element.is(Custom)) |custom| {
            custom.formStateChanged(frame);
        }
    } else if (name.eql(comptime .wrap("form"))) {
        if (element.is(Custom)) |custom| {
            custom.formStateChanged(frame);
        }
    } else if (name.eql(comptime .wrap("id"))) {
        formAttributeTargetsChanged(frame);
    }
}

fn formStateChangedInSubtree(root: *Node, frame: *Frame) void {
    var tw = TreeWalker.FullExcludeSelf.ElementsOf(Custom).init(root, .{});
    while (tw.next()) |custom| {
        custom.formStateChanged(frame);
    }
}

// An id changed or a form came or went: a form attribute can now resolve to
// a different form.
fn formAttributeTargetsChanged(frame: *Frame) void {
    for (frame._form_associated.items) |custom| {
        if (custom.asElement().hasAttributeSafe(comptime .wrap("form"))) {
            custom.formStateChanged(frame);
        }
    }
}

// Reactions are queued via enqueue* and fired via fireReaction at the outer
// CEReactions boundary (set up by the JS bridge, the parser pump, etc.).
//
// Dedup happens at enqueue time: the connected/disconnected flags flip when
// we queue a reaction so that a redundant enqueue (already-in-this-state)
// is dropped, and a remove+re-insert in the same scope queues both reactions
// in order. Fire-time is unconditional.
pub fn enqueueConnectedCallbackOnElement(comptime from_parser: bool, element: *Element, frame: *Frame) error{OutOfMemory}!void {
    // Autonomous custom element
    if (element.is(Custom)) |custom| {
        if (custom._upgrade_in_progress) return;
        // Upgrade if a definition exists but isn't yet attached
        if (custom._definition == null) {
            if (custom._upgrade_failed) {
                return;
            }

            // The registry is the document's, which might not be the caller's
            // (e.g. iframe.contentDocument.body.append(el)). A document without
            // a browsing context (DOMParser et al.) has no custom element.
            const document = element.asNode().ownerDocument(frame) orelse return;
            const realm = document._frame orelse return;

            const name = custom._tag_name.str();
            if (realm.window._custom_elements._definitions.get(name)) |definition| {
                try frame._ce_reactions.enqueueUpgrade(frame, custom, definition);
                return;
            }

            if (!custom._upgrade_candidate) {
                custom._upgrade_candidate = true;
                try frame._undefined_custom_elements.append(frame.page_arena, custom);
            }
            return;
        }

        // Dedup: skip if already queued/fired while connected.
        if (custom._connected_callback_invoked) return;
        custom._connected_callback_invoked = true;
        custom._disconnected_callback_invoked = false;
        try frame._ce_reactions.enqueueConnected(frame, element);
        return;
    }

    if (element._flags.builtin_undefined) {
        return tryUpgradeBuiltIn(element, frame);
    }

    // Customized built-in element - check if it actually has a definition first
    if (frame.getCustomizedBuiltInDefinition(element) == null) {
        return;
    }

    if (comptime from_parser) {
        // From parser, we know the element is brand new; skip the dedup check.
        try frame._customized_builtin_connected_callback_invoked.put(
            frame.page_arena,
            element,
            {},
        );
    } else {
        const gop = try frame._customized_builtin_connected_callback_invoked.getOrPut(
            frame.page_arena,
            element,
        );
        if (gop.found_existing) {
            return;
        }
        gop.value_ptr.* = {};
    }

    _ = frame._customized_builtin_disconnected_callback_invoked.remove(element);
    try frame._ce_reactions.enqueueConnected(frame, element);
}

pub fn enqueueDisconnectedCallbackOnElement(element: *Element, frame: *Frame) void {
    if (element.is(Custom)) |custom| {
        if (custom._definition == null or custom._upgrade_in_progress) return;
        if (custom._disconnected_callback_invoked) return;
        custom._disconnected_callback_invoked = true;
        custom._connected_callback_invoked = false;
        frame._ce_reactions.enqueueDisconnected(frame, element) catch |err| {
            log.warn(.bug, "ce_reactions enqueue fail", .{ .err = err });
        };
        return;
    }

    if (frame.getCustomizedBuiltInDefinition(element) == null) {
        return;
    }

    const gop = frame._customized_builtin_disconnected_callback_invoked.getOrPut(
        frame.page_arena,
        element,
    ) catch return;
    if (gop.found_existing) return;
    gop.value_ptr.* = {};
    _ = frame._customized_builtin_connected_callback_invoked.remove(element);

    frame._ce_reactions.enqueueDisconnected(frame, element) catch |err| {
        log.warn(.bug, "ce_reactions enqueue fail", .{ .err = err });
    };
}

// Enqueues the disconnected + connected pair of an element that was moved
// while connected, then those of its shadow tree.
pub fn enqueueReconnectedCallbacksOnElement(element: *Element, frame: *Frame) error{OutOfMemory}!void {
    enqueueDisconnectedCallbackOnElement(element, frame);
    try enqueueConnectedCallbackOnElement(false, element, frame);

    const shadow_root = element.hostedShadowRoot(frame) orelse return;
    var tw = TreeWalker.FullExcludeSelf.Elements.init(shadow_root.asNode(), .{});
    while (tw.next()) |el| {
        try enqueueReconnectedCallbacksOnElement(el, frame);
    }
}

// Enqueues an atomic-move reaction (moveBefore). Unlike connect/disconnect there
// is no dedup state to flip: a move always fires, and the element's connected
// state is unchanged by the move. The element's shadow tree (if any) always
// moves with it.
pub fn enqueueMoveCallbackOnElement(element: *Element, frame: *Frame) void {
    const eligible = if (element.is(Custom)) |custom|
        custom._definition != null and !custom._upgrade_in_progress
    else
        frame.getCustomizedBuiltInDefinition(element) != null;

    if (eligible) {
        frame._ce_reactions.enqueueMove(frame, element) catch |err| {
            log.warn(.bug, "ce_reactions enqueue fail", .{ .err = err });
        };
    }

    const shadow_root = element.hostedShadowRoot(frame) orelse return;
    var tw = TreeWalker.FullExcludeSelf.Elements.init(shadow_root.asNode(), .{});
    while (tw.next()) |el| {
        enqueueMoveCallbackOnElement(el, frame);
    }
}

// Reactions descend through the shadodom, so when an element is connected or
// disconnected, we need to enqueue the connect/disconnect callback for any
// nested element including those nested in a shadow root.
pub fn enqueueShadowTreeCallbacks(host: *Element, comptime reaction: enum { connected, disconnected }, frame: *Frame) error{OutOfMemory}!void {
    const shadow_root = host.hostedShadowRoot(frame) orelse return;
    var tw = TreeWalker.FullExcludeSelf.Elements.init(shadow_root.asNode(), .{});
    while (tw.next()) |el| {
        switch (comptime reaction) {
            .connected => try enqueueConnectedCallbackOnElement(false, el, frame),
            .disconnected => enqueueDisconnectedCallbackOnElement(el, frame),
        }
        try enqueueShadowTreeCallbacks(el, reaction, frame);
    }
}

pub fn enqueueAdoptedCallbackOnElement(element: *Element, old_document: *Document, new_document: *Document, frame: *Frame) void {
    if (element.is(Custom)) |custom| {
        if (custom._definition == null or custom._upgrade_in_progress) return;
    } else {
        if (frame.getCustomizedBuiltInDefinition(element) == null) return;
    }
    frame._ce_reactions.enqueueAdopted(frame, element, old_document, new_document) catch |err| {
        log.warn(.bug, "ce_reactions enqueue fail", .{ .err = err });
    };
}

pub fn enqueueAttributeChangedCallbackOnElement(element: *Element, name: String, old_value: ?String, new_value: ?String, namespace: ?String, frame: *Frame) void {
    if (element.is(Custom)) |custom| {
        if (custom._upgrade_in_progress) return;
        const definition = custom._definition orelse return;
        if (!definition.isAttributeObserved(name)) return;
    } else {
        const definition = frame.getCustomizedBuiltInDefinition(element) orelse return;
        if (!definition.isAttributeObserved(name)) return;
    }
    frame._ce_reactions.enqueueAttributeChanged(frame, element, name, old_value, new_value, namespace) catch |err| {
        log.warn(.bug, "ce_reactions enqueue fail", .{ .err = err });
    };
}

// Called by CustomElementReactions.popAndInvoke for each queued reaction.
// Filtering already happened at enqueue time, so just fire unconditionally.
pub fn fireReaction(reaction: Reaction, frame: *Frame) void {
    switch (reaction) {
        .upgrade => |u| {
            if (u.element._definition != null or u.element._upgrade_failed) return;
            const CustomElementRegistry = @import("../../CustomElementRegistry.zig");
            // queue on the caller's frame, which might not be the element's
            // (e.g. iframe.contentDocument.body.innerHTML = '....')
            const owner = u.element.asNode().ownerFrame(frame) orelse frame;
            // The reactions the upgrade queues (attributeChanged, connected)
            // are this element's: they fire right after its constructor,
            // before the next element's reactions.
            const checkpoint = owner._ce_reactions.push();
            defer owner._ce_reactions.popAndInvoke(checkpoint, owner);
            CustomElementRegistry.upgradeCustomElement(u.element, u.definition, owner) catch {};
        },
        .connected => |el| {
            if (el.is(Custom)) |custom| {
                custom.invokeCallback("connectedCallback", .{}, frame);
            } else if (frame.getCustomizedBuiltInDefinition(el)) |_| {
                invokeCallbackOnElement(el, "connectedCallback", .{}, frame);
            }
        },
        .disconnected => |el| {
            if (el.is(Custom)) |custom| {
                custom.invokeCallback("disconnectedCallback", .{}, frame);
            } else if (frame.getCustomizedBuiltInDefinition(el)) |_| {
                invokeCallbackOnElement(el, "disconnectedCallback", .{}, frame);
            }
        },
        .adopted => |a| {
            if (a.element.is(Custom)) |custom| {
                custom.invokeCallback("adoptedCallback", .{ a.old_document, a.new_document }, frame);
            } else if (frame.getCustomizedBuiltInDefinition(a.element)) |_| {
                invokeCallbackOnElement(a.element, "adoptedCallback", .{ a.old_document, a.new_document }, frame);
            }
        },
        .attribute_changed => |a| {
            if (a.element.is(Custom)) |custom| {
                custom.invokeCallback("attributeChangedCallback", .{ a.name, a.old_value, a.new_value, a.namespace }, frame);
            } else if (frame.getCustomizedBuiltInDefinition(a.element)) |_| {
                invokeCallbackOnElement(a.element, "attributeChangedCallback", .{ a.name, a.old_value, a.new_value, a.namespace }, frame);
            }
        },
        .move => |el| invokeCallbackOnElement(el, "move", .{}, frame),
        .form_associated => |f| f.element.invokeCallback("formAssociatedCallback", .{f.form}, frame),
        .form_disabled => |f| f.element.invokeCallback("formDisabledCallback", .{f.disabled}, frame),
        .form_reset => |custom| custom.invokeCallback("formResetCallback", .{}, frame),
    }
}

fn invokeCallbackOnElement(element: *Element, comptime callback_name: [:0]const u8, args: anytype, frame: *Frame) void {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    // Get the JS element object
    const js_val = ls.local.zigValueToJs(element, .{}) catch return;
    const js_element = js_val.toObject();

    if (comptime std.mem.eql(u8, callback_name, "move") == false) {
        // Call the callback method if it exists
        js_element.callMethod(void, callback_name, args) catch {};
        return;
    }

    // for "move", we call "connectedMoveCallback" if it exists, else we fallback
    // to  "disconnectedCallback" + "connectedCallback"
    if (js_element.has("connectedMoveCallback")) {
        js_element.callMethod(void, "connectedMoveCallback", .{}) catch {};
    } else {
        // Either callback may be undefined; the other still runs.
        js_element.callMethod(void, "disconnectedCallback", .{}) catch {};
        js_element.callMethod(void, "connectedCallback", .{}) catch {};
    }
}

pub fn initBuiltIn(element: *Element, frame: *Frame) !void {
    const is_value = element.getAttributeSafe(comptime .wrap("is")) orelse return;
    return initBuiltInWithIs(element, is_value, frame);
}

// `is_value` is the element's is value, which can differ from its `is` attribute
pub fn initBuiltInWithIs(element: *Element, is_value: []const u8, frame: *Frame) !void {
    element._flags.builtin_undefined = true;
    if (frame.window.getCustomElements()._definitions.get(is_value)) |definition| {
        return upgradeBuiltIn(element, definition, frame);
    }
    const CustomElementRegistry = @import("../../CustomElementRegistry.zig");
    if (CustomElementRegistry.isValidName(is_value)) {
        try frame._undefined_builtins.put(frame.page_arena, element, try frame.dupeString(is_value));
    }
}

pub fn upgradeBuiltIns(definition: *CustomElementDefinition, frame: *Frame) !void {
    var candidates: std.ArrayList(*Element) = .empty;
    for (frame._undefined_builtins.keys(), frame._undefined_builtins.values()) |element, is_value| {
        if (std.mem.eql(u8, is_value, definition.name) and element.asNode().isConnected()) {
            try candidates.append(frame.call_arena, element);
        }
    }
    try upgradeCandidates(candidates.items, definition, frame);
}

/// https://html.spec.whatwg.org/#dom-customelementregistry-define
/// Upgrades in shadow-including tree order, one element at a time: each
/// element's callbacks run before the next element is constructed.
pub fn upgradeCandidates(candidates: []*Element, definition: *CustomElementDefinition, frame: *Frame) !void {
    if (candidates.len > 1) {
        try sortInTreeOrder(candidates, frame);
    }
    for (candidates) |element| {
        const ce_checkpoint = frame._ce_reactions.push();
        defer frame._ce_reactions.popAndInvoke(ce_checkpoint, frame);

        // an earlier constructor might have upgraded it already
        if (element.is(Custom)) |custom| {
            if (custom._definition != null or custom._upgrade_failed) continue;
            const CustomElementRegistry = @import("../../CustomElementRegistry.zig");
            CustomElementRegistry.upgradeCustomElement(custom, definition, frame) catch {};
        } else if (frame._undefined_builtins.swapRemove(element)) {
            try upgradeBuiltIn(element, definition, frame);
        }
    }
}

// One shadow-including walk of the document: an element, then its shadow
// tree, then its children. Candidates in another document go last.
fn sortInTreeOrder(candidates: []*Element, frame: *Frame) !void {
    var pending: std.AutoArrayHashMapUnmanaged(*Element, void) = .empty;
    try pending.ensureTotalCapacity(frame.call_arena, candidates.len);
    for (candidates) |element| {
        pending.putAssumeCapacity(element, {});
    }

    // pending has them all, so candidates can be overwritten
    var sorted: std.ArrayList(*Element) = .initBuffer(candidates);
    collectInTreeOrder(frame.document.asNode(), &pending, &sorted, frame);
    sorted.appendSliceAssumeCapacity(pending.keys());
}

fn collectInTreeOrder(root: *Node, pending: *std.AutoArrayHashMapUnmanaged(*Element, void), sorted: *std.ArrayList(*Element), frame: *Frame) void {
    var tw = TreeWalker.Full.Elements.init(root, .{});
    while (tw.next()) |element| {
        // skip the lookup for elements that can't be a candidate
        const maybe_candidate = element._flags.builtin_undefined or element.is(Custom) != null;
        if (maybe_candidate and pending.swapRemove(element)) {
            sorted.appendAssumeCapacity(element);
            if (pending.count() == 0) {
                return;
            }
        }
        if (element.hostedShadowRoot(frame)) |shadow_root| {
            collectInTreeOrder(shadow_root.asNode(), pending, sorted, frame);
            if (pending.count() == 0) {
                return;
            }
        }
    }
}

pub fn tryUpgradeBuiltIn(element: *Element, frame: *Frame) error{OutOfMemory}!void {
    const is_value = frame._undefined_builtins.get(element) orelse return;
    const definition = frame.window.getCustomElements()._definitions.get(is_value) orelse return;
    _ = frame._undefined_builtins.swapRemove(element);
    return upgradeBuiltIn(element, definition, frame);
}

/// https://html.spec.whatwg.org/#concept-upgrade-an-element
/// Attempted once: a failed upgrade is never retried.
fn upgradeBuiltIn(element: *Element, definition: *CustomElementDefinition, frame: *Frame) error{OutOfMemory}!void {
    if (definition.extends != element.getTag()) {
        return;
    }

    const prev_upgrading = frame._upgrading_element;
    const prev_consumed = frame._upgrading_consumed;
    const node = element.asNode();
    frame._upgrading_element = node;
    frame._upgrading_consumed = false;
    defer {
        frame._upgrading_element = prev_upgrading;
        frame._upgrading_consumed = prev_consumed;
    }

    // PERFORMANCE OPTIMIZATION: This pattern is discouraged in general code.
    // Used here because: (1) multiple early returns before needing Local,
    // (2) called from both V8 callbacks (Local exists) and parser (no Local).
    // Prefer either: requiring *const js.Local parameter, OR always creating
    // Local.Scope upfront.
    var ls: js.Local.Scope = undefined;
    var ls_open = false;
    const local = blk: {
        if (frame.js.local) |l| {
            break :blk l;
        }
        frame.js.localScope(&ls);
        ls_open = true;
        break :blk &ls.local;
    };
    defer if (ls_open) {
        ls.deinit();
    };

    var try_catch: js.TryCatch = undefined;
    try_catch.init(local);
    defer try_catch.deinit();

    _ = local.toLocal(definition.constructor).newInstanceThrow() catch |err| {
        if (err != error.ExecutionTerminated) {
            log.debug(.js, "custom builtin ctor", .{ .name = definition.name, .err = err });
            if (try_catch.thrown()) |thrown| {
                frame.window.reportException(thrown) catch {};
            }
        }
        return;
    };

    element._flags.builtin_undefined = false;
    try frame.setCustomizedBuiltInDefinition(element, definition);
    Frame.change.stateChanged(element, .defined, frame);
    try enqueueUpgradeReactions(element, definition, frame);
}

/// The reactions an upgrade queues for an element's existing state.
pub fn enqueueUpgradeReactions(element: *Element, definition: *CustomElementDefinition, frame: *Frame) error{OutOfMemory}!void {
    for (element.attributeEntries()) |*attr| {
        const name = lp.String.wrap(attr.name());
        if (definition.isAttributeObserved(name)) {
            enqueueAttributeChangedCallbackOnElement(element, name, null, .wrap(attr.value()), null, frame);
        }
    }
    if (element.asNode().isConnected()) {
        try enqueueConnectedCallbackOnElement(false, element, frame);
    }
}

fn invokeCallback(self: *Custom, comptime callback_name: [:0]const u8, args: anytype, frame: *Frame) void {
    if (self._definition == null) {
        return;
    }

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const js_val = ls.local.zigValueToJs(self, .{}) catch return;
    const js_element = js_val.toObject();

    js_element.callMethod(void, callback_name, args) catch return;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Custom);

    pub const Meta = struct {
        pub var class_id: bridge.ClassId = undefined;
        // The template only applies to wrappers created outside construction:
        // undefined elements, or a defined one first seen by an isolated world.
        // Both get HTMLElement.prototype.
        pub const wrap_as = HtmlElement.JsApi;
    };
};
