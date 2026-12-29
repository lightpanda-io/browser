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

const lp = @import("lightpanda");
const std = @import("std");

const js = @import("../../../js/js.zig");
const Factory = @import("../../../Factory.zig");
const Frame = @import("../../../Frame.zig");

const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");

const HtmlElement = @import("../Html.zig");
const popover = @import("../popover.zig");

const Form = @import("Form.zig");
const Dialog = @import("Dialog.zig");
const CommandEvent = @import("../../event/CommandEvent.zig");
const ValidityState = @import("ValidityState.zig");

const String = lp.String;
const Button = @This();

pub const Proto = HtmlElement;

_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,
_custom_validity: ?[]const u8 = null,
_validity: ?*ValidityState = null,
_popover_target: ?*Element = null,
_command_for: ?*Element = null,

pub fn asElement(self: *Button) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asConstElement(self: *const Button) *const Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Button) *Node {
    return self.asElement().asNode();
}

// The type attribute's state: a missing or invalid value is Auto, which is a
// submit button unless the button has a command.
const TypeState = enum { submit, reset, button, auto };

fn typeState(self: *const Button) TypeState {
    const value = self.asConstElement().getAttributeInterned("type") orelse return .auto;
    inline for (.{ TypeState.submit, TypeState.reset, TypeState.button }) |state| {
        if (std.ascii.eqlIgnoreCase(value, @tagName(state))) {
            return state;
        }
    }
    return .auto;
}

/// https://html.spec.whatwg.org/multipage/form-elements.html#concept-submit-button
pub fn isSubmitButton(self: *const Button) bool {
    return switch (self.typeState()) {
        .submit => true,
        .reset, .button => false,
        .auto => {
            const el = self.asConstElement();
            if (el.getAttributeSafe(comptime .wrap("command")) != null or el.getAttributeSafe(comptime .wrap("commandfor")) != null) {
                return false;
            }
            const parent = @constCast(el).asNode().parentNode() orelse return true;
            const parent_el = parent.is(Element) orelse return true;
            return parent_el.getTag() != .select;
        },
    };
}

pub fn getType(self: *const Button) []const u8 {
    if (self.isSubmitButton()) {
        return "submit";
    }
    return switch (self.typeState()) {
        .reset => "reset",
        else => "button",
    };
}

fn setType(self: *Button, value: []const u8, frame: *Frame) !void {
    try self.asElement().setAttribute(.wrap("type"), .wrap(value), frame);
}

/// The command attribute's state
/// (https://html.spec.whatwg.org/multipage/form-elements.html#attr-button-command).
const Command = enum {
    @"toggle-popover",
    @"show-popover",
    @"hide-popover",
    close,
    @"request-close",
    @"show-modal",
    custom,
    unknown,

    fn parse(value_: ?[]const u8) Command {
        const value = value_ orelse return .unknown;
        if (std.mem.startsWith(u8, value, "--")) {
            return .custom;
        }
        inline for (.{ Command.@"toggle-popover", .@"show-popover", .@"hide-popover", .close, .@"request-close", .@"show-modal" }) |command| {
            if (std.ascii.eqlIgnoreCase(value, @tagName(command))) {
                return command;
            }
        }
        return .unknown;
    }

    fn isPopover(self: Command) bool {
        return switch (self) {
            .@"toggle-popover", .@"show-popover", .@"hide-popover" => true,
            else => false,
        };
    }
};

fn getCommand(self: *const Button) []const u8 {
    const value = self.asConstElement().getAttributeSafe(comptime .wrap("command"));
    return switch (Command.parse(value)) {
        .custom => value.?,
        .unknown => "",
        inline else => |command| @tagName(command),
    };
}

fn setCommand(self: *Button, value: []const u8, frame: *Frame) !void {
    try self.asElement().setAttribute(.wrap("command"), .wrap(value), frame);
}

fn getCommandForElement(self: *Button) ?*Element {
    return popover.associatedElement(self.asNode(), self._command_for, "commandfor");
}

fn setCommandForElement(self: *Button, value: ?*Element, frame: *Frame) !void {
    if (value == null) {
        try self.asElement().removeAttribute(.wrap("commandfor"), frame);
    } else {
        try self.asElement().setAttribute(.wrap("commandfor"), .wrap(""), frame);
    }
    // last: writing the attribute clears it
    self._command_for = value;
}

/// The button's activation behavior, past its disabled check
/// (https://html.spec.whatwg.org/multipage/form-elements.html#the-button-element:activation-behaviour):
/// a form owner's submit or reset, else its command, else its popover target.
pub fn activate(self: *Button, user_initiated: bool, frame: *Frame) !void {
    if (self.getForm()) |form| {
        if (self.isSubmitButton()) {
            return frame.submitForm(self.asElement(), form, .{ .user_initiated = user_initiated });
        }
        switch (self.typeState()) {
            .reset => return form.reset(frame),
            // A command button in a form does nothing, for compatibility
            // (https://github.com/whatwg/html/issues/10832)
            .auto => return,
            else => {},
        }
    }
    if (self.getCommandForElement()) |target| {
        return self.runCommand(target, frame);
    }
    return popover.runInvokerActivation(Factory.protoOf(self), self._popover_target, frame);
}

