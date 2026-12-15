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
const lp = @import("lightpanda");
const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const Factory = @import("../../Factory.zig");

const RuleStore = @import("../../css/RuleStore.zig");
const properties = @import("../../css/properties.zig");
const StyleManager = @import("../../StyleManager.zig");

const GenericRule = @import("GenericRule.zig");
const CSSRuleList = @import("CSSRuleList.zig");
const CSSStyleRule = @import("CSSStyleRule.zig");
const CSSStyleSheet = @import("CSSStyleSheet.zig");
const CSSGroupingRule = @import("CSSGroupingRule.zig");
const CSSStyleDeclaration = @import("CSSStyleDeclaration.zig");

/// A view of one entry in a RuleStore. The sheet keeps one view per rule
/// (see CSSStyleSheet.ruleView), so a rule read twice is the same object.
const CSSRule = @This();

pub const Type = enum(u8) {
    style,
    generic,
    grouping,
};

_type: Type,
_id: u32,

// The rule's position in `_store` when last seen: inserts and deletes shift it.
_hint: u32,

// Either the sheet's `_store`, a rule's nested one, or `_detached_store`.
_store: *RuleStore,

pub fn Subtype(comptime tag: Type) type {
    return switch (tag) {
        .style => CSSStyleRule,
        .generic => GenericRule,
        .grouping => CSSGroupingRule,
    };
}

fn tagOf(comptime T: type) Type {
    if (T == CSSStyleRule) {
        return .style;
    }
    if (T == GenericRule) {
        return .generic;
    }
    if (T == CSSGroupingRule) {
        return .grouping;
    }
    @compileError(@typeName(T) ++ " is not a CSSRule subtype");
}

// Takes a const rule but returns a mutable subtype; see Node.subtype.
pub fn subtype(self: *const CSSRule, comptime T: type) *T {
    const offset = comptime Factory.chainOffsetOf(T, T) - Factory.chainOffsetOf(T, CSSRule);
    const sub: *T = @ptrFromInt(@intFromPtr(self) + offset);
    if (comptime lp.IS_DEBUG) {
        // The arithmetic rides on the factory allocating the chain in one
        // block; the _proto_canary back pointer checks it.
        std.debug.assert(Factory.protoOf(sub) == self);
    }
    return sub;
}

pub fn is(self: *const CSSRule, comptime T: type) ?*T {
    if (self._type != comptime tagOf(T)) {
        return null;
    }
    return self.subtype(T);
}

pub fn as(self: *const CSSRule, comptime T: type) *T {
    return self.is(T).?;
}

/// The rule's entry. Only valid until the list next changes.
pub fn entry(self: *CSSRule) *RuleStore.Entry {
    const index = self._store.indexOf(self._id, self._hint).?;
    self._hint = index;
    return &self._store.entries()[index];
}

pub fn changed(self: *const CSSRule, frame: *Frame) void {
    if (self._store._detached) {
        // removed from the sheet. Not in any cascade
        return;
    }
    self._store._sheet.rulesModified(frame);
}

/// The rule's declaration of `id` changed through rule.style.
pub fn declarationChanged(self: *const CSSRule, id: properties.Id, frame: *Frame) void {
    if (StyleManager.readsDeclaration(id) == false and frame._session.experimental_features.computedstyle == false) {
        // Nothing the cascade answers depends on it
        return;
    }
    self.changed(frame);
}

pub fn getType(self: *CSSRule) u16 {
    return self.entry()._kind.ruleType();
}

pub fn getCssText(self: *CSSRule, frame: *Frame) ![]const u8 {
    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    try writeCssText(self.entry(), &buf, frame);
    return buf.written();
}

fn writeCssText(rule: *const RuleStore.Entry, buf: *std.Io.Writer.Allocating, frame: *Frame) std.Io.Writer.Error!void {
    const children = rule._children orelse {
        if (rule._kind == .style) {
            return writeStyleRule(rule, buf, frame);
        }
        // kept as written
        return buf.writer.writeAll(rule.text());
    };
    if (rule._kind == .style and children.entries().len == 0) {
        return writeStyleRule(rule, buf, frame);
    }
    // A grouping rule, or a style rule with nested rules. As Chrome writes
    // it: one child a line, not re-indented.
    try buf.writer.print("{s} {{\n", .{rule.text()});
    if (rule._block.length() > 0) {
        // Nested in a style rule, its declarations are that rule's
        try buf.writer.writeAll("  ");
        try CSSStyleDeclaration.formatBlock(&rule._block, &buf.writer, frame);
        try buf.writer.writeByte('\n');
    }
    for (children.entries()) |*child| {
        try buf.writer.writeAll("  ");
        try writeCssText(child, buf, frame);
        try buf.writer.writeByte('\n');
    }
    try buf.writer.writeByte('}');
}

