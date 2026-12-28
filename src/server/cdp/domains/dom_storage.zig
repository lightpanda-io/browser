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

const CDP = @import("../CDP.zig");
const Frame = @import("../../../browser/Frame.zig");
const storage = @import("../../../browser/webapi/storage/storage.zig");

// https://chromedevtools.github.io/devtools-protocol/tot/DOMStorage/
// The domStorageItem* events are not sent: Lightpanda fires no storage
// events, so enable and disable change nothing.
pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        enable,
        disable,
        getDOMStorageItems,
        setDOMStorageItem,
        removeDOMStorageItem,
        clear,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .enable, .disable => return cmd.sendResult(null, .{}),
        .getDOMStorageItems => return getDOMStorageItems(cmd),
        .setDOMStorageItem => return setDOMStorageItem(cmd),
        .removeDOMStorageItem => return removeDOMStorageItem(cmd),
        .clear => return clear(cmd),
    }
}

const StorageId = struct {
    securityOrigin: ?[]const u8 = null,
    storageKey: ?[]const u8 = null,
    isLocalStorage: bool,
};

const frame_not_found = "Frame not found for the given storage id";

fn getDOMStorageItems(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct { storageId: StorageId })) orelse return error.InvalidParams;
    const frame = try findFrame(cmd, params.storageId) orelse {
        return cmd.sendError(-32000, frame_not_found, .{});
    };

    const lookup = getLookup(frame, params.storageId) orelse {
        return cmd.sendResult(.{ .entries = &[_][2][]const u8{} }, .{});
    };

    const entries = try cmd.arena.alloc([2][]const u8, lookup.getLength());
    var it = lookup.iterator();
    var i: usize = 0;
    while (it.next()) |entry| : (i += 1) {
        entries[i] = .{ entry.key_ptr.*, entry.value_ptr.* };
    }
    return cmd.sendResult(.{ .entries = entries }, .{});
}

fn setDOMStorageItem(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        storageId: StorageId,
        key: []const u8,
        value: []const u8,
    })) orelse return error.InvalidParams;

    const frame = try findFrame(cmd, params.storageId) orelse {
        return cmd.sendError(-32000, frame_not_found, .{});
    };

    const session = frame._session;
    const allocator = session.browser.app.allocator;
    const shed = if (params.storageId.isLocalStorage) &session.storage_shed else try session.sessionStorageFor(frame);
    const bucket = try shed.getOrPut(allocator, frame.js.origin.key);
    const lookup = if (params.storageId.isLocalStorage) &bucket.local else &bucket.session;

    lookup.setItem(params.key, params.value) catch |err| switch (err) {
        error.QuotaExceeded => {
            const message = try cmd.arena.print("Setting the value of '{s}' exceeded the quota.", .{params.key});
            return cmd.sendError(-32000, message, .{});
        },
        else => return err,
    };
    return cmd.sendResult(null, .{});
}

fn removeDOMStorageItem(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        storageId: StorageId,
        key: []const u8,
    })) orelse return error.InvalidParams;
    const frame = try findFrame(cmd, params.storageId) orelse {
        return cmd.sendError(-32000, frame_not_found, .{});
    };

    const lookup = getLookup(frame, params.storageId) orelse {
        return cmd.sendResult(null, .{});
    };

    lookup.removeItem(params.key);
    return cmd.sendResult(null, .{});
}

fn clear(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct { storageId: StorageId })) orelse return error.InvalidParams;
    const frame = try findFrame(cmd, params.storageId) orelse {
        return cmd.sendError(-32000, frame_not_found, .{});
    };

    const lookup = getLookup(frame, params.storageId) orelse {
        return cmd.sendResult(null, .{});
    };

    lookup.clear();
    return cmd.sendResult(null, .{});
}

// The storage the page's localStorage or sessionStorage reads: the same one as
// Window's getters (sessionStorage per top-level browsing context). Null when
// the page never used it, so there is nothing to read or delete.
fn getLookup(frame: *Frame, storage_id: StorageId) ?*storage.Lookup {
    const session = frame._session;
    if (storage_id.isLocalStorage) {
        const bucket = session.storage_shed.get(frame.js.origin.key) orelse return null;
        return &bucket.local;
    }
    const shed = session.sessionStorageIfAny(frame) orelse return null;
    const bucket = shed.get(frame.js.origin.key) orelse return null;
    return &bucket.session;
}

// The frame of the command's target whose origin the storage id names. As in
// Chrome, null when no frame has it, and the id must spell it exactly:
// securityOrigin as the serialized origin, storageKey as the origin followed
// by '/'. A storageKey that isn't empty wins over securityOrigin.
fn findFrame(cmd: *CDP.Command, storage_id: StorageId) !?*Frame {
    const target = try cmd.target();
    const root = target.mainFrame() orelse return error.FrameNotLoaded;

    const storage_key = storage_id.storageKey orelse "";
    const origin = if (storage_key.len > 0)
        std.mem.cutSuffix(u8, storage_key, "/") orelse return null
    else
        storage_id.securityOrigin orelse return null;

    return findFirstFrame(root, origin);
}

