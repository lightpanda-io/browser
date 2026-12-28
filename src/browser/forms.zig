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

const Frame = @import("Frame.zig");
const TreeWalker = @import("webapi/TreeWalker.zig");
const Element = @import("webapi/Element.zig");
const Node = @import("webapi/Node.zig");

const Allocator = std.mem.Allocator;

const SelectOption = struct {
    value: []const u8,
    text: []const u8,

    pub fn jsonStringify(self: *const SelectOption, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("value");
        try jw.write(self.value);
        try jw.objectField("text");
        try jw.write(self.text);
        try jw.endObject();
    }
};

const FormField = struct {
    backendNodeId: ?u32 = null,
    node: *Node,
    tag_name: []const u8,
    name: ?[]const u8,
    input_type: ?[]const u8,
    required: bool,
    disabled: bool,
    value: ?[]const u8,
    placeholder: ?[]const u8,
    options: []SelectOption,
    validation_message: []const u8 = "",

    pub fn jsonStringify(self: *const FormField, jw: anytype) !void {
        try jw.beginObject();

        if (self.backendNodeId) |id| {
            try jw.objectField("backendNodeId");
            try jw.write(id);
        }

        try jw.objectField("tagName");
        try jw.write(self.tag_name);

        if (self.name) |v| {
            try jw.objectField("name");
            try jw.write(v);
        }

        if (self.input_type) |v| {
            try jw.objectField("inputType");
            try jw.write(v);
        }

        try jw.objectField("required");
        try jw.write(self.required);

        try jw.objectField("disabled");
        try jw.write(self.disabled);

        if (self.value) |v| {
            try jw.objectField("value");
            try jw.write(v);
        }

        if (self.validation_message.len != 0) {
            try jw.objectField("validationMessage");
            try jw.write(self.validation_message);
        }

        if (self.placeholder) |v| {
            try jw.objectField("placeholder");
            try jw.write(v);
        }

        if (self.options.len > 0) {
            try jw.objectField("options");
            try jw.beginArray();
            for (self.options) |opt| {
                try opt.jsonStringify(jw);
            }
            try jw.endArray();
        }

        try jw.endObject();
    }
};

const FormInfo = struct {
    backendNodeId: ?u32 = null,
    node: *Node,
    action: ?[]const u8,
    method: ?[]const u8,
    fields: []FormField,

    pub fn writeHeader(self: *const FormInfo, jw: anytype) !void {
        try jw.beginObject();

        if (self.backendNodeId) |id| {
            try jw.objectField("backendNodeId");
            try jw.write(id);
        }

        if (self.action) |v| {
            try jw.objectField("action");
            try jw.write(v);
        }

        if (self.method) |v| {
            try jw.objectField("method");
            try jw.write(v);
        }

        try jw.objectField("fields");
        try jw.beginArray();
    }

    pub fn jsonStringify(self: *const FormInfo, jw: anytype) !void {
        try self.writeHeader(jw);
        for (self.fields) |field| {
            try field.jsonStringify(jw);
        }
        try jw.endArray();
        try jw.endObject();
    }
};

pub const BoundedJson = struct {
    text: []const u8,
    truncated: bool,
    emitted_forms: usize,
    total_forms: usize,
    emitted_fields: usize,
    total_fields: usize,
};

