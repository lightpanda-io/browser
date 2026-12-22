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
const Event = @import("../../Event.zig");
const collections = @import("../../collections.zig");

const Custom = @import("Custom.zig");
pub const Input = @import("Input.zig");
pub const Button = @import("Button.zig");
pub const Select = @import("Select.zig");
pub const TextArea = @import("TextArea.zig");
const Output = @import("Output.zig");
const ValidityState = @import("ValidityState.zig");

const NodeLive = collections.NodeLive;
const HTMLFormControlsCollection = collections.HTMLFormControlsCollection;

const Form = @This();

pub const Proto = HtmlElement;
_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,

// Prevents submission of the form while we're in the process of submitting
// the form. You can imagine an onsubmit = () => form.submit() endless loop.
_firing_submission_events: bool = false,

// Prevents submission of the form while we're building the entry list for the
// form. You can imagine an formdata = () => form.submit() endless loop.
_constructing_entry_list: bool = false,

_locked_for_reset: bool = false,

fn asConstElement(self: *const Form) *const Element {
    return Factory.protoOf(self).asElement();
}
pub fn asElement(self: *Form) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Form) *Node {
    return self.asElement().asNode();
}

/// Canonicalize the `method` content attribute (or its `formmethod` submitter
/// override) per WHATWG HTML "limited to only known values":
///   - missing → returns `missing_default`
///   - "post" / "dialog" → returns the lowercased keyword
///   - empty / invalid / "get" → returns "get" (invalid-value default)
pub fn normalizeMethod(attr: ?[]const u8, missing_default: []const u8) []const u8 {
    const method = attr orelse return missing_default;
    if (std.ascii.eqlIgnoreCase(method, "post")) return "post";
    if (std.ascii.eqlIgnoreCase(method, "dialog")) return "dialog";
    return "get";
}

/// Canonicalize the `enctype` content attribute (or its `formenctype` submitter
/// override) per WHATWG HTML "limited to only known values":
///   - missing → returns `missing_default`
///   - "multipart/form-data" / "text/plain" → returns the lowercased keyword
///   - empty / invalid / urlencoded → returns "application/x-www-form-urlencoded"
pub fn normalizeEnctype(attr: ?[]const u8, missing_default: []const u8) []const u8 {
    const enctype = attr orelse return missing_default;
    if (std.ascii.eqlIgnoreCase(enctype, "multipart/form-data")) return "multipart/form-data";
    if (std.ascii.eqlIgnoreCase(enctype, "text/plain")) return "text/plain";
    return "application/x-www-form-urlencoded";
}

pub fn getMethod(self: *const Form) []const u8 {
    return normalizeMethod(self.asConstElement().getAttributeInterned("method"), "get");
}

pub fn setMethod(self: *Form, method: []const u8, frame: *Frame) !void {
    try self.asElement().setAttributeSafe(comptime .wrap("method"), .wrap(method), frame);
}

pub fn getElements(self: *Form, frame: *Frame) !*HTMLFormControlsCollection {
    const node_live = self.iterator(.{ .image_buttons = false, .listed = true }, frame);
    const elements = try frame._factory.chained(.{
        node_live.htmlCollectionValue(),
        HTMLFormControlsCollection{ ._proto = undefined },
    });
    elements._proto._chained = .form_controls;
    return elements;
}

const IteratorOpts = struct {
    image_buttons: bool = true, // form.elements doesn't incude input type=image
    outputs: bool = false, // only reset() wants <output>
    listed: bool = false, // form.elements also lists <fieldset>, <object> and <output>
};

pub fn iterator(self: *Form, opts: IteratorOpts, frame: *Frame) NodeLive(.form) {
    const form_id = self.asElement().getId();
    const root = if (form_id != null)
        self.asNode().getRootNode(.{}) // Has ID: walk entire document to find form=ID controls
    else
        self.asNode(); // No ID: walk only form subtree (no external controls possible)

    return NodeLive(.form).init(root, .{ .form = self, .form_id = form_id, .image_buttons = opts.image_buttons, .outputs = opts.outputs, .listed = opts.listed }, frame);
}

fn getAction(self: *Form, frame: *Frame) ![]const u8 {
    const element = self.asElement();
    const owner_url = element.asNode().ownerDocument(frame).?.getURL(frame);
    const action = element.getAttributeInterned("action") orelse return owner_url;
    if (action.len == 0) {
        return owner_url;
    }
    return element.asNode().resolveURLReflect(action, frame, .{});
}

fn setAction(self: *Form, value: []const u8, frame: *Frame) !void {
    try self.asElement().setAttributeSafe(comptime .wrap("action"), .wrap(value), frame);
}

fn getRelList(self: *Form, frame: *Frame) !*collections.DOMTokenList {
    return self.asElement().getRelList(frame);
}

fn setRelList(self: *Form, value: lp.String, frame: *Frame) !void {
    const list = try self.getRelList(frame);
    try list.setValue(value, frame);
}

