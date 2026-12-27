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

// Opt-in (--experimental-features domgc): lets V8 collect the wrappers of
// nodes JS can no longer reach, with the listeners they own.
//
// A node's wrapper is held by the identity map. Without domgc that Global is
// always strong, so a removed node's wrapper, and everything reachable from it
// (expandos, listener closures), lives as long as the page.
//
// With domgc, a wrapper whose node is in a detached tree is weak, and the tree
// is one unit for the GC: its root's wrapper holds its nodes' wrappers (the
// `domgc_members` private), each of them holds the root's (`domgc_root`). A
// tree inserted in another one is held through its root, which the new root
// holds, so that inserting costs nothing per node; `State.links` records who
// holds whom. While JS can reach one node of the tree, it can reach them all,
// and the tree handing out a node never makes a second wrapper. Once it can't
// reach any, V8 collects them together, and weakCallback drops their identity
// entries and listeners. A listener's function is held by its node's wrapper
// (`domgc_listeners`) and weakly by the listener, so a closure over the node
// doesn't keep it alive.
//
// Connected nodes (and nodes in a shadow tree) keep a strong wrapper, as
// without domgc. A shadow tree's wrappers also hold their host's, so a
// detached host stays alive while its shadow tree is reachable.
//
// Making a wrapper weak is deferred to `drain`, which runs when no native call
// is in progress: a native operation can remove a node and insert it back,
// running JS in between (custom element reactions...) and a GC could collect
// it in that window. Linking to a new tree and making strong is safe at any
// time, and done right away. Fresh wrappers are made weak in batches (or when
// the page is idle): most fresh nodes are inserted in the document before,
// and then there's nothing to do.
//
// Not handled yet: objects that hold a node natively and can hand it back to
// JS (Range, NodeIterator, live collections, MutationRecord, Attr's owner,
// pending loads...). Through them, a collected node gets a new wrapper,
// without its expandos and listeners.

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("js/js.zig");
const Frame = @import("Frame.zig");
const PageGroup = @import("PageGroup.zig");
const EventManagerBase = @import("EventManagerBase.zig");
const Node = @import("webapi/Node.zig");
const EventTarget = @import("webapi/EventTarget.zig");
const ShadowRoot = @import("webapi/ShadowRoot.zig");
const DocumentFragment = @import("webapi/DocumentFragment.zig");
const TreeWalker = @import("webapi/TreeWalker.zig");

const v8 = js.v8;
const log = lp.log;
const Allocator = std.mem.Allocator;

// The parameter of a weak wrapper's finalizer.
const Weak = struct {
    node: *Node,
    group: *PageGroup,
};

// `node`'s wrapper is at `index` in the `domgc_members` array of `holder`'s.
const Link = struct {
    holder: *Node,
    index: u32,
};

// A wrapper other wrappers can be linked to.
const Holder = struct {
    node: *Node,
    obj: *const v8.Object,
};

// Fresh wrappers are made weak in batches, of at least this many (or when
// the page is idle): most fresh nodes are inserted in the document first, and
// then there's nothing to do.
const young_batch = 1024;

// One per PageGroup, for its (main world) identity.
pub const State = struct {
    // The removed nodes whose subtree's wrappers drain makes weak.
    pending: std.ArrayList(*Node) = .empty,
    // The nodes wrapped while detached, still strong.
    young: std.ArrayList(*Node) = .empty,
    // The nodes with a weak wrapper.
    weak: std.AutoHashMapUnmanaged(*Node, *Weak) = .empty,
    weak_pool: std.heap.MemoryPool(Weak) = .empty,
    // The detached roots with a strong wrapper holding weak ones (a weak tree
    // was inserted in theirs since the last drain).
    mixed: std.AutoHashMapUnmanaged(*Node, void) = .empty,
    // Wrappers collected since the maps were last rehashed.
    collected: u32 = 0,
    // The wrappers held by another (detached root, or shadow host) one.
    links: std.AutoHashMapUnmanaged(*Node, Link) = .empty,

    // After identity.deinit(): resetting the Globals cancels their finalizers.
    pub fn deinit(self: *State, allocator: Allocator) void {
        self.pending.deinit(allocator);
        self.young.deinit(allocator);
        self.weak.deinit(allocator);
        self.weak_pool.deinit(allocator);
        self.mixed.deinit(allocator);
        self.links.deinit(allocator);
    }

    // Whether the wrappers `node` holds can be weak.
    fn holdsWeak(self: *const State, node: *Node) bool {
        return self.weak.contains(node) or self.mixed.contains(node);
    }
};