// The first frame, depth first from `frame`, whose origin is `origin`.
fn findFirstFrame(frame: *Frame, origin: []const u8) ?*Frame {
    if (hasOrigin(frame, origin)) {
        return frame;
    }
    for (frame.child_frames.items) |child| {
        if (findFirstFrame(child, origin)) |found| {
            return found;
        }
    }
    return null;
}

// Compares the key that selects the storage, not `frame.origin`: that one is
// set when a navigation starts, while the key still is the parent's or an
// opaque one until the response arrives.
fn hasOrigin(frame: *const Frame, origin: []const u8) bool {
    const key = frame.js.origin.key;
    if (std.mem.eql(u8, key, origin)) {
        return true;
    }
    // Setting document.domain replaced the key with a '!'-marked one.
    if (!std.mem.startsWith(u8, key, "!")) {
        return false;
    }
    return std.mem.eql(u8, frame.origin orelse return false, origin);
}

const testing = @import("../testing.zig");
const js = @import("../../../browser/js/js.zig");

const test_origin = "http://127.0.0.1:9582";

fn expectJs(frame: *Frame, script: [:0]const u8) !void {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    try testing.expect((try ls.local.compileAndRun(script, null)).isTrue());
}

fn runJs(frame: *Frame, script: [:0]const u8) !void {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun(script, null);
}

test "cdp.DOMStorage: setDOMStorageItem is seen by the page" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom_storage.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    try ctx.processMessage(.{ .id = 1, .method = "DOMStorage.enable" });
    try ctx.expectSentResult(null, .{ .id = 1 });

    // What agent-browser's `state load` sends.
    try ctx.processMessage(.{ .id = 2, .method = "DOMStorage.setDOMStorageItem", .params = .{
        .storageId = .{ .securityOrigin = test_origin, .isLocalStorage = true },
        .key = "token",
        .value = "secret-42",
    } });
    try ctx.expectSentResult(null, .{ .id = 2 });

    // A storageKey is the origin followed by '/'.
    try ctx.processMessage(.{ .id = 3, .method = "DOMStorage.setDOMStorageItem", .params = .{
        .storageId = .{ .storageKey = test_origin ++ "/", .isLocalStorage = false },
        .key = "tab",
        .value = "1",
    } });
    try ctx.expectSentResult(null, .{ .id = 3 });

    // Setting a key again replaces its value.
    try ctx.processMessage(.{ .id = 4, .method = "DOMStorage.setDOMStorageItem", .params = .{
        .storageId = .{ .securityOrigin = test_origin, .isLocalStorage = false },
        .key = "tab",
        .value = "2",
    } });
    try ctx.expectSentResult(null, .{ .id = 4 });

    try expectJs(frame,
        \\localStorage.getItem('token') === 'secret-42' && localStorage.length === 1 &&
        \\sessionStorage.getItem('tab') === '2' && sessionStorage.length === 1
    );

    try ctx.processMessage(.{ .id = 5, .method = "DOMStorage.disable" });
    try ctx.expectSentResult(null, .{ .id = 5 });
}

