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

const js = @import("../../../js/js.zig");
const Frame = @import("../../../Frame.zig");
const Factory = @import("../../../Factory.zig");
const collections = @import("../../collections.zig");

const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");

const HtmlElement = @import("../Html.zig");

const DataList = @This();

pub const Proto = HtmlElement;

_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,

pub fn asElement(self: *DataList) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *DataList) *Node {
    return self.asElement().asNode();
}

// https://html.spec.whatwg.org/multipage/form-elements.html#dom-datalist-options
// An HTMLCollection rooted at the datalist whose filter matches option elements.
fn getOptions(self: *DataList, frame: *Frame) collections.NodeLive(.tag_name_ns) {
    return collections.NodeLive(.tag_name_ns).init(self.asNode(), .{
        .namespace = .html,
        .local_name = comptime .wrap("option"),
    }, frame);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(DataList);

    pub const Meta = struct {
        pub const name = "HTMLDataListElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const options = bridge.accessor(DataList.getOptions, null, .{ .cache = .{ .internal = 1 } });
};

const testing = @import("../../../../testing.zig");
test "WebApi: HTML.DataList" {
    try testing.htmlRunner("element/html/datalist.html", .{});
}
