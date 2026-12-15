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

// https://html.spec.whatwg.org/multipage/webstorage.html#the-storageevent-interface
// A storage mutation queues a storage event on every other window that shares
// the map. localStorage reaches every window of the origin. sessionStorage
// reaches the other windows of the same top-level page. The window that
// wrote gets none.

const std = @import("std");
const lp = @import("lightpanda");

const Frame = @import("../../Frame.zig");
const storage = @import("storage.zig");
const StorageEvent = @import("../event/StorageEvent.zig");

const log = lp.log;

pub fn send(
    source: *storage.Storage,
    frame: *Frame,
    key: ?[]const u8,
    old_value: ?[]const u8,
    new_value: ?[]const u8,
) void {
    // The area's origin, not the document.domain security token.
    const area = storage.areaKey(frame);
    const top = topFrame(frame);
    const session = frame._session;
    for (session.pages.items) |page| {
        if (page.replacement != null) continue;
        queueTree(&page.frame, source, frame, area, top, frame.url, key, old_value, new_value);
    }
}

fn queueTree(
    frame: *Frame,
    source: *storage.Storage,
    source_frame: *Frame,
    area: []const u8,
    top: *Frame,
    url: []const u8,
    key: ?[]const u8,
    old_value: ?[]const u8,
    new_value: ?[]const u8,
) void {
    if (!frame.window._closed and std.mem.eql(u8, storage.areaKey(frame), area)) {
        const session_reaches = source._kind == .local or topFrame(frame) == top;
        if (session_reaches and frame != source_frame) {
            queueOne(frame, source._kind, url, key, old_value, new_value) catch |err| {
                log.debug(.browser, "storage event", .{ .err = err, .url = frame.url });
            };
        }
    }
    var i: usize = 0;
    while (i < frame.child_frames.items.len) : (i += 1) {
        queueTree(frame.child_frames.items[i], source, source_frame, area, top, url, key, old_value, new_value);
    }
}

fn queueOne(
    target: *Frame,
    kind: storage.Kind,
    url: []const u8,
    key: ?[]const u8,
    old_value: ?[]const u8,
    new_value: ?[]const u8,
) !void {
    const arena = try target.getArena(.tiny, "storage-event");
    errdefer arena.release();

    const task = try arena.create(Task);
    task.* = .{
        .arena = arena,
        .frame = target,
        .kind = kind,
        .url = try arena.dupe(u8, url),
        .key = if (key) |k| try arena.dupe(u8, k) else null,
        .old_value = if (old_value) |v| try arena.dupe(u8, v) else null,
        .new_value = if (new_value) |v| try arena.dupe(u8, v) else null,
    };
    try target.js.scheduler.add(task, Task.run, 0, .{
        .name = "storage",
        .finalizer = Task.cancelled,
    });
}

fn topFrame(frame: *Frame) *Frame {
    var current = frame;
    while (current.parent) |parent| current = parent;
    return current;
}

const Task = struct {
    arena: *lp.Arena,
    frame: *Frame,
    kind: storage.Kind,
    url: []const u8,
    key: ?[]const u8,
    old_value: ?[]const u8,
    new_value: ?[]const u8,

    fn cancelled(ctx: *anyopaque) void {
        const self: *Task = @ptrCast(@alignCast(ctx));
        self.arena.release();
    }

    fn run(ctx: *anyopaque) !?u32 {
        const self: *Task = @ptrCast(@alignCast(ctx));
        defer self.arena.release();

        const frame = self.frame;
        if (frame.window._closed) return null;
        const holder = frame.window.storageOf(self.kind) orelse return null;

        const event = try StorageEvent.initTrusted(comptime .wrap("storage"), .{
            .key = self.key,
            .oldValue = self.old_value,
            .newValue = self.new_value,
            .url = self.url,
        }, frame);
        event.setStorageArea(holder);
        try frame._event_manager.dispatch(frame.window.asEventTarget(), event.asEvent());
        return null;
    }
};
