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

// Node creation for a frame: the createElementNS comptime tag dispatch and its
// element-building helpers, plus the Text/Comment/CDATASection/ProcessingInstruction
// factories and XML Name validation. Nodes are created for a Document.

const std = @import("std");
const lp = @import("lightpanda");

const JS = @import("../js/js.zig");
const Frame = @import("../Frame.zig");
const Parser = @import("../parser/Parser.zig");

const Node = @import("../webapi/Node.zig");
const CData = @import("../webapi/CData.zig");
const Element = @import("../webapi/Element.zig");
const CustomElementDefinition = @import("../webapi/CustomElementDefinition.zig");

const log = lp.log;
const String = lp.String;
const IFrame = Element.Html.IFrame;

pub fn createElementNS(document: *const Node.Document, namespace: Element.Namespace, name: []const u8, attribute_iterator: anytype) !*Node {
    const from_parser = @TypeOf(attribute_iterator) == Parser.AttributeIterator or @TypeOf(attribute_iterator) == Parser.RebuiltAttributes;
    const from_clone = @TypeOf(attribute_iterator) == *Element.Attribute.List or @TypeOf(attribute_iterator) == *const Element.Attribute.List;
    const frame = frameOf(document);

    switch (namespace) {
        .html => {
            switch (name.len) {
                1 => switch (name[0]) {
                    'p' => return createHtmlElementT(
                        document,
                        Element.Html.Paragraph,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    'a' => return createHtmlElementT(
                        document,
                        Element.Html.Anchor,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    'b' => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("b"), ._tag = .b },
                    ),
                    'i' => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("i"), ._tag = .i },
                    ),
                    'q' => return createHtmlElementT(
                        document,
                        Element.Html.Quote,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("q"), ._tag = .q },
                    ),
                    's' => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("s"), ._tag = .s },
                    ),
                    'u' => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("u"), ._tag = .u },
                    ),
                    else => {},
                },
                2 => switch (@as(u16, @bitCast(name[0..2].*))) {
                    asUint("br") => return createHtmlElementT(
                        document,
                        Element.Html.BR,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("ol") => return createHtmlElementT(
                        document,
                        Element.Html.OL,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("ul") => return createHtmlElementT(
                        document,
                        Element.Html.UL,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("li") => return createHtmlElementT(
                        document,
                        Element.Html.LI,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("h1") => return createHtmlElementT(
                        document,
                        Element.Html.Heading,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("h1"), ._tag = .h1 },
                    ),
                    asUint("h2") => return createHtmlElementT(
                        document,
                        Element.Html.Heading,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("h2"), ._tag = .h2 },
                    ),
                    asUint("h3") => return createHtmlElementT(
                        document,
                        Element.Html.Heading,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("h3"), ._tag = .h3 },
                    ),
                    asUint("h4") => return createHtmlElementT(
                        document,
                        Element.Html.Heading,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("h4"), ._tag = .h4 },
                    ),
                    asUint("h5") => return createHtmlElementT(
                        document,
                        Element.Html.Heading,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("h5"), ._tag = .h5 },
                    ),
                    asUint("h6") => return createHtmlElementT(
                        document,
                        Element.Html.Heading,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("h6"), ._tag = .h6 },
                    ),
                    asUint("hr") => return createHtmlElementT(
                        document,
                        Element.Html.HR,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("em") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("em"), ._tag = .em },
                    ),
                    asUint("dd") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("dd"), ._tag = .dd },
                    ),
                    asUint("dl") => return createHtmlElementT(
                        document,
                        Element.Html.DList,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("dt") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("dt"), ._tag = .dt },
                    ),
                    asUint("td") => return createHtmlElementT(
                        document,
                        Element.Html.TableCell,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("td"), ._tag = .td },
                    ),
                    asUint("th") => return createHtmlElementT(
                        document,
                        Element.Html.TableCell,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("th"), ._tag = .th },
                    ),
                    asUint("tr") => return createHtmlElementT(
                        document,
                        Element.Html.TableRow,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("rb") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("rb"), ._tag = .rb },
                    ),
                    asUint("rp") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("rp"), ._tag = .rp },
                    ),
                    asUint("rt") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("rt"), ._tag = .rt },
                    ),
                    asUint("tt") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("tt"), ._tag = .tt },
                    ),
                    else => {},
                },
                3 => switch (@as(u24, @bitCast(name[0..3].*))) {
                    asUint("div") => return createHtmlElementT(
                        document,
                        Element.Html.Div,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("img") => return createHtmlElementT(
                        document,
                        Element.Html.Image,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("nav") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("nav"), ._tag = .nav },
                    ),
                    asUint("del") => return createHtmlElementT(
                        document,
                        Element.Html.Mod,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("del"), ._tag = .del },
                    ),
                    asUint("ins") => return createHtmlElementT(
                        document,
                        Element.Html.Mod,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("ins"), ._tag = .ins },
                    ),
                    asUint("col") => return createHtmlElementT(
                        document,
                        Element.Html.TableCol,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("col"), ._tag = .col },
                    ),
                    asUint("dir") => return createHtmlElementT(
                        document,
                        Element.Html.Directory,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("map") => return createHtmlElementT(
                        document,
                        Element.Html.Map,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("pre") => return createHtmlElementT(
                        document,
                        Element.Html.Pre,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("sub") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("sub"), ._tag = .sub },
                    ),
                    asUint("sup") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("sup"), ._tag = .sup },
                    ),
                    asUint("dfn") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("dfn"), ._tag = .dfn },
                    ),
                    asUint("bdi") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("bdi"), ._tag = .bdi },
                    ),
                    asUint("bdo") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("bdo"), ._tag = .bdo },
                    ),
                    asUint("big") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("big"), ._tag = .big },
                    ),
                    asUint("kbd") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("kbd"), ._tag = .kbd },
                    ),
                    asUint("rtc") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("rtc"), ._tag = .rtc },
                    ),
                    asUint("var") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("var"), ._tag = .@"var" },
                    ),
                    asUint("wbr") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("wbr"), ._tag = .wbr },
                    ),
                    else => {},
                },
                4 => switch (@as(u32, @bitCast(name[0..4].*))) {
                    asUint("span") => return createHtmlElementT(
                        document,
                        Element.Html.Span,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("meta") => return createHtmlElementT(
                        document,
                        Element.Html.Meta,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("link") => return createHtmlElementT(
                        document,
                        Element.Html.Link,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("slot") => return createHtmlElementT(
                        document,
                        Element.Html.Slot,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("html") => return createHtmlElementT(
                        document,
                        Element.Html.Html,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("head") => {
                        // Inject user-provided scripts.
                        if (document._frame) |realm| {
                            const inject_scripts = realm._session.inject_scripts;
                            const should_inject_scripts = from_parser and realm._parse_mode == .document and inject_scripts.len > 0;

                            if (should_inject_scripts) {
                                var ls: JS.Local.Scope = undefined;
                                realm.js.localScope(&ls);
                                defer ls.deinit();

                                for (inject_scripts) |inject_script| {
                                    var try_catch: JS.TryCatch = undefined;
                                    try_catch.init(&ls.local);
                                    defer try_catch.deinit();

                                    ls.local.eval(inject_script, "inject_script") catch |err| {
                                        const caught = try_catch.caughtOrError(realm.local_arena, err);
                                        log.err(.app, "inject script error", .{ .err = caught });
                                    };
                                }
                            }
                        }

                        return createHtmlElementT(
                            document,
                            Element.Html.Head,
                            namespace,
                            attribute_iterator,
                            .{},
                        );
                    },
                    asUint("body") => return createHtmlElementT(
                        document,
                        Element.Html.Body,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("form") => return createHtmlElementT(
                        document,
                        Element.Html.Form,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("main") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("main"), ._tag = .main },
                    ),
                    asUint("data") => return createHtmlElementT(
                        document,
                        Element.Html.Data,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("base") => return createHtmlElementT(
                        document,
                        Element.Html.Base,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("menu") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("menu"), ._tag = .menu },
                    ),
                    asUint("area") => return createHtmlElementT(
                        document,
                        Element.Html.Area,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("font") => return createHtmlElementT(
                        document,
                        Element.Html.Font,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("code") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("code"), ._tag = .code },
                    ),
                    asUint("time") => return createHtmlElementT(
                        document,
                        Element.Html.Time,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("abbr") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("abbr"), ._tag = .abbr },
                    ),
                    asUint("cite") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("cite"), ._tag = .cite },
                    ),
                    asUint("mark") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("mark"), ._tag = .mark },
                    ),
                    asUint("nobr") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("nobr"), ._tag = .nobr },
                    ),
                    asUint("ruby") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("ruby"), ._tag = .ruby },
                    ),
                    asUint("samp") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("samp"), ._tag = .samp },
                    ),
                    else => {},
                },
                5 => switch (@as(u40, @bitCast(name[0..5].*))) {
                    asUint("input") => return createHtmlElementT(
                        document,
                        Element.Html.Input,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("style") => return createHtmlElementT(
                        document,
                        Element.Html.Style,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("title") => return createHtmlElementT(
                        document,
                        Element.Html.Title,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("frame") => return createHtmlElementT(
                        document,
                        Element.Html.FrameElement,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("embed") => return createHtmlElementT(
                        document,
                        Element.Html.Embed,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("audio") => return createHtmlMediaElementT(
                        document,
                        Element.Html.Media.Audio,
                        namespace,
                        attribute_iterator,
                    ),
                    asUint("video") => return createHtmlMediaElementT(
                        document,
                        Element.Html.Media.Video,
                        namespace,
                        attribute_iterator,
                    ),
                    asUint("aside") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("aside"), ._tag = .aside },
                    ),
                    asUint("label") => return createHtmlElementT(
                        document,
                        Element.Html.Label,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("meter") => return createHtmlElementT(
                        document,
                        Element.Html.Meter,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("param") => return createHtmlElementT(
                        document,
                        Element.Html.Param,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("table") => return createHtmlElementT(
                        document,
                        Element.Html.Table,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("thead") => return createHtmlElementT(
                        document,
                        Element.Html.TableSection,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("thead"), ._tag = .thead },
                    ),
                    asUint("tbody") => return createHtmlElementT(
                        document,
                        Element.Html.TableSection,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("tbody"), ._tag = .tbody },
                    ),
                    asUint("tfoot") => return createHtmlElementT(
                        document,
                        Element.Html.TableSection,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("tfoot"), ._tag = .tfoot },
                    ),
                    asUint("track") => return createHtmlElementT(
                        document,
                        Element.Html.Track,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("small") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("small"), ._tag = .small },
                    ),
                    else => {},
                },
                6 => switch (@as(u48, @bitCast(name[0..6].*))) {
                    asUint("script") => return createHtmlElementT(
                        document,
                        Element.Html.Script,
                        namespace,
                        attribute_iterator,
                        .{ ._parser_inserted = from_parser, ._force_async = !from_parser },
                    ),
                    asUint("button") => return createHtmlElementT(
                        document,
                        Element.Html.Button,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("canvas") => return createHtmlElementT(
                        document,
                        Element.Html.Canvas,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("dialog") => return createHtmlElementT(
                        document,
                        Element.Html.Dialog,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("legend") => return createHtmlElementT(
                        document,
                        Element.Html.Legend,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("object") => return createHtmlElementT(
                        document,
                        Element.Html.Object,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("output") => return createHtmlElementT(
                        document,
                        Element.Html.Output,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("source") => return createHtmlElementT(
                        document,
                        Element.Html.Source,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("strong") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("strong"), ._tag = .strong },
                    ),
                    asUint("header") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("header"), ._tag = .header },
                    ),
                    asUint("footer") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("footer"), ._tag = .footer },
                    ),
                    asUint("select") => return createHtmlElementT(
                        document,
                        Element.Html.Select,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("option") => return createHtmlElementT(
                        document,
                        Element.Html.Option,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("iframe") => return createHtmlElementT(
                        document,
                        IFrame,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("figure") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("figure"), ._tag = .figure },
                    ),
                    asUint("hgroup") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("hgroup"), ._tag = .hgroup },
                    ),
                    asUint("center") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("center"), ._tag = .center },
                    ),
                    asUint("search") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("search"), ._tag = .search },
                    ),
                    asUint("strike") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("strike"), ._tag = .strike },
                    ),
                    else => {},
                },
                7 => switch (@as(u56, @bitCast(name[0..7].*))) {
                    asUint("section") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("section"), ._tag = .section },
                    ),
                    asUint("article") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("article"), ._tag = .article },
                    ),
                    asUint("details") => return createHtmlElementT(
                        document,
                        Element.Html.Details,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("summary") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("summary"), ._tag = .summary },
                    ),
                    asUint("caption") => return createHtmlElementT(
                        document,
                        Element.Html.TableCaption,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("marquee") => return createHtmlElementT(
                        document,
                        Element.Html.Marquee,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("address") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("address"), ._tag = .address },
                    ),
                    asUint("picture") => return createHtmlElementT(
                        document,
                        Element.Html.Picture,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("acronym") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("acronym"), ._tag = .acronym },
                    ),
                    asUint("noembed") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("noembed"), ._tag = .noembed },
                    ),
                    else => {},
                },
                8 => switch (@as(u64, @bitCast(name[0..8].*))) {
                    asUint("textarea") => return createHtmlElementT(
                        document,
                        Element.Html.TextArea,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("template") => return createHtmlElementT(
                        document,
                        Element.Html.Template,
                        namespace,
                        attribute_iterator,
                        .{ ._content = undefined },
                    ),
                    asUint("colgroup") => return createHtmlElementT(
                        document,
                        Element.Html.TableCol,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("colgroup"), ._tag = .colgroup },
                    ),
                    asUint("fieldset") => return createHtmlElementT(
                        document,
                        Element.Html.FieldSet,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("frameset") => {
                        if (comptime from_parser) {
                            log.debug(.not_implemented, "framset", .{ .note = "<framset>...</frameset> in html is not handled properly" });
                        }
                        return createHtmlElementT(
                            document,
                            Element.Html.FrameSet,
                            namespace,
                            attribute_iterator,
                            .{},
                        );
                    },
                    asUint("optgroup") => return createHtmlElementT(
                        document,
                        Element.Html.OptGroup,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("progress") => return createHtmlElementT(
                        document,
                        Element.Html.Progress,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("datalist") => return createHtmlElementT(
                        document,
                        Element.Html.DataList,
                        namespace,
                        attribute_iterator,
                        .{},
                    ),
                    asUint("noscript") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("noscript"), ._tag = .noscript },
                    ),
                    asUint("basefont") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("basefont"), ._tag = .basefont },
                    ),
                    asUint("noframes") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("noframes"), ._tag = .noframes },
                    ),
                    else => {},
                },
                9 => switch (@as(u72, @bitCast(name[0..9].*))) {
                    asUint("plaintext") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("plaintext"), ._tag = .plaintext },
                    ),
                    else => {},
                },
                10 => switch (@as(u80, @bitCast(name[0..10].*))) {
                    asUint("blockquote") => return createHtmlElementT(
                        document,
                        Element.Html.Quote,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("blockquote"), ._tag = .blockquote },
                    ),
                    asUint("figcaption") => return createHtmlElementT(
                        document,
                        Element.Html.Generic,
                        namespace,
                        attribute_iterator,
                        .{ ._tag_name = comptime .wrap("figcaption"), ._tag = .figcaption },
                    ),
                    else => {},
                },
                else => {},
            }
            const tag_name = try String.init(frame.page_arena, name, .{});

            // Check if this is a custom element (must have hyphen for HTML namespace)
            const has_hyphen = std.mem.findScalar(u8, name, '-') != null;
            if (has_hyphen and namespace == .html) {
                // A document without a browsing context has no registry: its
                // elements stay undefined until inserted into a document that
                // has one.
                const realm = document._frame orelse {
                    return createHtmlElementT(document, Element.Html.Custom, namespace, attribute_iterator, .{
                        ._tag_name = tag_name,
                        ._definition = null,
                    });
                };
                const creation = realm._custom_element_creation;
                const definition = realm.window._custom_elements._definitions.get(name);

                // Fragment-parse context element. It will not be inserted and
                // we should not run the custom element's constructor.
                //
                // Undefined elements are created in the "undefined" state and
                // upgraded later, when a matching definition is registered.
                if (creation == .bare_context or definition == null) {
                    const node = try createHtmlElementT(document, Element.Html.Custom, namespace, attribute_iterator, .{
                        ._tag_name = tag_name,
                        ._definition = definition,
                        ._upgrade_candidate = creation != .bare_context,
                    });
                    if (creation != .bare_context) {
                        try realm._undefined_custom_elements.append(realm.page_arena, node.as(Element).is(Element.Html.Custom).?);
                    }
                    return node;
                }

                if (from_clone or creation == .upgrade) {
                    const node = try createHtmlElementT(document, Element.Html.Custom, namespace, attribute_iterator, .{
                        ._tag_name = tag_name,
                        ._definition = null,
                    });
                    const reactions_frame = if (creation == .upgrade) creation.upgrade else realm;
                    try reactions_frame._ce_reactions.enqueueUpgrade(reactions_frame, node.as(Element).is(Element.Html.Custom).?, definition.?);
                    return node;
                }

                // https://dom.spec.whatwg.org/#concept-create-element, the
                // synchronous branch. super() has to create its own element
                const constructed = constructForToken(realm, definition.?, tag_name, from_parser) catch {
                    // Construction failed, we fallback to  HTMLUnknownElement
                    return createHtmlElementT(document, Element.Html.Unknown, namespace, attribute_iterator, .{
                        ._tag_name = tag_name,
                    });
                };

                // Attributes are applied after construction, so the constructor
                // observes none of them and each one enqueues its reaction.
                try populateElementAttributes(realm, constructed, attribute_iterator);
                for (constructed.attributeEntries()) |*attr| {
                    Element.Html.Custom.enqueueAttributeChangedCallbackOnElement(
                        constructed,
                        .wrap(attr.name()),
                        null, // old_value is null for initial attributes
                        .wrap(attr.value()),
                        null,
                        realm,
                    );
                }

                return constructed.asNode();
            }

            return createHtmlElementT(document, Element.Html.Unknown, namespace, attribute_iterator, .{ ._tag_name = tag_name });
        },
        .svg => {
            const Graphics = Element.Svg.Graphics;
            const Geometry = Graphics.Geometry;
            // SVG tag names are case-sensitive; no lowering before matching.
            switch (name.len) {
                1 => switch (name[0]) {
                    'g' => return createSvgElementT(document, Graphics.G, name, attribute_iterator, .{}),
                    'a' => return createSvgElementT(document, Graphics.A, name, attribute_iterator, .{}),
                    else => {},
                },
                3 => switch (@as(u24, @bitCast(name[0..3].*))) {
                    asUint("svg") => return createSvgElementT(document, Graphics.Svg, name, attribute_iterator, .{}),
                    asUint("use") => return createSvgElementT(document, Graphics.Use, name, attribute_iterator, .{}),
                    else => {},
                },
                4 => switch (@as(u32, @bitCast(name[0..4].*))) {
                    asUint("defs") => return createSvgElementT(document, Graphics.Defs, name, attribute_iterator, .{}),
                    asUint("desc") => return createSvgElementT(document, Element.Svg.Desc, name, attribute_iterator, .{}),
                    asUint("mask") => return createSvgElementT(document, Element.Svg.Mask, name, attribute_iterator, .{}),
                    asUint("rect") => return createSvgElementT(document, Geometry.Rect, name, attribute_iterator, .{}),
                    asUint("stop") => return createSvgElementT(document, Element.Svg.Stop, name, attribute_iterator, .{}),
                    asUint("text") => return createSvgElementT(document, Graphics.TextContent.TextPositioning.Text, name, attribute_iterator, .{}),
                    asUint("line") => return createSvgElementT(document, Geometry.Line, name, attribute_iterator, .{}),
                    asUint("path") => return createSvgElementT(document, Geometry.Path, name, attribute_iterator, .{}),
                    asUint("view") => return createSvgElementT(document, Element.Svg.View, name, attribute_iterator, .{}),
                    else => {},
                },
                5 => switch (@as(u40, @bitCast(name[0..5].*))) {
                    asUint("image") => return createSvgElementT(document, Graphics.Image, name, attribute_iterator, .{}),
                    asUint("title") => return createSvgElementT(document, Element.Svg.Title, name, attribute_iterator, .{}),
                    asUint("tspan") => return createSvgElementT(document, Graphics.TextContent.TextPositioning.TSpan, name, attribute_iterator, .{}),
                    else => {},
                },
                6 => switch (@as(u48, @bitCast(name[0..6].*))) {
                    asUint("circle") => return createSvgElementT(document, Geometry.Circle, name, attribute_iterator, .{}),
                    asUint("marker") => return createSvgElementT(document, Element.Svg.Marker, name, attribute_iterator, .{}),
                    asUint("switch") => return createSvgElementT(document, Graphics.Switch, name, attribute_iterator, .{}),
                    asUint("symbol") => return createSvgElementT(document, Graphics.Symbol, name, attribute_iterator, .{}),
                    else => {},
                },
                7 => switch (@as(u56, @bitCast(name[0..7].*))) {
                    asUint("ellipse") => return createSvgElementT(document, Geometry.Ellipse, name, attribute_iterator, .{}),
                    asUint("pattern") => return createSvgElementT(document, Element.Svg.Pattern, name, attribute_iterator, .{}),
                    asUint("polygon") => return createSvgElementT(document, Geometry.Polygon, name, attribute_iterator, .{}),
                    else => {},
                },
                8 => switch (@as(u64, @bitCast(name[0..8].*))) {
                    asUint("clipPath") => return createSvgElementT(document, Element.Svg.ClipPath, name, attribute_iterator, .{}),
                    asUint("metadata") => return createSvgElementT(document, Element.Svg.Metadata, name, attribute_iterator, .{}),
                    asUint("polyline") => return createSvgElementT(document, Geometry.Polyline, name, attribute_iterator, .{}),
                    asUint("textPath") => return createSvgElementT(document, Graphics.TextContent.TextPath, name, attribute_iterator, .{}),
                    else => {},
                },
                13 => switch (@as(u104, @bitCast(name[0..13].*))) {
                    asUint("foreignObject") => return createSvgElementT(document, Graphics.ForeignObject, name, attribute_iterator, .{}),
                    else => {},
                },
                14 => switch (@as(u112, @bitCast(name[0..14].*))) {
                    asUint("linearGradient") => return createSvgElementT(document, Element.Svg.GradientElement.LinearGradient, name, attribute_iterator, .{}),
                    asUint("radialGradient") => return createSvgElementT(document, Element.Svg.GradientElement.RadialGradient, name, attribute_iterator, .{}),
                    else => {},
                },
                else => {},
            }

            // No local_arena: the parser calls this outside of a JS call, where
            // nothing resets it. A name longer than any Tag can't match one.
            var lower_buf: [max_tag_len]u8 = undefined;
            const tag: Element.Tag = if (name.len > lower_buf.len)
                .unknown
            else
                std.meta.stringToEnum(Element.Tag, std.ascii.lowerString(&lower_buf, name)) orelse .unknown;
            return createSvgElementT(document, Element.Svg.Generic, name, attribute_iterator, .{ ._tag = tag });
        },
        else => {
            const tag_name = try String.init(frame.page_arena, name, .{});
            return createHtmlElementT(document, Element.Html.Unknown, namespace, attribute_iterator, .{ ._tag_name = tag_name });
        },
    }
}

