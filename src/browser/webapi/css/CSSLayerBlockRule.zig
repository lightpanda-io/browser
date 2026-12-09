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

const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const Factory = @import("../../Factory.zig");
const Parser = @import("../../css/Parser.zig");
const RuleStore = @import("../../css/RuleStore.zig");

const CSSRule = @import("CSSRule.zig");
const CSSGroupingRule = @import("CSSGroupingRule.zig");

/// An @layer block: `@layer name { ... }`, or an anonymous one, `@layer { ... }`.
/// (The statement form, `@layer a, b;`, holds no rules: it stays a generic rule.)
const CSSLayerBlockRule = @This();

pub const Proto = CSSGroupingRule;

_proto_canary: if (lp.IS_DEBUG) *CSSGroupingRule else void = undefined,

pub fn init(store: *RuleStore, id: u32, hint: u32, frame: *Frame) !*CSSLayerBlockRule {
    return frame._factory.chained(.{
        CSSRule{ ._type = .grouping, ._store = store, ._id = id, ._hint = hint },
        CSSGroupingRule{ ._type = .layer_block },
        CSSLayerBlockRule{},
    });
}

pub fn asCSSRule(self: *CSSLayerBlockRule) *CSSRule {
    return Factory.protoOf(self).asCSSRule();
}

/// The layer's name, "" for an anonymous layer.
fn getName(self: *CSSLayerBlockRule) []const u8 {
    return Parser.atRulePrelude(self.asCSSRule().entry().text());
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CSSLayerBlockRule);

    pub const Meta = struct {
        pub const name = "CSSLayerBlockRule";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const name = bridge.accessor(CSSLayerBlockRule.getName, null, .{});
};

const testing = @import("../../../testing.zig");
test "WebApi: CSSLayerBlockRule" {
    try testing.htmlRunner("css/layer_block_rule.html", .{});
}