pub fn enabled(group: *const PageGroup) bool {
    return group.session.experimental_features.domgc;
}

// The group whose wrappers `local` makes, when it's domgc's business.
fn active(local: *const js.Local) ?*PageGroup {
    const group = local.ctx.page.group;
    if (!enabled(group) or local.ctx.identity != &group.identity) {
        return null;
    }
    return group;
}

const Root = union(enum) {
    // Connected: the wrapper is strong.
    strong,
    // In a shadow tree: the wrapper is strong, and holds its host's, so that
    // a reachable shadow tree keeps its (maybe detached) host's tree alive.
    shadow: *Node,
    // The root of a detached tree.
    tree: *Node,
    // In an internal fragment, mid-operation: left for drain.
    internal,
};

fn rootOf(node: *Node) Root {
    return classify(node.getRootNode(.{}));
}

fn classify(root: *Node) Root {
    if (root._type == .document) {
        return .strong;
    }
    if (root.is(ShadowRoot)) |sr| {
        return .{ .shadow = sr._host.asNode() };
    }
    if (root.is(DocumentFragment)) |df| {
        if (df._internal) {
            return .internal;
        }
    }
    return .{ .tree = root };
}

// Called once `node` has its first (main world) wrapper.
pub fn wrapped(local: *const js.Local, node: *Node) void {
    const group = active(local) orelse return;
    switch (rootOf(node)) {
        .strong => {},
        .shadow => |host| {
            const h = holderFor(local, host) catch |err| return logError("wrapped", err);
            // after holderFor: wrapping the host can grow the identity map
            link(local, group, node, wrapperObject(local, group, node).?, h);
        },
        .internal => young(group, node),
        .tree => |root| {
            if (root != node) {
                const h = holderFor(local, root) catch |err| return logError("wrapped", err);
                // after holderFor: wrapping the root can grow the identity map
                link(local, group, node, wrapperObject(local, group, node).?, h);
            }
            young(group, node);
        },
    }
}

// Called once `child` is linked under its new parent. `child` was the root of
// its tree: its weak wrappers, if any, are held by its own (directly, or
// through the roots inserted in it), so this costs the weak wrappers, not the
// nodes. Strong ones (fresh, or removed from the document since the last
// drain) are left to drain.
pub fn inserted(frame: *Frame, child: *Node) void {
    const group = frame.page_group;
    if (!enabled(group)) {
        return;
    }
    if (!group.identity.identity_map.contains(js.Identity.keyOf(child))) {
        return;
    }
    const state = &group.domgc;
    const holds_weak = state.holdsWeak(child);
    const root = rootOf(child);
    switch (root) {
        // moved through it mid-operation, it keeps holding its subtree
        .internal => return,
        .tree, .strong => if (!holds_weak) return,
        // a shadow tree's wrappers hold the host
        .shadow => {},
    }

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    switch (root) {
        .internal => unreachable,
        // its tree joins this one, through it
        .tree => |r| {
            const h = holderFor(local, r) catch |err| return logError("inserted", err);
            // after holderFor: wrapping the root can grow the identity map
            const obj = wrapperObject(local, group, child) orelse return;
            link(local, group, child, obj, h);
            if (!state.weak.contains(r)) {
                state.mixed.put(group.session.browser.app.allocator, r, {}) catch |err| logError("inserted", err);
            }
        },
        .strong => attach(local, group, child, null),
        .shadow => |host| {
            const h = holderFor(local, host) catch |err| return logError("inserted", err);
            if (holds_weak) {
                attach(local, group, child, h);
            } else {
                link(local, group, child, wrapperObject(local, group, child) orelse return, h);
            }
        },
    }
    _ = state.mixed.remove(child);
}

// The wrappers `node` holds become strong, held by `holder` (the shadow host)
// or by nothing (connected). Wrappers of `node`'s shadow tree (if it's a host)
// keep holding it.
fn attach(local: *const js.Local, group: *PageGroup, node: *Node, holder: ?Holder) void {
    const state = &group.domgc;
    // after holderFor (the caller's): a GC can have collected it if JS
    // couldn't reach it
    const obj = wrapperObject(local, group, node) orelse return;
    var stack: std.ArrayList(*const v8.Object) = .empty;
    defer stack.deinit(local.call_arena);
    stack.append(local.call_arena, obj) catch |err| return logError("attach", err);

    while (stack.pop()) |o| {
        if (getPrivate(local, o, "domgc_members")) |m| {
            const members: *const v8.Array = @ptrCast(m);
            for (0..v8.v8__Array__Length(members)) |i| {
                const member = memberAt(local, members, @intCast(i)) orelse continue;
                const n = nodeOf(local, member) orelse continue;
                if (rootOf(n) == .shadow) {
                    continue;
                }
                unlink(local, group, n, member);
                stack.append(local.call_arena, member) catch |err| return logError("attach", err);
            }
        }
        const n = nodeOf(local, o) orelse continue;
        const global = group.identity.identity_map.getPtr(js.Identity.keyOf(n)) orelse continue;
        strengthen(group, n, global);
        _ = state.mixed.remove(n);
        if (holder) |h| {
            link(local, group, n, o, h);
        }
    }
}

