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

const js = @import("../../../js/js.zig");
const Frame = @import("../../../Frame.zig");
const Factory = @import("../../../Factory.zig");

const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");
const CSSStyleSheet = @import("../../css/CSSStyleSheet.zig");
const StyleSheetList = @import("../../css/StyleSheetList.zig");
const DOMTokenList = @import("../../collections.zig").DOMTokenList;

const HtmlElement = @import("../Html.zig");

const String = lp.String;
const Link = @This();

pub const Proto = HtmlElement;
_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,
// Cached CSSStyleSheet for an external `rel=stylesheet` once
// `Frame.loadExternalStylesheet` has registered it. Re-fetches (href
// mutated on a connected link) reuse this sheet via `replaceSync` so the
// old rules are dropped instead of accumulating in `document.styleSheets`.
// Mirrors `Style._sheet`.
_sheet: ?*CSSStyleSheet = null,
// Bumped each time the link is (re)processed or disconnected. A queued
// load/error from an earlier pass no longer matches and is dropped.
_generation: u32 = 0,
_processed_rel: []const u8 = "",

pub fn asHtml(self: *Link) *HtmlElement {
    return Factory.protoOf(self);
}
pub fn asElement(self: *Link) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asConstElement(self: *const Link) *const Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Link) *Node {
    return self.asElement().asNode();
}

pub fn getHref(self: *Link, frame: *Frame) ![]const u8 {
    const element = self.asElement();
    const href = element.getAttributeInterned("href") orelse return "";
    return element.asNode().resolveURLReflect(href, frame, .{});
}

pub fn setHref(self: *Link, value: []const u8, frame: *Frame) !void {
    const element = self.asElement();
    try element.setAttributeSafe(comptime .wrap("href"), .wrap(value), frame);
}

fn getRel(self: *Link) []const u8 {
    return self.asElement().getAttributeInterned("rel") orelse return "";
}

fn setRel(self: *Link, value: []const u8, frame: *Frame) !void {
    try self.asElement().setAttributeSafe(comptime .wrap("rel"), .wrap(value), frame);
}

pub fn getMedia(self: *Link) []const u8 {
    return self.asElement().getAttributeInterned("media") orelse return "";
}

pub fn setMedia(self: *Link, value: []const u8, frame: *Frame) !void {
    return self.asElement().setAttributeSafe(comptime .wrap("media"), .wrap(value), frame);
}

pub fn getSheet(self: *Link) ?*CSSStyleSheet {
    if (!self.asNode().isConnected()) {
        return null;
    }
    return self._sheet;
}

pub fn getDisabled(self: *const Link) bool {
    return self.asConstElement().hasAttributeInterned("disabled");
}

fn setDisabled(self: *Link, disabled: bool, frame: *Frame) !void {
    if (disabled) {
        try self.asElement().setAttributeSafe(comptime .wrap("disabled"), .wrap(""), frame);
    } else {
        try self.asElement().removeAttribute(comptime .wrap("disabled"), frame);
    }
    if (self._sheet) |sheet| {
        sheet.setDisabled(disabled, frame);
    }
}

fn getSizes(self: *Link, frame: *Frame) !?*DOMTokenList {
    const element = self.asElement();
    if (element._namespace != .html) {
        return null;
    }
    return element.getTokenList(.sizes, frame);
}

fn setSizes(self: *Link, value: String, frame: *Frame) !void {
    const list = try self.getSizes(frame) orelse return;
    try list.setValue(value, frame);
}

pub fn getRelList(self: *Link, frame: *Frame) !?*DOMTokenList {
    const element = self.asElement();
    // relList is only valid for HTML <link> elements, not SVG or MathML
    if (element._namespace != .html) {
        return null;
    }
    return element.getRelList(frame);
}

fn setRelList(self: *Link, value: String, frame: *Frame) !void {
    const list = try self.getRelList(frame) orelse return;
    try list.setValue(value, frame);
}

