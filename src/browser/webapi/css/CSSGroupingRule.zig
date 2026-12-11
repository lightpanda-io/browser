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

const CSSRule = @import("CSSRule.zig");
const CSSRuleList = @import("CSSRuleList.zig");
const CSSConditionRule = @import("CSSConditionRule.zig");
const CSSLayerBlockRule = @import("CSSLayerBlockRule.zig");

/// A rule that holds rules: @media, @supports, @layer. Its rules are the store's
/// children of its entry.
const CSSGroupingRule = @This();

pub const Proto = CSSRule;

pub const Type = enum(u8) {
    condition,
    layer_block,
};

_type: Type,
_proto_canary: if (lp.IS_DEBUG) *CSSRule else void = undefined,

pub fn Subtype(comptime tag: Type) type {
    return switch (tag) {
        .condition => CSSConditionRule,
        .layer_block => CSSLayerBlockRule,
    };
}

fn tagOf(comptime T: type) Type {
    if (T == CSSConditionRule) {
        return .condition;
    }
    if (T == CSSLayerBlockRule) {
        return .layer_block;
    }
    @compileError(@typeName(T) ++ " is not a CSSGroupingRule subtype");
}

pub fn subtype(self: *const CSSGroupingRule, comptime T: type) *T {
    const offset = comptime Factory.chainOffsetOf(T, T) - Factory.chainOffsetOf(T, CSSGroupingRule);
    const sub: *T = @ptrFromInt(@intFromPtr(self) + offset);
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(Factory.protoOf(sub) == self);
    }
    return sub;
}

pub fn is(self: *const CSSGroupingRule, comptime T: type) ?*T {
    if (self._type != comptime tagOf(T)) {
        return null;
    }
    return self.subtype(T);
}

pub fn asCSSRule(self: *CSSGroupingRule) *CSSRule {
    return Factory.protoOf(self);
}

fn getCssRules(self: *CSSGroupingRule, frame: *Frame) !js.NoIdentity(CSSRuleList) {
    return self.asCSSRule().childList(frame);
}

fn insertRule(self: *CSSGroupingRule, rule: []const u8, maybe_index: ?u32, frame: *Frame) !u32 {
    return self.asCSSRule().insertChildRule(rule, maybe_index, frame);
}

fn deleteRule(self: *CSSGroupingRule, index: u32, frame: *Frame) !void {
    return self.asCSSRule().deleteChildRule(index, frame);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CSSGroupingRule);

    pub const Meta = struct {
        pub const name = "CSSGroupingRule";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const cssRules = bridge.accessor(CSSGroupingRule.getCssRules, null, .{ .cache = .{ .private = "css_rules" } });
    pub const insertRule = bridge.function(CSSGroupingRule.insertRule, .{});
    pub const deleteRule = bridge.function(CSSGroupingRule.deleteRule, .{});
};