// Runs a custom element constructor for a token being created (parser or
// createElement), and validates the result against the post-conditions.
fn constructForToken(frame: *Frame, definition: *CustomElementDefinition, tag_name: String, comptime from_parser: bool) !*Element {
    // This is a creation, not an upgrade. super() ha to build a new element
    const prev_upgrading = frame._upgrading_element;
    const prev_consumed = frame._upgrading_consumed;
    frame._upgrading_element = null;
    frame._upgrading_consumed = false;
    defer {
        frame._upgrading_element = prev_upgrading;
        frame._upgrading_consumed = prev_consumed;
    }

    var ls: JS.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    if (from_parser) {
        // There are some things custom elements aren't allowed to do
        // when we're parsing.
        frame.document._throw_on_dynamic_markup_insertion_counter += 1;
    }
    defer if (from_parser) {
        frame.document._throw_on_dynamic_markup_insertion_counter -= 1;
    };

    const name = tag_name.str();
    const local = &ls.local;

    var try_catch: JS.TryCatch = undefined;
    try_catch.init(local);
    defer try_catch.deinit();

    const object = ls.toLocal(definition.constructor).newInstanceThrow() catch |err| {
        if (err != error.ExecutionTerminated) {
            log.debug(.js, "custom element constructor", .{ .name = name, .err = err, .type = frame._type, .url = frame.url });
            if (try_catch.thrown()) |thrown| {
                // Spec: report the exception
                frame.window.reportException(thrown) catch {};
            }
        }
        return err;
    };

    const reason: []const u8, const exc: JS.Value = blk: {
        // Validate the result. A result that isn't an HTMLElement is a
        // TypeError; any other violation is a NotSupportedError.
        const node = object.toZig(*Node) catch break :blk .{ "not a node", typeError(local) };
        const element = node.is(Element) orelse break :blk .{ "not an element", typeError(local) };
        if (element._namespace != .html) {
            break :blk .{ "wrong namespace", typeError(local) };
        }
        if (node._parent != null) {
            break :blk .{ "has a parent", notSupportedError(local) };
        }
        if (node.firstChild() != null) {
            break :blk .{ "has children", notSupportedError(local) };
        }
        if (element._attributes.isEmpty() == false) {
            break :blk .{ "has attributes", notSupportedError(local) };
        }
        if (node.ownerDocument(frame) != frame.document) {
            break :blk .{ "wrong document", notSupportedError(local) };
        }
        if (std.mem.eql(u8, element.getTagNameLower(), name) == false) {
            break :blk .{ "wrong local name", notSupportedError(local) };
        }
        return element;
    };

    log.debug(.js, "custom element not usable", .{ .name = name, .reason = reason, .type = frame._type, .url = frame.url });
    frame.window.reportError(exc) catch {};
    return error.CustomElementConstructionFailed;
}

