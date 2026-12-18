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

const lp = @import("lightpanda");

const js = @import("../../../js/js.zig");
const Factory = @import("../../../Factory.zig");
const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");

const HtmlElement = @import("../Html.zig");
const Form = @import("Form.zig");

const Legend = @This();

pub const Proto = HtmlElement;

_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,

pub fn asElement(self: *Legend) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Legend) *Node {
    return self.asElement().asNode();
}

// Its fieldset's, if that's its parent
fn getForm(self: *Legend) ?*Form {
    const parent = self.asNode()._parent orelse return null;
    if (parent.is(Element.Html.FieldSet) == null) {
        return null;
    }
    return Form.ownerOf(parent.as(Element));
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Legend);

    pub const Meta = struct {
        pub const name = "HTMLLegendElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    const reflect = Element.Reflect(Legend);
    pub const form = bridge.accessor(Legend.getForm, null, .{});
    pub const @"align" = reflect.string("align");
};