/// Register nodes and serialize `forms_data` as a JSON array bounded by
/// `max_bytes` (always valid JSON when `max_bytes >= 2`). Breaks on the first
/// form or field that would exceed the budget. When `max_bytes < 2`, returns
/// `"[]"` without registering nodes (`truncated` is true if any form exists).
pub fn renderJsonBounded(
    arena: Allocator,
    forms_data: []FormInfo,
    registry: anytype,
    max_bytes: usize,
) !BoundedJson {
    var total_fields: usize = 0;
    for (forms_data) |form| total_fields += form.fields.len;

    if (max_bytes < 2) {
        return .{
            .text = "[]",
            .truncated = forms_data.len > 0,
            .emitted_forms = 0,
            .total_forms = forms_data.len,
            .emitted_fields = 0,
            .total_fields = total_fields,
        };
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeByte('[');
    var emitted_forms: usize = 0;
    var emitted_fields: usize = 0;
    var truncated = false;

    // Reserve 3 bytes for closing `]}` of the active form and `]` of the array.
    const reserve = 3;

    outer: for (forms_data) |*form| {
        const form_start = out.written().len;
        const form_reg = try registry.register(form.node);
        form.backendNodeId = form_reg.id;

        if (emitted_forms > 0) try out.writer.writeByte(',');
        var form_jw: std.json.Stringify = .{ .writer = &out.writer };
        try form.writeHeader(&form_jw);

        if (form.fields.len == 0) {
            if (out.written().len + reserve > max_bytes) {
                out.shrinkRetainingCapacity(form_start);
                truncated = true;
                break :outer;
            }
            try out.writer.writeAll("]}");
            emitted_forms += 1;
            continue;
        }

        var form_fields: usize = 0;
        for (form.fields) |*field| {
            const field_start = out.written().len;
            const field_reg = try registry.register(field.node);
            field.backendNodeId = field_reg.id;

            if (form_fields > 0) try out.writer.writeByte(',');
            var field_jw: std.json.Stringify = .{ .writer = &out.writer };
            try field.jsonStringify(&field_jw);

            if (out.written().len + reserve > max_bytes) {
                truncated = true;
                if (form_fields == 0) {
                    out.shrinkRetainingCapacity(form_start);
                } else {
                    out.shrinkRetainingCapacity(field_start);
                    try out.writer.writeAll("]}");
                }
                break :outer;
            }
            if (form_fields == 0) emitted_forms += 1;
            form_fields += 1;
            emitted_fields += 1;
        }
        try out.writer.writeAll("]}");
    }
    try out.writer.writeByte(']');

    return .{
        .text = out.written(),
        .truncated = truncated,
        .emitted_forms = emitted_forms,
        .total_forms = forms_data.len,
        .emitted_fields = emitted_fields,
        .total_fields = total_fields,
    };
}

/// Populate backendNodeId on each form and its fields by registering
/// their nodes in the given registry. Works with both CDP and MCP registries.
pub fn registerNodes(forms_data: []FormInfo, registry: anytype) !void {
    for (forms_data) |*form| {
        const form_registered = try registry.register(form.node);
        form.backendNodeId = form_registered.id;
        for (form.fields) |*field| {
            const field_registered = try registry.register(field.node);
            field.backendNodeId = field_registered.id;
        }
    }
}

/// Collect all forms and their fields under `root`.
/// Uses Form.getElements() to include fields outside the <form> that
/// reference it via the form="id" attribute, matching browser behavior.
/// `arena` must be an arena allocator — returned slices borrow its memory.
pub fn collectForms(
    arena: Allocator,
    root: *Node,
    frame: *Frame,
    include_validation: bool,
) ![]FormInfo {
    var forms: std.ArrayList(FormInfo) = .empty;

    var tw = TreeWalker.Full.ElementsOf(Element.Html.Form).init(root, .{});
    while (tw.next()) |form| {
        const el = form.asElement();

        const fields = try collectFormFields(arena, form, frame, include_validation);
        if (fields.len == 0) continue;

        const action_attr = el.getAttributeInterned("action");
        const method_str = form.getMethod();

        try forms.append(arena, .{
            .node = el.asNode(),
            .action = if (action_attr) |a| if (a.len > 0) a else null else null,
            .method = method_str,
            .fields = fields,
        });
    }

    return forms.items;
}

fn collectFormFields(
    arena: Allocator,
    form: *Element.Html.Form,
    frame: *Frame,
    include_validation: bool,
) ![]FormField {
    var fields: std.ArrayList(FormField) = .empty;
    var form_aria_disabled: ?bool = null;

    var elements = try form.getElements(frame);
    var it = elements.iterator();
    while (it.next()) |el| {
        const node = el.asNode();

        if (el.is(Element.Html.Input)) |input| {
            switch (input._input_type) {
                .hidden, .submit, .reset, .button, .image => continue,
                else => {},
            }

            try fields.append(arena, .{
                .node = node,
                .tag_name = "input",
                .name = el.getName(),
                .input_type = input._input_type.toString(),
                .required = el.getAttributeInterned("required") != null,
                .disabled = fieldDisabled(el, form.asNode(), frame, &form_aria_disabled),
                .value = input.getRedactedValue(),
                .validation_message = if (include_validation) input.getRedactedValidationMessage(frame) else "",
                .placeholder = el.getAttributeInterned("placeholder"),
                .options = &.{},
            });
            continue;
        }

        if (el.is(Element.Html.TextArea)) |textarea| {
            try fields.append(arena, .{
                .node = node,
                .tag_name = "textarea",
                .name = el.getName(),
                .input_type = null,
                .required = el.getAttributeInterned("required") != null,
                .disabled = fieldDisabled(el, form.asNode(), frame, &form_aria_disabled),
                .value = try textarea.getValue(arena),
                .validation_message = if (include_validation) textarea.getValidationMessage() else "",
                .placeholder = el.getAttributeInterned("placeholder"),
                .options = &.{},
            });
            continue;
        }

        if (el.is(Element.Html.Select)) |select| {
            const options = try collectSelectOptions(arena, node, frame);

            try fields.append(arena, .{
                .node = node,
                .tag_name = "select",
                .name = el.getName(),
                .input_type = null,
                .required = el.getAttributeInterned("required") != null,
                .disabled = fieldDisabled(el, form.asNode(), frame, &form_aria_disabled),
                .value = select.getValue(frame),
                .validation_message = if (include_validation) select.getValidationMessage() else "",
                .placeholder = null,
                .options = options,
            });
            continue;
        }

        // Button elements from getElements() - skip (not fillable)
    }

    return fields.items;
}

/// Native disabled or effective `aria-disabled`, caching the form's own
/// ancestor resolution so fields inside `<form>` don't repeatedly climb above it.
fn fieldDisabled(el: *Element, form_node: *Node, frame: *const Frame, form_aria_disabled: *?bool) bool {
    if (el.isDisabled()) return true;
    var current: ?*Node = el.asNode();
    while (current) |node| : (current = node.flatTreeParent(frame)) {
        if (node == form_node) {
            if (form_aria_disabled.* == null) {
                form_aria_disabled.* = form_node.isAriaDisabled(frame);
            }
            return form_aria_disabled.*.?;
        }
        if (node.is(Element)) |anc| {
            if (anc.ariaDisabledState()) |state| return state;
        }
    }
    return false;
}

fn collectSelectOptions(
    arena: Allocator,
    select_node: *Node,
    frame: *Frame,
) ![]SelectOption {
    var options: std.ArrayList(SelectOption) = .empty;
    var tw = TreeWalker.Full.ElementsOf(Element.Html.Option).init(select_node, .{});
    while (tw.next()) |option| {
        try options.append(arena, .{
            .value = option.getValue(frame),
            .text = option.getText(frame),
        });
    }

    return options.items;
}

const testing = @import("../testing.zig");
fn testForms(html: []const u8) ![]FormInfo {
    const frame = try testing.createFrame();
    errdefer testing.test_session.closeAllPages();

    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), html);

    return collectForms(frame.call_arena, div.asNode(), frame, false);
}

