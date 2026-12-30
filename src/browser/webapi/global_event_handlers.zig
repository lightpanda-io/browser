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

const js = @import("../js/js.zig");
const EventTarget = @import("EventTarget.zig");

/// The event handler content attributes (onclick="...") of elements. `mixin` has
/// the matching properties.
pub const Handler = enum {
    onabort,
    onanimationcancel,
    onanimationend,
    onanimationiteration,
    onanimationstart,
    onauxclick,
    onbeforeinput,
    onbeforematch,
    onbeforetoggle,
    onblur,
    oncancel,
    oncanplay,
    oncanplaythrough,
    onchange,
    onclick,
    onclose,
    oncommand,
    oncontentvisibilityautostatechange,
    oncontextlost,
    oncontextmenu,
    oncontextrestored,
    oncopy,
    oncuechange,
    oncut,
    ondblclick,
    ondrag,
    ondragend,
    ondragenter,
    ondragleave,
    ondragover,
    ondragstart,
    ondrop,
    ondurationchange,
    onemptied,
    onended,
    onerror,
    onfocus,
    onformdata,
    onfullscreenchange,
    onfullscreenerror,
    ongotpointercapture,
    oninput,
    oninvalid,
    onkeydown,
    onkeypress,
    onkeyup,
    onload,
    onloadeddata,
    onloadedmetadata,
    onloadstart,
    onlostpointercapture,
    onmousedown,
    onmouseenter,
    onmouseleave,
    onmousemove,
    onmouseout,
    onmouseover,
    onmouseup,
    onpaste,
    onpause,
    onplay,
    onplaying,
    onpointercancel,
    onpointerdown,
    onpointerenter,
    onpointerleave,
    onpointermove,
    onpointerout,
    onpointerover,
    onpointerrawupdate,
    onpointerup,
    onprogress,
    onratechange,
    onreset,
    onresize,
    onscroll,
    onscrollend,
    onsecuritypolicyviolation,
    onseeked,
    onseeking,
    onselect,
    onselectionchange,
    onselectstart,
    onslotchange,
    onstalled,
    onsubmit,
    onsuspend,
    ontimeupdate,
    ontoggle,
    ontouchcancel,
    ontouchend,
    ontouchmove,
    ontouchstart,
    ontransitioncancel,
    ontransitionend,
    ontransitionrun,
    ontransitionstart,
    onvolumechange,
    onwaiting,
    onwebkitanimationend,
    onwebkitanimationiteration,
    onwebkitanimationstart,
    onwebkittransitionend,
    onwheel,
};

/// The WindowEventHandlers mixin: on Window, and on body/frameset elements.
const WindowHandler = enum {
    onafterprint,
    onbeforeprint,
    onbeforeunload,
    onhashchange,
    onlanguagechange,
    onmessage,
    onmessageerror,
    onoffline,
    ononline,
    onpagehide,
    onpageshow,
    onpopstate,
    onrejectionhandled,
    onstorage,
    onunhandledrejection,
    onunload,
};

fn nameMap(comptime E: type) std.StaticStringMap(E) {
    const names = @typeInfo(E).@"enum".field_names;
    var entries: [names.len]struct { []const u8, E } = undefined;
    for (names, 0..) |name, i| {
        entries[i] = .{ name, @field(E, name) };
    }
    return .initComptime(entries);
}

const handlers = nameMap(Handler);
const window_handlers = nameMap(WindowHandler);

fn typeOf(handler: Handler) []const u8 {
    return switch (handler) {
        .onwebkitanimationend => "webkitAnimationEnd",
        .onwebkitanimationiteration => "webkitAnimationIteration",
        .onwebkitanimationstart => "webkitAnimationStart",
        .onwebkittransitionend => "webkitTransitionEnd",
        else => @tagName(handler)["on".len..],
    };
}

/// The event type of the event handler content attribute `name` ("click" for
/// "onclick"), or null if it isn't one.
pub fn eventType(name: []const u8) ?[]const u8 {
    return typeOf(handlers.get(name) orelse return null);
}

/// The GlobalEventHandlers that HTMLElement, SVGElement, Document and Window have
/// in common.
pub const mixin: js.bridge.Mixin = blk: {
    @setEvalBranchQuota(10_000);
    var members: []const js.bridge.Mixin.Member = &.{};
    for (std.enums.values(Handler)) |handler| {
        switch (handler) {
            // Chrome's Window doesn't have these
            .oncopy, .oncut, .onpaste => continue,
            // Element and Document declare these
            .onfullscreenchange, .onfullscreenerror => continue,
            // Chrome without a touch screen hides the IDL attributes but still
            // compiles the content attributes.
            .ontouchcancel, .ontouchend, .ontouchmove, .ontouchstart => continue,
            else => {},
        }
        members = members ++ .{js.bridge.Mixin.Member{
            .name = @tagName(handler),
            .accessor = EventTarget.handlerAccessor(EventTarget, typeOf(handler)),
        }};
    }
    break :blk .init(members);
};

/// Whether `name` (e.g. "onpagehide") is a WindowEventHandlers attribute.
pub fn isWindowEventHandler(name: []const u8) bool {
    return window_handlers.has(name);
}

const testing = @import("../../testing.zig");
test "GlobalEventHandlers: eventType" {
    try testing.expectEqual("abort", eventType("onabort").?);
    try testing.expectEqual("select", eventType("onselect").?);
    try testing.expectEqual("webkitAnimationEnd", eventType("onwebkitanimationend").?);
    try testing.expectEqual("webkitTransitionEnd", eventType("onwebkittransitionend").?);
    try testing.expectEqual(null, eventType("abort"));
    try testing.expectEqual(null, eventType("on"));
    try testing.expectEqual(null, eventType(""));
    try testing.expectEqual(null, eventType("onunknown"));
    try testing.expectEqual(null, eventType("onpagehide"));
}

test "GlobalEventHandlers: isWindowEventHandler" {
    try testing.expectEqual(true, isWindowEventHandler("onpagehide"));
    try testing.expectEqual(true, isWindowEventHandler("onbeforeunload"));
    try testing.expectEqual(false, isWindowEventHandler("onload"));
    try testing.expectEqual(false, isWindowEventHandler("pagehide"));
}
