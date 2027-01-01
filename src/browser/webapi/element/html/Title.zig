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

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../../../js/js.zig");
const Frame = @import("../../../Frame.zig");
const Factory = @import("../../../Factory.zig");

const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");

const HtmlElement = @import("../Html.zig");

const Title = @This();

pub const Proto = HtmlElement;

_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,

pub fn asElement(self: *Title) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Title) *Node {
    return self.asElement().asNode();
}

// https://html.spec.whatwg.org/multipage/semantics.html#dom-title-text
// On setting, the spec does a "string replace all", which setTextContent is.
fn setText(self: *Title, value: []const u8, frame: *Frame) !void {
    try self.asNode().setTextContent(value, frame);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Title);

    pub const Meta = struct {
        pub const name = "HTMLTitleElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    // Child text content, not textContent: a nested element's text is skipped.
    pub const text = bridge.accessor(_text, Title.setText, .{ .ce_reactions = true });
    fn _text(self: *Title, frame: *const Frame) ![]const u8 {
        var buf = std.Io.Writer.Allocating.init(frame.local_arena);
        try self.asNode().getChildTextContent(&buf.writer);
        return buf.written();
    }
};

const testing = @import("../../../../testing.zig");
test "WebApi: HTML.Title" {
    try testing.htmlRunner("element/html/title.html", .{});
}
