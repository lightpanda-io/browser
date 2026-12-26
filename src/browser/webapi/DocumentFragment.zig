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
const js = @import("../js/js.zig");

const Frame = @import("../Frame.zig");
const Node = @import("Node.zig");
const Element = @import("Element.zig");
const ShadowRoot = @import("ShadowRoot.zig");
const Template = @import("element/html/Template.zig");
const collections = @import("collections.zig");
const Selector = @import("selector/Selector.zig");

const DocumentFragment = @This();

pub const Proto = Node;

_type: Type,
_proto: *Node,
_internal: bool = false,
_template: ?*Template = null,

pub const Type = union(enum) {
    generic,
    shadow_root: *ShadowRoot,
};

pub fn is(self: *DocumentFragment, comptime T: type) ?*T {
    switch (self._type) {
        .shadow_root => |shadow_root| {
            if (T == ShadowRoot) {
                return shadow_root;
            }
        },
        .generic => {},
    }
    return null;
}

pub fn as(self: *DocumentFragment, comptime T: type) *T {
    return self.is(T).?;
}

pub fn init(document: *const Node.Document, frame: *Frame) !*DocumentFragment {
    return frame._factory.node(document, DocumentFragment{
        ._type = .generic,
        ._proto = undefined,
    });
}

// Various functions accumulation mutations inside of a temporary
// DocumentFragment. This is spec-compliant, for a couple different reasons, but
// observers are a main one (e.g. MO sees 1 event with N addedNodes, not N events)
// This is internal, and we destroy it after the move/append/whatever is complete.
// BUT, if something fails, the the nodes that we "temporarily" accumulated into
// the DocumentFragment are still reachable and their parent is now the
// DocumentFragment, so it can't be destroyed.
// TL;DR - an internal DF is _internal = true, on success, we delete it. On
// failure, it just becomes a normal DF.
pub fn initInternal(document: *const Node.Document, frame: *Frame) !*DocumentFragment {
    const self = try init(document, frame);
    self._internal = true;
    return self;
}

pub fn deinitInternal(self: *DocumentFragment, frame: *Frame) void {
    if (self.asNode().firstChild() == null) {
        // JS never saw it, and no mutation record or live range targets it.
        frame._factory.destroy(self);
        return;
    }
    // Conversion or insertion failed. The nodes left inside stay there and
    // are reachable (and might already be reached) by JS.
    self._internal = false;
}

pub fn getHost(self: *const DocumentFragment) ?*Element {
    return switch (self._type) {
        .shadow_root => |shadow_root| shadow_root._host,
        .generic => if (self._template) |template| template.asElement() else null,
    };
}

pub fn asNode(self: *DocumentFragment) *Node {
    return self._proto;
}

pub fn asEventTarget(self: *DocumentFragment) *@import("EventTarget.zig") {
    return self._proto.asEventTarget();
}

pub fn getElementById(self: *DocumentFragment, id: []const u8) ?*Element {
    if (id.len == 0) {
        return null;
    }

    var tw = @import("TreeWalker.zig").Full.Elements.init(self.asNode(), .{});
    while (tw.next()) |el| {
        if (el.getId()) |element_id| {
            if (std.mem.eql(u8, element_id, id)) {
                return el;
            }
        }
    }
    return null;
}

pub fn querySelector(self: *DocumentFragment, selector: []const u8, frame: *Frame) !?*Element {
    return Selector.querySelector(self.asNode(), selector, frame) catch |err| Selector.mapErrorToDOM(err);
}

pub fn querySelectorAll(self: *DocumentFragment, input: []const u8, frame: *Frame) !*Selector.List {
    return Selector.querySelectorAll(self.asNode(), input, frame) catch |err| Selector.mapErrorToDOM(err);
}

fn getChildren(self: *DocumentFragment, frame: *Frame) !collections.NodeLive(.child_elements) {
    return collections.NodeLive(.child_elements).init(self.asNode(), {}, frame);
}

pub fn firstElementChild(self: *DocumentFragment) ?*Element {
    var maybe_child = self.asNode().firstChild();
    while (maybe_child) |child| {
        if (child.is(Element)) |el| return el;
        maybe_child = child.nextSibling();
    }
    return null;
}

fn lastElementChild(self: *DocumentFragment) ?*Element {
    var maybe_child = self.asNode().lastChild();
    while (maybe_child) |child| {
        if (child.is(Element)) |el| return el;
        maybe_child = child.previousSibling();
    }
    return null;
}

