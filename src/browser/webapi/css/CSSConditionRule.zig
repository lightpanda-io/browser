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
const Factory = @import("../../Factory.zig");
const Parser = @import("../../css/Parser.zig");

const CSSRule = @import("CSSRule.zig");
const CSSMediaRule = @import("CSSMediaRule.zig");
const CSSSupportsRule = @import("CSSSupportsRule.zig");
const CSSGroupingRule = @import("CSSGroupingRule.zig");

const CSSConditionRule = @This();

pub const Proto = CSSGroupingRule;

pub const Type = enum(u8) {
    media,
    supports,
};

_type: Type,
_proto_canary: if (lp.IS_DEBUG) *CSSGroupingRule else void = undefined,

pub fn Subtype(comptime tag: Type) type {
    return switch (tag) {
        .media => CSSMediaRule,
        .supports => CSSSupportsRule,
    };
}

fn tagOf(comptime T: type) Type {
    if (T == CSSMediaRule) {
        return .media;
    }
    if (T == CSSSupportsRule) {
        return .supports;
    }
    @compileError(@typeName(T) ++ " is not a CSSConditionRule subtype");
}

pub fn subtype(self: *const CSSConditionRule, comptime T: type) *T {
    const offset = comptime Factory.chainOffsetOf(T, T) - Factory.chainOffsetOf(T, CSSConditionRule);
    const sub: *T = @ptrFromInt(@intFromPtr(self) + offset);
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(Factory.protoOf(sub) == self);
    }
    return sub;
}

pub fn is(self: *const CSSConditionRule, comptime T: type) ?*T {
    if (self._type != comptime tagOf(T)) {
        return null;
    }
    return self.subtype(T);
}

pub fn asCSSRule(self: *CSSConditionRule) *CSSRule {
    return Factory.protoOf(self).asCSSRule();
}

pub fn getConditionText(self: *CSSConditionRule) []const u8 {
    return Parser.atRulePrelude(self.asCSSRule().entry().text());
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CSSConditionRule);

    pub const Meta = struct {
        pub const name = "CSSConditionRule";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const conditionText = bridge.accessor(CSSConditionRule.getConditionText, null, .{});
};