pub fn linkAddedCallback(self: *Link, frame: *Frame) !void {
    self._generation +%= 1;
    // if we're planning on navigating to another frame, don't trigger load event.
    if (frame.isGoingAway()) {
        return;
    }

    const element = self.asElement();
    self._processed_rel = element.getAttributeInterned("rel") orelse "";

    // A document without a browsing context (DOMParser et al.) loads nothing.
    if (element.getDocument(frame)._frame == null) {
        return;
    }

    const href = element.getAttributeInterned("href") orelse return;
    if (href.len == 0) {
        return;
    }

    const rel = element.getAttributeInterned("rel") orelse return;

    // Opt-in fetch for `rel="stylesheet"` — drives `frame.loadExternalStylesheet`,
    // which fires the load/error event itself.
    if (isStylesheet(rel)) {
        return frame.loadExternalStylesheet(self, href);
    }

    if (std.mem.eql(u8, rel, "preload")) {
        const as = element.getAttributeSafe(comptime .wrap("as")) orelse "";
        if (std.ascii.eqlIgnoreCase(as, "script")) {
            if (Frame.preload.scriptHint(frame, self.asHtml(), href)) {
                // load/error fires when the fetch settles
                return;
            }
        }
        // synthetic load, fires next tick
        return frame.queueLoad(self.asHtml());
    }

    if (std.mem.eql(u8, rel, "modulepreload")) {
        // "as" defaults to script in this case
        const as = element.getAttributeSafe(comptime .wrap("as")) orelse "";
        if (as.len == 0 or std.ascii.eqlIgnoreCase(as, "script")) {
            if (Frame.preload.moduleHint(frame, self.asHtml(), href)) {
                // load/error fires when the fetch settles
                return;
            }
        }
        // synthetic load, fires next tick
        return frame.queueLoad(self.asHtml());
    }
}

// `rel` is a set of case-insensitive keywords: VitePress writes
// `rel="preload stylesheet"`. An alternate style sheet is not applied.
fn isStylesheet(rel: []const u8) bool {
    return hasRelKeyword(rel, "stylesheet") and !hasRelKeyword(rel, "alternate");
}

pub fn hasRelKeyword(rel: []const u8, keyword: []const u8) bool {
    // HTML whitespace: unlike std.ascii.whitespace, no vertical tab
    var it = std.mem.tokenizeAny(u8, rel, "\t\n\x0C\r ");
    while (it.next()) |k| {
        if (std.ascii.eqlIgnoreCase(k, keyword)) {
            return true;
        }
    }
    return false;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Link);

    pub const Meta = struct {
        pub const name = "HTMLLinkElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    const reflect = Element.Reflect(Link);

    pub const as = reflect.enumerated("as", &.{ "fetch", "audio", "document", "embed", "font", "image", "manifest", "object", "report", "script", "sharedworker", "style", "track", "video", "worker", "xslt" }, .{});
    pub const rel = bridge.accessor(Link.getRel, Link.setRel, .{ .ce_reactions = true });
    pub const media = bridge.accessor(Link.getMedia, Link.setMedia, .{ .ce_reactions = true });
    pub const href = bridge.accessor(Link.getHref, Link.setHref, .{ .ce_reactions = true });
    pub const crossOrigin = reflect.enumerated("crossorigin", &.{ "anonymous", "use-credentials" }, .{ .missing = null, .nullable = true, .invalid = "anonymous" });
    pub const referrerPolicy = reflect.referrerPolicy();
    pub const charset = reflect.string("charset");
    pub const hreflang = reflect.string("hreflang");
    pub const integrity = reflect.string("integrity");
    pub const @"type" = reflect.string("type");
    pub const rev = reflect.string("rev");
    pub const target = reflect.string("target");
    pub const relList = bridge.accessor(Link.getRelList, Link.setRelList, .{ .null_as_undefined = true, .ce_reactions = true });
    pub const sizes = bridge.accessor(Link.getSizes, Link.setSizes, .{ .null_as_undefined = true, .ce_reactions = true });
    pub const disabled = bridge.accessor(Link.getDisabled, Link.setDisabled, .{ .ce_reactions = true });
    pub const sheet = bridge.accessor(Link.getSheet, null, .{});
};

