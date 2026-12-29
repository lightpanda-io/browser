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
const Frame = @import("../../../Frame.zig");
const Factory = @import("../../../Factory.zig");

const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");
const collections = @import("../../collections.zig");

const HtmlElement = @import("../Html.zig");
const Form = @import("Form.zig");
const ValidityState = @import("ValidityState.zig");

const FieldSet = @This();

pub const Proto = HtmlElement;

_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,
_custom_validity: ?[]const u8 = null,
_validity: ?*ValidityState = null,

pub fn asElement(self: *FieldSet) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *FieldSet) *Node {
    return self.asElement().asNode();
}

fn getForm(self: *FieldSet) ?*Form {
    return Form.ownerOf(self.asElement());
}

fn getElements(self: *FieldSet, frame: *Frame) collections.NodeLive(.listed) {
    return collections.NodeLive(.listed).init(self.asNode(), {}, frame);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(FieldSet);

    pub const Meta = struct {
        pub const name = "HTMLFieldSetElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    const reflect = Element.Reflect(FieldSet);

    pub const disabled = reflect.boolean("disabled");
    pub const name = reflect.string("name");
    pub const @"type" = bridge.property("fieldset", .{ .template = false, .readonly = true });
    pub const form = bridge.accessor(FieldSet.getForm, null, .{});
    pub const elements = bridge.accessor(FieldSet.getElements, null, .{ .cache = .{ .internal = 1 } });

    const cva = ValidityState.Barred(FieldSet);
    pub const willValidate = bridge.accessor(cva.getWillValidate, null, .{});
    pub const validity = bridge.accessor(cva.getValidity, null, .{});
    pub const validationMessage = bridge.accessor(cva.getValidationMessage, null, .{});
    pub const checkValidity = bridge.function(cva.checkValidity, .{});
    pub const reportValidity = bridge.function(cva.checkValidity, .{});
    pub const setCustomValidity = bridge.function(cva.setCustomValidity, .{});
};

const testing = @import("../../../../testing.zig");
test "WebApi: HTML.FieldSet" {
    try testing.htmlRunner("element/html/fieldset.html", .{});
}
