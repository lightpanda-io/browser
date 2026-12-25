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

const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");
const HtmlElement = @import("../Html.zig");

const String = lp.String;
const Script = @This();

pub const Proto = HtmlElement;

_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,
// null without a src attribute: src="" still makes the script external
_src: ?[]const u8 = null,
_executed: bool = false,
// dynamic scripts are forced to be async by default
_force_async: bool = true,
// Created by the document parser and not yet prepared (the spec's "parser
// document"): setting src doesn't prepare it, the parser will.
_parser_inserted: bool = false,
// Parsed inside an inline document.write() fragment so connecting it still
// prepares it as parser-inserted (preserving `defer` and parser order).
_document_write_inserted: bool = false,
// Where the document parser found the script's text.
_text_position: js.Local.SourcePosition = .{},

pub fn asHtml(self: *Script) *HtmlElement {
    return Factory.protoOf(self);
}

pub fn asElement(self: *Script) *Element {
    return Factory.protoOf(self).asElement();
}

pub fn asConstElement(self: *const Script) *const Element {
    return Factory.protoOf(self).asElement();
}

pub fn asNode(self: *Script) *Node {
    return self.asElement().asNode();
}

pub fn getSrc(self: *Script, frame: *Frame) ![]const u8 {
    const src = self._src orelse return "";
    return self.asNode().resolveURLReflect(src, frame, .{});
}

fn setSrc(self: *Script, src: []const u8, frame: *Frame) !void {
    try self.asElement().setAttributeSafe(comptime .wrap("src"), .wrap(src), frame);
}

fn getAsync(self: *const Script) bool {
    return self._force_async or self.asConstElement().getAttributeInterned("async") != null;
}

fn setAsync(self: *Script, value: bool, frame: *Frame) !void {
    self._force_async = false;
    if (value) {
        try self.asElement().setAttributeSafe(comptime .wrap("async"), .wrap(""), frame);
    } else {
        try self.asElement().removeAttribute(comptime .wrap("async"), frame);
    }
}

pub fn setInnerText(self: *Script, text: []const u8, frame: *Frame) !void {
    try self.asNode().setTextContent(text, frame);
}

/// https://html.spec.whatwg.org/multipage/scripting.html#dom-script-supports
/// Only the types this engine actually loads; loaders feature-detect module
/// support here and fall back to fetch()-based legacy loading when it fails.
pub fn supports(value: []const u8) bool {
    const supported = [_][]const u8{ "classic", "module", "importmap" };
    for (supported) |s| {
        if (std.mem.eql(u8, value, s)) return true;
    }
    return false;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Script);

    pub const Meta = struct {
        pub const name = "HTMLScriptElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    const reflect = Element.Reflect(Script);
    pub const crossOrigin = reflect.enumerated("crossorigin", &.{ "anonymous", "use-credentials" }, .{ .missing = null, .nullable = true, .invalid = "anonymous" });
    pub const integrity = reflect.string("integrity");
    pub const referrerPolicy = reflect.referrerPolicy();
    pub const htmlFor = reflect.string("for");
    pub const event = reflect.string("event");

    pub const src = bridge.accessor(Script.getSrc, Script.setSrc, .{ .ce_reactions = true });
    pub const @"defer" = reflect.boolean("defer");
    pub const async = bridge.accessor(Script.getAsync, Script.setAsync, .{ .ce_reactions = true });
    pub const @"type" = reflect.string("type");
    pub const charset = reflect.string("charset");
    pub const noModule = reflect.boolean("nomodule");
    pub const supports = bridge.function(Script.supports, .{ .static = true });
    pub const innerText = bridge.accessor(_innerText, Script.setInnerText, .{ .ce_reactions = true });
    fn _innerText(self: *Script, frame: *const Frame) ![]const u8 {
        var buf = std.Io.Writer.Allocating.init(frame.local_arena);
        try self.asNode().getTextContent(&buf.writer);
        return buf.written();
    }
    pub const text = bridge.accessor(_text, Script.setInnerText, .{ .ce_reactions = true });
    fn _text(self: *Script, frame: *const Frame) ![]const u8 {
        var buf = std.Io.Writer.Allocating.init(frame.local_arena);
        try self.asNode().getChildTextContent(&buf.writer);
        return buf.written();
    }
};

pub const Build = struct {
    // The parser sets attributes before inserting the element, and a
    // MutationObserver can read src before the parser completes the element.
    pub fn created(node: *Node, _: *Frame) !void {
        const self = node.as(Script);
        self._src = self.asElement().getAttributeInterned("src");
    }

    // The parser prepares the script now, whether or not it then runs it
    // (detached, in a template): it stops being parser-inserted, and is
    // force-async until the prepare goes ahead (Frame.scriptAddedCallback).
    // A fragment parse (innerHTML, DOMParser) doesn't prepare.
    pub fn complete(node: *Node, frame: *Frame) !void {
        if (frame._parse_mode == .fragment) {
            return;
        }
        const self = node.as(Script);
        if (frame._parse_mode == .document_write) {
            self._document_write_inserted = true;
            self._parser_inserted = false;
            self._force_async = false;
            return;
        }
        self._parser_inserted = false;
        self._force_async = self.asElement().getAttributeInterned("async") == null;
    }

    pub fn attributeChange(element: *Element, name: String, _: String, frame: *Frame) !void {
        if (name.eql(comptime .wrap("async"))) {
            // https://html.spec.whatwg.org/multipage/scripting.html#script-force-async
            element.as(Script)._force_async = false;
            return;
        }

        if (!name.eql(comptime .wrap("src"))) {
            return;
        }

        const self = element.as(Script);
        self._src = element.getAttributeInterned("src");
        const src = self._src orelse return;
        // Unlike the spec, Chrome doesn't prepare the script when src is set
        // to empty.
        if (src.len > 0 and !self._parser_inserted and element.asNode().isConnected()) {
            try frame.scriptAddedCallback(false, self);
        }
    }

    pub fn attributeRemove(element: *Element, name: String, _: *Frame) !void {
        if (name.eql(comptime .wrap("src"))) {
            element.as(Script)._src = null;
        }
    }

    // Per the HTML spec, the "already started" flag must be propagated to the
    // clone so that re-inserting a cloned <script> doesn't run it again.
    pub fn cloned(source_element: *Element, cloned_element: *Element, deep: bool, _: *Frame) !void {
        _ = deep;
        const source = source_element.as(Script);
        const clone = cloned_element.as(Script);
        clone._executed = source._executed;
        clone._force_async = source._force_async;
    }
};

const testing = @import("../../../../testing.zig");
test "WebApi: Script" {
    testing.silenceLog(&.{.http});
    try testing.htmlRunner("element/html/script", .{});
}