// Called once `child` is unlinked from its parent, `old_root` being the root
// of the tree it left.
pub fn removed(frame: *Frame, old_root: *Node, child: *Node) void {
    const group = frame.page_group;
    if (!enabled(group)) {
        return;
    }
    switch (classify(old_root)) {
        // strong wrappers: drain makes them weak, once the operation is over
        .strong, .shadow => enqueue(group, child),
        // still holding its subtree
        .internal => {},
        // Weak wrappers, held by the old root: they move to child now, as it
        // can be inserted elsewhere before drain runs.
        .tree => {
            if (group.identity.identity_map.count() == 0) {
                return;
            }
            var ls: js.Local.Scope = undefined;
            frame.js.localScope(&ls);
            defer ls.deinit();
            relink(&ls.local, group, child, child, false) catch |err| logError("removed", err);
        },
    }
}

// The pending wrappers join their tree and become weak. Runs when no native
// call is in progress (see Caller.deinit).
pub fn drain(local: *const js.Local) void {
    const group = local.ctx.page.group;
    if (local.ctx.identity != &group.identity) {
        return;
    }
    const state = &group.domgc;
    if (state.pending.items.len > 0 or state.mixed.count() > 0) {
        drainPending(local, group);
    }
    if (state.young.items.len >= young_batch) {
        drainYoung(local, group);
    }
    tidy(group);
}

// Collected wrappers leave tombstones in the maps they were in, and a lookup
// of a missing key (each new node's) probes past them all: rehashed once
// they're a fair share.
fn tidy(group: *PageGroup) void {
    const state = &group.domgc;
    if (state.collected < 4096 or state.collected < group.identity.identity_map.count() / 4) {
        return;
    }
    state.collected = 0;
    group.identity.rehash();
    group.event_listeners.rehash();
    // rehash needs an allocated map
    if (state.weak.capacity() > 0) {
        state.weak.rehash(std.hash_map.AutoContext(*Node){});
    }
    if (state.links.capacity() > 0) {
        state.links.rehash(std.hash_map.AutoContext(*Node){});
    }
}

// The page is idle: fresh wrappers still detached become weak.
pub fn idle(frame: *Frame) void {
    const group = frame.page_group;
    if (!enabled(group)) {
        return;
    }
    if (group.domgc.young.items.len > 0) {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        drainYoung(&ls.local, group);
    }
    tidy(group);
}

fn drainPending(local: *const js.Local, group: *PageGroup) void {
    const state = &group.domgc;
    // wrapping a root can append to pending
    var i: usize = 0;
    while (i < state.pending.items.len) : (i += 1) {
        const pending = state.pending.items[i];
        switch (rootOf(pending)) {
            .tree => |root| relink(local, group, pending, root, true) catch |err| return logError("drain", err),
            .shadow => |host| {
                // removed from the document into a shadow tree
                const h = holderFor(local, host) catch |err| return logError("drain", err);
                var walker = TreeWalker.Full.init(pending, .{});
                while (nextWrapped(group, &walker)) |n| {
                    link(local, group, n, wrapperObject(local, group, n) orelse continue, h);
                }
            },
            .strong, .internal => {},
        }
    }
    state.pending.clearRetainingCapacity();

    // Their weak members came from other trees. Weakening removes from mixed.
    while (state.mixed.count() > 0) {
        var it = state.mixed.keyIterator();
        const root = it.next().?.*;
        _ = state.mixed.remove(root);
        if (rootOf(root) == .tree) {
            weakenNode(local, group, root) catch |err| return logError("drain", err);
        }
    }
}