fn runCommand(self: *Button, target: *Element, frame: *Frame) !void {
    const command = Command.parse(self.asElement().getAttributeSafe(comptime .wrap("command")));
    // Whether the target takes the command: a custom one goes to any element;
    // the popover ones to any HTML element; the others to a dialog.
    switch (command) {
        .unknown => return,
        .custom => {},
        else => {
            if (target.is(Element.Html) == null) return;
            if (!command.isPopover() and target.is(Dialog) == null) return;
        },
    }

    // Composed as in Chrome: the source is retargeted, not hidden
    const event = (try CommandEvent.initTrusted(comptime .wrap("command"), .{
        .cancelable = true,
        .composed = true,
        .source = self.asElement(),
        .command = self.getCommand(),
    }, frame)).asEvent();
    // canceled
    if (try frame._event_manager.dispatchCancelable(target.asEventTarget(), event)) {
        return;
    }
    if (!target.asNode().isConnected()) {
        return;
    }

    const result: anyerror!void = switch (command) {
        .custom, .unknown => {},
        .@"hide-popover", .@"show-popover", .@"toggle-popover" => blk: {
            if (popover.getState(target) == null) break :blk;
            const open = popover.isOpen(target, frame);
            break :blk switch (command) {
                .@"hide-popover" => if (open) popover.hide(target, frame),
                .@"show-popover" => if (!open) popover.show(target, frame),
                else => if (open) popover.hide(target, frame) else popover.show(target, frame),
            };
        },
        .close, .@"request-close", .@"show-modal" => blk: {
            const dialog = target.is(Dialog).?;
            if (popover.isOpen(target, frame)) break :blk;
            const value = self.asElement().getAttributeInterned("value");
            break :blk switch (command) {
                .close => dialog.close(value, frame),
                .@"request-close" => dialog.requestClose(value, frame),
                else => if (!dialog.getOpen()) dialog.showModal(frame),
            };
        },
    };
    // as with popovertarget, a target that can't take it is left as it is
    result catch |err| switch (err) {
        error.InvalidStateError, error.NotSupported => {},
        else => return err,
    };
}

pub fn getForm(self: *Button) ?*Form {
    return Form.ownerOf(self.asElement());
}

fn getLabels(self: *Button, frame: *Frame) !js.Array {
    return @import("Label.zig").getControlLabels(self.asElement(), frame);
}

// Form submission attribute overrides
// https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#form-submission-0
//
// Each `formX` IDL attribute reflects the matching `formx` content attribute and
// overrides the form-owner's value when this button is the submitter. Per spec
// these are "no missing value default" reflections — getters return "" when the
// content attribute is absent, so the `submitter.formX || form.X` idiom in
// downstream CDP clients (e.g. Turbo's FormSubmission constructor) falls
// through to the form's value.

fn getFormAction(self: *Button, frame: *Frame) ![]const u8 {
    const element = self.asElement();
    const owner_url = element.asNode().ownerDocument(frame).?.getURL(frame);
    const action = element.getAttributeSafe(comptime .wrap("formaction")) orelse return owner_url;
    if (action.len == 0) {
        return owner_url;
    }
    return element.asNode().resolveURLReflect(action, frame, .{});
}

fn setFormAction(self: *Button, value: []const u8, frame: *Frame) !void {
    try self.asElement().setAttributeSafe(comptime .wrap("formaction"), .wrap(value), frame);
}

fn getFormEnctype(self: *const Button) []const u8 {
    return Form.normalizeEnctype(self.asConstElement().getAttributeSafe(comptime .wrap("formenctype")), "");
}

fn setFormEnctype(self: *Button, value: []const u8, frame: *Frame) !void {
    try self.asElement().setAttributeSafe(comptime .wrap("formenctype"), .wrap(value), frame);
}

fn getFormMethod(self: *const Button) []const u8 {
    return Form.normalizeMethod(self.asConstElement().getAttributeSafe(comptime .wrap("formmethod")), "");
}

fn setFormMethod(self: *Button, value: []const u8, frame: *Frame) !void {
    try self.asElement().setAttributeSafe(comptime .wrap("formmethod"), .wrap(value), frame);
}

pub fn getFormNoValidate(self: *const Button) bool {
    return self.asConstElement().getAttributeSafe(.wrap("formnovalidate")) != null;
}

fn setFormNoValidate(self: *Button, value: bool, frame: *Frame) !void {
    if (value) {
        try self.asElement().setAttributeSafe(.wrap("formnovalidate"), .wrap(""), frame);
    } else {
        try self.asElement().removeAttribute(.wrap("formnovalidate"), frame);
    }
}

// Constraint validation
// https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#the-constraint-validation-api
//
// Per spec, only buttons with type="submit" participate in constraint validation,
// and the only flag they can raise is customError. type="reset" and type="button"
// are barred from constraint validation entirely.