fn typeError(local: *const JS.Local) JS.Value {
    return .{ .local = local, .handle = local.isolate.createTypeError("Invalid custom element constructor return value") };
}

fn notSupportedError(local: *const JS.Local) JS.Value {
    const DOMException = @import("../webapi/DOMException.zig");
    const ex = DOMException.fromError(error.NotSupported).?;
    return local.zigValueToJs(ex, .{}) catch .{ .local = local, .handle = local.isolate.createError("not supported") };
}

fn createHtmlElementT(document: *const Node.Document, comptime E: type, namespace: Element.Namespace, attribute_iterator: anytype, html_element: E) !*Node {
    const frame = frameOf(document);
    const html_element_ptr = try frame._factory.htmlElement(document, html_element);
    const element = html_element_ptr.asElement();
    element._namespace = namespace;
    element._attributes._bits.normalize = namespace == .html;
    try populateElementAttributes(frame, element, attribute_iterator);

    // Check for customized built-in element via "is" attribute. A document
    // without a browsing context has no registry.
    if (document._frame != null) {
        try Element.Html.Custom.initBuiltIn(element, frame);
    }

    const node = element.asNode();
    if (@hasDecl(E, "Build") and @hasDecl(E.Build, "created")) {
        if (comptime (@TypeOf(attribute_iterator) == Parser.AttributeIterator or @TypeOf(attribute_iterator) == Parser.RebuiltAttributes) and @hasDecl(E.Build, "parser_created_on_insert")) {
            // The element wants its parent, it'll do this work when inserted.
            return node;
        }
        @call(.auto, @field(E.Build, "created"), .{ node, frame }) catch |err| {
            log.debug(.frame, "build.created", .{ .tag = node.getNodeName(frame.local_arena), .err = err, .type = frame._type, .url = frame.url });
            return err;
        };
    }
    return node;
}