fn drainYoung(local: *const js.Local, group: *PageGroup) void {
    const state = &group.domgc;
    // wrapping a root can append to young
    var i: usize = 0;
    while (i < state.young.items.len) : (i += 1) {
        const node = state.young.items[i];
        const root = switch (rootOf(node)) {
            .tree => |r| r,
            .strong, .shadow, .internal => continue,
        };
        if (node != root) {
            const h = holderFor(local, root) catch |err| return logError("drain", err);
            // after holderFor: wrapping the root can grow the identity map, and
            // its allocation can GC a weak wrapper JS can't reach
            const global = group.identity.identity_map.getPtr(js.Identity.keyOf(node)) orelse continue;
            if (!state.links.contains(node)) {
                link(local, group, node, globalObject(local, global), h);
            }
            // a strong root never holds weak wrappers
            weakenNode(local, group, root) catch |err| return logError("drain", err);
        }
        weakenNode(local, group, node) catch |err| return logError("drain", err);
    }
    state.young.clearRetainingCapacity();
}

// The wrappers of `top`'s subtree are held by `root` (and made weak, with the
// root's).
fn relink(local: *const js.Local, group: *PageGroup, top: *Node, root: *Node, make_weak: bool) !void {
    const state = &group.domgc;
    var walker = TreeWalker.Full.init(top, .{});
    var holder: ?Holder = null;
    var holds_weak = false;
    while (nextWrapped(group, &walker)) |n| {
        if (n != root and holder == null) {
            holder = try holderFor(local, root);
        }
        // after holderFor: wrapping the root can grow the identity map, and
        // its allocation can GC `n`'s wrapper if it was weak and unreachable
        const global = group.identity.identity_map.getPtr(js.Identity.keyOf(n)) orelse continue;
        const obj = globalObject(local, global);
        link(local, group, n, obj, if (n == root) null else holder);
        if (make_weak) {
            try weaken(local, group, n, global, obj);
        } else if (n != root and state.weak.contains(n)) {
            holds_weak = true;
        }
    }
    if (holder == null or state.weak.contains(root)) {
        return;
    }
    if (make_weak) {
        if (top != root) {
            try weakenNode(local, group, root);
        }
    } else if (holds_weak) {
        // a strong root never holds weak wrappers unnoticed
        try state.mixed.put(group.session.browser.app.allocator, root, {});
    }
}

fn weakenNode(local: *const js.Local, group: *PageGroup, node: *Node) !void {
    const global = group.identity.identity_map.getPtr(js.Identity.keyOf(node)) orelse return;
    try weaken(local, group, node, global, globalObject(local, global));
}

// A listener was added to `target`. If its node's wrapper is weak, the wrapper
// holds the function and the listener's handle becomes weak. The held
// functions are rebuilt rather than appended to, so that a node that keeps
// adding and removing listeners while detached doesn't accumulate them.
pub fn listenerAdded(local: *const js.Local, target: *EventTarget, function: EventManagerBase.Function) void {
    const group = active(local) orelse return;
    const node = target.is(Node) orelse return;
    if (!group.domgc.weak.contains(node)) {
        return;
    }
    _ = functionSlot(function) orelse return;
    holdListeners(local, group, node, wrapperObject(local, group, node).?);
}

fn enqueue(group: *PageGroup, node: *Node) void {
    group.domgc.pending.append(group.session.browser.app.allocator, node) catch |err| logError("enqueue", err);
}

fn young(group: *PageGroup, node: *Node) void {
    group.domgc.young.append(group.session.browser.app.allocator, node) catch |err| logError("young", err);
}

fn logError(comptime ctx: []const u8, err: anyerror) void {
    log.warn(.js, "domgc." ++ ctx, .{ .err = err });
}

fn nextWrapped(group: *PageGroup, walker: *TreeWalker.Full) ?*Node {
    while (walker.next()) |n| {
        if (group.identity.identity_map.contains(js.Identity.keyOf(n))) {
            return n;
        }
    }
    return null;
}

fn nodeOf(local: *const js.Local, obj: *const v8.Object) ?*Node {
    return local.jsValueToZig(*Node, .{ .local = local, .handle = @ptrCast(obj) }) catch null;
}

fn globalObject(local: *const js.Local, global: *v8.Global) *const v8.Object {
    return @ptrCast(v8.v8__Global__Get(global, local.isolate.handle).?);
}

fn wrapperObject(local: *const js.Local, group: *PageGroup, node: *Node) ?*const v8.Object {
    const global = group.identity.identity_map.getPtr(js.Identity.keyOf(node)) orelse return null;
    return globalObject(local, global);
}

// The node's wrapper, made if it has none yet.
fn holderFor(local: *const js.Local, node: *Node) !Holder {
    const value = try local.zigValueToJs(node, .{});
    return .{ .node = node, .obj = @ptrCast(value.handle) };
}

fn privateKey(local: *const js.Local, comptime name: []const u8) *const v8.Private {
    return @ptrCast(v8.v8__Global__Get(&@field(local.ctx.env.private_symbols, name).handle, local.isolate.handle).?);
}

