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

const lp = @import("lightpanda");
const Factory = @import("../../../Factory.zig");
const js = @import("../../../js/js.zig");
const Frame = @import("../../../Frame.zig");

const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");
const DOMTokenList = @import("../../collections.zig").DOMTokenList;

const HtmlElement = @import("../Html.zig");
const Form = @import("Form.zig");
const ValidityState = @import("ValidityState.zig");

const String = lp.String;
const Output = @This();

pub const Proto = HtmlElement;

_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,
_custom_validity: ?[]const u8 = null,
_validity: ?*ValidityState = null,
_default_value_override: ?[]const u8 = null,

pub fn asElement(self: *Output) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Output) *Node {
    return self.asElement().asNode();
}

fn getForm(self: *Output) ?*Form {
    return Form.ownerOf(self.asElement());
}

fn getValue(self: *Output, frame: *Frame) ![]const u8 {
    return self.asNode().getTextContentAlloc(frame.local_arena);
}

fn setValue(self: *Output, value: []const u8, frame: *Frame) !void {
    if (self._default_value_override == null) {
        const text = try self.asNode().getTextContentAlloc(frame.local_arena);
        self._default_value_override = try frame.dupeString(text);
    }
    try self.asNode().setTextContent(value, frame);
}

fn getDefaultValue(self: *Output, frame: *Frame) ![]const u8 {
    return self._default_value_override orelse self.getValue(frame);
}

fn setDefaultValue(self: *Output, value: []const u8, frame: *Frame) !void {
    if (self._default_value_override == null) {
        return self.asNode().setTextContent(value, frame);
    }
    self._default_value_override = try frame.dupeString(value);
}

pub fn reset(self: *Output, frame: *Frame) !void {
    const default_value = try self.getDefaultValue(frame);
    try self.asNode().setTextContent(default_value, frame);
    self._default_value_override = null;
}

fn getLabels(self: *Output, frame: *Frame) !js.Array {
    return @import("Label.zig").getControlLabels(self.asElement(), frame);
}

fn getHtmlFor(self: *Output, frame: *Frame) !?*DOMTokenList {
    const element = self.asElement();
    if (element._namespace != .html) {
        return null;
    }
    return element.getTokenList(.@"for", frame);
}

fn setHtmlFor(self: *Output, value: String, frame: *Frame) !void {
    const list = try self.getHtmlFor(frame) orelse return;
    try list.setValue(value, frame);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Output);

    pub const Meta = struct {
        pub const name = "HTMLOutputElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    const reflect = Element.Reflect(Output);
    pub const form = bridge.accessor(Output.getForm, null, .{});
    pub const name = reflect.string("name");
    pub const @"type" = bridge.property("output", .{ .template = false, .readonly = true });

    pub const value = bridge.accessor(Output.getValue, Output.setValue, .{ .ce_reactions = true });
    pub const defaultValue = bridge.accessor(Output.getDefaultValue, Output.setDefaultValue, .{ .ce_reactions = true });
    pub const labels = bridge.accessor(Output.getLabels, null, .{});
    pub const htmlFor = bridge.accessor(Output.getHtmlFor, Output.setHtmlFor, .{ .null_as_undefined = true, .ce_reactions = true });

    const cva = ValidityState.Barred(Output);
    pub const willValidate = bridge.accessor(cva.getWillValidate, null, .{});
    pub const validity = bridge.accessor(cva.getValidity, null, .{});
    pub const validationMessage = bridge.accessor(cva.getValidationMessage, null, .{});
    pub const checkValidity = bridge.function(cva.checkValidity, .{});
    pub const reportValidity = bridge.function(cva.checkValidity, .{});
    pub const setCustomValidity = bridge.function(cva.setCustomValidity, .{});
};

const testing = @import("../../../../testing.zig");
test "WebApi: HTML.Output" {
    try testing.htmlRunner("element/html/output.html", .{});
}
