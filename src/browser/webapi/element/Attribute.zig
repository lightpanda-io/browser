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
const StyleManager = @import("../../StyleManager.zig");
const Factory = @import("../../Factory.zig");

const Node = @import("../Node.zig");
const Element = @import("../Element.zig");

const String = lp.String;
const Allocator = std.mem.Allocator;

pub fn registerTypes() []const type {
    return &.{
        Attribute,
        NamedNodeMap,
    };
}

pub const Attribute = @This();

pub const Proto = Node;

// Longest attribute name we store, see List.Entry.
pub const max_name_len = std.math.maxInt(u20);

// An attribute's namespace. The values that aren't named here index
// PageGroup.attribute_namespaces.
pub const Namespace = enum(u12) {
    none,
    xlink,
    xml,
    xmlns,
    _,

    const reserved = @typeInfo(Namespace).@"enum".field_names.len;
    const max_custom = std.math.maxInt(u12) + 1 - reserved;

    // null when no attribute can have this namespace, because it was never
    // interned.
    fn find(uri_: ?[]const u8, frame: *const Frame) ?Namespace {
        const uri = uri_ orelse return .none;
        return wellKnown(uri) orelse {
            const index = frame.page_group.attribute_namespaces.getIndex(uri) orelse return null;
            return fromIndex(index);
        };
    }

    pub fn intern(uri_: ?[]const u8, frame: *Frame) !Namespace {
        const uri = uri_ orelse return .none;
        if (wellKnown(uri)) |namespace| {
            return namespace;
        }
        const page = frame.page;
        const namespaces = &page.group.attribute_namespaces;
        if (namespaces.getIndex(uri)) |index| {
            return fromIndex(index);
        }
        if (namespaces.count() == max_custom) {
            // No legitimate page gets here. The attribute still works by name.
            return .none;
        }
        const index = namespaces.count();
        try namespaces.put(page.arena, try page.arena.dupe(u8, uri), {});
        return fromIndex(index);
    }

    fn toUri(self: Namespace, frame: *const Frame) ?[]const u8 {
        return switch (self) {
            .none => null,
            .xlink => "http://www.w3.org/1999/xlink",
            .xml => "http://www.w3.org/XML/1998/namespace",
            .xmlns => "http://www.w3.org/2000/xmlns/",
            _ => frame.page_group.attribute_namespaces.keys()[@backingInt(self) - reserved],
        };
    }

    fn wellKnown(uri: []const u8) ?Namespace {
        if (uri.len == 0) {
            return .none;
        }
        inline for (.{ Namespace.xlink, Namespace.xml, Namespace.xmlns }) |namespace| {
            if (std.mem.eql(u8, uri, comptime namespace.toUri(undefined).?)) {
                return namespace;
            }
        }
        return null;
    }

    fn fromIndex(index: usize) Namespace {
        return @fromBackingInt(@intCast(index + reserved));
    }
};

_name: String,
_value: String,
_namespace: Namespace = .none,
_element: ?*Element,
_proto_canary: if (lp.IS_DEBUG) *Node else void = undefined,

pub fn asNode(self: *Attribute) *Node {
    return Factory.protoOf(self);
}

pub fn format(self: *const Attribute, writer: *std.Io.Writer) !void {
    return formatAttribute(self._name.str(), self._value.str(), writer);
}

pub fn getName(self: *const Attribute) String {
    return self._name;
}

pub fn getValue(self: *const Attribute) String {
    return self._value;
}

pub fn setValue(self: *Attribute, data_: ?String, frame: *Frame) !void {
    const data = data_ orelse String.empty;
    const el = self._element orelse {
        self._value = try data.dupe(frame.page_arena);
        return;
    };
    // this takes ownership of the data
    try el.setAttributeSafe(self._name, data, frame);
}

pub fn getNamespaceURI(self: *const Attribute, frame: *const Frame) ?[]const u8 {
    return self._namespace.toUri(frame);
}

pub fn getLocalName(self: *const Attribute) []const u8 {
    return localName(self._name.str(), self._namespace);
}

pub fn getPrefix(self: *const Attribute) ?[]const u8 {
    const name = self._name.str();
    const local_name = self.getLocalName();
    if (local_name.len == name.len) {
        return null;
    }
    return name[0 .. name.len - local_name.len - 1];
}

// Without a namespace there's no prefix: setAttribute("a:b") has "a:b" as its
// local name.
fn localName(name: []const u8, namespace: Namespace) []const u8 {
    if (namespace == .none) {
        return name;
    }
    const colon = std.mem.findScalar(u8, name, ':') orelse return name;
    return name[colon + 1 ..];
}