test "browser.forms: login form" {
    const forms = try testForms(
        \\<form action="/login" method="POST">
        \\  <input type="email" name="email" required placeholder="Email">
        \\  <input type="password" name="password" required>
        \\  <input type="submit" value="Log In">
        \\</form>
    );
    defer testing.test_session.closeAllPages();

    try testing.expectEqual(1, forms.len);
    try testing.expectEqual("/login", forms[0].action.?);
    try testing.expectEqual("post", forms[0].method.?);
    try testing.expectEqual(2, forms[0].fields.len);
    try testing.expectEqual("email", forms[0].fields[0].name.?);
    try testing.expectEqual("email", forms[0].fields[0].input_type.?);
    try testing.expect(forms[0].fields[0].required);
    try testing.expect(!forms[0].fields[0].disabled);
    try testing.expectEqual("password", forms[0].fields[1].name.?);
}

test "browser.forms: password value is redacted only when set" {
    const forms = try testForms(
        \\<form>
        \\  <input type="password" name="empty">
        \\  <input type="password" name="filled" value="secret">
        \\</form>
    );
    defer testing.test_session.closeAllPages();

    try testing.expectEqual(2, forms[0].fields.len);
    try testing.expectEqual("", forms[0].fields[0].value.?);
    try testing.expectEqual("*****", forms[0].fields[1].value.?);
}

