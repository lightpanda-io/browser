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

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const EventTarget = @import("../EventTarget.zig");
const MediaQuery = @import("../../css/MediaQuery.zig");
const MediaQueryListEvent = @import("../event/MediaQueryListEvent.zig");

const log = lp.log;

const MediaQueryList = @This();

pub const Proto = EventTarget;

_proto: *EventTarget,
_frame: js.FrameHandle,
_media: []const u8,
// What listeners last observed; `change` fires when the viewport flips it.
_matches: bool,

// `handle` is the frame of the window that matchMedia() was called on. When
// it's gone, the list is allocated from the caller's `frame`.
pub fn init(query: []const u8, handle: js.FrameHandle, frame: *Frame) !*MediaQueryList {
    const target = handle.get();
    const owner = target orelse frame;
    const media = try owner.dupeString(query);
    const self = try owner._factory.eventTarget(MediaQueryList{
        ._proto = undefined,
        ._media = media,
        ._frame = handle,
        ._matches = if (target) |t| MediaQuery.matches(media, t.getViewport()) else false,
    });
    if (target) |t| {
        try t._media_query_lists.append(t.page_arena, self);
    }
    return self;
}

pub fn asEventTarget(self: *MediaQueryList) *EventTarget {
    return self._proto;
}

pub fn getMedia(self: *const MediaQueryList) []const u8 {
    return self._media;
}

/// Re-evaluates the stored query against the current viewport on every call
/// so the result stays in sync with viewport emulation. The viewport comes
/// from the frame (the page's is overridable via Emulation.setDeviceMetricsOverride),
/// matching `Window.innerWidth` / `innerHeight`.
fn getMatches(self: *const MediaQueryList) bool {
    // A query of a document that is gone matches nothing.
    const frame = self._frame.get() orelse return false;
    return MediaQuery.matches(self._media, frame.getViewport());
}

pub fn viewportChanged(self: *MediaQueryList) void {
    const matches = self.getMatches();
    if (matches == self._matches) return;
    self._matches = matches;

    const frame = self._frame.get() orelse return;
    if (!frame.hasDirectListeners(self.asEventTarget(), "change")) return;
    self.dispatchChange(matches) catch |err| {
        log.debug(.browser, "matchMedia change", .{ .err = err, .media = self._media });
    };
}

fn dispatchChange(self: *MediaQueryList, matches: bool) !void {
    const frame = self._frame.get() orelse return;
    const event = try MediaQueryListEvent.initTrusted(comptime .wrap("change"), .{
        .matches = matches,
        .media = self._media,
    }, frame);
    try frame.dispatch(self.asEventTarget(), event.asEvent(), .{ .context = "MediaQueryList change" });
}

pub fn addListener(self: *MediaQueryList, cb_: ?js.Function, exec: *js.Execution) !void {
    const cb = cb_ orelse return;
    try self._proto.addEventListener("change", .{ .value = .{ .function = cb } }, null, exec);
}

pub fn removeListener(self: *MediaQueryList, cb_: ?js.Function, exec: *js.Execution) !void {
    const cb = cb_ orelse return;
    try self._proto.removeEventListener("change", .{ .value = .{ .function = cb } }, null, exec);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(MediaQueryList);

    pub const Meta = struct {
        pub const name = "MediaQueryList";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const media = bridge.accessor(MediaQueryList.getMedia, null, .{});
    pub const matches = bridge.accessor(MediaQueryList.getMatches, null, .{});
    pub const addListener = bridge.function(MediaQueryList.addListener, .{});
    pub const removeListener = bridge.function(MediaQueryList.removeListener, .{});
    pub const onchange = EventTarget.handlerAccessor(MediaQueryList, "change");
};

const testing = @import("../../../testing.zig");
test "WebApi: MediaQueryList" {
    try testing.htmlRunner("css/media_query_list.html", .{});
}

test "WebApi: media @-rule cascade" {
    try testing.htmlRunner("css/media_at_rule_cascade.html", .{});
}

test "WebApi: MediaQueryList change survives iframe renavigation" {
    const page = try testing.pageTest("runner/iframe_idle.html", .{});
    defer page.close();

    var runner = page.session.runner(.{});
    const frame = page.frame().?;
    const child = frame.child_frames.items[1];
    {
        var ls: js.Local.Scope = undefined;
        child.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec("matchMedia('(max-width: 500px)').addListener(() => {});", null);
    }
    try testing.expectEqual(1, child._media_query_lists.items.len);

    // Re-navigating the iframe re-inits the Frame in place and destroys its
    // JS context; the old document's lists must go with it.
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        // Its viewport is its box: only a relative one follows the page's
        _ = try ls.local.exec(
            \\const iframe = document.querySelectorAll('iframe')[1];
            \\iframe.style.width = '100vw';
            \\iframe.src = 'runner1.html';
        , null);
    }
    try runner.waitForFrame(page.frame_id, 2000, .{ .until = .done });
    try testing.expectEqual(true, child == frame.child_frames.items[1]);
    try testing.expectEqual(0, child._media_query_lists.items.len);

    {
        var ls: js.Local.Scope = undefined;
        child.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec(
            \\window.fired = [];
            \\matchMedia('(max-width: 500px)').addListener(e => fired.push(e.matches));
        , null);
    }
    page.session.browser.setViewportOverride(.{ .width = 400, .height = 800, .scale = 1 });
    defer page.session.browser.setViewportOverride(null);

    var ls: js.Local.Scope = undefined;
    child.js.localScope(&ls);
    defer ls.deinit();
    const v = try ls.local.exec("fired.join() === 'true'", null);
    try testing.expect(v.toBool());
}

test "WebApi: MediaQueryList created during a change listener waits for the next change" {
    const page = try testing.pageTest("hi.html", .{});
    defer page.close();

    const frame = page.frame().?;
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec(
            \\window.fired = [];
            \\matchMedia('(max-width: 500px)').addListener(e => {
            \\  fired.push('outer:' + e.matches);
            \\  matchMedia('(max-width: 600px)').addListener(e => fired.push('inner:' + e.matches));
            \\});
        , null);
    }

    const browser = page.session.browser;
    defer browser.setViewportOverride(null);

    // The inner list is created at 400px, where it already matches.
    browser.setViewportOverride(.{ .width = 400, .height = 800, .scale = 1 });
    try testing.expectEqual(2, frame._media_query_lists.items.len);
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        const v = try ls.local.exec("fired.join() === 'outer:true'", null);
        try testing.expect(v.toBool());
    }

    // Both flip at 700px. The outer listener creates a third list which,
    // again, has nothing to report.
    browser.setViewportOverride(.{ .width = 700, .height = 800, .scale = 1 });
    try testing.expectEqual(3, frame._media_query_lists.items.len);
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const v = try ls.local.exec("fired.join() === 'outer:true,outer:false,inner:false'", null);
    try testing.expect(v.toBool());
}