pub fn getWillValidate(self: *const Button) bool {
    const element = self.asConstElement();
    if (element.isDisabled() or ValidityState.hasDatalistAncestor(element)) return false;
    return self.isSubmitButton();
}

fn getValidity(self: *Button, frame: *Frame) !*ValidityState {
    if (self._validity) |v| return v;
    const v = try frame._factory.create(ValidityState{ ._owner = self.asElement() });
    self._validity = v;
    return v;
}

fn getValidationMessage(self: *const Button) []const u8 {
    if (!self.getWillValidate()) return "";
    return self._custom_validity orelse "";
}

fn checkValidity(self: *Button, frame: *Frame) !bool {
    return ValidityState.checkValidity(self.asElement(), frame);
}

fn reportValidity(self: *Button, frame: *Frame) !bool {
    return self.checkValidity(frame);
}

fn setCustomValidity(self: *Button, message: []const u8, frame: *Frame) !void {
    if (message.len == 0) {
        self._custom_validity = null;
    } else {
        self._custom_validity = try frame.dupeString(message);
    }
}

pub fn hasCustomValidity(self: *const Button) bool {
    return self._custom_validity != null;
}

fn getPopoverTargetElement(self: *Button) ?*Element {
    return popover.invokerTarget(self.asNode(), self._popover_target);
}

fn setPopoverTargetElement(self: *Button, value: ?*Element, frame: *Frame) !void {
    self._popover_target = value;
    if (value == null) {
        try self.asElement().removeAttribute(.wrap("popovertarget"), frame);
    } else {
        try self.asElement().setAttribute(.wrap("popovertarget"), .wrap(""), frame);
    }
}

fn getPopoverTargetAction(self: *Button) []const u8 {
    return @tagName(popover.getInvokerAction(self.asElement()));
}

fn setPopoverTargetAction(self: *Button, value: []const u8, frame: *Frame) !void {
    try self.asElement().setAttribute(.wrap("popovertargetaction"), .wrap(value), frame);
}

pub fn getValue(self: *const Button) []const u8 {
    return self.asConstElement().getAttributeInterned("value") orelse "";
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Button);

    pub const Meta = struct {
        pub const name = "HTMLButtonElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    const reflect = Element.Reflect(Button);

    pub const disabled = reflect.boolean("disabled");
    pub const name = reflect.string("name");
    pub const form = bridge.accessor(Button.getForm, null, .{});
    pub const formAction = bridge.accessor(Button.getFormAction, Button.setFormAction, .{ .ce_reactions = true });
    pub const formEnctype = bridge.accessor(Button.getFormEnctype, Button.setFormEnctype, .{ .ce_reactions = true });
    pub const formMethod = bridge.accessor(Button.getFormMethod, Button.setFormMethod, .{ .ce_reactions = true });
    pub const formNoValidate = bridge.accessor(Button.getFormNoValidate, Button.setFormNoValidate, .{ .ce_reactions = true });
    pub const formTarget = reflect.string("formtarget");
    pub const value = reflect.string("value");
    pub const @"type" = bridge.accessor(Button.getType, Button.setType, .{ .ce_reactions = true });
    pub const command = bridge.accessor(Button.getCommand, Button.setCommand, .{ .ce_reactions = true });
    pub const commandForElement = bridge.accessor(Button.getCommandForElement, Button.setCommandForElement, .{ .ce_reactions = true });
    pub const labels = bridge.accessor(Button.getLabels, null, .{});
    pub const popoverTargetElement = bridge.accessor(Button.getPopoverTargetElement, Button.setPopoverTargetElement, .{ .ce_reactions = true });
    pub const popoverTargetAction = bridge.accessor(Button.getPopoverTargetAction, Button.setPopoverTargetAction, .{ .ce_reactions = true });
    pub const willValidate = bridge.accessor(Button.getWillValidate, null, .{});
    pub const validity = bridge.accessor(Button.getValidity, null, .{});
    pub const validationMessage = bridge.accessor(Button.getValidationMessage, null, .{});
    pub const checkValidity = bridge.function(Button.checkValidity, .{});
    pub const reportValidity = bridge.function(Button.reportValidity, .{});
    pub const setCustomValidity = bridge.function(Button.setCustomValidity, .{});
};

pub const Build = struct {
    pub fn created(_: *Node, _: *Frame) !void {
        // No initialization needed - disabled is lazy from attribute
    }

    pub fn attributeChange(element: *Element, name: String, _: String, _: *Frame) !void {
        clearCommandFor(element, name);
    }

    pub fn attributeRemove(element: *Element, name: String, _: *Frame) !void {
        clearCommandFor(element, name);
    }

    // The attribute replaces an element set through commandForElement.
    fn clearCommandFor(element: *Element, name: String) void {
        if (name.eql(comptime .wrap("commandfor"))) {
            element.as(Button)._command_for = null;
        }
    }
};

const testing = @import("../../../../testing.zig");
test "WebApi: HTML.Button" {
    try testing.htmlRunner("element/html/button.html", .{});
}

test "WebApi: HTML.Button command" {
    try testing.htmlRunner("element/html/button_command.html", .{});
}
