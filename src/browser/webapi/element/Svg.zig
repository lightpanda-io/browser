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

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const Factory = @import("../../Factory.zig");

const Node = @import("../Node.zig");
const Element = @import("../Element.zig");
const AnimatedString = @import("../svg/AnimatedString.zig");
const CSSStyleProperties = @import("../css/CSSStyleProperties.zig");

pub const Stop = @import("svg/Stop.zig");
pub const Mask = @import("svg/Mask.zig");
pub const View = @import("svg/View.zig");
pub const Desc = @import("svg/Desc.zig");
pub const Title = @import("svg/Title.zig");
pub const Marker = @import("svg/Marker.zig");
pub const Pattern = @import("svg/Pattern.zig");
pub const Generic = @import("svg/Generic.zig");
pub const Graphics = @import("svg/Graphics.zig");
pub const Metadata = @import("svg/Metadata.zig");
pub const ClipPath = @import("svg/ClipPath.zig");
pub const GradientElement = @import("svg/GradientElement.zig");

const HtmlElement = @import("Html.zig");
const EventTarget = @import("../EventTarget.zig");
const global_event_handlers = @import("../global_event_handlers.zig");
const DOMStringMap = @import("DOMStringMap.zig");

const String = lp.String;

const Svg = @This();

pub const Proto = Element;
_type: Type,
_tag_name: String, // Svg elements are case-preserving
_proto_canary: if (lp.IS_DEBUG) *Element else void = undefined,

pub const Type = enum(u8) {
    graphics,
    view,
    title,
    desc,
    metadata,
    gradient,
    clip_path,
    marker,
    mask,
    pattern,
    stop,
    generic,
};

pub fn Subtype(comptime tag: Type) type {
    return switch (tag) {
        .graphics => Graphics,
        .view => View,
        .title => Title,
        .desc => Desc,
        .metadata => Metadata,
        .gradient => GradientElement,
        .clip_path => ClipPath,
        .marker => Marker,
        .mask => Mask,
        .pattern => Pattern,
        .stop => Stop,
        .generic => Generic,
    };
}

pub fn subtype(self: *const Svg, comptime T: type) *T {
    const offset = comptime Factory.chainOffsetOf(T, T) - Factory.chainOffsetOf(T, Svg);
    const sub: *T = @ptrFromInt(@intFromPtr(self) + offset);
    if (comptime lp.IS_DEBUG) {
        // This pointer dance only works because the factory allocates the chain
        // in a contiguous block of memory. In debug, we assert this holds via
        // the _proto_canary back pointer.
        std.debug.assert(Factory.protoOf(sub) == self);
    }
    return sub;
}

pub fn is(self: *Svg, comptime T: type) ?*T {
    switch (self._type) {
        inline else => |tag| {
            if (Subtype(tag) == T) {
                return self.subtype(T);
            }
        },
    }
    if (self._type == .graphics) {
        return self.subtype(Graphics).is(T);
    }
    if (self._type == .gradient) {
        return self.subtype(GradientElement).is(T);
    }
    return null;
}

pub fn getTag(self: *const Svg) Element.Tag {
    return switch (self._type) {
        .graphics => blk: {
            const g = self.subtype(Graphics);
            break :blk switch (g._type) {
                .svg => .svg,
                .g => .g,
                // No dedicated Element.Tag values; tag-name matching falls back
                // to _tag_name, like it does for generic SVG elements.
                .a, .use, .image, .defs, .symbol, .switch_element, .foreign_object => .unknown,
                .text_content => tc: {
                    const content = g.subtype(Graphics.TextContent);
                    break :tc switch (content._type) {
                        .positioning => switch (content.subtype(Graphics.TextContent.TextPositioning)._type) {
                            .text => .text,
                            .tspan => .unknown,
                        },
                        .text_path => .unknown,
                    };
                },
                .geometry => switch (g.subtype(Graphics.Geometry)._type) {
                    .rect => .rect,
                    .circle => .circle,
                    .ellipse => .ellipse,
                    .line => .line,
                    .path => .path,
                    .polygon => .polygon,
                    .polyline => .polyline,
                },
            };
        },
        .generic => self.subtype(Generic)._tag,
        .title => .title,
        .view, .desc, .metadata, .gradient, .clip_path, .marker, .mask, .pattern, .stop => .unknown,
    };
}

pub fn asElement(self: *Svg) *Element {
    return Factory.protoOf(self);
}
pub fn asNode(self: *Svg) *Node {
    return self.asElement().asNode();
}