fn getChildElementCount(self: *DocumentFragment) usize {
    var count: usize = 0;
    var it = self.asNode().childrenIterator();
    while (it.next()) |node| {
        if (node.is(Element) != null) {
            count += 1;
        }
    }
    return count;
}

pub fn append(self: *DocumentFragment, nodes: js.Variadic(Node.NodeOrText), frame: *Frame) !void {
    const parent = self.asNode();
    for (nodes.values) |node_or_text| {
        const child = try node_or_text.toNode(parent.getDocument(frame));
        _ = try parent.appendChild(child, frame);
    }
}

pub fn prepend(self: *DocumentFragment, nodes: js.Variadic(Node.NodeOrText), frame: *Frame) !void {
    const parent = self.asNode();
    var i = nodes.values.len;
    while (i > 0) {
        i -= 1;
        const child = try nodes.values[i].toNode(parent.getDocument(frame));
        _ = try parent.insertBefore(child, parent.firstChild(), frame);
    }
}

pub fn replaceChildren(self: *DocumentFragment, nodes: js.Variadic(Node.NodeOrText), frame: *Frame) !void {
    return self.asNode().replaceChildren(nodes.values, frame);
}

pub fn moveBefore(self: *DocumentFragment, node: js.Value, child: js.Value, frame: *Frame) !void {
    return self.asNode().moveBefore(node, child, frame);
}

pub fn getInnerHTML(self: *DocumentFragment, writer: *std.Io.Writer, frame: *Frame) !void {
    const dump = @import("../dump.zig");
    // Fragment serialization never includes nested shadow trees — a host
    // inside this fragment (or shadow root) serializes only its light
    // children, exactly like Element.innerHTML.
    const node = self.asNode();
    const XMLSerializer = @import("XMLSerializer.zig");
    if (XMLSerializer.isXml(node, frame)) return XMLSerializer.serialize(node, true, writer, frame);
    return dump.children(node, .{ .shadow = .skip }, writer, frame);
}

pub fn setInnerHTML(self: *DocumentFragment, html: []const u8, frame: *Frame) !void {
    const parent = self.asNode();
    return parent.setHTML(html, .{}, frame);
}

pub fn cloneFragment(self: *DocumentFragment, deep: bool, document: *const Node.Document, frame: *Frame) !*Node {
    const fragment = try DocumentFragment.init(document, frame);
    const fragment_node = fragment.asNode();

    if (deep) {
        try self.asNode().cloneChildrenInto(fragment_node, document, frame);
    }

    return fragment_node;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(DocumentFragment);

    pub const Meta = struct {
        pub const name = "DocumentFragment";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(_constructor, .{});
    fn _constructor(frame: *Frame) !*DocumentFragment {
        return init(frame.document, frame);
    }

    pub const getElementById = bridge.function(_getElementById, .{});
    fn _getElementById(self: *DocumentFragment, value_: ?js.Value) !?*Element {
        const value = value_ orelse return null;
        if (value.isNull()) {
            return self.getElementById("null");
        }
        if (value.isUndefined()) {
            return self.getElementById("undefined");
        }
        return self.getElementById(try value.toZig([]const u8));
    }

    pub const querySelector = bridge.function(DocumentFragment.querySelector, .{});
    pub const querySelectorAll = bridge.function(DocumentFragment.querySelectorAll, .{});
    pub const children = bridge.accessor(DocumentFragment.getChildren, null, .{ .cache = .{ .private = "children" } });
    pub const childElementCount = bridge.accessor(DocumentFragment.getChildElementCount, null, .{});
    pub const firstElementChild = bridge.accessor(DocumentFragment.firstElementChild, null, .{});
    pub const lastElementChild = bridge.accessor(DocumentFragment.lastElementChild, null, .{});
    pub const append = bridge.function(DocumentFragment.append, .{ .ce_reactions = true, .unscopable = true });
    pub const prepend = bridge.function(DocumentFragment.prepend, .{ .ce_reactions = true, .unscopable = true });
    pub const moveBefore = bridge.function(DocumentFragment.moveBefore, .{ .ce_reactions = true });
    pub const replaceChildren = bridge.function(DocumentFragment.replaceChildren, .{ .ce_reactions = true, .unscopable = true });
};

const testing = @import("../../testing.zig");
test "WebApi: DocumentFragment" {
    try testing.htmlRunner("document_fragment", .{});
}