fn getAcceptCharset(self: *Form) []const u8 {
    return self.asElement().getAttributeSafe(.wrap("accept-charset")) orelse "";
}

fn setAcceptCharset(self: *Form, value: []const u8, frame: *Frame) !void {
    try self.asElement().setAttributeSafe(.wrap("accept-charset"), .wrap(value), frame);
}

fn getEnctype(self: *const Form) []const u8 {
    return normalizeEnctype(self.asConstElement().getAttributeSafe(comptime .wrap("enctype")), "application/x-www-form-urlencoded");
}

fn setEnctype(self: *Form, value: []const u8, frame: *Frame) !void {
    try self.asElement().setAttributeSafe(comptime .wrap("enctype"), .wrap(value), frame);
}

pub fn getLength(self: *Form, frame: *Frame) !u32 {
    const elements = try self.getElements(frame);
    return elements.length(frame);
}

pub fn submit(self: *Form, frame: *Frame) !void {
    return frame.submitForm(null, self, .{ .fire_event = false });
}

pub fn reset(self: *Form, frame: *Frame) !void {
    if (self._locked_for_reset) {
        // don't let a listener keep resetting during a reset
        return;
    }
    self._locked_for_reset = true;
    defer self._locked_for_reset = false;

    const event = try Event.initTrusted(comptime .wrap("reset"), .{ .bubbles = true, .cancelable = true }, frame.page);
    if (try frame._event_manager.dispatchCancelable(self.asElement().asEventTarget(), event)) {
        return;
    }

    // resetting an <output> replaces its children, which ends the tree walker
    // what would be inside of it
    var controls: std.ArrayList(*Element) = .empty;
    var it = self.iterator(.{ .outputs = true }, frame);
    while (it.next()) |element| {
        try controls.append(frame.call_arena, element);
    }

    for (controls.items) |element| {
        if (element.is(Input)) |input| {
            try input.reset(frame);
        } else if (element.is(Select)) |select| {
            select.reset(frame);
        } else if (element.is(TextArea)) |textarea| {
            textarea.reset();
        } else if (element.is(Output)) |output| {
            try output.reset(frame);
        } else if (element.is(Custom)) |custom| {
            try frame._ce_reactions.enqueueFormReset(frame, custom);
        }
    }
}

/// https://html.spec.whatwg.org/multipage/forms.html#dom-form-requestsubmit
/// Like submit(), but fires the submit event and validates the form.
fn requestSubmit(self: *Form, submitter: ?*Element, frame: *Frame) !void {
    const submitter_element = if (submitter) |s| blk: {
        // The submitter must be a submit button.
        if (isSubmitButton(s) == false) {
            return error.TypeError;
        }

        // The submitter's form owner must be this form element.
        const submitter_form = ownerOf(s);
        if (submitter_form == null or submitter_form.? != self) return error.NotFound;

        break :blk s;
    } else self.asElement();

    return frame.submitForm(submitter_element, self, .{});
}

/// The form's first submit button in tree order.
/// https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#default-button
pub fn getDefaultButton(self: *Form, frame: *Frame) ?*Element {
    var it = self.iterator(.{}, frame);
    while (it.next()) |element| {
        if (isSubmitButton(element)) {
            return element;
        }
    }
    return null;
}

/// Implicit submission without a default button only submits when the form has
/// at most one field that blocks it. Like Chrome, it also requires `trigger`,
/// the field that got the Enter key, to be that field: Enter on a checkbox or
/// a radio does not submit.
/// https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#implicit-submission
pub fn canSubmitImplicitly(self: *Form, trigger: *Input, frame: *Frame) bool {
    var blocker: ?*Input = null;
    var it = self.iterator(.{}, frame);
    while (it.next()) |element| {
        const input = element.is(Input) orelse continue;
        switch (input._input_type) {
            .text, .search, .url, .tel, .email, .password, .date, .month, .week, .time, .@"datetime-local", .number => {
                if (blocker != null) {
                    return false;
                }
                blocker = input;
            },
            else => {},
        }
    }
    return blocker == trigger;
}

/// Returns true if the element is a submit button per the HTML spec:
/// - <input type="submit"> or <input type="image">
/// - <button type="submit"> (including default, since button's default type is "submit")
pub fn isSubmitButton(element: *Element) bool {
    if (element.is(Input)) |input| {
        return input._input_type == .submit or input._input_type == .image;
    }
    if (element.is(Button)) |button| {
        return std.mem.eql(u8, button.getType(), "submit");
    }
    return false;
}

// https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#form-owner
pub fn ownerOf(element: *Element) ?*Form {
    // A form attribute is authoritative, even when it names nothing. It
    // resolves in the control's own tree (shadow root or document), not the
    // calling realm's. An <img> has a form owner but no form attribute.
    const element_node = element.asNode();
    if (element.getTag() != .img and element_node.isConnected()) {
        if (element.getAttributeSafe(comptime .wrap("form"))) |form_id| {
            const form_element = Frame.getElementByIdFromNode(element_node, form_id) orelse return null;
            return form_element.is(Form);
        }
    }

    var node = element_node._parent;
    while (node) |n| : (node = n._parent) {
        if (n.is(Element.Html.Form)) |form| {
            return form;
        }
    }
    return null;
}