fn getPrivate(local: *const js.Local, obj: *const v8.Object, comptime name: []const u8) ?*const v8.Value {
    const value = v8.v8__Object__GetPrivate(obj, local.handle, privateKey(local, name)) orelse return null;
    if (v8.v8__Value__IsUndefined(value)) {
        return null;
    }
    return value;
}

fn setPrivate(local: *const js.Local, obj: *const v8.Object, comptime name: []const u8, value: *const v8.Value) void {
    var out: v8.MaybeBool = undefined;
    v8.v8__Object__SetPrivate(obj, local.handle, privateKey(local, name), value, &out);
}

fn deletePrivate(local: *const js.Local, obj: *const v8.Object, comptime name: []const u8) void {
    var out: v8.MaybeBool = undefined;
    v8.v8__Object__DeletePrivate(obj, local.handle, privateKey(local, name), &out);
}

// Makes `node`'s wrapper (`obj`) held by `holder`'s, leaving its previous
// holder. A null holder (connected, or the root itself) only leaves.
fn link(local: *const js.Local, group: *PageGroup, node: *Node, obj: *const v8.Object, holder: ?Holder) void {
    const state = &group.domgc;
    const allocator = group.session.browser.app.allocator;
    const old = state.links.get(node);
    if (old) |o| {
        if (holder != null and o.holder == holder.?.node) {
            return;
        }
    }
    const h = holder orelse return unlink(local, group, node, obj);

    // join first: the wrapper is never without a holder
    var out: v8.MaybeBool = undefined;
    const members: *const v8.Array = if (getPrivate(local, h.obj, "domgc_members")) |m| @ptrCast(m) else blk: {
        const m = local.newArray(0).handle;
        setPrivate(local, h.obj, "domgc_members", @ptrCast(m));
        break :blk m;
    };
    var index = v8.v8__Array__Length(members);
    if (index >= 64 and std.math.isPowerOfTwo(index)) {
        index = compact(local, group, members);
    }
    v8.v8__Object__SetAtIndex(@ptrCast(members), local.handle, index, @ptrCast(obj), &out);
    setPrivate(local, obj, "domgc_root", @ptrCast(h.obj));
    state.links.put(allocator, node, .{ .holder = h.node, .index = index }) catch |err| logError("link", err);

    if (old) |o| {
        clearMember(local, group, o);
    }
}

fn unlink(local: *const js.Local, group: *PageGroup, node: *Node, obj: *const v8.Object) void {
    const kv = group.domgc.links.fetchRemove(node) orelse return;
    deletePrivate(local, obj, "domgc_root");
    clearMember(local, group, kv.value);
}

// Empties the slot of a member that left.
fn clearMember(local: *const js.Local, group: *PageGroup, l: Link) void {
    const holder_obj = wrapperObject(local, group, l.holder) orelse return;
    const members = getPrivate(local, holder_obj, "domgc_members") orelse return;
    var out: v8.MaybeBool = undefined;
    v8.v8__Object__SetAtIndex(@ptrCast(members), local.handle, l.index, v8.v8__Undefined(local.isolate.handle), &out);
}

fn memberAt(local: *const js.Local, members: *const v8.Array, index: u32) ?*const v8.Object {
    const value = v8.v8__Object__GetIndex(@ptrCast(members), local.handle, index) orelse return null;
    if (!v8.v8__Value__IsObject(value)) {
        return null;
    }
    return @ptrCast(value);
}

// Moves the members down over the slots of those that left, and returns the
// new length. At each doubling: appending stays amortized O(1), and a holder
// whose members come and go doesn't grow.
fn compact(local: *const js.Local, group: *PageGroup, members: *const v8.Array) u32 {
    const state = &group.domgc;
    var out: v8.MaybeBool = undefined;
    const len = v8.v8__Array__Length(members);
    var kept: u32 = 0;
    for (0..len) |i| {
        const member = memberAt(local, members, @intCast(i)) orelse continue;
        if (kept != i) {
            v8.v8__Object__SetAtIndex(@ptrCast(members), local.handle, kept, @ptrCast(member), &out);
            if (nodeOf(local, member)) |n| {
                if (state.links.getPtr(n)) |l| {
                    l.index = kept;
                }
            }
        }
        kept += 1;
    }
    if (kept != len) {
        const name = local.newString("length") catch return len;
        const length = local.isolate.initInteger(kept);
        v8.v8__Object__Set(@ptrCast(members), local.handle, @ptrCast(name.handle), @ptrCast(length.handle), &out);
    }
    return kept;
}