// Parser-created <link> elements are void (no closing tag) so they never
// reach `Frame.nodeComplete`. Mirror `Image.Build.created` so static head
// links in HTML go through `linkAddedCallback` at element-create time,
// with attributes already populated by `populateElementAttributes`.
pub const Build = struct {
    pub fn attributeChange(element: *Element, name: String, value: String, frame: *Frame) !void {
        const link = element.as(Link);
        if (name.eql(comptime .wrap("media"))) {
            // regardless of the media, the sheet stays loaded, the media only
            // decides if its rules apply.
            if (link._sheet) |sheet| {
                sheet.rulesModified(frame);
            }
            return;
        }
        if (name.eql(comptime .wrap("disabled"))) {
            if (link._sheet) |sheet| {
                sheet.setDisabled(element.hasAttributeInterned("disabled"), frame);
            }
            return;
        }
        const is_rel = name.eql(comptime .wrap("rel"));
        if (!is_rel and !name.eql(comptime .wrap("href"))) return;
        if (is_rel and !isStylesheet(value.str())) {
            if (link._sheet) |sheet| {
                link._sheet = null;
                if (try StyleSheetList.forNode(element.asNode(), frame)) |sheets| {
                    sheets.remove(sheet);
                }
                sheet.rulesModified(frame);
            }
        }
        if (is_rel and std.mem.eql(u8, value.str(), link._processed_rel)) return;
        if (element.asNode().isConnected()) {
            try link.linkAddedCallback(element.ownerFrame(frame) orelse return);
        }
    }

    pub fn attributeRemove(element: *Element, name: String, frame: *Frame) !void {
        try attributeChange(element, name, .wrap(""), frame);
    }

    pub fn disconnected(element: *Element, _: *Frame) !void {
        element.as(Link)._generation +%= 1;
    }

    // A moved link keeps its sheet. That sheet takes the link's new position.
    pub fn connected(element: *Element, frame: *Frame) !void {
        const sheet = element.as(Link)._sheet orelse return;
        const sheets = try StyleSheetList.forNode(element.asNode(), frame) orelse return;
        try sheets.reposition(sheet, frame);
        sheet.rulesModified(frame);
    }

    pub fn created(node: *Node, frame: *Frame) !void {
        const self = node.as(Link);
        return self.linkAddedCallback(frame);
    }
};

const testing = @import("../../../../testing.zig");
test "WebApi: HTML.Link" {
    try testing.htmlRunner("element/html/link.html", .{});
}

test "WebApi: HTML.Link external stylesheet" {
    testing.silenceLog(&.{.http});
    try testing.htmlRunner("css/external_stylesheet.html", .{ .load_resources = .{ .stylesheet = true } });
}

test "WebApi: HTML.Link stylesheet prescan" {
    try testing.htmlRunner("css/stylesheet_prescan.html", .{ .load_resources = .{ .stylesheet = true } });
}

test "WebApi: HTML.Link stylesheet rel keywords" {
    try testing.htmlRunner("css/stylesheet_rel.html", .{ .load_resources = .{ .stylesheet = true } });
}

test "WebApi: HTML.Link external stylesheet charset" {
    try testing.htmlRunner("css/stylesheet_charset.html", .{ .load_resources = .{ .stylesheet = true } });
}

test "WebApi: HTML.Link stylesheet media" {
    try testing.htmlRunner("css/stylesheet_media.html", .{ .load_resources = .{ .stylesheet = true } });
}

test "WebApi: HTML.Link external stylesheet event ordering" {
    testing.silenceLog(&.{.http});
    try testing.htmlRunner("css/stylesheet_event_order.html", .{ .load_resources = .{ .stylesheet = true } });
}

// Regression: a synchronous external-stylesheet fetch must not strand the
// completion of an in-flight <script defer> (held back by the blocking-
// request gate during the sync window). Otherwise the deferred-script queue
// never drains and the document is stuck at readyState "loading".
test "WebApi: HTML.Link deferred script then external stylesheet" {
    testing.silenceLog(&.{.http});
    try testing.htmlRunner("css/deferred_script_then_stylesheet.html", .{ .load_resources = .{ .stylesheet = true } });
}