test "browser.forms: form with select" {
    const forms = try testForms(
        \\<form>
        \\  <select name="color">
        \\    <option value="red">Red</option>
        \\    <option value="blue">Blue</option>
        \\  </select>
        \\</form>
    );
    defer testing.test_session.closeAllPages();

    try testing.expectEqual(1, forms.len);
    try testing.expectEqual(1, forms[0].fields.len);
    try testing.expectEqual("select", forms[0].fields[0].tag_name);
    try testing.expectEqual(2, forms[0].fields[0].options.len);
    try testing.expectEqual("red", forms[0].fields[0].options[0].value);
    try testing.expectEqual("Red", forms[0].fields[0].options[0].text);
}

test "browser.forms: form with textarea" {
    const forms = try testForms(
        \\<form method="POST">
        \\  <textarea name="message" placeholder="Your message"></textarea>
        \\</form>
    );
    defer testing.test_session.closeAllPages();

    try testing.expectEqual(1, forms.len);
    try testing.expectEqual(1, forms[0].fields.len);
    try testing.expectEqual("textarea", forms[0].fields[0].tag_name);
    try testing.expectEqual("Your message", forms[0].fields[0].placeholder.?);
}

test "browser.forms: empty form skipped" {
    const forms = try testForms(
        \\<form action="/empty">
        \\  <p>No fields here</p>
        \\</form>
    );
    defer testing.test_session.closeAllPages();

    try testing.expectEqual(0, forms.len);
}

test "browser.forms: hidden and reset inputs excluded" {
    const forms = try testForms(
        \\<form>
        \\  <input type="hidden" name="csrf" value="token123">
        \\  <input type="reset" name="wipe">
        \\  <input type="text" name="username">
        \\</form>
    );
    defer testing.test_session.closeAllPages();

    try testing.expectEqual(1, forms.len);
    try testing.expectEqual(1, forms[0].fields.len);
    try testing.expectEqual("username", forms[0].fields[0].name.?);
}

test "browser.forms: multiple forms" {
    const forms = try testForms(
        \\<form action="/search" method="GET">
        \\  <input type="text" name="q" placeholder="Search">
        \\</form>
        \\<form action="/login" method="POST">
        \\  <input type="email" name="email">
        \\  <input type="password" name="pass">
        \\</form>
    );
    defer testing.test_session.closeAllPages();

    try testing.expectEqual(2, forms.len);
    try testing.expectEqual(1, forms[0].fields.len);
    try testing.expectEqual(2, forms[1].fields.len);
}

test "browser.forms: disabled fields flagged" {
    const forms = try testForms(
        \\<form>
        \\  <input type="text" name="enabled_field">
        \\  <input type="text" name="disabled_field" disabled>
        \\</form>
    );
    defer testing.test_session.closeAllPages();

    try testing.expectEqual(1, forms.len);
    try testing.expectEqual(2, forms[0].fields.len);
    try testing.expect(!forms[0].fields[0].disabled);
    try testing.expect(forms[0].fields[1].disabled);
}