test "cdp.DOMStorage: getDOMStorageItems, removeDOMStorageItem and clear" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom_storage.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    try runJs(frame, "localStorage.setItem('a', '1'); sessionStorage.setItem('b', '2'); sessionStorage.setItem('c', '3')");

    const local: StorageId = .{ .securityOrigin = test_origin, .isLocalStorage = true };
    const session: StorageId = .{ .securityOrigin = test_origin, .isLocalStorage = false };

    try ctx.processMessage(.{ .id = 1, .method = "DOMStorage.getDOMStorageItems", .params = .{ .storageId = local } });
    try ctx.expectSentResult(.{ .entries = &[_][2][]const u8{.{ "a", "1" }} }, .{ .id = 1 });

    try ctx.processMessage(.{ .id = 2, .method = "DOMStorage.removeDOMStorageItem", .params = .{ .storageId = local, .key = "a" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    // As in Chrome, removing a missing key isn't an error.
    try ctx.processMessage(.{ .id = 3, .method = "DOMStorage.removeDOMStorageItem", .params = .{ .storageId = local, .key = "nope" } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try expectJs(frame, "localStorage.length === 0 && sessionStorage.length === 2");

    try ctx.processMessage(.{ .id = 4, .method = "DOMStorage.clear", .params = .{ .storageId = session } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try expectJs(frame, "sessionStorage.length === 0");

    try ctx.processMessage(.{ .id = 5, .method = "DOMStorage.getDOMStorageItems", .params = .{ .storageId = session } });
    try ctx.expectSentResult(.{ .entries = &[_][2][]const u8{} }, .{ .id = 5 });
}

test "cdp.DOMStorage: storage the page never used" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom_storage.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    const local: StorageId = .{ .securityOrigin = test_origin, .isLocalStorage = true };

    try ctx.processMessage(.{ .id = 1, .method = "DOMStorage.getDOMStorageItems", .params = .{ .storageId = local } });
    try ctx.expectSentResult(.{ .entries = &[_][2][]const u8{} }, .{ .id = 1 });
    try ctx.processMessage(.{ .id = 2, .method = "DOMStorage.removeDOMStorageItem", .params = .{ .storageId = local, .key = "k" } });
    try ctx.expectSentResult(null, .{ .id = 2 });
    try ctx.processMessage(.{ .id = 3, .method = "DOMStorage.clear", .params = .{ .storageId = local } });
    try ctx.expectSentResult(null, .{ .id = 3 });

    // Reading or deleting doesn't create the origin's storage.
    try testing.expectEqual(null, frame._session.storage_shed.get(frame.js.origin.key));
}

test "cdp.DOMStorage: storage of a child frame's origin" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom_storage.html" });
    const main = (try testing.firstTarget(bc)).mainFrame().?;
    const child = main.child_frames.items[0];

    try ctx.processMessage(.{ .id = 1, .method = "DOMStorage.setDOMStorageItem", .params = .{
        .storageId = .{ .securityOrigin = "http://localhost:9582", .isLocalStorage = true },
        .key = "k",
        .value = "child",
    } });
    try ctx.expectSentResult(null, .{ .id = 1 });

    try expectJs(child, "localStorage.getItem('k') === 'child'");
    try expectJs(main, "localStorage.getItem('k') === null");
}

test "cdp.DOMStorage: an iframe that is loading doesn't expose its parent's storage" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom1.html" });
    const main = (try testing.firstTarget(bc)).mainFrame().?;
    try runJs(main,
        \\const iframe = document.createElement('iframe');
        \\iframe.src = 'http://localhost:9582/src/browser/tests/cdp/dom1.html';
        \\document.body.appendChild(iframe);
        \\localStorage.setItem('parent', '1');
    );

    const child_id: StorageId = .{ .securityOrigin = "http://localhost:9582", .isLocalStorage = true };
    const item = .{ .storageId = child_id, .key = "k", .value = "child" };

    // The response hasn't arrived: no frame has that origin yet.
    try ctx.processMessage(.{ .id = 1, .method = "DOMStorage.setDOMStorageItem", .params = item });
    try ctx.expectSentError(-32000, frame_not_found, .{ .id = 1 });
    try ctx.processMessage(.{ .id = 2, .method = "DOMStorage.getDOMStorageItems", .params = .{ .storageId = child_id } });
    try ctx.expectSentError(-32000, frame_not_found, .{ .id = 2 });
    try ctx.processMessage(.{ .id = 3, .method = "DOMStorage.clear", .params = .{ .storageId = child_id } });
    try ctx.expectSentError(-32000, frame_not_found, .{ .id = 3 });

    try testing.waitForPage(bc);
    try ctx.processMessage(.{ .id = 4, .method = "DOMStorage.setDOMStorageItem", .params = item });
    try ctx.expectSentResult(null, .{ .id = 4 });

    try expectJs(main.child_frames.items[0], "localStorage.getItem('k') === 'child' && localStorage.length === 1");
    try expectJs(main, "localStorage.getItem('parent') === '1' && localStorage.length === 1");
}

test "cdp.DOMStorage: sessionStorage is per page, localStorage per origin" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom1.html" });
    const first = (try testing.firstTarget(bc)).mainFrame().?;
    try runJs(first, "sessionStorage.setItem('k', 'first'); localStorage.setItem('k', 'first')");

    // Another page of the same browser context, as Playwright's newPage().
    try ctx.processMessage(.{ .id = 1, .method = "Target.createTarget", .params = .{
        .url = test_origin ++ "/src/browser/tests/cdp/dom1.html",
    } });
    try testing.expectEqual(2, bc.targets.items.len);
    const second_target = bc.targets.items[1];
    var runner = bc.session.runner(.{});
    try runner.waitForFrame(second_target.frame_id.?, 2000, .{ .until = .done });
    const second = second_target.mainFrame().?;

    try expectJs(second, "sessionStorage.length === 0 && localStorage.getItem('k') === 'first'");
    try runJs(second, "sessionStorage.setItem('k', 'second')");
    try expectJs(first, "sessionStorage.getItem('k') === 'first' && sessionStorage.length === 1");

    // DOMStorage reads the page's own.
    const session: StorageId = .{ .securityOrigin = test_origin, .isLocalStorage = false };
    try ctx.processMessage(.{ .id = 2, .method = "DOMStorage.getDOMStorageItems", .params = .{ .storageId = session } });
    try ctx.expectSentResult(.{ .entries = &[_][2][]const u8{.{ "k", "first" }} }, .{ .id = 2 });

    // It outlives a navigation of its page.
    try runJs(first, "location.href = '" ++ test_origin ++ "/src/browser/tests/cdp/dom2.html'");
    try testing.waitForPage(bc);
    try expectJs((try testing.firstTarget(bc)).mainFrame().?, "sessionStorage.getItem('k') === 'first'");
}

test "cdp.DOMStorage: a first page that is loading has no storage" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-DS" });
    try ctx.processMessage(.{ .id = 1, .method = "Target.createTarget", .params = .{
        .url = test_origin ++ "/src/browser/tests/cdp/dom1.html",
    } });

    const item = .{
        .storageId = StorageId{ .securityOrigin = test_origin, .isLocalStorage = true },
        .key = "k",
        .value = "v",
    };
    try ctx.processMessage(.{ .id = 2, .method = "DOMStorage.setDOMStorageItem", .params = item });
    try ctx.expectSentError(-32000, frame_not_found, .{ .id = 2 });

    try testing.waitForPage(bc);
    try ctx.processMessage(.{ .id = 3, .method = "DOMStorage.setDOMStorageItem", .params = item });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try expectJs((try testing.firstTarget(bc)).mainFrame().?, "localStorage.getItem('k') === 'v'");
}

test "cdp.DOMStorage: a page that set document.domain" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom1.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    try runJs(frame, "document.domain = document.domain");
    try testing.expect(std.mem.startsWith(u8, frame.js.origin.key, "!"));

    try ctx.processMessage(.{ .id = 1, .method = "DOMStorage.setDOMStorageItem", .params = .{
        .storageId = .{ .securityOrigin = test_origin, .isLocalStorage = true },
        .key = "k",
        .value = "v",
    } });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try expectJs(frame, "localStorage.getItem('k') === 'v'");
}

