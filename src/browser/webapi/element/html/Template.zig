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

const js = @import("../../../js/js.zig");
const Factory = @import("../../../Factory.zig");
const Frame = @import("../../../Frame.zig");

const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");
const DocumentFragment = @import("../../DocumentFragment.zig");

const HtmlElement = @import("../Html.zig");

const String = lp.String;

const Template = @This();

pub const Proto = HtmlElement;

_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,
_content: *DocumentFragment,

pub fn asElement(self: *Template) *Element {
    return Factory.protoOf(self).asElement();
}

pub fn asConstElement(self: *const Template) *const Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Template) *Node {
    return self.asElement().asNode();
}

pub fn getContent(self: *Template) *DocumentFragment {
    return self._content;
}

pub fn setInnerHTML(self: *Template, html: []const u8, frame: *Frame) !void {
    return self._content.asNode().setHTML(html, .{ .context = self.asElement() }, frame);
}

fn getShadowRootMode(self: *const Template) []const u8 {
    const value = self.asConstElement().getAttributeSafe(.wrap("shadowrootmode")) orelse return "";

    if (std.ascii.eqlIgnoreCase(value, "open")) {
        return "open";
    }

    if (std.ascii.eqlIgnoreCase(value, "closed")) {
        return "closed";
    }

    return "";
}

fn setShadowRootMode(self: *Template, value: []const u8, frame: *Frame) !void {
    try self.asElement().setAttributeSafe(.wrap("shadowrootmode"), .wrap(value), frame);
}

fn getBoolAttribute(self: *const Template, name: String) bool {
    return self.asConstElement().getAttributeSafe(name) != null;
}

fn setBoolAttribute(self: *Template, name: String, value: bool, frame: *Frame) !void {
    if (value) {
        try self.asElement().setAttributeSafe(name, .wrap(""), frame);
    } else {
        try self.asElement().removeAttribute(name, frame);
    }
}

pub fn getOuterHTML(self: *Template, writer: *std.Io.Writer, frame: *Frame) !void {
    const dump = @import("../../../dump.zig");
    const XMLSerializer = @import("../../XMLSerializer.zig");
    const el = self.asElement();
    if (XMLSerializer.isXml(el.asNode(), frame)) {
        return XMLSerializer.serialize(el.asNode(), false, writer, frame);
    }

    try el.format(writer);
    try dump.children(self._content.asNode(), .{ .shadow = .skip }, writer, frame);
    try writer.writeAll("</");
    try writer.writeAll(el.getTagNameDump());
    try writer.writeByte('>');
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Template);

    pub const Meta = struct {
        pub const name = "HTMLTemplateElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const content = bridge.accessor(Template.getContent, null, .{});
    pub const innerHTML = bridge.accessor(_getInnerHTML, _setInnerHTML, .{ .ce_reactions = true });

    fn _getInnerHTML(self: *Template, frame: *Frame) ![]const u8 {
        var buf = std.Io.Writer.Allocating.init(frame.local_arena);
        // The template's document decides HTML or XML, even when its
        // content was adopted into another.
        const XMLSerializer = @import("../../XMLSerializer.zig");
        if (XMLSerializer.isXml(self.asElement().asNode(), frame)) {
            try XMLSerializer.serialize(self.asElement().asNode(), true, &buf.writer, frame);
        } else {
            const dump = @import("../../../dump.zig");
            try dump.children(self._content.asNode(), .{ .shadow = .skip }, &buf.writer, frame);
        }
        return buf.written();
    }
    fn _setInnerHTML(self: *Template, value: js.Value, frame: *Frame) !void {
        // `[LegacyNullToEmptyString] DOMString`: a JS null becomes "", not "null".
        return self.setInnerHTML(if (value.isNull()) "" else try value.toZig([]const u8), frame);
    }

    pub const outerHTML = bridge.accessor(_getOuterHTML, null, .{});
    fn _getOuterHTML(self: *Template, frame: *Frame) ![]const u8 {
        var buf = std.Io.Writer.Allocating.init(frame.local_arena);
        try self.getOuterHTML(&buf.writer, frame);
        return buf.written();
    }

    pub const shadowRootMode = bridge.accessor(Template.getShadowRootMode, Template.setShadowRootMode, .{ .ce_reactions = true });

    pub const shadowRootDelegatesFocus = bridge.accessor(_getShadowRootDelegatesFocus, _setShadowRootDelegatesFocus, .{ .ce_reactions = true });
    fn _getShadowRootDelegatesFocus(self: *const Template) bool {
        return self.getBoolAttribute(.wrap("shadowrootdelegatesfocus"));
    }
    fn _setShadowRootDelegatesFocus(self: *Template, value: bool, frame: *Frame) !void {
        try self.setBoolAttribute(.wrap("shadowrootdelegatesfocus"), value, frame);
    }

    pub const shadowRootClonable = bridge.accessor(_getShadowRootClonable, _setShadowRootClonable, .{ .ce_reactions = true });
    fn _getShadowRootClonable(self: *const Template) bool {
        return self.getBoolAttribute(.wrap("shadowrootclonable"));
    }
    fn _setShadowRootClonable(self: *Template, value: bool, frame: *Frame) !void {
        try self.setBoolAttribute(.wrap("shadowrootclonable"), value, frame);
    }

    pub const shadowRootSerializable = bridge.accessor(_getShadowRootSerializable, _setShadowRootSerializable, .{ .ce_reactions = true });
    fn _getShadowRootSerializable(self: *const Template) bool {
        return self.getBoolAttribute(.wrap("shadowrootserializable"));
    }
    fn _setShadowRootSerializable(self: *Template, value: bool, frame: *Frame) !void {
        try self.setBoolAttribute(.wrap("shadowrootserializable"), value, frame);
    }
};

pub const Build = struct {
    pub fn created(node: *Node, frame: *Frame) !void {
        const self = node.as(Template);
        // The content DocumentFragment belongs to the inert template contents
        // owner document, not to the template's own document.
        const owner = try node.getDocument(frame).templateContentsOwner(frame);
        self._content = try DocumentFragment.init(owner, frame);
        self._content._template = self;
    }

    // Per the HTML spec's cloning steps for <template>, a deep clone must
    // also copy the content fragment (the element itself has no childNodes,
    // so the generic deep-clone loop won't do it).
    pub fn cloned(source_element: *Element, cloned_element: *Element, deep: bool, frame: *Frame) !void {
        if (!deep) {
            return;
        }
        const source = source_element.as(Template);
        const clone = cloned_element.as(Template);
        const clone_content = clone._content.asNode();
        var child_it = source._content.asNode().childrenIterator();
        while (child_it.next()) |child| {
            if (try child.cloneNodeForAppending(true, clone_content.getDocument(frame), frame)) |cloned_child| {
                try frame.appendNode(clone_content, cloned_child, .{});
            }
        }
    }
};

const testing = @import("../../../../testing.zig");
test "WebApi: Template" {
    try testing.htmlRunner("element/html/template.html", .{});
}
