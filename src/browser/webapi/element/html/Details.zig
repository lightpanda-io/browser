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
const String = lp.String;

const js = @import("../../../js/js.zig");
const Frame = @import("../../../Frame.zig");
const Factory = @import("../../../Factory.zig");

const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");

const HtmlElement = @import("../Html.zig");
const TreeWalker = @import("../../TreeWalker.zig");
const ToggleTask = @import("../toggle_task.zig").ToggleTask;

const Details = @This();

pub const Proto = HtmlElement;

// Whether it has [open], as of its last change: the attribute hooks
// don't get the old value.
_was_open: bool = false,
_toggle: ToggleTask = .{},
_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,

pub fn asElement(self: *Details) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asConstElement(self: *const Details) *const Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Details) *Node {
    return self.asElement().asNode();
}

// A closed <details> renders only its summary.
pub fn isClosed(self: *Details) bool {
    return self.getOpen() == false;
}

/// Its first <summary> child: the one a closed details renders and a click
/// toggles it from. Any other <summary> is content.
pub fn summary(self: *Details) ?*Element {
    var child = self.asElement().firstElementChild();
    while (child) |c| : (child = c.nextElementSibling()) {
        if (c.getTag() == .summary) return c;
    }
    return null;
}

pub fn setOpen(self: *Details, open: bool, frame: *Frame) !void {
    if (open) {
        try self.asElement().setAttributeSafe(comptime .wrap("open"), .wrap(""), frame);
    } else {
        try self.asElement().removeAttribute(comptime .wrap("open"), frame);
    }
}

pub fn getOpen(self: *const Details) bool {
    return self.asConstElement().getAttributeSafe(comptime .wrap("open")) != null;
}

fn groupName(self: *Details) ?[]const u8 {
    const name = self.asConstElement().getAttributeSafe(comptime .wrap("name")) orelse return null;
    return if (name.len == 0) null else name;
}

/// The other open details of its name group: same name, same tree.
fn openInGroup(self: *Details, name: []const u8) ?*Details {
    const root = self.asNode().getRootNode(.{});
    var tw = TreeWalker.Full.Elements.init(root, .{});
    while (tw.next()) |el| {
        const other = el.is(Details) orelse continue;
        if (other == self or !other.getOpen()) continue;
        const other_name = other.groupName() orelse continue;
        if (std.mem.eql(u8, name, other_name)) return other;
    }
    return null;
}

/// https://html.spec.whatwg.org/multipage/interactive-elements.html#ensure-details-exclusivity-by-closing-other-elements-if-needed
fn closeOthers(self: *Details, frame: *Frame) !void {
    const name = self.groupName() orelse return;
    if (self.openInGroup(name)) |other| {
        try other.asElement().removeAttribute(comptime .wrap("open"), frame);
    }
}

/// https://html.spec.whatwg.org/multipage/interactive-elements.html#ensure-details-exclusivity-by-closing-the-given-element-if-needed
fn closeIfOtherOpen(self: *Details, frame: *Frame) !void {
    if (!self.getOpen()) return;
    const name = self.groupName() orelse return;
    if (self.openInGroup(name) != null) {
        try self.asElement().removeAttribute(comptime .wrap("open"), frame);
    }
}

pub const Build = struct {
    pub fn created(node: *Node, frame: *Frame) !void {
        const self = node.as(Details);
        if (self.getOpen()) {
            self._was_open = true;
            try self._toggle.queue(self.asElement(), false, true, frame);
        }
    }

    pub fn attributeChange(element: *Element, name: String, _: String, frame: *Frame) !void {
        const self = element.as(Details);
        if (name.eql(comptime .wrap("open"))) {
            if (self._was_open) return;
            self._was_open = true;
            // its toggle event first, then the one it closes
            try self._toggle.queue(element, false, true, frame);
            try self.closeOthers(frame);
        } else if (name.eql(comptime .wrap("name"))) {
            try self.closeIfOtherOpen(frame);
        }
    }

    pub fn attributeRemove(element: *Element, name: String, frame: *Frame) !void {
        if (!name.eql(comptime .wrap("open"))) return;
        const self = element.as(Details);
        if (!self._was_open) return;
        self._was_open = false;
        try self._toggle.queue(element, true, false, frame);
    }

    pub fn connected(element: *Element, frame: *Frame) !void {
        try element.as(Details).closeIfOtherOpen(frame);
    }
};

pub const JsApi = struct {
    pub const bridge = js.Bridge(Details);

    pub const Meta = struct {
        pub const name = "HTMLDetailsElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    const reflect = Element.Reflect(Details);

    pub const open = reflect.boolean("open");
    pub const name = reflect.string("name");
};

const testing = @import("../../../../testing.zig");
test "WebApi: HTML.Details" {
    try testing.htmlRunner("element/html/details.html", .{});
}

test "WebApi: HTML.Details toggle event and name groups" {
    try testing.htmlRunner("element/html/details_toggle.html", .{});
}

test "WebApi: HTML.Summary click toggles parent details" {
    try testing.htmlRunner("element/html/summary_click.html", .{});
}
