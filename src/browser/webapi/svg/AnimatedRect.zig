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

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");

const Element = @import("../Element.zig");

const Rect = @import("Rect.zig");

const AnimatedRect = @This();

_base_val: *Rect,
_anim_val: *Rect,

pub const Lookup = std.AutoHashMapUnmanaged(*Element, *AnimatedRect);

pub fn getOrCreate(element: *Element, frame: *Frame) !*AnimatedRect {
    const page = frame.page;
    const gop = try page.group.svg_animated_rects.getOrPut(page.arena, element);
    if (!gop.found_existing) {
        errdefer _ = page.group.svg_animated_rects.remove(element);
        gop.value_ptr.* = try create(element, frame);
    }
    return gop.value_ptr.*;
}

fn create(element: *Element, frame: *Frame) !*AnimatedRect {
    const base_val = try Rect.create(element, false, frame);
    const anim_val = try Rect.create(element, true, frame);
    return frame._factory.create(AnimatedRect{
        ._base_val = base_val,
        ._anim_val = anim_val,
    });
}

pub fn getBaseVal(self: *AnimatedRect) *Rect {
    return self._base_val;
}

fn getAnimVal(self: *AnimatedRect) *Rect {
    return self._anim_val;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(AnimatedRect);

    pub const Meta = struct {
        pub const name = "SVGAnimatedRect";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const baseVal = bridge.accessor(AnimatedRect.getBaseVal, null, .{});
    pub const animVal = bridge.accessor(AnimatedRect.getAnimVal, null, .{});
};
