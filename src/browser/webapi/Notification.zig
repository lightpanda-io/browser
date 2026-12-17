// Copyright (C) 2023-2026 Lightpanda (Selecy SAS)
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

const js = @import("../js/js.zig");
const URL = @import("../URL.zig");
const PageGroup = @import("../PageGroup.zig");

const EventTarget = @import("EventTarget.zig");

const Execution = js.Execution;

const Notification = @This();

pub const Proto = EventTarget;

_rc: lp.RC = .{},
_arena: *lp.Arena,
_proto: *EventTarget,
_title: []const u8,
_body: []const u8 = "",
_icon: []const u8 = "",
_image: []const u8 = "",
_badge: []const u8 = "",
_tag: []const u8 = "",
_lang: []const u8 = "",
_dir: Direction = .auto,
_silent: bool = false,
_require_interaction: bool = false,
_renotify: bool = false,

const Direction = enum {
    auto,
    ltr,
    rtl,

    pub const js_enum_from_string = true;
};

const Options = struct {
    badge: ?[]const u8 = null,
    body: ?[]const u8 = null,
    dir: Direction = .auto,
    icon: ?[]const u8 = null,
    image: ?[]const u8 = null,
    lang: ?[]const u8 = null,
    renotify: ?bool = null,
    requireInteraction: ?bool = null,
    silent: ?bool = null,
    tag: ?[]const u8 = null,
};

pub fn init(title: []const u8, options_: ?Options, exec: *const Execution) !*Notification {
    const arena = try exec.getArena(.small, "Notification");
    errdefer arena.release();

    const options = options_ orelse Options{};
    return exec._factory.eventTargetWithAllocator(arena.allocator(), Notification{
        ._arena = arena,
        ._proto = undefined,
        ._title = try arena.dupe(u8, title),
        ._body = if (options.body) |v| try arena.dupe(u8, v) else "",
        ._icon = try resolveURL(arena, options.icon, exec),
        ._image = try resolveURL(arena, options.image, exec),
        ._badge = try resolveURL(arena, options.badge, exec),
        ._tag = if (options.tag) |v| try arena.dupe(u8, v) else "",
        ._lang = if (options.lang) |v| try arena.dupe(u8, v) else "",
        ._dir = options.dir,
        ._silent = options.silent orelse false,
        ._require_interaction = options.requireInteraction orelse false,
        ._renotify = options.renotify orelse false,
    });
}

// Chrome leaves an empty or unparsable URL empty; the spec throws a TypeError.
fn resolveURL(arena: *lp.Arena, url_: ?[]const u8, exec: *const Execution) ![]const u8 {
    const url = url_ orelse return "";
    if (url.len == 0) {
        return "";
    }
    return URL.resolve(arena.allocator(), exec.base(), url, .{ .encoding = exec.charset.* }) catch |err| switch (err) {
        error.TypeError => "",
        else => err,
    };
}

pub fn deinit(self: *Notification, group: *PageGroup) void {
    group.removeTarget(self._proto);
    self._arena.release();
}

pub fn releaseRef(self: *Notification, group: *PageGroup) void {
    self._rc.release(self, group);
}

pub fn acquireRef(self: *Notification) void {
    self._rc.acquire();
}

pub fn close(_: *Notification) void {}

fn getPermission() []const u8 {
    return "default";
}

fn getMaxActions() u32 {
    return 2;
}

fn requestPermission(_: ?js.Function, exec: *const Execution) !js.Promise {
    return exec.js.local.?.resolvePromise("default");
}

fn getTitle(self: *const Notification) []const u8 {
    return self._title;
}
fn getBody(self: *const Notification) []const u8 {
    return self._body;
}
fn getIcon(self: *const Notification) []const u8 {
    return self._icon;
}
fn getImage(self: *const Notification) []const u8 {
    return self._image;
}
fn getBadge(self: *const Notification) []const u8 {
    return self._badge;
}
fn getTag(self: *const Notification) []const u8 {
    return self._tag;
}
fn getLang(self: *const Notification) []const u8 {
    return self._lang;
}
fn getDir(self: *const Notification) []const u8 {
    return @tagName(self._dir);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Notification);

    pub const Meta = struct {
        pub const name = "Notification";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(Notification.init, .{});

    pub const permission = bridge.accessor(getPermission, null, .{ .static = true });
    pub const maxActions = bridge.accessor(getMaxActions, null, .{ .static = true });
    pub const requestPermission = bridge.function(Notification.requestPermission, .{ .static = true });

    pub const close = bridge.function(Notification.close, .{ .noop = true });

    pub const title = bridge.accessor(getTitle, null, .{});
    pub const body = bridge.accessor(getBody, null, .{});
    pub const icon = bridge.accessor(getIcon, null, .{});
    pub const image = bridge.accessor(getImage, null, .{});
    pub const badge = bridge.accessor(getBadge, null, .{});
    pub const tag = bridge.accessor(getTag, null, .{});
    pub const lang = bridge.accessor(getLang, null, .{});
    pub const dir = bridge.accessor(getDir, null, .{});
    pub const silent = bridge.fastAccessor("_silent", null);
    pub const requireInteraction = bridge.fastAccessor("_require_interaction", null);
    pub const renotify = bridge.fastAccessor("_renotify", null);
};

const testing = @import("../../testing.zig");
test "WebApi: Notification" {
    try testing.htmlRunner("notification.html", .{});
}
