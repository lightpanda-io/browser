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
const js = @import("../js/js.zig");

const PageGroup = @import("../PageGroup.zig");
const URL = @import("URL.zig");
const U = @import("../URL.zig");
const Frame = @import("../Frame.zig");
const NavigationKind = @import("navigation/root.zig").NavigationKind;

const Location = @This();

_url: *URL,
_frame: js.FrameHandle,
_rc: lp.RC = .{},

pub fn init(raw_url: []const u8, frame: *Frame) !*Location {
    const url = try URL.init(raw_url, null, &frame.js.execution);
    url.acquireRef();
    errdefer url.releaseRef(frame.page_group);

    return frame._factory.create(Location{
        ._url = url,
        ._frame = frame.handle(),
    });
}

pub fn deinit(self: *const Location, group: *PageGroup) void {
    self._url.releaseRef(group);
}

pub fn acquireRef(self: *Location) void {
    self._rc.acquire();
}

pub fn releaseRef(self: *Location, group: *PageGroup) void {
    self._rc.release(self, group);
}

fn getPathname(self: *const Location) []const u8 {
    return self._url.getPathname();
}

fn getProtocol(self: *const Location) []const u8 {
    return self._url.getProtocol();
}

pub fn getHostname(self: *const Location) []const u8 {
    return self._url.getHostname();
}

pub fn getHost(self: *const Location) []const u8 {
    return self._url.getHost();
}

pub fn getPort(self: *const Location) []const u8 {
    return self._url.getPort();
}

pub fn getOrigin(self: *const Location, exec: *const js.Execution) ![]const u8 {
    return self._url.getOrigin(exec);
}

fn getSearch(self: *const Location, exec: *const js.Execution) ![]const u8 {
    return self._url.getSearch(exec);
}

pub fn getHash(self: *const Location) []const u8 {
    return self._url.getHash();
}

pub fn historyHandling(target: *const Frame) NavigationKind {
    if (target.isCompletelyLoaded()) {
        return .{ .push = null };
    }
    // if the document isn't completely loaded, a navigation replaces its entry.
    return .{ .replace = null };
}

pub fn setPathname(self: *const Location, pathname: []const u8, frame: *Frame) !void {
    const target = self._frame.get() orelse return;
    const new_url = try U.setPathname(target.url, pathname, frame.call_arena);
    return target.scheduleNavigation(new_url, .{
        .reason = .script,
        .kind = historyHandling(target),
    }, .{ .script = target });
}

fn setSearch(self: *const Location, search: []const u8, frame: *Frame) !void {
    const target = self._frame.get() orelse return;
    const new_url = try U.setSearch(target.url, search, frame.call_arena);
    return target.scheduleNavigation(new_url, .{
        .reason = .script,
        .kind = historyHandling(target),
    }, .{ .script = target });
}

fn setHash(self: *const Location, hash: []const u8, frame: *Frame) !void {
    const target = self._frame.get() orelse return;
    const old_url = target.url;
    const base_end = std.mem.findScalar(u8, old_url, '#') orelse old_url.len;
    // Includes the leading '#'; empty when the URL has no fragment.
    const old_fragment = old_url[base_end..];

    // Clearing the hash on an URL w/ no fragment does nothing.
    if (old_fragment.len == 0 and (hash.len == 0 or std.mem.eql(u8, hash, "#"))) {
        return;
    }

    const normalized_hash: []const u8 = blk: {
        if (hash.len == 0) {
            break :blk "#";
        } else if (hash[0] == '#') {
            break :blk hash;
        }
        // Scratch only: scheduleNavigation dupes the URL into its own arena
        // synchronously, so the local arena suffices.
        break :blk try frame.local_arena.print("#{s}", .{hash});
    };

    // No navigation when the fragment doesn't change.
    if (std.mem.eql(u8, old_fragment, normalized_hash)) {
        return;
    }

    const target_url = try frame.local_arena.print("{s}{s}", .{ old_url[0..base_end], normalized_hash });

    return target.scheduleNavigation(target_url, .{
        .reason = .script,
        .kind = historyHandling(target),
    }, .{ .script = target });
}

// The href setter, assign() and replace() parse the URL relative to the entry
// settings object: the calling script's document. It isn't this location's
// document when a script navigates another same-origin window, as in
// iframe.contentWindow.location.href = "page.html". V8 only exposes the
// incumbent context, which is the entry one for a call made by a script.
fn parseFromCaller(caller: *const Frame, target: *const Frame, url: [:0]const u8, frame: *Frame) ![]const u8 {
    if (caller == target) {
        return url;
    }
    return try U.resolve(frame.call_arena, caller.navigationBase(), url, .{ .encoding = caller.charset });
}

// The caller initiates the navigation, not the target: a cross-origin page can
// navigate this window, but not run a javascript: URL in it, nor send its
// SameSite=Strict cookies or its Referer.
pub fn assign(self: *const Location, url: [:0]const u8, frame: *Frame) !void {
    const target = self._frame.get() orelse return;
    const caller = frame.js.getIncumbent() orelse return;
    const target_url = try parseFromCaller(caller, target, url, frame);
    return caller.scheduleNavigation(target_url, .{ .reason = .script, .kind = historyHandling(target) }, .{ .script = target });
}

pub fn replace(self: *const Location, url: [:0]const u8, frame: *Frame) !void {
    const target = self._frame.get() orelse return;
    const caller = frame.js.getIncumbent() orelse return;
    const target_url = try parseFromCaller(caller, target, url, frame);
    return caller.scheduleNavigation(target_url, .{ .reason = .script, .kind = .{ .replace = null } }, .{ .script = target });
}

pub fn reload(self: *const Location) !void {
    const target = self._frame.get() orelse return;
    return target.scheduleNavigation(target.url, .{ .reason = .script, .kind = .reload }, .{ .script = target });
}

pub fn toString(self: *const Location, exec: *const js.Execution) ![]const u8 {
    return self._url.toString(exec);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Location);

    pub const Meta = struct {
        pub const name = "Location";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const toString = bridge.function(Location.toString, .{ .unforgeable = true });
    pub const href = bridge.accessor(Location.toString, setHref, .{ .unforgeable = true, .deletable = false });
    fn setHref(self: *const Location, url: [:0]const u8, frame: *Frame) !void {
        return self.assign(url, frame);
    }

    pub const search = bridge.accessor(Location.getSearch, Location.setSearch, .{ .unforgeable = true, .deletable = false });
    pub const hash = bridge.accessor(Location.getHash, Location.setHash, .{ .unforgeable = true, .deletable = false });
    pub const pathname = bridge.accessor(Location.getPathname, Location.setPathname, .{ .unforgeable = true, .deletable = false });
    pub const hostname = bridge.accessor(Location.getHostname, null, .{ .unforgeable = true, .deletable = false });
    pub const host = bridge.accessor(Location.getHost, null, .{ .unforgeable = true, .deletable = false });
    pub const port = bridge.accessor(Location.getPort, null, .{ .unforgeable = true, .deletable = false });
    pub const origin = bridge.accessor(Location.getOrigin, null, .{ .unforgeable = true, .deletable = false });
    pub const protocol = bridge.accessor(Location.getProtocol, null, .{ .unforgeable = true, .deletable = false });
    pub const assign = bridge.function(Location.assign, .{ .unforgeable = true });
    pub const replace = bridge.function(Location.replace, .{ .unforgeable = true });
    pub const reload = bridge.function(Location.reload, .{ .unforgeable = true });
};