pub fn getOwnerElement(self: *const Attribute) ?*Element {
    return self._element;
}

// Always true per the DOM Standard, which keeps it for legacy code. Selenium's
// getAttribute atom still checks it before reading the value.
pub fn getSpecified(_: *const Attribute) bool {
    return true;
}

pub fn isEqualNode(self: *const Attribute, other: *const Attribute) bool {
    return self._namespace == other._namespace and
        std.mem.eql(u8, self.getLocalName(), other.getLocalName()) and
        self.getValue().eql(other.getValue());
}

pub fn clone(self: *const Attribute, document: *const Node.Document, frame: *Frame) !*Attribute {
    return frame._factory.node(document, Attribute{
        ._element = null,
        ._name = self._name,
        ._value = self._value,
        ._namespace = self._namespace,
    });
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Attribute);

    pub const Meta = struct {
        pub const name = "Attr";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const name = bridge.accessor(Attribute.getName, null, .{});
    pub const localName = bridge.accessor(Attribute.getLocalName, null, .{});
    pub const prefix = bridge.accessor(Attribute.getPrefix, null, .{});
    pub const value = bridge.accessor(Attribute.getValue, Attribute.setValue, .{ .ce_reactions = true });
    pub const namespaceURI = bridge.accessor(Attribute.getNamespaceURI, null, .{});
    pub const ownerElement = bridge.accessor(Attribute.getOwnerElement, null, .{});
    pub const specified = bridge.accessor(Attribute.getSpecified, null, .{});
};