test "cdp.DOMStorage: storageKey wins over securityOrigin" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom_storage.html" });
    const main = (try testing.firstTarget(bc)).mainFrame().?;

    const ids = [_]StorageId{
        .{ .securityOrigin = "", .storageKey = test_origin ++ "/", .isLocalStorage = true },
        .{ .securityOrigin = "http://localhost:9582", .storageKey = test_origin ++ "/", .isLocalStorage = true },
        // An empty storageKey is the same as none.
        .{ .securityOrigin = test_origin, .storageKey = "", .isLocalStorage = true },
    };
    for (ids, 1..) |storage_id, msg_id| {
        try runJs(main, "localStorage.clear()");
        try ctx.processMessage(.{ .id = msg_id, .method = "DOMStorage.setDOMStorageItem", .params = .{
            .storageId = storage_id,
            .key = "k",
            .value = "v",
        } });
        try ctx.expectSentResult(null, .{ .id = msg_id });
        try expectJs(main, "localStorage.getItem('k') === 'v'");
    }
}

test "cdp.DOMStorage: a storage id that names no frame" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .url = "cdp/dom_storage.html" });

    // As in Chrome, the id must spell the origin exactly, and a frame of the
    // target must have it.
    const ids = [_]StorageId{
        .{ .securityOrigin = "http://example.com", .isLocalStorage = true },
        .{ .securityOrigin = test_origin ++ "/", .isLocalStorage = true },
        .{ .storageKey = test_origin, .isLocalStorage = true },
        .{ .isLocalStorage = true },
    };
    for (ids, 1..) |storage_id, msg_id| {
        try ctx.processMessage(.{ .id = msg_id, .method = "DOMStorage.setDOMStorageItem", .params = .{
            .storageId = storage_id,
            .key = "k",
            .value = "v",
        } });
        try ctx.expectSentError(-32000, frame_not_found, .{ .id = msg_id });
    }
}

test "cdp.DOMStorage: setDOMStorageItem past the quota" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom_storage.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    const value = try testing.arena_allocator.alloc(u8, 5 * 1024 * 1024 + 1);
    @memset(value, 'x');
    try ctx.processMessage(.{ .id = 1, .method = "DOMStorage.setDOMStorageItem", .params = .{
        .storageId = .{ .securityOrigin = test_origin, .isLocalStorage = true },
        .key = "big",
        .value = value,
    } });
    try ctx.expectSentError(-32000, "Setting the value of 'big' exceeded the quota.", .{ .id = 1 });
    try expectJs(frame, "localStorage.length === 0");
}