// A style rule without nested rules: one line.
fn writeStyleRule(rule: *const RuleStore.Entry, buf: *std.Io.Writer.Allocating, frame: *Frame) !void {
    try buf.writer.print("{s} {{ ", .{rule.text()});
    if (rule._block.length() > 0) {
        try CSSStyleDeclaration.formatBlock(&rule._block, &buf.writer, frame);
        try buf.writer.writeByte(' ');
    }
    try buf.writer.writeByte('}');
}

fn getParentRule(self: *const CSSRule) ?*CSSRule {
    // null once removed (the rule sits in the sheet's detached store)
    return self._store._owner;
}

/// The rules nested in this one. Either a grouping rule's, or a style rule's (CSS nesting).
pub fn childStore(self: *CSSRule, frame: *Frame) !*RuleStore {
    const own = self.entry();
    // A style rule's is only created when something is nested in it
    const store = own._children orelse blk: {
        const store = try RuleStore.init(frame.page_group.recycling, self._store._sheet, self._store._depth + 1);
        store._detached = self._store._detached;
        own._children = store;
        break :blk store;
    };
    store._owner = self;
    return store;
}

/// cssRules of a rule that holds rules. [SameObject]: the bridge caches it on
/// the rule's wrapper, so this runs once per wrapper.
pub fn childList(self: *CSSRule, frame: *Frame) !js.NoIdentity(CSSRuleList) {
    return .wrap(try CSSRuleList.init(try self.childStore(frame), frame));
}

pub fn insertChildRule(self: *CSSRule, rule: []const u8, maybe_index: ?u32, frame: *Frame) !u32 {
    const store = try self.childStore(frame);
    return store._sheet.insertChildRule(store, rule, maybe_index orelse 0, frame);
}

pub fn deleteChildRule(self: *CSSRule, index: u32, frame: *Frame) !void {
    // Not childStore: a style rule with nothing nested in it would get a store
    // (and readsRule would count it as nesting from then on)
    const store = self.entry()._children orelse return error.IndexSizeError;
    return store._sheet.deleteChildRule(store, index, frame);
}

fn getParentStyleSheet(self: *const CSSRule) ?*CSSStyleSheet {
    if (self._store._detached) {
        return null;
    }
    return self._store._sheet;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CSSRule);

    pub const Meta = struct {
        pub const name = "CSSRule";
        pub var class_id: bridge.ClassId = undefined;
    };

    // Spec rule-type constants. Wrapped with `bridge.property(.template)` so
    // they're exposed on the JS-side `CSSRule` constructor (e.g.
    // `CSSRule.KEYFRAMES_RULE === 7`). Without the wrapping these are plain
    // Zig declarations that never reach JS, and code reading them gets
    // `undefined`.
    pub const STYLE_RULE = bridge.property(1, .{ .template = true });
    pub const CHARSET_RULE = bridge.property(2, .{ .template = true });
    pub const IMPORT_RULE = bridge.property(3, .{ .template = true });
    pub const MEDIA_RULE = bridge.property(4, .{ .template = true });
    pub const FONT_FACE_RULE = bridge.property(5, .{ .template = true });
    pub const PAGE_RULE = bridge.property(6, .{ .template = true });
    pub const KEYFRAMES_RULE = bridge.property(7, .{ .template = true });
    pub const KEYFRAME_RULE = bridge.property(8, .{ .template = true });
    pub const MARGIN_RULE = bridge.property(9, .{ .template = true });
    pub const NAMESPACE_RULE = bridge.property(10, .{ .template = true });
    pub const COUNTER_STYLE_RULE = bridge.property(11, .{ .template = true });
    pub const SUPPORTS_RULE = bridge.property(12, .{ .template = true });
    pub const DOCUMENT_RULE = bridge.property(13, .{ .template = true });
    pub const FONT_FEATURE_VALUES_RULE = bridge.property(14, .{ .template = true });
    pub const VIEWPORT_RULE = bridge.property(15, .{ .template = true });
    pub const REGION_STYLE_RULE = bridge.property(16, .{ .template = true });

    pub const @"type" = bridge.accessor(CSSRule.getType, null, .{});
    pub const cssText = bridge.accessor(CSSRule.getCssText, null, .{});
    pub const parentRule = bridge.accessor(CSSRule.getParentRule, null, .{});
    pub const parentStyleSheet = bridge.accessor(CSSRule.getParentStyleSheet, null, .{});
};
