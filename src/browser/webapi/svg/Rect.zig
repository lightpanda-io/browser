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

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const Element = @import("../Element.zig");
const DOMRect = @import("../DOMRect.zig");
const NumberScanner = @import("NumberScanner.zig");

const String = lp.String;
const Rect = @This();

// An SVGRect. Reflecting an element's viewBox attribute, it reads the
// attribute each time and writing a field writes the attribute back; without
// an element (getBBox(), createSVGRect()) it holds its own values.
_element: ?*Element,
_read_only: bool = false,
_own: Value = .{},

pub const Value = DOMRect.Data;

pub fn create(element: *Element, read_only: bool, frame: *Frame) !*Rect {
    return frame._factory.create(Rect{
        ._element = element,
        ._read_only = read_only,
    });
}

pub fn detached(value: Value, frame: *Frame) !*Rect {
    return frame._factory.create(Rect{
        ._element = null,
        ._own = value,
    });
}

fn getX(self: *const Rect) f64 {
    return self.current().x;
}

fn setX(self: *Rect, value: f64, frame: *Frame) !void {
    var v = try self.writable();
    v.x = value;
    try self.write(v, frame);
}

fn getY(self: *const Rect) f64 {
    return self.current().y;
}

fn setY(self: *Rect, value: f64, frame: *Frame) !void {
    var v = try self.writable();
    v.y = value;
    try self.write(v, frame);
}

fn getWidth(self: *const Rect) f64 {
    return self.current().width;
}

fn setWidth(self: *Rect, value: f64, frame: *Frame) !void {
    var v = try self.writable();
    v.width = value;
    try self.write(v, frame);
}

fn getHeight(self: *const Rect) f64 {
    return self.current().height;
}

fn setHeight(self: *Rect, value: f64, frame: *Frame) !void {
    var v = try self.writable();
    v.height = value;
    try self.write(v, frame);
}

fn writable(self: *const Rect) !Value {
    if (self._read_only) {
        return error.NoModificationAllowed;
    }
    return self.current();
}

// viewBox: four numbers, then only whitespace (no trailing comma); anything
// else is the zero rect, as in Chrome.
fn current(self: *const Rect) Value {
    const element = self._element orelse return self._own;
    const raw = element.getAttributeSafe(String.wrap("viewBox")) orelse return .{};
    return parse(raw) orelse .{};
}

pub fn parse(raw: []const u8) ?Value {
    var numbers: [4]f64 = undefined;
    var scanner: NumberScanner = .{ .input = raw };
    for (&numbers) |*n| {
        n.* = (scanner.next() catch return null) orelse return null;
    }
    for (raw[scanner.index..]) |c| {
        if (!std.ascii.isWhitespace(c)) return null;
    }
    return .{ .x = numbers[0], .y = numbers[1], .width = numbers[2], .height = numbers[3] };
}

fn write(self: *Rect, value: Value, frame: *Frame) !void {
    const element = self._element orelse {
        self._own = value;
        return;
    };
    const serialized = try frame.local_arena.print("{d} {d} {d} {d}", .{ value.x, value.y, value.width, value.height });
    try element.setAttributeSafe(String.wrap("viewBox"), .wrap(serialized), frame);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Rect);

    pub const Meta = struct {
        pub const name = "SVGRect";
        pub var class_id: bridge.ClassId = undefined;
        // getBBox() and createSVGRect() return a fresh rect each call
        pub const optional_identity = true;
    };

    pub const x = bridge.accessor(Rect.getX, Rect.setX, .{});
    pub const y = bridge.accessor(Rect.getY, Rect.setY, .{});
    pub const width = bridge.accessor(Rect.getWidth, Rect.setWidth, .{});
    pub const height = bridge.accessor(Rect.getHeight, Rect.setHeight, .{});
};
