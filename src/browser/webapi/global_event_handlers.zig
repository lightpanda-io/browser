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

/// The event handler content attributes (onclick="...") of HTML elements.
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
    ondragexit,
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
    // Chrome without a touch screen hides the IDL attributes but still
    // compiles the content attributes.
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

fn nameMap(comptime E: type) std.StaticStringMap(void) {
    const names = @typeInfo(E).@"enum".field_names;
    var entries: [names.len]struct { []const u8 } = undefined;
    for (names, 0..) |name, i| {
        entries[i] = .{name};
    }
    return .initComptime(entries);
}

const handlers = nameMap(Handler);
const window_handlers = nameMap(WindowHandler);

/// Whether `name` (e.g. "onclick") is an event handler content attribute.
pub fn isEventHandler(name: []const u8) bool {
    return handlers.has(name);
}

/// The event type handler `name` (e.g. "onclick") runs for: its name without
/// `on`, but for the prefixed animation events, whose types are camel case.
pub fn eventType(name: []const u8) []const u8 {
    const prefixed = std.StaticStringMap([]const u8).initComptime(.{
        .{ "onwebkitanimationend", "webkitAnimationEnd" },
        .{ "onwebkitanimationiteration", "webkitAnimationIteration" },
        .{ "onwebkitanimationstart", "webkitAnimationStart" },
        .{ "onwebkittransitionend", "webkitTransitionEnd" },
    });
    return prefixed.get(name) orelse name[2..];
}

/// Whether `name` (e.g. "onpagehide") is a WindowEventHandlers attribute.
pub fn isWindowEventHandler(name: []const u8) bool {
    return window_handlers.has(name);
}

const testing = @import("../../testing.zig");
test "GlobalEventHandlers: isEventHandler" {
    try testing.expectEqual(true, isEventHandler("onabort"));
    try testing.expectEqual(true, isEventHandler("onselect"));
    try testing.expectEqual(false, isEventHandler("abort"));
    try testing.expectEqual(false, isEventHandler("on"));
    try testing.expectEqual(false, isEventHandler(""));
    try testing.expectEqual(false, isEventHandler("onunknown"));
    try testing.expectEqual(false, isEventHandler("onpagehide"));
}

test "GlobalEventHandlers: isWindowEventHandler" {
    try testing.expectEqual(true, isWindowEventHandler("onpagehide"));
    try testing.expectEqual(true, isWindowEventHandler("onbeforeunload"));
    try testing.expectEqual(false, isWindowEventHandler("onload"));
    try testing.expectEqual(false, isWindowEventHandler("pagehide"));
}

test "GlobalEventHandlers: eventType" {
    try testing.expectEqual("click", eventType("onclick"));
    try testing.expectEqual("webkitAnimationEnd", eventType("onwebkitanimationend"));
    try testing.expectEqual("webkitTransitionEnd", eventType("onwebkittransitionend"));
}
