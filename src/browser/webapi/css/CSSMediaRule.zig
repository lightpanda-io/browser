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
const MediaList = @import("MediaList.zig");
const CSSGroupingRule = @import("CSSGroupingRule.zig");
const CSSConditionRule = @import("CSSConditionRule.zig");

const CSSMediaRule = @This();

pub const Proto = CSSConditionRule;

_proto_canary: if (lp.IS_DEBUG) *CSSConditionRule else void = undefined,

pub fn init(store: *RuleStore, id: u32, hint: u32, frame: *Frame) !*CSSMediaRule {
    return frame._factory.chained(.{
        CSSRule{ ._type = .grouping, ._store = store, ._id = id, ._hint = hint },
        CSSGroupingRule{ ._type = .condition },
        CSSConditionRule{ ._type = .media },
        CSSMediaRule{},
    });
}

pub fn asCSSRule(self: *CSSMediaRule) *CSSRule {
    return Factory.protoOf(self).asCSSRule();
}

// [SameObject]: the bridge caches it on the rule's wrapper
fn getMedia(self: *CSSMediaRule, frame: *Frame) !js.NoIdentity(MediaList) {
    return .wrap(try frame._factory.create(MediaList{ ._rule = self }));
}

// [PutForwards=mediaText], which is [LegacyNullToEmptyString]
fn setMedia(self: *CSSMediaRule, value: js.Value, frame: *Frame) !void {
    const text = if (value.isNull()) "" else try value.toZig([]const u8);
    return MediaList.setText(self, text, frame);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CSSMediaRule);

    pub const Meta = struct {
        pub const name = "CSSMediaRule";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const media = bridge.accessor(CSSMediaRule.getMedia, CSSMediaRule.setMedia, .{ .cache = .{ .internal = 1 } });
};

const testing = @import("../../../testing.zig");
test "WebApi: CSSMediaRule" {
    try testing.htmlRunner("css/media_rule.html", .{});
}