fn weaken(local: *const js.Local, group: *PageGroup, node: *Node, global: *v8.Global, obj: *const v8.Object) !void {
    const state = &group.domgc;
    const allocator = group.session.browser.app.allocator;
    const gop = try state.weak.getOrPut(allocator, node);
    if (gop.found_existing) {
        return;
    }
    _ = state.mixed.remove(node);
    errdefer state.weak.removeByPtr(gop.key_ptr);
    const weak = try state.weak_pool.create(allocator);
    weak.* = .{ .node = node, .group = group };
    gop.value_ptr.* = weak;
    v8.v8__Global__SetWeakFinalizer(global, weak, weakCallback, v8.kParameter);
    holdListeners(local, group, node, obj);
}

// The wrapper holds its listeners' functions, and their handles become weak.
// Rebuilt from the live listeners, so that removed ones go. The new array is
// filled before it replaces the old one, which may be the only holder of the
// functions.
fn holdListeners(local: *const js.Local, group: *PageGroup, node: *Node, obj: *const v8.Object) void {
    // One function (the usual case) is held as is, more in an array.
    var held: ?*const v8.Value = null;
    var array: ?*const v8.Array = null;
    var index: u32 = 0;
    var out: v8.MaybeBool = undefined;
    var it = group.event_listeners.targetListeners(node.asEventTarget());
    while (it.next()) |listener| {
        const slot = functionSlot(listener.function) orelse continue;
        const function = v8.v8__Global__Get(&slot.handle, local.isolate.handle).?;
        v8.v8__Global__SetWeak(&slot.handle);
        if (held == null) {
            held = function;
            continue;
        }
        const a = array orelse blk: {
            const a = local.newArray(0).handle;
            v8.v8__Object__SetAtIndex(@ptrCast(a), local.handle, 0, held.?, &out);
            index = 1;
            break :blk a;
        };
        array = a;
        v8.v8__Object__SetAtIndex(@ptrCast(a), local.handle, index, function, &out);
        index += 1;
    }
    if (array) |a| {
        setPrivate(local, obj, "domgc_listeners", @ptrCast(a));
    } else if (held) |f| {
        setPrivate(local, obj, "domgc_listeners", f);
    } else {
        deletePrivate(local, obj, "domgc_listeners");
    }
}

fn strengthen(group: *PageGroup, node: *Node, global: *v8.Global) void {
    const kv = group.domgc.weak.fetchRemove(node) orelse return;
    v8.v8__Global__ClearWeak(global);
    group.domgc.weak_pool.destroy(kv.value);

    var it = group.event_listeners.targetListeners(node.asEventTarget());
    while (it.next()) |listener| {
        const slot = functionSlot(listener.function) orelse continue;
        v8.v8__Global__ClearWeak(&slot.handle);
    }
    // the wrapper's `domgc_listeners` is left, it's rebuilt when it's weak again
}

// The handle of a listener function the wrapper can own. Event handlers
// (onclick...) keep a strong one.
fn functionSlot(function: EventManagerBase.Function) ?*js.GlobalSlot {
    return switch (function) {
        .value => |f| f.slot,
        .object => |o| o.slot,
        .handler, .handler_source => null,
    };
}

// The tree was collected: `node`'s wrapper, and with it its listeners'
// functions, are gone.
fn weakCallback(info: ?*const v8.WeakCallbackInfo) callconv(.c) void {
    const weak: *Weak = @ptrCast(@alignCast(v8.v8__WeakCallbackInfo__GetParameter(info.?).?));
    const node = weak.node;
    const group = weak.group;

    group.identity.remove(js.Identity.keyOf(node));
    _ = group.domgc.weak.remove(node);
    _ = group.domgc.links.remove(node);
    group.domgc.collected += 1;
    group.domgc.weak_pool.destroy(weak);
    group.removeTarget(node.asEventTarget());
}

const testing = @import("../testing.zig");

const GcTest = struct {
    page: @import("Session.zig").PageHandle,
    frame: *Frame,

    fn init() !GcTest {
        testing.test_session.experimental_features.domgc = true;
        errdefer testing.test_session.experimental_features = .{};
        const page = try testing.pageTest("hi.html", .{});
        return .{ .page = page, .frame = page.frame().? };
    }

    fn deinit(self: *GcTest) void {
        self.page.close();
        testing.test_session.experimental_features = .{};
    }

    fn eval(self: *GcTest, src: []const u8) !void {
        var ls: js.Local.Scope = undefined;
        self.frame.js.localScope(&ls);
        defer ls.deinit();
        try ls.local.eval(src, null);
    }

    fn gc(self: *GcTest) void {
        idle(self.frame);
        // Not env.memoryPressureNotification: it skips small heaps.
        const isolate = testing.test_session.browser.env.isolate;
        for (0..3) |_| {
            isolate.memoryPressureNotification(.critical);
        }
    }

    fn listeners(self: *GcTest) usize {
        return self.frame.page_group.event_listeners.listenerCount();
    }

    fn wrappers(self: *GcTest) usize {
        return self.frame.page_group.identity.identity_map.count();
    }
};

