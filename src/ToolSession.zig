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

//! An isolated browsing context driven through `lp.tools`: its own Browser
//! (hence V8 isolate), Session, Notification and node Registry. `self` must
//! not move after `init` — Browser registers self-pointers.

const std = @import("std");

const App = @import("App.zig");
const Browser = @import("browser/Browser.zig");
const Session = @import("browser/Session.zig");
const Notification = @import("Notification.zig");
const NodeRegistry = @import("NodeRegistry.zig");
const PageToolsSeen = @import("browser/tools.zig").PageToolsSeen;
const TreeSeen = @import("browser/tools.zig").TreeSeen;

const ToolSession = @This();

browser: Browser,
session: *Session,
notification: *Notification,
registry: NodeRegistry,
page_tools_seen: PageToolsSeen = .{},
tree_seen: TreeSeen = .{},

/// Leaves the browser's isolate entered, like `Browser.init`; callers
/// sharing one thread between several isolates park it with
/// `exitIsolate` afterwards.
pub fn init(self: *ToolSession, app: *App) !void {
    // `self` comes in undefined, so its field defaults don't apply.
    self.page_tools_seen = .{};
    self.tree_seen = .{};

    self.notification = try .init(app.allocator);
    errdefer self.notification.deinit();

    self.registry = .init(app.allocator);
    errdefer self.registry.deinit();
    try self.notification.register(.frame_destroyed, &self.registry, NodeRegistry.onFrameDestroyed);

    try self.browser.init(app, .{});
    errdefer self.browser.deinit();

    try self.restartSession();
}

/// Replace the session with a fresh one on the same browser: page, cookies,
/// storage, history and clipboard gone. The old `session` pointer is invalid afterwards.
pub fn restartSession(self: *ToolSession) !void {
    self.session = try self.browser.newSession(self.notification);
    try self.session.enableConsoleCapture();
}

/// The isolate must be current (`enterIsolate` if parked): Browser.deinit's
/// Env.deinit exit has to balance against this context's isolate.
pub fn deinit(self: *ToolSession) void {
    self.tree_seen.deinit(self.browser.app.allocator);
    self.browser.deinit();
    self.registry.deinit();
    self.notification.deinit();
}

/// V8's "current isolate" is a per-thread stack: when several contexts
/// share a thread, bracket any use of the Browser/Session with
/// enterIsolate/exitIsolate and leave it un-entered otherwise.
pub fn enterIsolate(self: *ToolSession) void {
    self.browser.env.isolate.enter();
}

pub fn exitIsolate(self: *ToolSession) void {
    self.browser.env.isolate.exit();
}

const tools = @import("browser/tools.zig");
const testing = @import("testing.zig");

test "ToolSession: isolates interleave on one thread and tear down balanced" {
    const arena = testing.arena_allocator;

    var a: ToolSession = undefined;
    try a.init(testing.test_app);
    try loadBlank(&a);
    a.exitIsolate();

    var b: ToolSession = undefined;
    try b.init(testing.test_app);
    try loadBlank(&b);
    b.exitIsolate();

    a.enterIsolate();
    try testing.expectEqual("a", (try tools.evalScript(arena, a.session, &a.registry, "globalThis.tag = 'a'")).text);
    a.exitIsolate();

    b.enterIsolate();
    try testing.expectEqual("undefined", (try tools.evalScript(arena, b.session, &b.registry, "String(globalThis.tag)")).text);
    b.exitIsolate();

    a.enterIsolate();
    try testing.expectEqual("a", (try tools.evalScript(arena, a.session, &a.registry, "globalThis.tag")).text);
    a.deinit();

    b.enterIsolate();
    b.deinit();
}

fn loadBlank(ts: *ToolSession) !void {
    const page = try ts.session.createPage();
    try page.navigate("about:blank", .{});
    var runner = ts.session.runner(.{});
    try runner.waitForFrame(page.frame_id, 2000, .{ .until = .done });
}

test "ToolSession: a destroyed page takes its nodes out of the registry" {
    const arena = testing.arena_allocator;

    var ts: ToolSession = undefined;
    try ts.init(testing.test_app);
    defer ts.deinit();

    const page = try ts.session.createPage();
    try page.navigate("http://localhost:9582/src/browser/tests/mcp_actions.html", .{});
    var runner = ts.session.runner(.{});
    try runner.waitForFrame(page.frame_id, 2000, .{ .until = .done });
    const args = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"selector\":\"#btn\"}", .{});
    _ = try tools.call(arena, ts.session, &ts.registry, "waitForSelector", args, .{ .source = .mcp });
    try testing.expectEqual(1, ts.registry.lookup_by_id.count());

    ts.session.closePage(page.frame_id);
    ts.session.processDestroyQueues();
    try testing.expectEqual(0, ts.registry.lookup_by_id.count());
}

test "ToolSession: restartSession clears the browser clipboard" {
    var ts: ToolSession = undefined;
    try ts.init(testing.test_app);
    defer ts.deinit();

    try ts.browser.setClipboard("copied-secret");
    try testing.expectEqual("copied-secret", ts.browser.clipboard);

    try ts.restartSession();
    try testing.expectEqual("", ts.browser.clipboard);
}