fn getAtIndex(self: *Form, index: usize, frame: *Frame) ?*Element {
    var it = self.iterator(.{ .image_buttons = false, .listed = true }, frame);
    return it.getAtIndex(index, frame);
}

// https://html.spec.whatwg.org/multipage/forms.html#dom-form-nameditem
// One matching control is returned as is; more than one as a live RadioNodeList.
fn namedItem(self: *Form, name: []const u8, frame: *Frame) !?HTMLFormControlsCollection.NamedItemResult {
    if (name.len == 0) {
        return null;
    }

    var first: ?*Element = null;
    var it = self.iterator(.{ .image_buttons = false, .listed = true }, frame);
    while (it.next()) |element| {
        if (HTMLFormControlsCollection.matchesName(element, name) == false) {
            continue;
        }
        if (first == null) {
            first = element;
            continue;
        }
        // Only the RadioNodeList needs a collection; it holds a ref to it.
        const elements = try self.getElements(frame);
        return .{ .radio_node_list = try elements.radioNodeList(name, frame) };
    }

    const element = first orelse return null;
    return .{ .element = element };
}

/// https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#dom-form-checkvalidity
/// Returns true if every submittable element in the form is valid. Fires an
/// `invalid` event on each failing element.
pub fn checkValidity(self: *Form, frame: *Frame) !bool {
    var iter = self.iterator(.{}, frame);
    var all_valid = true;
    while (iter.next()) |element| {
        const ok = try ValidityState.checkValidity(element, frame);
        if (!ok) all_valid = false;
    }
    return all_valid;
}

/// https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#dom-form-reportvalidity
/// Headless: identical to checkValidity (no UI to draw).
fn reportValidity(self: *Form, frame: *Frame) !bool {
    return self.checkValidity(frame);
}

pub fn getNoValidate(self: *const Form) bool {
    return self.asConstElement().getAttributeInterned("novalidate") != null;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Form);
    pub const Meta = struct {
        pub const name = "HTMLFormElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const @"[int]" = bridge.indexed(Form.getAtIndex, null, .{ .null_as_undefined = true });
    pub const array_iterator = bridge.arrayIterator(.{ .iterable = false });
    pub const @"[str]" = bridge.namedIndexed(Form.namedItem, null, null, null, struct {
        fn wrap(self: *Form, field_name: []const u8, frame: *Frame) !u32 {
            if (field_name.len == 0) {
                return error.NotHandled;
            }

            var it = self.iterator(.{ .image_buttons = false, .listed = true }, frame);
            while (it.next()) |element| {
                if (HTMLFormControlsCollection.matchesName(element, field_name)) {
                    return js.v8.DontEnum;
                }
            }
            return error.NotHandled;
        }
    }.wrap, .{ .null_as_undefined = true });

    const reflect = Element.Reflect(Form);
    pub const encoding = reflect.enumerated("enctype", &.{ "application/x-www-form-urlencoded", "multipart/form-data", "text/plain" }, .{ .missing = "application/x-www-form-urlencoded" });
    pub const autocomplete = reflect.enumerated("autocomplete", &.{ "on", "off" }, .{ .missing = "on" });

    pub const name = reflect.string("name");
    pub const method = bridge.accessor(Form.getMethod, Form.setMethod, .{ .ce_reactions = true });
    pub const action = bridge.accessor(Form.getAction, Form.setAction, .{ .ce_reactions = true });
    pub const target = reflect.string("target");
    pub const rel = reflect.string("rel");
    pub const relList = bridge.accessor(Form.getRelList, Form.setRelList, .{ .ce_reactions = true });
    pub const acceptCharset = bridge.accessor(Form.getAcceptCharset, Form.setAcceptCharset, .{ .ce_reactions = true });
    pub const enctype = bridge.accessor(Form.getEnctype, Form.setEnctype, .{ .ce_reactions = true });
    pub const noValidate = reflect.boolean("novalidate");
    pub const elements = bridge.accessor(Form.getElements, null, .{ .cache = .{ .internal = 1 } });
    pub const length = bridge.accessor(Form.getLength, null, .{});
    pub const submit = bridge.function(Form.submit, .{});
    pub const requestSubmit = bridge.function(Form.requestSubmit, .{});
    pub const reset = bridge.function(Form.reset, .{ .ce_reactions = true });
    pub const checkValidity = bridge.function(Form.checkValidity, .{});
    pub const reportValidity = bridge.function(Form.reportValidity, .{});
};

const testing = @import("../../../../testing.zig");
test "WebApi: HTML.Form" {
    try testing.htmlRunner("element/html/form.html", .{});
    try testing.htmlRunner("element/html/form-validity.html", .{});
    try testing.htmlRunner("element/html/form_owner.html", .{});
}