fn createHtmlMediaElementT(document: *const Node.Document, comptime E: type, namespace: Element.Namespace, attribute_iterator: anytype) !*Node {
    const frame = frameOf(document);
    const media_element = try frame._factory.htmlMediaElement(document, E{});
    const element = media_element.asElement();
    element._namespace = namespace;
    try populateElementAttributes(frame, element, attribute_iterator);
    if (document._frame != null) {
        try Element.Html.Custom.initBuiltIn(element, frame);
    }
    const node = element.asNode();
    try Element.Html.Media.Build.created(node, frame);
    return node;
}

fn createSvgElementT(document: *const Node.Document, comptime E: type, tag_name: []const u8, attribute_iterator: anytype, svg_element: E) !*Node {
    const frame = frameOf(document);
    const svg_element_ptr = try frame._factory.svgElement(document, tag_name, svg_element);
    return initSvgElement(frame, svg_element_ptr.asElement(), attribute_iterator);
}

fn initSvgElement(frame: *Frame, element: *Element, attribute_iterator: anytype) !*Node {
    element._namespace = .svg;
    element._attributes._bits.normalize = false;
    try populateElementAttributes(frame, element, attribute_iterator);
    return element.asNode();
}

// Allocation and scratch for nodes of `document`: its frame's, or the root
// frame of a Page of its group for a document without a browsing context.
// Anything that depends on the browsing context itself goes through
// `document._frame` and is skipped when that is null.
fn frameOf(document: *const Node.Document) *Frame {
    return document._frame orelse &document._page_group.firstPage().frame;
}