// This is what an Element references. It isn't exposed to JavaScript. In
// JavaScript, the element attribute list (el.attributes) is the NamedNodeMap
// which exposes Attributes. It isn't ideal that we have both.
// NamedNodeMap and Attribute are relatively fat and awkward to use. You can
// imagine a page will have tens of thousands of attributes, and it's very likely
// that page will _never_ load a single Attribute. It might get a string value
// from a string key, but it won't load the full Attribute. And, even if it does,
// it will almost certainly load relatively few.
// The main issue with Attribute is that it's a full Node -> EventTarget. It's
// _huge_ for something that's essentially just name=>value.
// That said, we need identity. el.getAttributeNode("id") should return the same
// Attribute value (the same JSValue) when called multiple time, and that gets
// more important when you look at the [hardly every used] el.removeAttributeNode
// and setAttributeNode.
// So, we maintain a lookup, page.attribute_lookup, to serve as an identity map
// from our internal Entry to a proper Attribute. This is lazily populated
// whenever an Attribute is created. Why not just have an ?*Attribute field
// in our Entry? Because that would require an extra 8 bytes for every single
// attribute in the DOM, and, again, we expect that to almost always be null.
pub const List = struct {
    _len: u16 = 0,
    _bits: Bits = .{},
    // align(4) so that the List is 12 bytes with no tail padding: with the
    // Element's own 4 bytes, an Element is 16 bytes rather than 24.
    _entries: [*]Entry align(4) = @constCast(&empty_entries),

    // normalize shares the capacity's u16, a byte of its own would cost every
    // element 8 (see above).
    const Bits = packed struct(u16) {
        cap: u15 = 0,
        normalize: bool = true,
    };
    const max_cap = std.math.maxInt(u15);

    const empty_entries: [0]Entry = .{};

    pub const Lookup = std.AutoHashMapUnmanaged(LookupKey, *Attribute);

    // for Page.attribute_lookup which is our identity map for attributes
    const LookupKey = struct {
        list: *const List,
        // canonical (see canonicalizeName), so identity is the address
        name: [*]const u8,
    };

    pub fn entries(self: *const List) []const Entry {
        return self._entries[0..self._len];
    }

    pub fn isEmpty(self: *const List) bool {
        return self._len == 0;
    }

    pub fn length(self: *const List) usize {
        return self._len;
    }

    pub fn get(self: *const List, name: String, frame: *Frame) !?String {
        const entry = (try self.getEntry(name, frame)) orelse return null;
        return .wrap(entry.value());
    }

    pub fn eql(self: *const List, other: *const List) bool {
        if (self._len != other._len) {
            return false;
        }

        search: for (self.entries()) |*attr| {
            for (other.entries()) |*other_attr| {
                if (attr.eql(other_attr)) {
                    continue :search; // Found match.
                }
            }
            // Iterated over all `other` and no match.
            return false;
        }
        return true;
    }

    // meant for internal usage, where the name is known to be properly cased
    pub fn getSafe(self: *const List, name: String) ?[]const u8 {
        const entry = self.getEntryWithNormalizedName(name) orelse return null;
        return entry.value();
    }

    // meant for internal usage, where the name is known to be properly cased
    pub fn hasSafe(self: *const List, name: String) bool {
        return self.getEntryWithNormalizedName(name) != null;
    }

    // Like getSafe, but faster! Only usable for values that are String.intern
    // so that the comparison becomes a single pointer equality.
    pub fn getInterned(self: *const List, comptime name: []const u8) ?[]const u8 {
        const entry = self.getEntryWithInternedName(name) orelse return null;
        return entry.value();
    }

    pub fn hasInterned(self: *const List, comptime name: []const u8) bool {
        return self.getEntryWithInternedName(name) != null;
    }

    pub fn getAttribute(self: *const List, name: String, element: *Element, frame: *Frame) !?*Attribute {
        const entry = (try self.getEntry(name, frame)) orelse return null;
        return self.getOrCreateAttribute(entry, element, frame);
    }

    pub fn getNS(self: *const List, namespace: ?[]const u8, local_name: []const u8, frame: *const Frame) ?String {
        const entry = self.getEntryNS(namespace, local_name, frame) orelse return null;
        return .wrap(entry.value());
    }

    pub fn getAttributeNS(self: *const List, namespace: ?[]const u8, local_name: []const u8, element: *Element, frame: *Frame) !?*Attribute {
        const entry = self.getEntryNS(namespace, local_name, frame) orelse return null;
        return try self.getOrCreateAttribute(entry, element, frame);
    }

    // Identity map access: a given (list, name) always yields the same
    // *Attribute until the attribute is removed.
    pub fn getOrCreateAttribute(self: *const List, entry: *const Entry, element: *Element, frame: *Frame) !*Attribute {
        const page = frame.page;
        const gop = try page.group.attribute_lookup.getOrPut(page.arena, .{ .list = self, .name = entry._name_ptr });
        if (!gop.found_existing) {
            gop.value_ptr.* = try entry.toAttribute(element, element.ownerFrame(frame) orelse frame);
        }
        return gop.value_ptr.*;
    }

    pub fn put(self: *List, name: String, value: String, element: *Element, frame: *Frame) ![]const u8 {
        const result = try self.getEntryAndNormalizedName(name, frame);
        return self._put(result, value, element, frame, .dom);
    }

    pub fn putSafe(self: *List, name: String, value: String, element: *Element, frame: *Frame) ![]const u8 {
        const entry = self.getEntryWithNormalizedName(name);
        return self._put(.{ .entry = entry, .normalized = name }, value, element, frame, .dom);
    }

    // Names are unique in a List. In a browser, an element can have two
    // attributes with the same qualified name in different namespaces: here,
    // the last one set replaces the other.
    pub fn putNS(self: *List, namespace: Namespace, name: String, value: String, element: *Element, frame: *Frame) ![]const u8 {
        if (self.findEntryNS(namespace, localName(name.str(), namespace))) |entry| {
            return self._put(.{ .entry = entry, .normalized = .wrap(entry.name()) }, value, element, frame, .dom);
        }

        const entry = self.getEntryWithNormalizedName(name);
        if (entry) |e| {
            e._name_bits.namespace = namespace;
            if (frame.page_group.attribute_lookup.get(.{ .list = self, .name = e._name_ptr })) |attr| {
                // putAttribute already detached the Attr it replaces
                if (attr._element != null) {
                    attr._namespace = namespace;
                }
            }
        }
        return self._put(.{ .entry = entry, .normalized = name, .namespace = namespace }, value, element, frame, .dom);
    }

    // A style attribute whose change no selector can see.
    pub fn putInertStyle(self: *List, value: String, element: *Element, frame: *Frame) !void {
        const name = comptime String.wrap("style");
        const entry = self.getEntryWithNormalizedName(name);
        _ = try self._put(.{ .entry = entry, .normalized = name }, value, element, frame, .layout);
    }

    // Returns the entry's canonical name, not the *Entry: attributeChange can
    // run script which mutates the list, moving or shifting entries. The
    // canonical name is interned, so it stays valid.
    fn _put(self: *List, result: NormalizeAndEntry, value: String, element: *Element, frame: *Frame, comptime change: enum { dom, layout }) ![]const u8 {
        const owner = element.ownerFrame(frame) orelse frame;
        const is_id = shouldAddToIdMap(result.normalized, element);

        var entry: *Entry = undefined;
        var changed = true;
        var old_value: ?String = null;
        if (result.entry) |e| {
            // the old bytes are arena-owned or static; they outlive this update
            old_value = String.wrap(e.value());
            if (is_id) {
                owner.removeElementId(element, e.value());
            }
            changed = !value.eql(old_value.?);
            if (changed) {
                e.setValue(try owner.dupeString(value.str()));
            }
            entry = e;

            // An Attr is the attribute itself, so one handed out earlier must
            // see the new value. Every write to an existing entry lands here.
            // putAttribute detaches the Attr it replaces before calling us:
            // that one keeps its old value.
            if (frame.page_group.attribute_lookup.get(.{ .list = self, .name = e._name_ptr })) |attr| {
                if (attr._element != null) {
                    attr._value = .wrap(e.value());
                }
            }
        } else {
            if (result.normalized.len > max_name_len) {
                return error.InvalidCharacterError;
            }
            try self.ensureUnusedCapacity(1, owner);
            entry = &self._entries[self._len];
            entry.* = .init(
                try canonicalizeName(result.normalized.str(), owner),
                result.namespace,
                try owner.dupeString(value.str()),
            );
            self._len += 1;
        }

        const name = entry.name();
        if (is_id) {
            const parent = element.asNode()._parent orelse {
                return name;
            };
            try owner.addElementId(parent, element, entry.value());
        }
        const attr_name = String.wrap(name);
        const stored = String.wrap(entry.value());
        switch (change) {
            .dom => if (changed) Frame.change.attributeSet(element, attr_name, old_value, stored, owner),
            .layout => Frame.change.inertStyleSet(element, owner),
        }
        // Observers and custom elements still see same-value writes.
        owner.attributeChange(element, attr_name, stored, old_value);
        return name;
    }

    // Optimized for cloning. We know the names are already normalized and
    // unique. We know the Element is detached (and thus, don't need to check
    // for `id`).
    pub fn cloneFrom(self: *List, other: *const List, frame: *Frame) !void {
        try self.ensureTotalCapacity(self._len + other._len, frame);
        // names are page-canonical and values immutable + page_arena-owned: share them
        @memcpy(self._entries[self._len..][0..other._len], other.entries());
        self._len += other._len;
    }

    // not efficient, won't be called often (if ever!)
    pub fn putAttribute(self: *List, attribute: *Attribute, element: *Element, frame: *Frame) !?*Attribute {
        // we expect our caller to make sure this is true
        if (comptime lp.IS_DEBUG) {
            std.debug.assert(attribute._element == null);
        }

        const entry = self.findEntryNS(attribute._namespace, attribute.getLocalName()) orelse
            self.getEntryWithNormalizedName(attribute._name);
        const existing_attribute = if (entry) |e| try self.getOrCreateAttribute(e, element, frame) else null;
        if (existing_attribute) |ea| {
            // Per DOM "replace an attribute": one handle-attribute-changes call
            // with (old, new), not a remove-then-add that would fire two
            // attributeChanged reactions. Detach the old wrapper; put() updates
            // the entry in place and fires the single reaction.
            ea._element = null;
        }

        const name = try self.putNS(attribute._namespace, attribute._name, attribute._value, element, frame);
        // Its entry's name: when it replaces one with another prefix, that
        // one's qualified name stays.
        attribute._name = .wrap(name);
        attribute._element = element;
        attribute.asNode()._owner = element.asNode()._owner;
        const page = frame.page;
        try page.group.attribute_lookup.put(page.arena, .{ .list = self, .name = name.ptr }, attribute);
        return existing_attribute;
    }

    // An Attr's node document follows its element's: re-own the ones handed out
    pub fn adopt(self: *const List, owner: u32, frame: *const Frame) void {
        const lookup = &frame.page_group.attribute_lookup;
        if (lookup.count() == 0) {
            return;
        }
        for (self.entries()) |*entry| {
            if (lookup.get(.{ .list = self, .name = entry._name_ptr })) |attr| {
                attr.asNode()._owner = owner;
            }
        }
    }

    // called form our parser, names already lower-cased
    /// Whether the attribute was added.
    pub fn putNew(self: *List, namespace: Namespace, name: []const u8, value: []const u8, frame: *Frame) !bool {
        if (try self.getEntry(.wrap(name), frame) != null) {
            // When parsing, if there are duplicate names, it isn't valid, and
            // the first is kept
            return false;
        }
        const len = self._len;
        if (len == max_cap or name.len > max_name_len or value.len > std.math.maxInt(u32)) {
            // Bad input. Drop rather than fail the parse
            return false;
        }

        try self.ensureUnusedCapacity(1, frame);
        self._entries[len] = .init(
            try canonicalizeName(name, frame),
            namespace,
            try frame.dupeString(value),
        );
        self._len = len + 1;
        return true;
    }

    pub fn delete(self: *List, name: String, element: *Element, frame: *Frame) !void {
        const result = try self.getEntryAndNormalizedName(name, frame);
        const entry = result.entry orelse return;
        return self._delete(entry, result.normalized, element, frame);
    }

    pub fn deleteSafe(self: *List, name: String, element: *Element, frame: *Frame) void {
        const entry = self.getEntryWithNormalizedName(name) orelse return;
        self._delete(entry, name, element, frame);
    }

    pub fn deleteNS(self: *List, namespace: ?[]const u8, local_name: []const u8, element: *Element, frame: *Frame) void {
        const entry = self.getEntryNS(namespace, local_name, frame) orelse return;
        self._delete(entry, .wrap(entry.name()), element, frame);
    }

    fn _delete(self: *List, entry: *Entry, normalized: String, element: *Element, frame: *Frame) void {
        const owner = element.ownerFrame(frame) orelse frame;
        const is_id = shouldAddToIdMap(normalized, element);
        const old_value = entry.value();
        const name = entry.name();

        if (is_id) {
            owner.removeElementId(element, old_value);
        }

        // remove this BEFORE triggering anything, incase that re-enters delete
        // or some other callback.
        if (frame.page_group.attribute_lookup.fetchRemove(.{ .list = self, .name = entry._name_ptr })) |kv| {
            // The attribute can still be alive
            kv.value._element = null;
        }
        const index = (@intFromPtr(entry) - @intFromPtr(self._entries)) / @sizeOf(Entry);
        const list_entries = self._entries[0..self._len];
        std.mem.copyForwards(Entry, list_entries[index .. list_entries.len - 1], list_entries[index + 1 ..]);
        self._len -= 1;

        Frame.change.attributeRemoved(element, .wrap(name), .wrap(old_value), owner);
        owner.attributeRemove(element, .wrap(name), .wrap(old_value));
    }

    pub fn getNames(self: *const List, allocator: Allocator) ![][]const u8 {
        var arr: std.ArrayList([]const u8) = .empty;
        try arr.ensureTotalCapacityPrecise(allocator, self._len);
        for (self.entries()) |*e| {
            arr.appendAssumeCapacity(e.name());
        }
        return arr.items;
    }

    pub fn ensureTotalCapacity(self: *List, count: usize, frame: *Frame) !void {
        const cap: u15 = @intCast(@min(count, max_cap));
        return self.setCapacity(cap, frame);
    }

    fn ensureUnusedCapacity(self: *List, extra: u16, frame: *Frame) !void {
        const needed = @as(u32, self._len) + extra;
        if (needed <= self._bits.cap) {
            return;
        }
        if (needed > max_cap) {
            return error.OutOfMemory;
        }
        // Lists are sized exactly at creation; dynamic additions are rare and
        // small, so grow slowly.
        return self.setCapacity(@intCast(@min(@max(needed, @as(u32, self._bits.cap) + 2), max_cap)), frame);
    }

    fn setCapacity(self: *List, new_cap: u15, frame: *Frame) !void {
        if (new_cap <= self._bits.cap) {
            return;
        }
        if (self._bits.cap == 0) {
            self._entries = (try frame.page_arena.alloc(Entry, new_cap)).ptr;
        } else {
            self._entries = (try frame.page_arena.realloc(self._entries[0..self._bits.cap], new_cap)).ptr;
        }
        self._bits.cap = new_cap;
    }

    fn getEntry(self: *const List, name: String, frame: *Frame) !?*Entry {
        const result = try self.getEntryAndNormalizedName(name, frame);
        return result.entry;
    }

    // Dangerous, the returned normalized name can live in frame.local_arena,
    // so it's only valid until that's reset.
    const NormalizeAndEntry = struct {
        entry: ?*Entry,
        normalized: String,
        // for a new entry
        namespace: Namespace = .none,
    };
    fn getEntryAndNormalizedName(self: *const List, name: String, frame: *Frame) !NormalizeAndEntry {
        const normalized =
            if (self._bits.normalize) try normalizeNameForLookup(name, frame) else name;

        return .{
            .normalized = normalized,
            .entry = self.getEntryWithNormalizedName(normalized),
        };
    }

    fn getEntryWithNormalizedName(self: *const List, name: String) ?*Entry {
        const name_str = name.str();
        StyleManager.fill_check.attributeRead(name_str);
        for (self._entries[0..self._len]) |*e| {
            if (std.mem.eql(u8, e.name(), name_str)) {
                return e;
            }
        }
        return null;
    }

    fn getEntryNS(self: *const List, namespace: ?[]const u8, local_name: []const u8, frame: *const Frame) ?*Entry {
        return self.findEntryNS(Namespace.find(namespace, frame) orelse return null, local_name);
    }

    fn findEntryNS(self: *const List, namespace: Namespace, local_name: []const u8) ?*Entry {
        for (self._entries[0..self._len]) |*e| {
            if (e._name_bits.namespace == namespace and std.mem.eql(u8, e.localName(), local_name)) {
                return e;
            }
        }
        return null;
    }

    fn getEntryWithInternedName(self: *const List, comptime name: []const u8) ?*Entry {
        const static = comptime String.intern(name) orelse
            @compileError("not an interned attribute name: " ++ name);
        StyleManager.fill_check.attributeRead(name);

        for (self._entries[0..self._len]) |*e| {
            if (e._name_ptr == static.ptr) {
                return e;
            }
            // The invariant above rests on identical string literals sharing
            // one address, which is a compiler detail rather than a language
            // guarantee. If it ever stops holding the compare just misses, so
            // trip here instead of returning a silent null.
            if (comptime lp.IS_DEBUG) {
                std.debug.assert(std.mem.eql(u8, e.name(), name) == false);
            }
        }
        return null;
    }

    // Two []const u8 would be 32 bytes. Packed like this, it's 24.
    pub const Entry = struct {
        _name_ptr: [*]const u8,
        _value_ptr: [*]const u8,
        _name_bits: NameBits,
        _value_len: u32,

        // An attribute name is never close to 4GB, so the namespace fits in the
        // same 4 bytes. The length comes first: reading it is a single mask.
        const NameBits = packed struct(u32) {
            len: u20,
            namespace: Namespace,
        };

        fn init(canonical_name: []const u8, namespace: Namespace, value_: []const u8) Entry {
            return .{
                ._name_ptr = canonical_name.ptr,
                ._value_ptr = value_.ptr,
                ._name_bits = .{ .len = @intCast(canonical_name.len), .namespace = namespace },
                ._value_len = @intCast(value_.len),
            };
        }

        pub fn name(self: *const Entry) []const u8 {
            return self._name_ptr[0..self._name_bits.len];
        }

        pub fn localName(self: *const Entry) []const u8 {
            return Attribute.localName(self.name(), self._name_bits.namespace);
        }

        pub fn value(self: *const Entry) []const u8 {
            return self._value_ptr[0..self._value_len];
        }

        fn setValue(self: *Entry, value_: []const u8) void {
            self._value_ptr = value_.ptr;
            self._value_len = @intCast(value_.len);
        }

        /// Returns true if 2 entries are equal. Names can't be compared by
        /// pointer alone: the entries can belong to different frames.
        pub fn eql(self: *const Entry, other: *const Entry) bool {
            if (self._name_bits.namespace != other._name_bits.namespace) {
                return false;
            }
            if (self._name_ptr != other._name_ptr and !std.mem.eql(u8, self.localName(), other.localName())) {
                return false;
            }
            return std.mem.eql(u8, self.value(), other.value());
        }

        pub fn format(self: *const Entry, writer: *std.Io.Writer) !void {
            return formatAttribute(self.name(), self.value(), writer);
        }

        fn toAttribute(self: *const Entry, element: *Element, frame: *Frame) !*Attribute {
            return frame._factory.node(element.getDocument(frame), Attribute{
                ._element = element,
                // The entry's bytes outlive the entry itself, so the
                // Attribute can wrap them without duping.
                ._name = .wrap(self.name()),
                ._value = .wrap(self.value()),
                ._namespace = self._name_bits.namespace,
            });
        }
    };
};