test "browser.forms: disabled fieldset" {
    const forms = try testForms(
        \\<form>
        \\  <fieldset disabled>
        \\    <input type="text" name="in_disabled_fieldset">
        \\  </fieldset>
        \\  <input type="text" name="outside_fieldset">
        \\</form>
    );
    defer testing.test_session.closeAllPages();

    try testing.expectEqual(1, forms.len);
    try testing.expectEqual(2, forms[0].fields.len);
    try testing.expect(forms[0].fields[0].disabled);
    try testing.expect(!forms[0].fields[1].disabled);
}

test "browser.forms: external field via form attribute" {
    const forms = try testForms(
        \\<input type="text" name="external" form="myform">
        \\<form id="myform" action="/submit">
        \\  <input type="text" name="internal">
        \\</form>
    );
    defer testing.test_session.closeAllPages();

    try testing.expectEqual(1, forms.len);
    try testing.expectEqual(2, forms[0].fields.len);
}

test "browser.forms: checkbox and radio return value attribute" {
    const forms = try testForms(
        \\<form>
        \\  <input type="checkbox" name="agree" value="yes" checked>
        \\  <input type="radio" name="color" value="red">
        \\</form>
    );
    defer testing.test_session.closeAllPages();

    try testing.expectEqual(1, forms.len);
    try testing.expectEqual(2, forms[0].fields.len);
    try testing.expectEqual("checkbox", forms[0].fields[0].input_type.?);
    try testing.expectEqual("yes", forms[0].fields[0].value.?);
    try testing.expectEqual("radio", forms[0].fields[1].input_type.?);
    try testing.expectEqual("red", forms[0].fields[1].value.?);
}

test "browser.forms: form without action or method" {
    const forms = try testForms(
        \\<form>
        \\  <input type="text" name="q">
        \\</form>
    );
    defer testing.test_session.closeAllPages();

    try testing.expectEqual(1, forms.len);
    try testing.expectEqual(null, forms[0].action);
    try testing.expectEqual("get", forms[0].method.?);
    try testing.expectEqual(1, forms[0].fields.len);
}