fn populateElementAttributes(frame: *Frame, element: *Element, list: anytype) !void {
    if (@TypeOf(list) == *Element.Attribute.List or @TypeOf(list) == *const Element.Attribute.List) {
        // from cloneNode
        try element._attributes.cloneFrom(list, frame);
        element.noteStyleAttribute();
        return noteEventHandlerAttributes(element, frame);
    }

    if (@TypeOf(list) == Parser.RebuiltAttributes) {
        // from the parser, rebuilding an element in another document
        try element._attributes.cloneFrom(list.list, frame);
        element.noteStyleAttribute();
        return noteEventHandlerAttributes(element, frame);
    }

    // from the parser
    if (@TypeOf(list) == @TypeOf(null)) {
        return;
    }
    const count = list.count();
    if (count == 0) {
        return;
    }
    var attributes = &element._attributes;
    try attributes.ensureTotalCapacity(count, frame);
    while (list.next()) |attr| {
        const name = try parserAttributeName(frame, attr.name);
        const namespace: Element.Attribute.Namespace = try .intern(attr.name.ns.slice(), frame);
        _ = try attributes.putNew(namespace, name, attr.value.slice(), frame);
    }
    element.noteStyleAttribute();
    try noteEventHandlerAttributes(element, frame);
}

// Register the on* attribute handlers with the event manager
fn noteEventHandlerAttributes(element: *Element, frame: *Frame) !void {
    const html = element.is(Element.Html) orelse return;
    for (element._attributes.entries()) |*entry| {
        // entry must be by-ref
        try html.eventHandlerAttributeChanged(entry.name(), entry.value(), frame);
    }
}