// The nearest ancestor <svg> element, null when this is the outermost svg.
fn getOwnerSvgElement(self: *Svg) ?*Graphics.Svg {
    var node = self.asNode().parentNode();
    while (node) |n| : (node = n.parentNode()) {
        const element = n.is(Element) orelse return null;
        if (element._namespace != .svg) {
            return null;
        }
        const svg = element.as(Svg);
        if (svg.is(Graphics.Svg)) |gfx_svg| {
            return gfx_svg;
        }
        if (svg._tag_name.eql(.wrap("foreignObject"))) {
            return null;
        }
    }
    return null;
}

// tabIndex defaults to 0 on an SVG <a> and to -1 on every other SVG element,
// as it does for HTML elements that are not focusable by default.
fn getTabIndex(self: *Svg) i32 {
    if (self.asElement().getAttributeInterned("tabindex")) |attr| {
        if (HtmlElement.parseInteger(attr)) |tab_index| {
            return tab_index;
        }
    }
    return if (self.is(Graphics.A) != null) 0 else -1;
}

fn setTabIndex(self: *Svg, value: i32, frame: *Frame) !void {
    var buf: [12]u8 = undefined;
    const str = std.mem.print(&buf, "{d}", .{value}) catch unreachable;
    try self.asElement().setAttributeSafe(comptime .wrap("tabindex"), .wrap(str), frame);
}

fn getAutofocus(self: *Svg) bool {
    return self.asElement().getAttributeInterned("autofocus") != null;
}

fn setAutofocus(self: *Svg, autofocus: bool, frame: *Frame) !void {
    if (autofocus) {
        try self.asElement().setAttributeSafe(comptime .wrap("autofocus"), .wrap(""), frame);
    } else {
        try self.asElement().removeAttribute(comptime .wrap("autofocus"), frame);
    }
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Svg);

    pub const Meta = struct {
        pub const name = "SVGElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const GlobalEventHandlers = global_event_handlers.mixin;
    pub const oncopy = EventTarget.handlerAccessor(Svg, "copy");
    pub const oncut = EventTarget.handlerAccessor(Svg, "cut");
    pub const onpaste = EventTarget.handlerAccessor(Svg, "paste");

    //  Overrides el.className to return a readonly AnimatedString
    pub const className = bridge.accessor(_className, null, .{});
    fn _className(self: *Svg, frame: *Frame) !*AnimatedString {
        return AnimatedString.getOrCreate(self.asElement(), .class, frame);
    }

    pub const dataset = bridge.accessor(_dataset, null, .{});
    fn _dataset(self: *Svg, frame: *Frame) !*DOMStringMap {
        return self.asElement().getDataset(frame);
    }

    pub const style = bridge.accessor(_style, _setStyle, .{ .ce_reactions = true });
    fn _style(self: *Svg, frame: *Frame) !*CSSStyleProperties {
        return self.asElement().getOrCreateStyle(frame);
    }
    fn _setStyle(self: *Svg, value: []const u8, frame: *Frame) !void {
        return self.asElement().setStyle(value, frame);
    }

    pub const focus = bridge.function(_focus, .{});
    fn _focus(self: *Svg, frame: *Frame) !void {
        return self.asElement().focus(frame);
    }

    pub const blur = bridge.function(_blur, .{});
    fn _blur(self: *Svg, frame: *Frame) !void {
        return self.asElement().blur(frame);
    }

    pub const nonce = bridge.accessor(_nonce, _setNonce, .{ .ce_reactions = true });
    fn _nonce(self: *Svg) []const u8 {
        return self.asElement().getAttributeSafe(comptime .wrap("nonce")) orelse "";
    }
    fn _setNonce(self: *Svg, value: []const u8, frame: *Frame) !void {
        try self.asElement().setAttributeSafe(comptime .wrap("nonce"), .wrap(value), frame);
    }

    pub const tabIndex = bridge.accessor(Svg.getTabIndex, Svg.setTabIndex, .{ .ce_reactions = true });
    pub const autofocus = bridge.accessor(Svg.getAutofocus, Svg.setAutofocus, .{ .ce_reactions = true });

    pub const ownerSVGElement = bridge.accessor(Svg.getOwnerSvgElement, null, .{});
    // closest thing we can provide
    pub const viewportElement = bridge.accessor(Svg.getOwnerSvgElement, null, .{});
};

const testing = @import("../../../testing.zig");
test "WebApi: Svg" {
    try testing.htmlRunner("element/svg", .{});
}