test "DomGc: an unreachable detached tree is collected with its listeners" {
    var t = try GcTest.init();
    defer t.deinit();

    // connected: their wrappers stay
    try t.eval("document.body");
    t.gc();
    const listeners = t.listeners();
    const wrappers = t.wrappers();

    try t.eval(
        \\(() => {
        \\  const d = document.createElement('div');
        \\  document.body.appendChild(d);
        \\  for (let i = 0; i < 100; i++) {
        \\    const e = document.createElement('div');
        \\    e.textContent = 'node ' + i;
        \\    e.expando = e;
        \\    e.addEventListener('click', () => e.expando);
        \\    d.appendChild(e);
        \\  }
        \\  d.remove();
        \\  const lone = document.createElement('span');
        \\  lone.addEventListener('click', () => lone);
        \\})();
    );
    try testing.expect(t.listeners() >= listeners + 101);
    try testing.expect(t.wrappers() >= wrappers + 102);

    t.gc();
    try testing.expectEqual(listeners, t.listeners());
    try testing.expectEqual(wrappers, t.wrappers());
}

test "DomGc: a reachable node keeps its tree's wrappers and listeners" {
    var t = try GcTest.init();
    defer t.deinit();

    try t.eval(
        \\globalThis.clicks = 0;
        \\(() => {
        \\  // held through its root
        \\  const root = document.createElement('div');
        \\  root.innerHTML = '<p><span></span></p>';
        \\  const span = root.querySelector('span');
        \\  span.foo = 42;
        \\  span.addEventListener('click', () => clicks++);
        \\  globalThis.root = root;
        \\
        \\  // held through a leaf, removed from the document
        \\  const removed = document.createElement('section');
        \\  removed.innerHTML = '<article><b></b></article>';
        \\  document.body.appendChild(removed);
        \\  removed.foo = 'removed';
        \\  removed.addEventListener('click', () => clicks++);
        \\  globalThis.leaf = removed.querySelector('b');
        \\  removed.remove();
        \\
        \\  // removed, inserted back: strong again
        \\  const back = document.createElement('div');
        \\  back.id = 'back';
        \\  back.foo = 'back';
        \\  back.addEventListener('click', () => clicks++);
        \\  document.body.appendChild(back);
        \\  back.remove();
        \\  document.body.appendChild(back);
        \\
        \\  // the template pattern: wired detached, inserted later
        \\  const frag = document.createElement('div');
        \\  frag.innerHTML = '<button id=wired></button>';
        \\  frag.firstChild.addEventListener('click', () => clicks++);
        \\  globalThis.frag = frag;
        \\})();
    );
    t.gc();
    try t.eval(
        \\document.body.appendChild(frag.firstChild);
        \\frag = null;
    );
    t.gc();
    try t.eval(
        \\const span = root.querySelector('span');
        \\if (span.foo !== 42) throw new Error('span expando lost');
        \\span.click();
        \\
        \\const removed = leaf.parentNode.parentNode;
        \\if (removed.foo !== 'removed') throw new Error('removed expando lost');
        \\removed.click();
        \\
        \\const back = document.getElementById('back');
        \\if (back.foo !== 'back') throw new Error('back expando lost');
        \\back.click();
        \\
        \\document.getElementById('wired').click();
        \\if (clicks !== 4) throw new Error('clicks: ' + clicks);
    );
}

test "DomGc: nested and split detached trees keep their wrappers" {
    var t = try GcTest.init();
    defer t.deinit();

    try t.eval(
        \\(() => {
        \\  // a tree inserted in another one, held through the outer root
        \\  const inner = document.createElement('div');
        \\  inner.innerHTML = '<p><i></i></p>';
        \\  inner.querySelector('i').foo = 'nested';
        \\  const outer = document.createElement('section');
        \\  outer.appendChild(inner);
        \\  globalThis.outer = outer;
        \\
        \\  // a subtree taken out of a detached tree, then held alone
        \\  const big = document.createElement('div');
        \\  big.innerHTML = '<article><u></u></article>';
        \\  big.querySelector('u').foo = 'split';
        \\  globalThis.big = big;
        \\})();
    );
    t.gc();
    try t.eval(
        \\globalThis.article = big.firstChild;
        \\article.remove();
        \\big = null;
    );
    t.gc();
    try t.eval(
        \\document.body.appendChild(outer);
        \\document.body.appendChild(article);
        \\outer = null;
        \\article = null;
    );
    t.gc();
    try t.eval(
        \\if (document.querySelector('i').foo !== 'nested') throw new Error('nested expando lost');
        \\if (document.querySelector('u').foo !== 'split') throw new Error('split expando lost');
    );
}