// Attributes are stored by qualified name, so a prefixed attribute
// (`xlink:href` in foreign content, `xml:id` in XML) must keep its prefix —
// that is what `getAttribute("xlink:href")` and `Attr.name` see in
// browsers. The joined name only has to outlive putNew, which canonicalizes
// it into the frame arena.
fn parserAttributeName(frame: *Frame, qname: Parser.QualName) ![]const u8 {
    const local = qname.local.slice();
    const prefix = (qname.prefix.unwrap() orelse return local).slice();
    if (prefix.len == 0) {
        return local;
    }
    return frame.local_arena.print("{s}:{s}", .{ prefix, local });
}

// Called when `new MyElement()` is invoked directly in JS (not via the
// customElements.define/upgrade path). `new_target` is the constructor
// function that was used with `new`. We find the matching definition in the
// registry by function identity and allocate a detached Custom element with
// the registered tag name.
pub fn constructCustomElement(frame: *Frame, new_target: JS.Function) !*Element {
    const definition = findDefinition(frame, new_target) orelse return error.IllegalConstructor;

    // `class extends HTMLElement`, defined with `{extends: "abbr"}`.
    if (definition.extends) |tag| {
        return createCustomizedBuiltIn(frame, definition, tag, Element.Html.Generic);
    }

    const tag_name = try String.init(frame.page_arena, definition.name, .{});
    const node = try createHtmlElementT(frame.document, Element.Html.Custom, .html, null, .{
        ._tag_name = tag_name,
        ._definition = definition,
    });
    const element = node.as(Element);
    if (definition.form_associated) {
        try element.is(Element.Html.Custom).?.registerFormAssociated(frame);
    }
    return element;
}