fn shouldAddToIdMap(normalized_name: String, element: *Element) bool {
    if (!normalized_name.eql(comptime .wrap("id"))) {
        return false;
    }

    const node = element.asNode();
    // Shadow tree elements are always added to their shadow root's map
    if (node.isInShadowTree()) {
        return true;
    }
    // Document tree elements only when connected
    return node.isConnected();
}

// names and things that would break serialization aren't allowed.
const invalid_name_chars = "\x00\t\n\x0C\r />=";

pub fn validateAttributeName(name: String) !void {
    const name_str = name.str();

    if (name_str.len == 0) {
        return error.InvalidCharacterError;
    }

    if (std.mem.findAny(u8, name_str, invalid_name_chars) != null) {
        return error.InvalidCharacterError;
    }
}

// Every stored entry name either comes from the static String.intern or from
// the page's attribute_names. Beyond avoiding extra dupes/allocations, this
// gives a stable pointer for the page's lifetime, which List.LookupKey
// relies on for identity.
fn canonicalizeName(name: []const u8, frame: *Frame) ![]const u8 {
    if (String.intern(name)) |static| {
        return static;
    }
    const page = frame.page;
    const gop = try page.group.attribute_names.getOrPut(page.arena, name);
    if (!gop.found_existing) {
        gop.key_ptr.* = try page.arena.dupe(u8, name);
    }
    return gop.key_ptr.*;
}