test "browser.forms: renderJsonBounded caps large forms with valid JSON and preserves full output under budget" {
    const DummyRegistry = struct {
        next: u32 = 1,
        fn register(self: *@This(), _: *Node) !struct { id: u32 } {
            const id = self.next;
            self.next += 1;
            return .{ .id = id };
        }
    };

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);

    var html_buf: std.Io.Writer.Allocating = .init(frame.call_arena);
    try html_buf.writer.writeAll("<form action=\"/filter\" method=\"get\">");
    for (0..300) |i| {
        try html_buf.writer.print("<input type=\"text\" name=\"field_{d}\">", .{i});
    }
    try html_buf.writer.writeAll("</form><form style=\"display:none\" action=\"/login\" method=\"post\"><input type=\"password\" name=\"pw\"></form>");
    try Frame.parse.htmlAsChildren(frame, div.asNode(), html_buf.written());

    const forms_data = try collectForms(frame.call_arena, div.asNode(), frame, false);
    try testing.expectEqual(2, forms_data.len);
    try testing.expectEqual(300, forms_data[0].fields.len);
    try testing.expectEqual(1, forms_data[1].fields.len);

    // Under budget: nothing omitted, hidden login form kept.
    var full_reg: DummyRegistry = .{};
    const full = try renderJsonBounded(frame.call_arena, forms_data, &full_reg, 64 * 1024);
    try testing.expect(!full.truncated);
    try testing.expectEqual(2, full.emitted_forms);
    try testing.expectEqual(301, full.emitted_fields);
    const full_parsed = try std.json.parseFromSliceLeaky(std.json.Value, frame.call_arena, full.text, .{});
    try testing.expectEqual(2, full_parsed.array.items.len);

    // Over budget: stays <= max_bytes, valid JSON, truncated flagged.
    const cap: usize = 1024;
    var cap_reg: DummyRegistry = .{};
    const capped = try renderJsonBounded(frame.call_arena, forms_data, &cap_reg, cap);
    try testing.expect(capped.truncated);
    try testing.expect(capped.text.len <= cap);
    try testing.expect(capped.emitted_fields > 0 and capped.emitted_fields < 301);
    const cap_parsed = try std.json.parseFromSliceLeaky(std.json.Value, frame.call_arena, capped.text, .{});
    try testing.expectEqual(1, cap_parsed.array.items.len);
    try testing.expectEqual(capped.emitted_fields, cap_parsed.array.items[0].object.get("fields").?.array.items.len);

    // 0-field forms are preserved under budget and truncate cleanly over budget.
    var empty_form = [_]FormInfo{.{
        .node = div.asNode(),
        .action = "/empty",
        .method = "post",
        .fields = &.{},
    }};
    var empty_reg: DummyRegistry = .{};
    const empty_full = try renderJsonBounded(frame.call_arena, &empty_form, &empty_reg, 64 * 1024);
    try testing.expect(!empty_full.truncated);
    try testing.expectEqual(1, empty_full.emitted_forms);
    try testing.expect(std.mem.find(u8, empty_full.text, "\"fields\":[]") != null);

    var tiny_reg: DummyRegistry = .{};
    const empty_tiny = try renderJsonBounded(frame.call_arena, &empty_form, &tiny_reg, 10);
    try testing.expect(empty_tiny.truncated);
    try testing.expectEqual("[]", empty_tiny.text);
    try testing.expectEqual(0, empty_tiny.emitted_forms);

    var sub_two_reg: DummyRegistry = .{};
    const sub_two = try renderJsonBounded(frame.call_arena, &empty_form, &sub_two_reg, 0);
    try testing.expect(sub_two.truncated);
    try testing.expectEqual("[]", sub_two.text);
    try testing.expectEqual(1, sub_two_reg.next);

    var no_forms_reg: DummyRegistry = .{};
    const no_forms = try renderJsonBounded(frame.call_arena, &.{}, &no_forms_reg, 0);
    try testing.expect(!no_forms.truncated);
    try testing.expectEqual("[]", no_forms.text);
    try testing.expectEqual(1, no_forms_reg.next);
}

test "browser.forms: aria-disabled fields and overrides" {
    const forms = try testForms(
        \\<form>
        \\  <input type="text" name="direct" aria-disabled="true">
        \\  <textarea name="enabled" aria-disabled="false"></textarea>
        \\</form>
        \\<form aria-disabled="true">
        \\  <input type="text" name="inherited">
        \\  <input type="text" name="overridden" aria-disabled="false">
        \\  <select name="sel"><option>A</option></select>
        \\</form>
        \\<div aria-disabled="true">
        \\  <form>
        \\    <input type="text" name="outer_a">
        \\    <input type="text" name="outer_b">
        \\    <input type="text" name="outer_override" aria-disabled="false">
        \\  </form>
        \\</div>
        \\<input type="text" name="ext_enabled" form="outside">
        \\<div aria-disabled="true"><input type="text" name="ext_disabled" form="outside"></div>
        \\<form id="outside"></form>
    );
    defer testing.test_session.closeAllPages();

    try testing.expectEqual(4, forms.len);
    try testing.expectEqual(2, forms[0].fields.len);
    try testing.expect(forms[0].fields[0].disabled);
    try testing.expect(!forms[0].fields[1].disabled);

    try testing.expectEqual(3, forms[1].fields.len);
    try testing.expect(forms[1].fields[0].disabled);
    try testing.expect(!forms[1].fields[1].disabled);
    try testing.expect(forms[1].fields[2].disabled);

    try testing.expectEqual(3, forms[2].fields.len);
    try testing.expect(forms[2].fields[0].disabled);
    try testing.expect(forms[2].fields[1].disabled);
    try testing.expect(!forms[2].fields[2].disabled);

    try testing.expectEqual(2, forms[3].fields.len);
    try testing.expect(!forms[3].fields[0].disabled);
    try testing.expect(forms[3].fields[1].disabled);
}