// class MyButton extends HTMLButtonElement
// new MyButton() <- this
// (only valid when defined with {extends: "button"})`
// `Interface` is the builtin whose constructor  super() reached.
pub fn constructCustomizedBuiltIn(frame: *Frame, new_target: JS.Function, comptime Interface: type) !*Element {
    const definition = findDefinition(frame, new_target) orelse return error.IllegalConstructor;
    // An autonomous definition has to extend HTMLElement itself.
    const tag = definition.extends orelse return error.TypeError;
    return createCustomizedBuiltIn(frame, definition, tag, Interface);
}

fn findDefinition(frame: *Frame, new_target: JS.Function) ?*CustomElementDefinition {
    var it = frame.window._custom_elements._definitions.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.*.constructor.isEqual(new_target)) {
            return entry.value_ptr.*;
        }
    }
    return null;
}

fn createCustomizedBuiltIn(frame: *Frame, definition: *CustomElementDefinition, tag: Element.Tag, comptime Interface: type) !*Element {
    const node = try createElementNS(frame.document, .html, @tagName(tag), null);
    const element = node.as(Element);
    // `extends` has to name an element of the interface super() reached.
    if (isOwnInterface(element, Interface) == false) {
        return error.TypeError;
    }
    try frame.setCustomizedBuiltInDefinition(element, definition);
    return element;
}

// Whether `Interface` is the element's own interface, not one it inherits.
pub fn isOwnInterface(element: *Element, comptime Interface: type) bool {
    // An interface with subtypes (HTMLMediaElement) is no element's own.
    if (comptime @hasField(Interface, "_type")) {
        return false;
    }
    if (comptime Interface.Proto == Element.Html) {
        return element.is(Interface) != null;
    }
    const parent = element.is(Interface.Proto) orelse return false;
    return parent.is(Interface) != null;
}