test "DomGc: a deep tree is built, moved and collected" {
    var t = try GcTest.init();
    defer t.deinit();

    try t.eval("document.body");
    t.gc();
    const wrappers = t.wrappers();

    // Bottom-up, then moved around the document: each insertion costs the
    // same however big the subtree.
    try t.eval(
        \\(() => {
        \\  let top = document.createElement('div');
        \\  for (let i = 0; i < 5000; i++) {
        \\    const parent = document.createElement('div');
        \\    parent.appendChild(top);
        \\    top = parent;
        \\  }
        \\  const a = document.createElement('div');
        \\  const b = document.createElement('div');
        \\  document.body.append(a, b);
        \\  for (let i = 0; i < 200; i++) {
        \\    (i % 2 ? a : b).appendChild(top);
        \\  }
        \\  a.remove();
        \\  b.remove();
        \\})();
    );
    t.gc();
    try testing.expectEqual(wrappers, t.wrappers());
}

test "DomGc: a reachable shadow tree keeps its detached host" {
    var t = try GcTest.init();
    defer t.deinit();

    try t.eval(
        \\(() => {
        \\  const host = document.createElement('div');
        \\  host.foo = 'host';
        \\  const shadow = host.attachShadow({ mode: 'open' });
        \\  shadow.innerHTML = '<p><b></b></p>';
        \\  document.body.appendChild(host);
        \\  globalThis.b = shadow.querySelector('b');
        \\  host.remove();
        \\})();
    );
    t.gc();
    try t.eval(
        \\if (b.getRootNode().host.foo !== 'host') throw new Error('host expando lost');
    );
}

test "DomGc: a fresh root holding a weak tree keeps it" {
    var t = try GcTest.init();
    defer t.deinit();

    try t.eval(
        \\(() => {
        \\  const weak = document.createElement('div');
        \\  weak.innerHTML = '<p></p>';
        \\  weak.firstChild.foo = 'weak';
        \\  globalThis.weak = weak;
        \\})();
    );
    t.gc();
    try t.eval(
        \\globalThis.fresh = document.createElement('section');
        \\fresh.appendChild(weak);
        \\weak = null;
    );
    // no idle: the fresh root is still strong
    for (0..3) |_| {
        testing.test_session.browser.env.isolate.memoryPressureNotification(.critical);
    }
    try t.eval(
        \\if (fresh.firstChild.firstChild.foo !== 'weak') throw new Error('lost while held by a fresh root');
        \\document.body.appendChild(fresh);
        \\fresh = null;
    );
    t.gc();
    try t.eval(
        \\if (document.querySelector('section p').foo !== 'weak') throw new Error('lost once connected');
    );
}

test "DomGc: a holder whose members come and go keeps the ones it has" {
    var t = try GcTest.init();
    defer t.deinit();

    try t.eval("globalThis.root = document.createElement('div'); globalThis.n = 0;");
    for (0..300) |_| {
        try t.eval(
            \\{ const c = document.createElement('p');
            \\c.foo = n;
            \\root.appendChild(c); }
        );
        // linked to root, and weak
        idle(t.frame);
        // every 10th stays
        try t.eval("if (n++ % 10) root.lastChild.remove();");
    }
    try testing.expect(t.frame.page_group.domgc.links.count() >= 30);
    t.gc();
    try t.eval(
        \\const kept = Array.from(root.children);
        \\if (kept.length !== 30) throw new Error('length: ' + kept.length);
        \\kept.forEach((c, i) => { if (c.foo !== i * 10) throw new Error('expando lost at ' + i); });
    );
}

test "DomGc: maps are tidied after many collections, listeners or not" {
    var t = try GcTest.init();
    defer t.deinit();

    try testing.expectEqual(0, t.listeners());
    try t.eval(
        \\for (let i = 0; i < 5000; i++) {
        \\  document.createElement('div').appendChild(document.createElement('p'));
        \\}
    );
    t.gc();
    try testing.expect(t.frame.page_group.domgc.collected >= 4096);
    idle(t.frame);
    try testing.expectEqual(0, t.frame.page_group.domgc.collected);
}
