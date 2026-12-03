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
const RuleStore = @import("../../css/RuleStore.zig");

const CSSRule = @import("CSSRule.zig");
const CSSRuleList = @import("CSSRuleList.zig");

/// An `@media` rule: the CSSGroupingRule face (cssRules, insertRule,
/// deleteRule) over the entry's child store.
const CSSMediaRule = @This();

pub const Proto = CSSRule;

_rules: ?*CSSRuleList = null,
_proto_canary: if (lp.IS_DEBUG) *CSSRule else void = undefined,

pub fn init(store: *RuleStore, id: u32, hint: u32, frame: *Frame) !*CSSMediaRule {
    return frame._factory.chained(.{
        CSSRule{ ._type = .media, ._store = store, ._id = id, ._hint = hint },
        CSSMediaRule{},
    });
}

pub fn asCSSRule(self: *CSSMediaRule) *CSSRule {
    return Factory.protoOf(self);
}

/// The rule's child store, created on first use: an empty `@media` keeps none.
fn childrenStore(self: *CSSMediaRule, frame: *Frame) !*RuleStore {
    const rule = self.asCSSRule();
    const entry = rule.entry();
    if (entry._children) |children| {
        return children;
    }
    const children = try RuleStore.init(frame.page.recycling, rule._store._sheet);
    children._detached = rule._store._detached;
    entry._children = children;
    return children;
}

fn getCssRules(self: *CSSMediaRule, frame: *Frame) !*CSSRuleList {
    if (self._rules) |rules| {
        return rules;
    }
    const rules = try CSSRuleList.init(try self.childrenStore(frame), frame);
    self._rules = rules;
    return rules;
}

fn insertRule(self: *CSSMediaRule, rule: []const u8, maybe_index: ?u32, frame: *Frame) !u32 {
    const store = try self.childrenStore(frame);
    return self.asCSSRule()._store._sheet.insertRuleInto(store, rule, maybe_index orelse 0, frame);
}

fn deleteRule(self: *CSSMediaRule, index: u32, frame: *Frame) !void {
    const store = try self.childrenStore(frame);
    return self.asCSSRule()._store._sheet.removeRuleAt(store, index, frame);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CSSMediaRule);

    pub const Meta = struct {
        pub const name = "CSSMediaRule";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const cssRules = bridge.accessor(CSSMediaRule.getCssRules, null, .{});
    pub const insertRule = bridge.function(CSSMediaRule.insertRule, .{});
    pub const deleteRule = bridge.function(CSSMediaRule.deleteRule, .{});
};

const testing = @import("../../../testing.zig");

test "WebApi: CSSMediaRule" {
    testing.silenceLog(&.{.js});
    try testing.htmlRunner("css/media_rule.html", .{});
}