pub fn createTextNode(document: *const Node.Document, text: []const u8) !*Node {
    const frame = frameOf(document);
    const cd = try frame._factory.cdataNode(document, .{
        ._type = .text,
        ._data = try frame.dupeSSO(text),
    }, CData.Text{});
    return cd.asNode();
}

pub fn createComment(document: *const Node.Document, text: []const u8) !*Node {
    const frame = frameOf(document);
    const cd = try frame._factory.cdataNode(document, .{
        ._type = .comment,
        ._data = try frame.dupeSSO(text),
    }, CData.Comment{});
    return cd.asNode();
}

pub fn createCDATASection(document: *const Node.Document, data: []const u8) !*Node {
    // Validate that the data doesn't contain "]]>"
    if (std.mem.find(u8, data, "]]>") != null) {
        return error.InvalidCharacterError;
    }

    const frame = frameOf(document);
    const cd = try frame._factory.cdataNode(document, .{
        ._type = .cdata_section,
        ._data = try frame.dupeSSO(data),
    }, CData.CDATASection{});
    return cd.asNode();
}

pub fn createProcessingInstruction(document: *const Node.Document, target: []const u8, data: []const u8) !*Node {
    // Validate neither target nor data contain "?>"
    if (std.mem.find(u8, target, "?>") != null) {
        return error.InvalidCharacterError;
    }
    if (std.mem.find(u8, data, "?>") != null) {
        return error.InvalidCharacterError;
    }

    // Validate target follows XML Name production
    try validateXmlName(target);

    const frame = frameOf(document);
    const owned_target = try frame.dupeString(target);

    const cd = try frame._factory.cdataNode(document, .{
        ._type = .processing_instruction,
        ._data = try frame.dupeSSO(data),
    }, CData.ProcessingInstruction{
        ._target = owned_target,
    });
    return cd.asNode();
}

/// Validate a string against the XML Name production.
/// https://www.w3.org/TR/xml/#NT-Name
fn validateXmlName(name: []const u8) !void {
    if (name.len == 0) return error.InvalidCharacterError;

    var i: usize = 0;

    // First character must be a NameStartChar.
    const first_len = std.unicode.utf8ByteSequenceLength(name[0]) catch
        return error.InvalidCharacterError;
    if (first_len > name.len) return error.InvalidCharacterError;
    const first_cp = std.unicode.utf8Decode(name[0..][0..first_len]) catch
        return error.InvalidCharacterError;
    if (!isXmlNameStartChar(first_cp)) return error.InvalidCharacterError;
    i = first_len;

    // Subsequent characters must be NameChars.
    while (i < name.len) {
        const cp_len = std.unicode.utf8ByteSequenceLength(name[i]) catch
            return error.InvalidCharacterError;
        if (i + cp_len > name.len) return error.InvalidCharacterError;
        const cp = std.unicode.utf8Decode(name[i..][0..cp_len]) catch
            return error.InvalidCharacterError;
        if (!isXmlNameChar(cp)) return error.InvalidCharacterError;
        i += cp_len;
    }
}

fn isXmlNameStartChar(c: u21) bool {
    return c == ':' or
        (c >= 'A' and c <= 'Z') or
        c == '_' or
        (c >= 'a' and c <= 'z') or
        (c >= 0xC0 and c <= 0xD6) or
        (c >= 0xD8 and c <= 0xF6) or
        (c >= 0xF8 and c <= 0x2FF) or
        (c >= 0x370 and c <= 0x37D) or
        (c >= 0x37F and c <= 0x1FFF) or
        (c >= 0x200C and c <= 0x200D) or
        (c >= 0x2070 and c <= 0x218F) or
        (c >= 0x2C00 and c <= 0x2FEF) or
        (c >= 0x3001 and c <= 0xD7FF) or
        (c >= 0xF900 and c <= 0xFDCF) or
        (c >= 0xFDF0 and c <= 0xFFFD) or
        (c >= 0x10000 and c <= 0xEFFFF);
}

fn isXmlNameChar(c: u21) bool {
    return isXmlNameStartChar(c) or
        c == '-' or
        c == '.' or
        (c >= '0' and c <= '9') or
        c == 0xB7 or
        (c >= 0x300 and c <= 0x36F) or
        (c >= 0x203F and c <= 0x2040);
}

const max_tag_len = blk: {
    var max: usize = 0;
    for (std.meta.fieldNames(Element.Tag)) |tag_name| {
        max = @max(max, tag_name.len);
    }
    break :blk max;
};

fn asUint(comptime string: anytype) @Int(
    .unsigned,
    @bitSizeOf(@TypeOf(string.*)) - 8, // (- 8) to exclude sentinel 0
) {
    const byteLength = @sizeOf(@TypeOf(string.*)) - 1;
    const expectedType = *const [byteLength:0]u8;
    if (@TypeOf(string) != expectedType) {
        @compileError("expected : " ++ @typeName(expectedType) ++ ", got: " ++ @typeName(@TypeOf(string)));
    }

    return @bitCast(@as(*const [byteLength]u8, string).*);
}