fn normalizeNameForLookup(name: String, frame: *Frame) !String {
    if (!needsLowerCasing(name.str())) {
        return name;
    }
    const normalized = try std.ascii.allocLowerString(frame.local_arena, name.str());
    return .wrap(normalized);
}

pub fn needsLowerCasing(name: []const u8) bool {
    var remaining = name;
    if (comptime std.simd.suggestVectorLength(u8)) |vector_len| {
        const V = @Vector(vector_len, u8);
        while (remaining.len > vector_len) {
            const chunk: V = remaining[0..vector_len].*;
            // 'A'...'Z' wrap to 0...25, every other byte to 26 or more
            if (@reduce(.Min, chunk -% @as(V, @splat('A'))) < 26) {
                return true;
            }
            remaining = remaining[vector_len..];
        }
    }

    for (remaining) |b| {
        if (std.ascii.isUpper(b)) {
            return true;
        }
    }
    return false;
}

pub fn normalizeNameForLookupAlloc(allocator: Allocator, name: String) !String {
    const normalized = try std.ascii.allocLowerString(allocator, name.str());
    return .wrap(normalized);
}

pub const NamedNodeMap = struct {
    // Whenever the NamedNodeMap creates an Attribute, it needs to provide the
    // "ownerElement". The attribute list is the element's.
    _element: *Element,

    fn list(self: *const NamedNodeMap) *List {
        return &self._element._attributes;
    }

    pub fn length(self: *const NamedNodeMap) u32 {
        return self.list()._len;
    }

    pub fn getAtIndex(self: *const NamedNodeMap, index: usize, frame: *Frame) !?*Attribute {
        const l = self.list();
        if (index >= l._len) {
            return null;
        }
        return l.getOrCreateAttribute(&l._entries[index], self._element, frame);
    }

    pub fn getByName(self: *const NamedNodeMap, name: String, frame: *Frame) !?*Attribute {
        return self.list().getAttribute(name, self._element, frame);
    }

    fn getByNameNS(self: *const NamedNodeMap, namespace: ?[]const u8, local_name: String, frame: *Frame) !?*Attribute {
        return self.list().getAttributeNS(namespace, local_name.str(), self._element, frame);
    }

    pub fn set(self: *const NamedNodeMap, attribute: *Attribute, frame: *Frame) !?*Attribute {
        return self._element.setAttributeNode(attribute, frame);
    }

    fn removeByName(self: *const NamedNodeMap, name: String, frame: *Frame) !?*Attribute {
        // this 2-step process (get then delete) isn't efficient. But we don't
        // expect this to be called often, and this lets us keep delete straightforward.
        const attr = (try self.getByName(name, frame)) orelse return null;
        try self.list().delete(name, self._element, frame);
        return attr;
    }

    fn removeByNameNS(self: *const NamedNodeMap, namespace: ?[]const u8, local_name: String, frame: *Frame) !?*Attribute {
        const attr = (try self.getByNameNS(namespace, local_name, frame)) orelse return null;
        self.list().deleteNS(namespace, local_name.str(), self._element, frame);
        return attr;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(NamedNodeMap);

        pub const Meta = struct {
            pub const name = "NamedNodeMap";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const length = bridge.accessor(NamedNodeMap.length, null, .{});
        pub const @"[int]" = bridge.indexed(NamedNodeMap.getAtIndex, struct {
            fn wrap(self: *const NamedNodeMap, frame: *Frame) !js.Array {
                const len = self.length();
                var arr = frame.js.local.?.newArray(len);
                for (0..len) |i| {
                    _ = try arr.set(@intCast(i), i, .{});
                }
                return arr;
            }
        }.wrap, .{ .null_as_undefined = true });

        pub const @"[str]" = bridge.namedIndexed(NamedNodeMap.getByName, null, null, struct {
            fn wrap(self: *const NamedNodeMap, frame: *Frame) !js.Array {
                const names = try self.list().getNames(frame.local_arena);
                var arr = frame.js.local.?.newArray(@intCast(names.len));
                for (names, 0..) |name, i| {
                    _ = try arr.set(@intCast(i), name, .{});
                }
                return arr;
            }
        }.wrap, struct {
            fn wrap(self: *const NamedNodeMap, name: String, frame: *Frame) !u32 {
                if ((try self.list().get(name, frame)) != null) {
                    // Named properties are [LegacyUnenumerableNamedProperties]
                    return js.v8.DontEnum;
                }
                return error.NotHandled;
            }
        }.wrap, .{ .null_as_undefined = true });

        pub const getNamedItem = bridge.function(NamedNodeMap.getByName, .{});
        pub const getNamedItemNS = bridge.function(NamedNodeMap.getByNameNS, .{});
        pub const setNamedItem = bridge.function(NamedNodeMap.set, .{ .ce_reactions = true });
        pub const setNamedItemNS = bridge.function(NamedNodeMap.set, .{ .ce_reactions = true });
        pub const removeNamedItem = bridge.function(NamedNodeMap.removeByName, .{ .ce_reactions = true });
        pub const removeNamedItemNS = bridge.function(NamedNodeMap.removeByNameNS, .{ .ce_reactions = true });
        pub const item = bridge.function(_item, .{});
        fn _item(self: *const NamedNodeMap, index: u32, frame: *Frame) !?*Attribute {
            return self.getAtIndex(index, frame);
        }
        pub const array_iterator = bridge.arrayIterator(.{ .iterable = false });
    };
};

pub fn formatAttribute(name: []const u8, value: []const u8, writer: *std.Io.Writer) !void {
    try writer.writeAll(name);

    // Boolean attributes with empty values are serialized without a value

    if (value.len == 0 and boolean_attributes_lookup.has(name)) {
        return;
    }

    try writer.writeByte('=');
    if (value.len == 0) {
        return writer.writeAll("\"\"");
    }

    try writer.writeByte('"');
    const offset = std.mem.findAny(u8, value, "&\"<>\xc2") orelse {
        try writer.writeAll(value);
        return writer.writeByte('"');
    };

    try writeEscapedAttributeValue(value, offset, writer);
    return writer.writeByte('"');
}

const boolean_attributes = [_][]const u8{
    "checked",
    "disabled",
    "required",
    "readonly",
    "multiple",
    "selected",
    "autofocus",
    "autoplay",
    "controls",
    "loop",
    "muted",
    "hidden",
    "async",
    "defer",
    "novalidate",
    "formnovalidate",
    "ismap",
    "reversed",
    "default",
    "open",
};

const boolean_attributes_lookup = std.StaticStringMap(void).initComptime(blk: {
    var entries: [boolean_attributes.len]struct { []const u8, void } = undefined;
    for (boolean_attributes, 0..) |attr, i| {
        entries[i] = .{ attr, {} };
    }
    break :blk entries;
});

fn writeEscapedAttributeValue(value: []const u8, first_offset: usize, writer: *std.Io.Writer) !void {
    var remaining = value;
    var next: ?usize = first_offset;
    while (next) |offset| : (next = std.mem.findAny(u8, remaining, "&\"<>\xc2")) {
        try writer.writeAll(remaining[0..offset]);
        const escaped: []const u8 = switch (remaining[offset]) {
            '&' => "&amp;",
            '"' => "&quot;",
            '<' => "&lt;",
            '>' => "&gt;",
            0xC2 => {
                // non breaking space (U+00A0, C2 A0 in UTF-8)
                if (remaining.len > offset + 1 and remaining[offset + 1] == 0xA0) {
                    try writer.writeAll("&nbsp;");
                    remaining = remaining[offset + 2 ..];
                } else {
                    try writer.writeByte(0xC2);
                    remaining = remaining[offset + 1 ..];
                }
                continue;
            },
            else => unreachable,
        };
        try writer.writeAll(escaped);
        remaining = remaining[offset + 1 ..];
    }

    if (remaining.len > 0) {
        try writer.writeAll(remaining);
    }
}

const testing = @import("../../../testing.zig");
test "Attribute: needsLowerCasing" {
    try testing.expectEqual(false, needsLowerCasing(""));
    try testing.expectEqual(false, needsLowerCasing("data-x"));
    try testing.expectEqual(true, needsLowerCasing("data-X"));

    // longer than any vector: '@' and '[' sit just outside 'A'...'Z'
    const long = "access-control-allow-origin-0123456789-@[`{-access-control-allow-origin";
    try testing.expectEqual(false, needsLowerCasing(long));
    try testing.expectEqual(true, needsLowerCasing("A" ++ long));
    try testing.expectEqual(true, needsLowerCasing(long ++ "Z"));
    try testing.expectEqual(true, needsLowerCasing(long[0..20] ++ "M" ++ long[20..]));
}
