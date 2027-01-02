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

const js = @import("../js/js.zig");
const dump = @import("../dump.zig");
const Frame = @import("../Frame.zig");
const layout = @import("../layout.zig");
const Factory = @import("../Factory.zig");
const StyleManager = @import("../StyleManager.zig");
const user_input = @import("../frame/user_input.zig");

const Node = @import("Node.zig");
const Window = @import("Window.zig");
const ShadowRoot = @import("ShadowRoot.zig");
const EventTarget = @import("EventTarget.zig");
const collections = @import("collections.zig");
const Sanitizer = @import("Sanitizer.zig");
const global_event_handlers = @import("global_event_handlers.zig");

const Selector = @import("selector/Selector.zig");
const Animation = @import("animation/Animation.zig");
const CSSStyleProperties = @import("css/CSSStyleProperties.zig");

const slotting = @import("element/slotting.zig");
const DOMStringMap = @import("element/DOMStringMap.zig");

pub const DOMRect = @import("DOMRect.zig");
pub const Svg = @import("element/Svg.zig");
pub const Html = @import("element/Html.zig");
pub const Attribute = @import("element/Attribute.zig");
pub const Reflect = @import("element/reflection.zig").Reflect;

const log = lp.log;
const String = lp.String;
const Allocator = std.mem.Allocator;

const Element = @This();

pub const Proto = Node;

pub const DatasetLookup = std.AutoHashMapUnmanaged(*Element, *DOMStringMap);
pub const StyleLookup = std.AutoHashMapUnmanaged(*Element, *CSSStyleProperties);
pub const ComputedStyleLookup = std.AutoHashMapUnmanaged(ComputedStyleKey, *CSSStyleProperties);

pub const ComputedStyleKey = struct {
    element: *Element,
    pseudo: PseudoElement,
};

pub const PseudoElement = enum {
    none,
    before,
    after,
    other,

    pub fn parse(pseudo: []const u8) PseudoElement {
        if (pseudo.len == 0 or pseudo[0] != ':') {
            return .none;
        }
        const name = if (std.mem.startsWith(u8, pseudo, "::")) pseudo[2..] else pseudo[1..];
        if (std.ascii.eqlIgnoreCase(name, "before")) return .before;
        if (std.ascii.eqlIgnoreCase(name, "after")) return .after;
        return .other;
    }
};

pub const ClassListLookup = std.AutoHashMapUnmanaged(*Element, *collections.DOMTokenList);
pub const RelListLookup = std.AutoHashMapUnmanaged(*Element, *collections.DOMTokenList);
pub const PartListLookup = std.AutoHashMapUnmanaged(*Element, *collections.DOMTokenList);
pub const ShadowRootLookup = std.AutoHashMapUnmanaged(*Element, *ShadowRoot);
pub const NamespaceUriLookup = std.AutoHashMapUnmanaged(*Element, []const u8);

pub const ScrollPosition = struct {
    x: u32 = 0,
    y: u32 = 0,
    // Throttle state for the async scroll/scrollend dispatch
    state: enum { scroll, end, done } = .done,
};
pub const ScrollPositionLookup = std.AutoHashMapUnmanaged(*Element, ScrollPosition);

pub const Namespace = enum(u8) {
    html,
    svg,
    mathml,
    xml,
    // We should keep the original value, but don't.  If this becomes important
    // consider storing it in a frame lookup, like `_element_class_lists`, rather
    // that adding a slice directly here (directly in every element).
    unknown,
    null,

    pub fn toUri(self: Namespace) ?[]const u8 {
        return switch (self) {
            .html => "http://www.w3.org/1999/xhtml",
            .svg => "http://www.w3.org/2000/svg",
            .mathml => "http://www.w3.org/1998/Math/MathML",
            .xml => "http://www.w3.org/XML/1998/namespace",
            .unknown => "http://lightpanda.io/unsupported/namespace",
            .null => null,
        };
    }

    pub fn parse(namespace_: ?[]const u8) Namespace {
        const namespace = namespace_ orelse return .null;
        if (namespace.len == 0) {
            return .null;
        }
        if (namespace.len == "http://www.w3.org/1999/xhtml".len) {
            // Common case, avoid the string comparison. Recklessly
            @branchHint(.likely);
            return .html;
        }
        if (std.mem.eql(u8, namespace, "http://www.w3.org/XML/1998/namespace")) {
            return .xml;
        }
        if (std.mem.eql(u8, namespace, "http://www.w3.org/2000/svg")) {
            return .svg;
        }
        if (std.mem.eql(u8, namespace, "http://www.w3.org/1998/Math/MathML")) {
            return .mathml;
        }
        return .unknown;
    }
};

pub const Flags = packed struct(u8) {
    shadow_host: bool = false,
    customized_builtin: bool = false,

    // Prevents nested clicks (which have a specific spec-compliant behavior
    // compared to other events). If this bit can be more useful for something
    // else, a stack in EventManager (for click-specifically) is an alterantive
    // approach
    click_in_progress: bool = false,

    // The element may have inline style: a materialized entry in the frame's
    // _element_styles, or a `style` attribute not yet materialized. Set once,
    // never cleared. A clear bit lets the faux layout skip both the map probe
    // and the attribute scan for the many elements that have neither.
    has_inline_style: bool = false,

    // Created with an "is" value and not upgraded (yet, or ever): not :defined.
    builtin_undefined: bool = false,

    // Its inline style may declare a transform or a translate. Like
    // has_inline_style, set once: few styles do, and every position read asks.
    has_inline_transform: bool = false,

    // Its inline style may declare a border. The same, for every size read.
    has_inline_border: bool = false,

    _unused: u1 = 0,
};

_type: Type,
_namespace: Namespace = .html,
// Presence hints for the frame's element-keyed side tables: a set bit means
// "maybe in the map" (the map stays the authority), a clear bit skips the
// lookup. Turns the per-element map probe in tree walks into a bit test on
// memory the walk already touches. Fits in existing struct padding.
_flags: Flags = .{},
_attributes: Attribute.List = .{},
// Only valid when _type == .html (see Html.embedded_in_proto).
_html: Html = undefined,
// The element's index into the StyleManager records, 0 until claimed
_style_slot: u32 = 0,
// In debug, set so that we can check that we have a proper contiguous block
// of memory for the entire chain (and thus, simple pointer arithmetics will
// work to resolve the proto).
_proto_canary: if (lp.IS_DEBUG) *Node else void = undefined,

pub const Type = enum(u8) {
    html,
    svg,
};

pub fn Subtype(comptime tag: Type) type {
    return switch (tag) {
        .html => Html,
        .svg => Svg,
    };
}

pub fn subtype(self: *const Element, comptime T: type) *T {
    const offset = comptime Factory.chainOffsetOf(T, T) - Factory.chainOffsetOf(T, Element);
    const sub: *T = @ptrFromInt(@intFromPtr(self) + offset);
    if (comptime lp.IS_DEBUG) {
        // This pointer dance only works because the factory allocates the chain
        // in a contiguous block of memory. In debug, we assert this holds via
        // the _proto_canary back pointer.
        std.debug.assert(Factory.protoOf(sub) == self);
    }
    return sub;
}

pub fn is(self: *Element, comptime T: type) ?*T {
    const type_name = @typeName(T);
    switch (self._type) {
        .html => {
            const el = self.subtype(Html);
            if (T == Html) {
                return el;
            }
            if (comptime std.mem.startsWith(u8, type_name, "browser.webapi.element.html.")) {
                return el.is(T);
            }
        },
        .svg => {
            const svg = self.subtype(Svg);
            if (T == Svg) {
                return svg;
            }
            if (comptime std.mem.startsWith(u8, type_name, "browser.webapi.element.svg.")) {
                return svg.is(T);
            }
        },
    }
    return null;
}

pub fn as(self: *Element, comptime T: type) *T {
    return self.is(T).?;
}

pub fn getDocument(self: *Element, frame: *const Frame) *Node.Document {
    return self.asNode().getDocument(frame);
}

pub fn asNode(self: *Element) *Node {
    return Factory.protoOf(self);
}

pub fn asEventTarget(self: *Element) *EventTarget {
    return self.asNode().asEventTarget();
}

// An event handler content attribute (onclick="...") sets the handler to its
// uncompiled source; removing the attribute removes the handler.
pub fn eventHandlerAttributeChanged(self: *Element, name: []const u8, frame: *Frame) !void {
    if (name.len < 3 or name[0] != 'o' or name[1] != 'n') {
        return;
    }
    // The handler keeps this slice, so it has to be the stored value.
    const value = self.getAttributeSafe(.wrap(name));

    // Not getTag(): an SVG element named "body" has the same tag.
    const is_body = self.is(Html.Body) != null or self.is(Html.FrameSet) != null;
    if (is_body and Window.isWindowReflectingHandler(name)) {
        // These belong to the Window (see Window.reflectingHandlerAccessor)
        const owner = self.ownerFrame(frame) orelse return;
        return owner._event_manager.setHandlerSource(owner.window.asEventTarget(), name[2..], value);
    }

    const typ = global_event_handlers.eventType(name) orelse return;
    return frame._event_manager.setHandlerSource(self.asEventTarget(), typ, value);
}

pub fn asConstNode(self: *const Element) *const Node {
    return Factory.protoOf(@constCast(self));
}

pub fn isEqualNode(self: *Element, other: *Element, frame: *Frame) bool {
    if (self._namespace != other._namespace) {
        return false;
    }

    // Custom namespace URIs live in a page lookup, not in the enum.
    if (self._namespace == .unknown and !optionalStringEql(self.getNamespaceUri(frame), other.getNamespaceUri(frame))) {
        return false;
    }

    if (!optionalStringEql(self._prefix(), other._prefix())) {
        return false;
    }

    if (!std.mem.eql(u8, self.getLocalName(), other.getLocalName())) {
        return false;
    }

    if (self._attributes.eql(&other._attributes) == false) {
        return false;
    }

    return self.asNode().isEqualChildren(other.asNode(), frame);
}

fn optionalStringEql(a: ?[]const u8, b: ?[]const u8) bool {
    const av = a orelse return b == null;
    const bv = b orelse return false;
    return std.mem.eql(u8, av, bv);
}

pub fn getTagNameLower(self: *const Element) []const u8 {
    switch (self._type) {
        .html => {
            const he = self.subtype(Html);
            switch (he._type) {
                .custom => {
                    @branchHint(.unlikely);
                    return he.subtype(Html.Custom)._tag_name.str();
                },
                else => return switch (he._type) {
                    .anchor => "a",
                    .area => "area",
                    .base => "base",
                    .body => "body",
                    .br => "br",
                    .button => "button",
                    .canvas => "canvas",
                    .custom => he.subtype(Html.Custom)._tag_name.str(),
                    .data => "data",
                    .datalist => "datalist",
                    .details => "details",
                    .dialog => "dialog",
                    .directory => "dir",
                    .div => "div",
                    .dl => "dl",
                    .embed => "embed",
                    .fieldset => "fieldset",
                    .font => "font",
                    .frame => "frame",
                    .frameset => "frameset",
                    .form => "form",
                    .generic => he.subtype(Html.Generic)._tag_name.str(),
                    .heading => he.subtype(Html.Heading)._tag_name.str(),
                    .head => "head",
                    .html => "html",
                    .hr => "hr",
                    .iframe => "iframe",
                    .img => "img",
                    .input => "input",
                    .label => "label",
                    .legend => "legend",
                    .li => "li",
                    .link => "link",
                    .map => "map",
                    .marquee => "marquee",
                    .media => switch (he.subtype(Html.Media)._type) {
                        .audio => "audio",
                        .video => "video",
                        .generic => "media",
                    },
                    .meta => "meta",
                    .meter => "meter",
                    .mod => he.subtype(Html.Mod)._tag_name.str(),
                    .object => "object",
                    .ol => "ol",
                    .optgroup => "optgroup",
                    .option => "option",
                    .output => "output",
                    .p => "p",
                    .picture => "picture",
                    .param => "param",
                    .pre => "pre",
                    .progress => "progress",
                    .quote => he.subtype(Html.Quote)._tag_name.str(),
                    .script => "script",
                    .select => "select",
                    .slot => "slot",
                    .source => "source",
                    .span => "span",
                    .style => "style",
                    .table => "table",
                    .table_caption => "caption",
                    .table_cell => he.subtype(Html.TableCell)._tag_name.str(),
                    .table_col => he.subtype(Html.TableCol)._tag_name.str(),
                    .table_row => "tr",
                    .table_section => he.subtype(Html.TableSection)._tag_name.str(),
                    .template => "template",
                    .textarea => "textarea",
                    .time => "time",
                    .title => "title",
                    .track => "track",
                    .ul => "ul",
                    .unknown => he.subtype(Html.Unknown)._tag_name.str(),
                },
            }
        },
        .svg => return self.subtype(Svg)._tag_name.str(),
    }
}

pub fn getTagNameSpec(self: *const Element, allocator: Allocator) []const u8 {
    return switch (self._type) {
        .html => blk: {
            const he = self.subtype(Html);
            break :blk switch (he._type) {
                .anchor => "A",
                .area => "AREA",
                .base => "BASE",
                .body => "BODY",
                .br => "BR",
                .button => "BUTTON",
                .canvas => "CANVAS",
                .custom => upperTagName(&he.subtype(Html.Custom)._tag_name, allocator),
                .data => "DATA",
                .datalist => "DATALIST",
                .details => "DETAILS",
                .dialog => "DIALOG",
                .directory => "DIR",
                .div => "DIV",
                .dl => "DL",
                .embed => "EMBED",
                .fieldset => "FIELDSET",
                .font => "FONT",
                .frame => "FRAME",
                .frameset => "FRAMESET",
                .form => "FORM",
                .generic => upperTag(he.subtype(Html.Generic)._tag),
                .heading => upperTag(he.subtype(Html.Heading)._tag),
                .head => "HEAD",
                .html => "HTML",
                .hr => "HR",
                .iframe => "IFRAME",
                .img => "IMG",
                .input => "INPUT",
                .label => "LABEL",
                .legend => "LEGEND",
                .li => "LI",
                .link => "LINK",
                .map => "MAP",
                .marquee => "MARQUEE",
                .meta => "META",
                .media => switch (he.subtype(Html.Media)._type) {
                    .audio => "AUDIO",
                    .video => "VIDEO",
                    .generic => "MEDIA",
                },
                .meter => "METER",
                .mod => upperTag(he.subtype(Html.Mod)._tag),
                .object => "OBJECT",
                .ol => "OL",
                .optgroup => "OPTGROUP",
                .option => "OPTION",
                .output => "OUTPUT",
                .p => "P",
                .picture => "PICTURE",
                .param => "PARAM",
                .pre => "PRE",
                .progress => "PROGRESS",
                .quote => upperTag(he.subtype(Html.Quote)._tag),
                .script => "SCRIPT",
                .select => "SELECT",
                .slot => "SLOT",
                .source => "SOURCE",
                .span => "SPAN",
                .style => "STYLE",
                .table => "TABLE",
                .table_caption => "CAPTION",
                .table_cell => upperTag(he.subtype(Html.TableCell)._tag),
                .table_col => upperTag(he.subtype(Html.TableCol)._tag),
                .table_row => "TR",
                .table_section => upperTag(he.subtype(Html.TableSection)._tag),
                .template => "TEMPLATE",
                .textarea => "TEXTAREA",
                .time => "TIME",
                .title => "TITLE",
                .track => "TRACK",
                .ul => "UL",
                .unknown => switch (self._namespace) {
                    .html => upperTagName(&he.subtype(Html.Unknown)._tag_name, allocator),
                    .svg, .xml, .mathml, .unknown, .null => he.subtype(Html.Unknown)._tag_name.str(),
                },
            };
        },
        .svg => self.subtype(Svg)._tag_name.str(),
    };
}

pub fn getTagNameDump(self: *const Element) []const u8 {
    switch (self._type) {
        .html => return self.getTagNameLower(),
        .svg => return self.subtype(Svg)._tag_name.str(),
    }
}

pub fn getNamespaceURI(self: *const Element) ?[]const u8 {
    return self._namespace.toUri();
}

pub fn getNamespaceUri(self: *Element, frame: *Frame) ?[]const u8 {
    if (self._namespace != .unknown) return self._namespace.toUri();
    return frame.page_group.element_namespace_uris.get(self);
}

pub fn lookupNamespaceURIForElement(self: *Element, prefix: ?[]const u8, frame: *Frame) ?[]const u8 {
    // Hardcoded reserved prefixes
    if (prefix) |p| {
        if (std.mem.eql(u8, p, "xml")) return "http://www.w3.org/XML/1998/namespace";
        if (std.mem.eql(u8, p, "xmlns")) return "http://www.w3.org/2000/xmlns/";
    }

    // Step 1: check element's own namespace/prefix
    if (self.getNamespaceUri(frame)) |ns_uri| {
        const el_prefix = self._prefix();
        const match = if (prefix == null and el_prefix == null)
            true
        else if (prefix != null and el_prefix != null)
            std.mem.eql(u8, prefix.?, el_prefix.?)
        else
            false;
        if (match) return ns_uri;
    }

    // Step 2: search xmlns attributes
    for (self._attributes.entries()) |*entry| {
        if (prefix == null) {
            if (std.mem.eql(u8, entry.name(), "xmlns")) {
                const val = entry.value();
                return if (val.len == 0) null else val;
            }
        } else {
            const name = entry.name();
            if (std.mem.startsWith(u8, name, "xmlns:")) {
                if (std.mem.eql(u8, name["xmlns:".len..], prefix.?)) {
                    const val = entry.value();
                    return if (val.len == 0) null else val;
                }
            }
        }
    }

    // Step 3: recurse to parent element
    const parent = self.asNode().parentElement() orelse return null;
    return parent.lookupNamespaceURIForElement(prefix, frame);
}

// Locate a namespace prefix: the inverse of lookupNamespaceURIForElement.
// Given a namespace URI, find the prefix that declares it.
pub fn lookupPrefixForElement(self: *Element, namespace: []const u8, frame: *Frame) ?[]const u8 {
    // Step 1: element's own namespace/prefix
    if (self.getNamespaceUri(frame)) |ns_uri| {
        if (self._prefix()) |el_prefix| {
            if (std.mem.eql(u8, ns_uri, namespace)) {
                return el_prefix;
            }
        }
    }

    // Step 2: search xmlns: attribute declarations for one whose value is the namespace
    for (self._attributes.entries()) |*entry| {
        const name = entry.name();
        if (std.mem.startsWith(u8, name, "xmlns:") and std.mem.eql(u8, entry.value(), namespace)) {
            return name["xmlns:".len..];
        }
    }

    // Step 3: recurse to parent element
    const parent = self.asNode().parentElement() orelse return null;
    return parent.lookupPrefixForElement(namespace, frame);
}

fn _prefix(self: *const Element) ?[]const u8 {
    const name = self.getTagNameLower();
    if (std.mem.findPos(u8, name, 0, ":")) |pos| {
        return name[0..pos];
    }
    return null;
}

pub fn getLocalName(self: *Element) []const u8 {
    const name = self.getTagNameLower();
    if (std.mem.findPos(u8, name, 0, ":")) |pos| {
        return name[pos + 1 ..];
    }

    return name;
}

// Wrapper methods that delegate to Html implementations
pub fn getInnerText(self: *Element, writer: *std.Io.Writer, frame: *Frame) !void {
    const he = self.is(Html) orelse return error.NotHtmlElement;
    return he.getInnerText(writer, frame);
}

pub fn setInnerText(self: *Element, text: []const u8, frame: *Frame) !void {
    const he = self.is(Html) orelse return error.NotHtmlElement;
    return he.setInnerText(text, frame);
}

pub fn insertAdjacentHTML(
    self: *Element,
    position: []const u8,
    html_or_xml: []const u8,
    frame: *Frame,
) !void {
    const node = self.asNode();

    // The parse context is the node we insert into
    const context_node, _ = try node.findAdjacentNodes(position, .html);
    const context = if (context_node.is(Element)) |el|
        if (el.is(Html.Html) == null) el else null
    else
        null;

    const fragment = (try Node.DocumentFragment.init(node.getDocument(frame), frame)).asNode();
    try Frame.parse.fragment(frame, fragment, html_or_xml, .{ .context = context });

    const target_node, const prev_node = try node.findAdjacentNodes(position, .html);

    var iter = fragment.childrenIterator();
    while (iter.next()) |child_node| {
        _ = try target_node.insertBefore(child_node, prev_node, frame);
    }
}

pub fn requestFullscreen(_: *const Element, frame: *Frame) js.Promise {
    return frame.js.local.?.rejectPromise(.{ .type_error = "Fullscreen is not supported" });
}

pub fn getOuterHTML(self: *Element, writer: *std.Io.Writer, frame: *Frame) !void {
    return dump.deep(self.asNode(), .{ .shadow = .skip }, writer, frame);
}

pub fn setOuterHTML(self: *Element, html: []const u8, frame: *Frame) !void {
    const node = self.asNode();
    const parent = node._parent orelse return;

    // The parent of a documentElement is the Document, which cannot be modified.
    if (parent._type == .document) {
        return error.NoModificationAllowed;
    }

    // Observers of the parent must see a single mutation record replacing
    // this node with the parsed nodes.
    const notify = Frame.observers.hasMutationObservers(frame);
    var added: std.ArrayList(*Node) = .empty;

    var fragment: ?*Node = null;
    if (html.len > 0) {
        const frag = (try Node.DocumentFragment.init(node.getDocument(frame), frame)).asNode();
        // The parent is the parse context (a fragment parent means body).
        try Frame.parse.fragment(frame, frag, html, .{ .context = parent.is(Element) });
        fragment = frag;
    }

    // Parsing (and each insertion below) can synchronously run a custom
    // element constructor that mutates the live tree; per the spec's replace
    // step, a node that is no longer our parent's child cannot be replaced.
    if (node._parent != parent) {
        return error.NotFound;
    }

    // Captured after the parse: a constructor may have reshuffled siblings.
    const previous_sibling = node.previousSibling();
    const next_sibling = node.nextSibling();

    if (fragment) |frag| {
        var it = frag.childrenIterator();
        while (it.next()) |child| {
            if (node._parent != parent) {
                return error.NotFound;
            }
            if (notify) {
                try added.append(frame.call_arena, child);
            }
            frame.removeNode(frag, child, .{ .reconnect_to = parent, .notify_observers = false });
            try frame.insertNodeRelative(parent, child, .{ .before = node }, .{ .notify_observers = false });
        }
    }

    if (node._parent != parent) {
        return error.NotFound;
    }
    frame.removeNode(parent, node, .{ .reconnect_to = null, .notify_observers = false });

    if (notify) {
        const removed = [_]*Node{node};
        Frame.observers.notifyChildListChange(frame, parent, added.items, &removed, previous_sibling, next_sibling);
    }
}

pub fn getInnerHTML(self: *Element, writer: *std.Io.Writer, frame: *Frame) !void {
    return dump.children(self.asNode(), .{ .shadow = .skip }, writer, frame);
}

pub fn getHTML(self: *Element, opts: dump.Opts.Shadow.Declarative, writer: *std.Io.Writer, frame: *Frame) !void {
    return dump.getHTML(self.asNode(), opts, writer, frame);
}

pub fn setInnerHTML(self: *Element, html: []const u8, frame: *Frame) !void {
    const parent = self.asNode();
    return parent.setHTML(html, .{}, frame);
}

pub fn setHTML(self: *Element, html: []const u8, options: ?Sanitizer.Options, frame: *Frame) !void {
    return Sanitizer.setAndFilterHTML(self.htmlTarget(), self, html, options, true, frame);
}

/// allows declarative shadow dom
pub fn setHTMLUnsafe(self: *Element, html: []const u8, options: ?Sanitizer.Options, frame: *Frame) !void {
    return Sanitizer.setAndFilterHTML(self.htmlTarget(), self, html, options, false, frame);
}

fn htmlTarget(self: *Element) *Node {
    if (self.is(Html.Template)) |template| {
        return template.getContent().asNode();
    }
    return self.asNode();
}

pub fn getId(self: *const Element) ?[]const u8 {
    return self.getAttributeInterned("id");
}

pub fn setId(self: *Element, value: []const u8, frame: *Frame) !void {
    return self.setAttributeSafe(comptime .wrap("id"), .wrap(value), frame);
}

// ** INTERN ONL **. Unlike other getters, e.g. getClassName, getSlot, this
// isn't a WebApi (some individual types DO have a name getter, but not Element).
// BUT, enough code internally needs this, that the helper exists.
pub fn getName(self: *const Element) ?[]const u8 {
    return self.getAttributeInterned("name");
}

pub fn hasName(self: *const Element) bool {
    return self.hasAttributeInterned("name");
}

pub fn getSlot(self: *const Element) ?[]const u8 {
    return self.getAttributeSafe(comptime .wrap("slot"));
}

pub fn setSlot(self: *Element, value: []const u8, frame: *Frame) !void {
    return self.setAttributeSafe(comptime .wrap("slot"), .wrap(value), frame);
}

pub fn getDir(self: *const Element) ?[]const u8 {
    return self.getAttributeInterned("dir");
}

pub fn getClassName(self: *const Element) ?[]const u8 {
    return self.getAttributeInterned("class");
}

pub fn setClassName(self: *Element, value: []const u8, frame: *Frame) !void {
    return self.setAttributeSafe(comptime .wrap("class"), .wrap(value), frame);
}

/// DANGER: Invalidated by mutation of the attribute list.
pub fn attributeEntries(self: *const Element) []const Attribute.List.Entry {
    return self._attributes.entries();
}

pub fn getAttribute(self: *const Element, name: String, frame: *Frame) !?String {
    return self._attributes.get(name, frame);
}

pub fn getAttributeNS(
    self: *const Element,
    namespace_: ?[]const u8,
    local_name: String,
    frame: *const Frame,
) ?String {
    return self._attributes.getNS(namespace_, local_name.str(), frame);
}

pub fn getAttributeSafe(self: *const Element, name: String) ?[]const u8 {
    return self._attributes.getSafe(name);
}

pub fn hasAttribute(self: *const Element, name: String, frame: *Frame) !bool {
    const value = try self._attributes.get(name, frame);
    return value != null;
}

pub fn hasAttributeNS(
    self: *const Element,
    namespace_: ?[]const u8,
    local_name: String,
    frame: *const Frame,
) bool {
    return self.getAttributeNS(namespace_, local_name, frame) != null;
}

pub fn hasAttributeSafe(self: *const Element, name: String) bool {
    return self._attributes.hasSafe(name);
}

// Like getAttributeSafe, but faster! Only usable for values that are String.intern
// so that the comparison becomes a single pointer equality.
pub fn getAttributeInterned(self: *const Element, comptime name: []const u8) ?[]const u8 {
    return self._attributes.getInterned(name);
}

pub fn hasAttributeInterned(self: *const Element, comptime name: []const u8) bool {
    return self._attributes.hasInterned(name);
}

pub fn isHiddenUntilFound(self: *const Element) bool {
    const value = self.getAttributeInterned("hidden") orelse return false;
    return std.ascii.eqlIgnoreCase(value, "until-found") and self.getTag() != .embed;
}

/// Only HTML elements take the inert attribute. This is the element's own
/// attribute; Node.isInert also checks its flat-tree ancestors.
pub fn hasInertAttribute(self: *const Element) bool {
    return self._namespace == .html and self.hasAttributeSafe(comptime .wrap("inert"));
}

/// Tri-state `aria-disabled` on this element alone: `null` when absent or
/// empty (inherits from ancestors), `false` for ASCII `"false"` (overrides
/// an ancestor's `aria-disabled="true"`), and `true` for any other
/// non-empty value (matching Chrome / `AXNode.parseAriaState`).
/// Node.isAriaDisabled resolves inheritance across flat-tree ancestors.
pub fn ariaDisabledState(self: *const Element) ?bool {
    const raw = self.getAttributeInterned("aria-disabled") orelse return null;
    if (raw.len == 0) return null;
    return !std.ascii.eqlIgnoreCase(raw, "false");
}

/// Whether `aria-disabled` makes this element disabled in the accessibility
/// tree (matching Chrome/Blink's `AXObject::Restriction()`): an element's own
/// `aria-disabled="true"` disables it unconditionally, own `"false"` overrides
/// ancestors, and an inherited `"true"` applies only to focusable descendants
/// (plus `<option>`).
pub fn isAriaDisabled(self: *Element, frame: *const Frame) bool {
    if (self.ariaDisabledState()) |state| return state;
    if (self.focusTabIndex() == null and self.getTag() != .option) return false;
    const parent = self.asNode().flatTreeParent(frame) orelse return false;
    return parent.isAriaDisabled(frame);
}

// Per HTML "concept-fe-disabled", only listed elements participate in the
// disabled concept. Anything else (e.g. <div disabled>) has no disabled
// state and never matches :disabled / :enabled.
pub fn hasDisabledConcept(self: *const Element) bool {
    return switch (self.getTag()) {
        .button, .input, .select, .textarea, .optgroup, .option, .fieldset => true,
        .custom => {
            const custom = @constCast(self).is(Html.Custom) orelse return false;
            return custom.isFormAssociated();
        },
        else => false,
    };
}

/// Chrome's IsDisabledFormControl: a disabled control, where trusted mouse
/// events stop. A disabled <fieldset> disables its descendants but is not one
/// itself.
pub fn isDisabledFormControl(self: *const Element) bool {
    return self.getTag() != .fieldset and self.isDisabled();
}

pub fn isDisabled(self: *const Element) bool {
    if (!self.hasDisabledConcept()) {
        return false;
    }

    if (self.getAttributeInterned("disabled") != null) {
        return true;
    }

    // <option> and <optgroup> inherit from their owner <select> (itself
    // disabled by an ancestor <fieldset>), and an option also from its
    // <optgroup>. whatwg/html#12205.
    const tag = self.getTag();
    if (tag == .option or tag == .optgroup) {
        const parent = self.asConstNode()._parent orelse return false;
        if (tag == .option) {
            var node: ?*Node = parent;
            while (node) |n| : (node = n._parent) {
                if (n.is(Html.Select) != null) break;
                const optgroup = n.is(Html.OptGroup) orelse continue;
                if (optgroup.asElement().getAttributeInterned("disabled") != null) {
                    return true;
                }
                break;
            }
        }
        const pos = Html.Select.listPosition(parent) orelse return false;
        return pos.select.asElement().isDisabled();
    }

    const element_node = self.asConstNode();
    var current: ?*Node = element_node._parent;
    while (current) |node| {
        current = node._parent;
        const ancestor = node.is(Element) orelse continue;

        if (ancestor.getTag() == .fieldset and ancestor.getAttributeInterned("disabled") != null) {
            var child = ancestor.firstElementChild();
            while (child) |c| {
                if (c.getTag() == .legend) {
                    if (c.asNode().contains(element_node)) return false;
                    break;
                }
                child = c.nextElementSibling();
            }
            return true;
        }
    }
    return false;
}

pub fn hasAttributes(self: *const Element) bool {
    return self._attributes.isEmpty() == false;
}

pub fn getAttributeNode(self: *Element, name: String, frame: *Frame) !?*Attribute {
    return self._attributes.getAttribute(name, self, frame);
}

pub fn getAttributeNodeNS(self: *Element, namespace_: ?[]const u8, local_name: String, frame: *Frame) !?*Attribute {
    return self._attributes.getAttributeNS(namespace_, local_name.str(), self, frame);
}

pub fn setAttribute(self: *Element, name: String, value: String, frame: *Frame) !void {
    try Attribute.validateAttributeName(name);
    _ = try self._attributes.put(name, value, self, frame);
}

pub fn setAttributeNS(
    self: *Element,
    namespace_: ?[]const u8,
    qualified_name: []const u8,
    value: String,
    frame: *Frame,
) !void {
    const extracted = try Node.Document.validateAndExtract(namespace_, qualified_name, .attribute);
    const namespace: Attribute.Namespace = try .intern(extracted.namespace, frame);
    _ = try self._attributes.putNS(namespace, .wrap(qualified_name), value, self, frame);
}

pub fn setAttributeSafe(self: *Element, name: String, value: String, frame: *Frame) !void {
    _ = try self._attributes.putSafe(name, value, self, frame);
}

pub fn setInertStyleAttribute(self: *Element, value: String, frame: *Frame) !void {
    try self._attributes.putInertStyle(value, self, frame);
}

pub fn getShadowRoot(self: *Element, frame: *Frame) ?*ShadowRoot {
    const shadow_root = self.hostedShadowRoot(frame) orelse return null;
    if (shadow_root._mode == .closed) return null;
    return shadow_root;
}

pub fn getAssignedSlot(self: *Element, frame: *Frame) ?*Html.Slot {
    // Hidden by a closed shadow tree
    return slotting.findSlot(self.asNode(), true, frame);
}

// Whether this element may host a shadow root
fn isValidShadowHost(self: *const Element) bool {
    if (self._namespace != .html) {
        return false;
    }

    return switch (self.getTag()) {
        .article, .aside, .blockquote, .body, .div, .footer, .header, .main, .nav, .p, .section, .span, .h1, .h2, .h3, .h4, .h5, .h6, .custom => true,
        else => false,
    };
}

pub fn attachShadow(self: *Element, opts: ShadowRoot.AttachOptions, frame: *Frame) !*ShadowRoot {
    if (!self.isValidShadowHost()) {
        return error.NotSupported;
    }

    // A custom element whose definition lists "shadow" in disabledFeatures
    // cannot host a shadow root (imperative or declarative).
    if (self.is(Html.Custom)) |custom| {
        if (frame.window._custom_elements._definitions.get(custom._tag_name.str())) |def| {
            if (def.disable_shadow) {
                return error.NotSupported;
            }
        }
    }

    if (self.hostedShadowRoot(frame)) |existing| {
        // Imperative attachShadow over a declarative shadow root with a matching
        // mode empties it and returns the same root. The parser
        // (opts.declarative) never replaces an existing root.
        if (opts.declarative or !existing._declarative or existing._mode != opts.mode) {
            return error.NotSupported;
        }
        try existing.asNode().replaceChildren(&.{}, frame);
        existing._declarative = false;
        return existing;
    }

    const shadow_root = try ShadowRoot.init(self, opts, frame);
    shadow_root._available_to_internals = opts.declarative or blk: {
        const custom = self.is(Html.Custom) orelse break :blk false;
        break :blk custom._definition != null;
    };
    const page = frame.page;
    try page.group.element_shadow_roots.put(page.arena, self, shadow_root);
    self._flags.shadow_host = true;
    Frame.change.shadowAttached(self, frame);
    return shadow_root;
}

// The shadow root this element hosts, closed ones included (the JS-facing
// getShadowRoot filters those). The flag check skips the map probe for the
// overwhelming majority of elements, which host nothing.
pub fn hostedShadowRoot(self: *Element, frame: *const Frame) ?*ShadowRoot {
    if (!self._flags.shadow_host) {
        return null;
    }
    return frame.page_group.element_shadow_roots.get(self);
}

pub fn insertAdjacentElement(
    self: *Element,
    position: []const u8,
    element: *Element,
    frame: *Frame,
) !?*Element {
    const target_node, const prev_node = self.asNode().findAdjacentNodes(position, .node) catch |err| switch (err) {
        // beforebegin/afterend with no parent is a no-op returning null.
        error.AdjacentNoParent => return null,
        else => return err,
    };
    _ = try target_node.insertBefore(element.asNode(), prev_node, frame);
    return element;
}

pub fn insertAdjacentText(
    self: *Element,
    where: []const u8,
    data: []const u8,
    frame: *Frame,
) !void {
    const target_node, const prev_node = self.asNode().findAdjacentNodes(where, .node) catch |err| switch (err) {
        // beforebegin/afterend with no parent is a no-op.
        error.AdjacentNoParent => return,
        else => return err,
    };
    const text_node = try Frame.node_factory.createTextNode(self.getDocument(frame), data);
    _ = try target_node.insertBefore(text_node, prev_node, frame);
}

pub fn setAttributeNode(self: *Element, attr: *Attribute, frame: *Frame) !?*Attribute {
    if (attr._element) |el| {
        if (el == self) {
            return attr;
        }
        return error.InUseAttribute;
    }

    return self._attributes.putAttribute(attr, self, frame);
}

pub fn removeAttribute(self: *Element, name: String, frame: *Frame) !void {
    return self._attributes.delete(name, self, frame);
}

pub fn removeAttributeNS(self: *Element, namespace_: ?[]const u8, local_name: String, frame: *Frame) void {
    self._attributes.deleteNS(namespace_, local_name.str(), self, frame);
}

pub fn removeAttributeSafe(self: *Element, name: String, frame: *Frame) void {
    self._attributes.deleteSafe(name, self, frame);
}

pub fn toggleAttribute(self: *Element, name: String, force: ?bool, frame: *Frame) !bool {
    try Attribute.validateAttributeName(name);
    const has = try self.hasAttribute(name, frame);

    const should_add = force orelse !has;

    if (should_add and !has) {
        try self.setAttribute(name, String.empty, frame);
        return true;
    } else if (!should_add and has) {
        try self.removeAttribute(name, frame);
        return false;
    }

    return should_add;
}

pub fn removeAttributeNode(self: *Element, attr: *Attribute, frame: *Frame) !*Attribute {
    if (attr._element == null or attr._element.? != self) {
        return error.NotFound;
    }
    self.removeAttributeSafe(attr._name, frame);
    attr._element = null;
    return attr;
}

pub fn getAttributeNames(self: *const Element, frame: *Frame) ![][]const u8 {
    return self._attributes.getNames(frame.local_arena);
}

pub fn getAttributeNamedNodeMap(self: *Element, frame: *Frame) !*Attribute.NamedNodeMap {
    const page = frame.page;
    const gop = try page.group.attribute_named_node_map_lookup.getOrPut(page.arena, @intFromPtr(self));
    if (!gop.found_existing) {
        gop.value_ptr.* = try frame._factory.create(Attribute.NamedNodeMap{ ._element = self });
    }
    return gop.value_ptr.*;
}

// The materialized style is built with the element's own frame, not the
// caller's: a same-origin script can reach an element in another frame.
pub fn getOrCreateStyle(self: *Element, frame: *Frame) !*CSSStyleProperties {
    const owner = self.ownerFrame(frame) orelse frame;
    const page = frame.page;
    const gop = try page.group.element_styles.getOrPut(page.arena, self);
    if (!gop.found_existing) {
        gop.value_ptr.* = try CSSStyleProperties.init(.{ .inline_style = self }, owner);
    }
    self._flags.has_inline_style = true;
    return gop.value_ptr.*;
}

pub fn existingStyle(self: *Element, frame: *Frame) ?*CSSStyleProperties {
    if (!self._flags.has_inline_style) {
        return null;
    }
    return frame.page_group.element_styles.get(self);
}

/// The inline style object, parsed from the style attribute on first use;
/// null when the element has neither.
pub fn inlineStyle(self: *Element, frame: *Frame) ?*CSSStyleProperties {
    if (!self._flags.has_inline_style) {
        return null;
    }
    if (self.existingStyle(frame)) |style| {
        return style;
    }
    if (self.getAttributeInterned("style") == null) {
        return null;
    }
    return self.getOrCreateStyle(frame) catch |err| {
        log.err(.browser, "inline style parse", .{ .err = err });
        return null;
    };
}

// Marks the element as possibly having inline style once a `style` attribute
// lands on it. Attribute population paths that bypass attributeChange (the
// parser, cloneNode) call this after filling the list.
pub fn noteStyleAttribute(self: *Element, frame: *Frame) void {
    if (self._attributes.getSafe(comptime .wrap("style"))) |value| {
        self.noteInlineStyle(value, frame);
    }
}

pub fn noteInlineStyle(self: *Element, value: []const u8, frame: *Frame) void {
    self._flags.has_inline_style = true;
    if (self._flags.has_inline_transform == false and (std.ascii.findIgnoreCase(value, "trans") != null or
        std.ascii.findIgnoreCase(value, "scale") != null or std.ascii.findIgnoreCase(value, "rotate") != null))
    {
        self._flags.has_inline_transform = true;
    }
    if (self._flags.has_inline_border == false and std.ascii.findIgnoreCase(value, "border") != null) {
        self._flags.has_inline_border = true;
    }
    if (frame.page.inline_order == false and StyleManager.declaresOrder(value)) {
        frame.page.inline_order = true;
    }
}

pub fn setStyle(self: *Element, value: []const u8, frame: *Frame) !void {
    const style = try self.getOrCreateStyle(frame);
    try style.asCSSStyleDeclaration().setCssText(value, frame);
}

pub fn getClassList(self: *Element, frame: *Frame) !*collections.DOMTokenList {
    const page = frame.page;
    const gop = try page.group.element_class_lists.getOrPut(page.arena, self);
    if (!gop.found_existing) {
        gop.value_ptr.* = try frame._factory.create(collections.DOMTokenList{
            ._element = self,
            ._attribute = .class,
        });
    }
    return gop.value_ptr.*;
}

pub fn setClassList(self: *Element, value: String, frame: *Frame) !void {
    const class_list = try self.getClassList(frame);
    try class_list.setValue(value, frame);
}

pub fn setPartList(self: *Element, value: String, frame: *Frame) !void {
    const part_list = try self.getPartList(frame);
    try part_list.setValue(value, frame);
}

pub fn getPartList(self: *Element, frame: *Frame) !*collections.DOMTokenList {
    const page = frame.page;
    const gop = try page.group.element_part_lists.getOrPut(page.arena, self);
    if (!gop.found_existing) {
        gop.value_ptr.* = try frame._factory.create(collections.DOMTokenList{
            ._element = self,
            ._attribute = .part,
        });
    }
    return gop.value_ptr.*;
}

pub fn getRelList(self: *Element, frame: *Frame) !*collections.DOMTokenList {
    const page = frame.page;
    const gop = try page.group.element_rel_lists.getOrPut(page.arena, self);
    if (!gop.found_existing) {
        gop.value_ptr.* = try frame._factory.create(collections.DOMTokenList{
            ._element = self,
            ._attribute = .rel,
        });
    }
    return gop.value_ptr.*;
}

// The other DOMTokenList-reflected attributes (class and rel have dedicated
// lookups above).
pub const TokenListAttribute = enum { sizes, sandbox, @"for", blocking };
pub const TokenListKey = struct { element: *Element, attribute: TokenListAttribute };
pub const TokenListLookup = std.AutoHashMapUnmanaged(TokenListKey, *collections.DOMTokenList);

pub fn getTokenList(self: *Element, comptime attribute: TokenListAttribute, frame: *Frame) !*collections.DOMTokenList {
    const page = frame.page;
    const gop = try page.group.element_token_lists.getOrPut(page.arena, .{ .element = self, .attribute = attribute });
    if (!gop.found_existing) {
        gop.value_ptr.* = try frame._factory.create(collections.DOMTokenList{
            ._element = self,
            ._attribute = @field(collections.DOMTokenList.Attribute, @tagName(attribute)),
        });
    }
    return gop.value_ptr.*;
}

pub fn getDataset(self: *Element, frame: *Frame) !*DOMStringMap {
    const page = frame.page;
    const gop = try page.group.element_datasets.getOrPut(page.arena, self);
    if (!gop.found_existing) {
        gop.value_ptr.* = try frame._factory.create(DOMStringMap{
            ._element = self,
        });
    }
    return gop.value_ptr.*;
}

pub fn replaceChildren(self: *Element, nodes: js.Variadic(Node.NodeOrText), frame: *Frame) !void {
    return self.asNode().replaceChildren(nodes.values, frame);
}

pub fn replaceWith(self: *Element, nodes: js.Variadic(Node.NodeOrText), frame: *Frame) !void {
    return self.asNode().replaceWithNodes(nodes.values, frame);
}

pub fn remove(self: *Element, frame: *Frame) void {
    const node = self.asNode();
    const parent = node._parent orelse return;
    frame.removeNode(parent, node, .{ .reconnect_to = null });
}

// SVG 2 <a> links via `href`; xlink:href is the deprecated SVG 1.1 spelling.
pub fn svgAnchorHref(self: *Element) ?[]const u8 {
    return self.getAttributeInterned("href") orelse self.getAttributeSafe(comptime .wrap("xlink:href"));
}

pub fn isSvgLink(self: *Element) bool {
    return self.is(Svg.Graphics.A) != null and self.svgAnchorHref() != null;
}

// The contenteditable attribute's own state: true for the true and
// plaintext-only states, false for false, null for inherit (no attribute,
// or an invalid value). The attribute only applies to HTML elements.
pub fn contentEditableState(self: *Element) ?bool {
    return (self.declaredEditability() orelse return null) != .disabled;
}

const Editability = enum { rich, plain, disabled };

fn declaredEditability(self: *Element) ?Editability {
    if (self.is(Html) == null) {
        return null;
    }
    const value = self.getAttributeInterned("contenteditable") orelse return null;
    if (value.len == 0 or std.ascii.eqlIgnoreCase(value, "true")) {
        return .rich;
    }
    if (std.ascii.eqlIgnoreCase(value, "plaintext-only")) {
        return .plain;
    }
    if (std.ascii.eqlIgnoreCase(value, "false")) {
        return .disabled;
    }
    return null;
}

// An editing host takes focus like a form control does. In a designMode
// document the body is one: the spec names the document element, but Chrome
// edits and focuses the body, and so do we.
pub fn isEditingHost(self: *Element) bool {
    if (self.contentEditableState()) |editable| {
        return editable;
    }
    if (self.is(Html.Body) == null) {
        return false;
    }
    const root = self.asNode().parentNode() orelse return false;
    if (root.is(Html.Html) == null) {
        return false;
    }
    const document = (root.parentNode() orelse return false).is(Node.Document) orelse return false;
    return document._design_mode;
}

// An editing host or a descendant of one: the nearest contenteditable
// attribute in a true or false state decides, then the document's designMode.
pub fn isEditable(self: *Element) bool {
    return self.inheritsEditability(false);
}

// Editable, and not in a plaintext-only host: content that can hold formatting.
pub fn isRichlyEditable(self: *Element) bool {
    return self.inheritsEditability(true);
}

fn inheritsEditability(self: *Element, rich_only: bool) bool {
    var node: ?*Node = self.asNode();
    while (node) |n| : (node = n.parentNode()) {
        if (n.is(Element)) |el| {
            if (el.declaredEditability()) |state| {
                return state == .rich or (!rich_only and state == .plain);
            }
        } else if (n.is(Node.Document)) |document| {
            return document._design_mode;
        }
    }
    return false;
}

/// First `<summary>` child of a `<details>` element (HTML §4.11.1.2).
pub fn isMainSummary(self: *Element) bool {
    if (self.getTag() != .summary) return false;
    const parent_el = self.asNode().parentElement() orelse return false;
    const details = parent_el.is(Html.Details) orelse return false;
    return details.summary() == self;
}

/// Focusable without a tabindex attribute.
fn isNativelyFocusable(self: *Element) bool {
    const html = self.is(Html) orelse return self.isSvgLink();
    return switch (html._type) {
        .button, .select, .textarea, .iframe => true,
        .input => html.subtype(Html.Input)._input_type != .hidden,
        .anchor, .area => self.hasAttributeInterned("href"),
        .generic => self.isMainSummary(),
        else => false,
    };
}

// The tabindex of a focusable area, or null when the element can't take focus
// at all. A negative value is still focusable, just skipped by sequential
// focus navigation.
// https://html.spec.whatwg.org/multipage/interaction.html#focusable-area
pub fn focusTabIndex(self: *Element) ?i32 {
    const index: i32 = blk: {
        if (self.getAttributeInterned("tabindex")) |attr| {
            if (Html.parseInteger(attr)) |value| break :blk value;
        }

        // A dialog can receive focus when it opens, but isn't a Tab stop itself.
        if (self.is(Html.Dialog) != null) break :blk -1;
        if (self.isNativelyFocusable() or self.isEditingHost()) break :blk 0;
        return null;
    };
    return if (self.isDisabled()) null else index;
}

// A focusable area that can take focus right now: connected, not inert and
// being rendered.
pub fn isFocusable(self: *Element, frame: *Frame) bool {
    if (self.focusTabIndex() == null) {
        return false;
    }
    const node = self.asNode();
    if (node.isConnected() == false) {
        return false;
    }
    const modals = node.getDocument(frame)._modal_dialogs.items;
    if (modals.len > 0) {
        // Only the top modal and its flat-tree descendants can take focus.
        // The modal itself escapes inertness inherited from its ancestors.
        const modal = modals[modals.len - 1].asNode();
        var current: ?*Node = node;
        while (current) |ancestor| : (current = ancestor.flatTreeParent(frame)) {
            if (ancestor.is(Element)) |el| {
                if (el.hasInertAttribute()) return false;
            }
            if (ancestor == modal) break;
        } else return false;
    } else if (node.isInert(frame)) {
        return false;
    }
    return self.isVisible(frame);
}

/// What focusing an editing host does to the selection.
pub const FocusCaret = enum {
    none,
    restore,
};

pub fn focus(self: *Element, frame: *Frame) !void {
    return self.focusWith(.restore, frame);
}

pub fn focusWith(self: *Element, caret: FocusCaret, frame: *Frame) !void {
    if (self.asNode().isConnected() == false) {
        // a disconnected node cannot take focus
        return;
    }

    const owner = self.ownerFrame(frame) orelse return;
    const already_active = owner.document._active_element == self;
    if (already_active == false and self.isFocusable(owner) == false) {
        return;
    }

    try focusFrameAncestors(owner);

    if (already_active) {
        return;
    }

    const doc = owner.document;
    const old_active = doc._active_element;
    const new_target = self.asEventTarget();
    doc.setActiveElement(self, owner);

    const old_related: ?*EventTarget = if (old_active) |old| try blurFocusedArea(old, new_target, owner) else null;

    if (doc._active_element != self) return; // A blur handler moved focus.

    if (caret == .restore) {
        // Place caret before the focus events fire
        try user_input.caretOnFocus(self, owner);
    }

    const FocusEvent = @import("event/FocusEvent.zig");

    // Dispatch focus on new element (no bubble, composed)
    const focus_event = try FocusEvent.initTrusted(comptime .wrap("focus"), .{ .composed = true, .relatedTarget = old_related }, owner);
    try owner._event_manager.dispatch(new_target, focus_event.asEvent());

    if (doc._active_element != self) return; // A focus handler moved focus.

    // Dispatch focusin on new element (bubbles, composed)
    const focusin_event = try FocusEvent.initTrusted(comptime .wrap("focusin"), .{ .bubbles = true, .composed = true, .relatedTarget = old_related }, owner);
    try owner._event_manager.dispatch(new_target, focusin_event.asEvent());
}

/// Establish the iframe containers of a focused element or document viewport.
pub fn focusFrameAncestors(owner: *Frame) !void {
    // The focus chain runs through navigable containers: each <iframe> holding
    // the focused document is the focused area of its parent document, so the
    // parent's activeElement is that <iframe>. Like Chrome, ancestors blur
    // their previous element first, and the <iframe> itself gets no focus events.
    // https://html.spec.whatwg.org/multipage/interaction.html#focus-chain
    var child = owner;
    while (child.iframe) |container| {
        const parent = child.parent orelse break;
        const parent_doc = parent.document;
        const old = parent_doc._active_element;
        if (old == container.asElement()) {
            break;
        }
        parent_doc.setActiveElement(container.asElement(), parent);
        if (old) |o| {
            _ = try blurFocusedArea(o, null, parent);
        }
        child = parent;
    }
}

// `old` just lost focus in `frame`'s document. When it's an <iframe> holding
// the focus chain, the element focused inside it is what blurs (and its
// document's activeElement is cleared); the <iframe> itself gets no events.
// Returns the relatedTarget for the element taking focus: the blurred element,
// unless it was in another document.
fn blurFocusedArea(old: *Element, related: ?*EventTarget, frame: *Frame) !?*EventTarget {
    var el = old;
    var el_frame = frame;
    var el_related = related;
    while (el.is(Html.IFrame)) |iframe| {
        const window = iframe._window orelse break;
        const child = window._frame.get() orelse break;
        const inner = child.document._active_element orelse return null;
        child.document.setActiveElement(null, child);
        el = inner;
        el_frame = child;
        // relatedTarget doesn't cross documents
        el_related = null;
    }
    try dispatchBlur(el, el_related, el_frame);
    return if (el_frame == frame) el.asEventTarget() else null;
}

// Dispatches blur (no bubble) then focusout (bubbles) on `old`, which just lost focus.
fn dispatchBlur(old: *Element, related: ?*EventTarget, frame: *Frame) !void {
    const FocusEvent = @import("event/FocusEvent.zig");
    const old_target = old.asEventTarget();

    if (old.is(Html.Input)) |input| {
        try input.dispatchChangeIfEdited(frame);
    } else if (old.is(Html.TextArea)) |textarea| {
        try textarea.dispatchChangeIfEdited(frame);
    }

    const blur_event = try FocusEvent.initTrusted(comptime .wrap("blur"), .{ .composed = true, .relatedTarget = related }, frame);
    try frame._event_manager.dispatch(old_target, blur_event.asEvent());

    const focusout_event = try FocusEvent.initTrusted(comptime .wrap("focusout"), .{ .bubbles = true, .composed = true, .relatedTarget = related }, frame);
    try frame._event_manager.dispatch(old_target, focusout_event.asEvent());
}

pub fn blur(self: *Element, frame: *Frame) !void {
    // A frameless document never has a focused element.
    const owner = self.ownerFrame(frame) orelse return;
    const doc = owner.document;
    if (doc._active_element != self) return;

    doc.setActiveElement(null, owner);
    _ = try blurFocusedArea(self, null, owner);
}

pub fn getChildren(self: *Element, frame: *Frame) !collections.NodeLive(.child_elements) {
    return collections.NodeLive(.child_elements).init(self.asNode(), {}, frame);
}

pub fn append(self: *Element, nodes: js.Variadic(Node.NodeOrText), frame: *Frame) !void {
    return self.asNode().appendNodes(nodes.values, frame);
}

pub fn prepend(self: *Element, nodes: js.Variadic(Node.NodeOrText), frame: *Frame) !void {
    return self.asNode().prependNodes(nodes.values, frame);
}

pub fn moveBefore(self: *Element, node: js.Value, child: js.Value, frame: *Frame) !void {
    return self.asNode().moveBefore(node, child, frame);
}

pub fn before(self: *Element, nodes: js.Variadic(Node.NodeOrText), frame: *Frame) !void {
    const node = self.asNode();
    const parent = node.parentNode() orelse return;

    for (nodes.values) |node_or_text| {
        const child = try node_or_text.toNode(self.getDocument(frame));
        _ = try parent.insertBefore(child, node, frame);
    }
}

pub fn after(self: *Element, nodes: js.Variadic(Node.NodeOrText), frame: *Frame) !void {
    const node = self.asNode();
    const parent = node.parentNode() orelse return;
    const viable_next = Node.NodeOrText.viableNextSibling(node, nodes.values);

    for (nodes.values) |node_or_text| {
        const child = try node_or_text.toNode(self.getDocument(frame));
        _ = try parent.insertBefore(child, viable_next, frame);
    }
}

pub fn firstElementChild(self: *Element) ?*Element {
    var maybe_child = self.asNode().firstChild();
    while (maybe_child) |child| {
        if (child.is(Element)) |el| return el;
        maybe_child = child.nextSibling();
    }
    return null;
}

pub fn lastElementChild(self: *Element) ?*Element {
    var maybe_child = self.asNode().lastChild();
    while (maybe_child) |child| {
        if (child.is(Element)) |el| return el;
        maybe_child = child.previousSibling();
    }
    return null;
}

pub fn nextElementSibling(self: *Element) ?*Element {
    var maybe_sibling = self.asNode().nextSibling();
    while (maybe_sibling) |sibling| {
        if (sibling.is(Element)) |el| return el;
        maybe_sibling = sibling.nextSibling();
    }
    return null;
}

pub fn previousElementSibling(self: *Element) ?*Element {
    var maybe_sibling = self.asNode().previousSibling();
    while (maybe_sibling) |sibling| {
        if (sibling.is(Element)) |el| return el;
        maybe_sibling = sibling.previousSibling();
    }
    return null;
}

pub fn getChildElementCount(self: *Element) usize {
    var count: usize = 0;
    var it = self.asNode().childrenIterator();
    while (it.next()) |node| {
        if (node.is(Element) != null) {
            count += 1;
        }
    }
    return count;
}

pub fn matches(self: *Element, selector: []const u8, frame: *Frame) !bool {
    return Selector.matches(self, selector, frame) catch |err| Selector.mapErrorToDOM(err);
}

pub fn querySelector(self: *Element, selector: []const u8, frame: *Frame) !?*Element {
    return Selector.querySelector(self.asNode(), selector, frame) catch |err| Selector.mapErrorToDOM(err);
}

pub fn querySelectorAll(self: *Element, input: []const u8, frame: *Frame) !*Selector.List {
    return Selector.querySelectorAll(self.asNode(), input, frame) catch |err| Selector.mapErrorToDOM(err);
}

const GetAnimationsOpts = struct {
    subtree: bool = false,
};
fn getAnimations(self: *Element, opts_: ?GetAnimationsOpts, frame: *Frame) ![]*Animation {
    const opts = opts_ orelse GetAnimationsOpts{};
    const node = self.asNode();
    return node.getDocument(frame).animationsIn(node, opts.subtree, frame);
}

const KeyframeAnimationOpts = struct {
    duration: ?js.Value = null,
};

// keyframes is nullable but required, so it can't be a ?js.Object: that would
// accept a missing argument.
pub fn animate(self: *Element, keyframes: js.Value, options_: ?js.Value, frame: *Frame) !*Animation {
    if (!keyframes.isNullOrUndefined() and !keyframes.isObject()) {
        return error.TypeError;
    }
    if (options_) |options| {
        try validateAnimationOptions(options);
    }

    const timeline = try self.asNode().getDocument(frame).getTimeline(frame);
    const animation = try Animation.init(self, timeline, frame);
    try animation.play(frame);
    return animation;
}

// options is a duration or a dictionary. The timing is not used, but an invalid
// duration throws.
fn validateAnimationOptions(options: js.Value) !void {
    if (options.isNullOrUndefined()) {
        return;
    }
    if (!options.isObject()) {
        return validateAnimationDuration(try options.toF64());
    }

    const opts = try options.local.jsValueToZig(KeyframeAnimationOpts, options);
    const duration = opts.duration orelse return;
    if (duration.isUndefined()) {
        return;
    }
    if (duration.isNumber()) {
        return validateAnimationDuration(try duration.toF64());
    }
    if (!std.mem.eql(u8, try duration.toStringSlice(), "auto")) {
        return error.TypeError;
    }
}

fn validateAnimationDuration(duration: f64) !void {
    if (std.math.isNan(duration) or duration < 0) {
        return error.TypeError;
    }
}

pub fn closest(self: *Element, input: []const u8, frame: *Frame) !?*Element {
    if (input.len == 0) {
        return error.SyntaxError;
    }

    const selector = Selector.cachedParse(frame._session.browser, input) catch |err| return Selector.mapErrorToDOM(err);

    var current: ?*Element = self;
    while (current) |el| {
        if (try Selector.matchesWithScope(el, selector, self, frame)) {
            return el;
        }

        const parent = el.asNode()._parent orelse break;

        if (parent.is(ShadowRoot) != null) {
            break;
        }

        current = parent.is(Element);
    }
    return null;
}

pub fn parentElement(self: *Element) ?*Element {
    return self.asNode().parentElement();
}

// Style checks go through the StyleManager of the element's own frame, not
// the caller's: its stylesheets and materialized inline styles are per-frame,
// and a same-origin script can reach an element in another frame.
pub fn hasPointerEventsNone(self: *Element, frame: *Frame) bool {
    const owner = self.ownerFrame(frame) orelse return false;
    return owner._style_manager.hasPointerEventsNone(self);
}

pub fn isVisible(self: *Element, frame: *Frame) bool {
    const owner = self.ownerFrame(frame) orelse return false;
    return !owner._style_manager.isHidden(self, .{});
}

fn computedPosition(self: *Element, frame: *Frame) StyleManager.Position {
    const owner = self.ownerFrame(frame) orelse return .static;
    return owner._style_manager.position(self);
}

const CheckVisibilityOpts = struct {
    checkOpacity: bool = false,
    checkVisibilityCSS: bool = false,
    opacityProperty: bool = false,
    visibilityProperty: bool = false,
};

pub fn checkVisibility(self: *Element, opts_: ?CheckVisibilityOpts, frame: *Frame) bool {
    const opts = opts_ orelse CheckVisibilityOpts{};
    const owner = self.ownerFrame(frame) orelse return false;
    return !owner._style_manager.isHidden(self, .{
        .check_skipped = true,
        .check_opacity = opts.checkOpacity or opts.opacityProperty,
        .check_visibility = opts.visibilityProperty or opts.checkVisibilityCSS,
    });
}

pub const Axis = enum {
    width,
    height,

    // The axis' value, and whether it's explicit or the default
    pub const State = struct {
        value: f64,
        explicit: bool = false,
    };
};

pub fn getElementAxis(self: *Element, frame: *Frame, comptime axis: Axis) Axis.State {
    const tag = self.getTag();
    const root = self.isRootContainer();
    const replaced = tag == .img or tag == .iframe or tag == .canvas or tag == .video;

    if (self.ownerFrame(frame)) |owner| {
        const style_manager = &owner._style_manager;
        // Roots take only an inline size: a sheet's `height: 100vh` on body
        // would shrink the box every synthetic position must fit in.
        // A presentational width or height attribute is a declaration.
        const size = if (root) style_manager.inlineSize(self, axis) else style_manager.declaredSize(self, axis);
        if (size) |v| {
            return .{ .value = v, .explicit = true };
        }
        if (replaced and style_manager.takesNaturalSize(self, axis) == false) {
            return .{ .value = 5.0 };
        }
    }

    // Root containers span the document, see Document.extent.
    if (root) {
        const doc = self.asNode().ownerDocument(frame) orelse return .{ .value = 0.0 };
        return .{ .value = switch (axis) {
            .width => @floatFromInt((self.ownerFrame(frame) orelse frame).getViewport().width),
            .height => if (tag == .body) doc.bodyHeight(self) else doc.extent().height,
        } };
    }

    // The natural size, for when CSS overrides the attributes (`width:
    // auto`). A loaded image's comes from its header; until then its
    // attributes stand in. A canvas' attributes are its own.
    if (tag == .img or tag == .canvas) {
        if (self.is(Html.Image)) |img| {
            const natural = switch (axis) {
                .width => img._natural_width,
                .height => img._natural_height,
            };
            if (natural > 0) {
                return .{ .value = @floatFromInt(natural), .explicit = true };
            }
        }
        if (self.getAttributeInterned(@tagName(axis))) |attr| {
            if (std.fmt.parseFloat(f64, attr)) |parsed| {
                return .{ .value = parsed, .explicit = true };
            } else |_| {}
        }
    }

    // Replaced elements without an intrinsic size are 300x150. An iframe's
    // content is hit-tested inside this box.
    if (tag == .iframe or tag == .canvas or tag == .video) {
        return .{ .value = switch (axis) {
            .width => 300.0,
            .height => 150.0,
        }, .explicit = true };
    }

    // An empty box, which a size-contained one is whatever it holds
    if (self.ownerFrame(frame)) |owner| {
        const style_manager = &owner._style_manager;
        if (tag == .br) {
            // A line of text tall (see layout.Flow.advance), and no width
            // even as a grid item, which would stretch
            return switch (axis) {
                .width => .{ .value = 0, .explicit = true },
                .height => .{ .value = layout.textLineHeight(self, owner) },
            };
        }
        if (tag == .hr and self._type == .html) {
            // All border
            return .{ .value = 0 };
        }
        const kind = style_manager.sizeContainment(self);
        if (kind == .size or (axis == .width and kind == .inline_size)) {
            return .{ .value = 0 };
        }

        // some controls have a natural size
        // Check the type, not the tag: an <input> inside <svg> has tag .input.
        const natural = if (self.is(Html.Input)) |input| blk: {
            if (input.widgetSize(axis)) |size| {
                return .{ .value = size };
            }
            break :blk input.naturalSize(axis, style_manager.computedFontSize(self));
        } else if (self.is(Html.TextArea)) |textarea|
            textarea.naturalSize(axis, style_manager.computedFontSize(self))
        else if (self.is(Html.Select) != null) switch (axis) {
            // Memoized: the width reads every option
            .width => layout.contentWidth(self, .full, owner),
            .height => layout.contentHeight(self, owner),
        } else null;
        if (natural) |size| {
            const edges = style_manager.boxEdges(self, axis);
            return .{ .value = size + edges.padding.px + edges.border };
        }
    }
    return .{ .value = 5.0 };
}

// The document's <html>, or a <body> under it. These span the document and
// scroll the viewport. A script can insert these tags anywhere, and a nested
// one gets treated as a normal element.
pub fn isRootContainer(self: *const Element) bool {
    const parent = self.asConstNode().parentNode() orelse return false;
    return switch (self.getTag()) {
        .html => parent._type == .document,
        .body => {
            const html = parent.is(Element) orelse return false;
            return html.getTag() == .html and html.isRootContainer();
        },
        else => false,
    };
}

// We can't do this correctly without full styles and more rendering. We also
// can't just ignore the children since some sites append nodes until a certain
// width / height treshold is reached. If the size isn't explicit, we fallback
// to the content size.
pub fn getClientWidth(self: *Element, frame: *Frame) f64 {
    return self.clientAxis(frame, .width);
}

pub fn getClientHeight(self: *Element, frame: *Frame) f64 {
    return self.clientAxis(frame, .height);
}

fn clientAxis(self: *Element, frame: *Frame, comptime axis: Axis) f64 {
    if (!self.isVisible(frame)) {
        return 0.0;
    }
    if (self.viewportAxis(frame, axis)) |size| {
        return size;
    }
    const owner = self.ownerFrame(frame) orelse return self.boxAxis(frame, axis);
    return layout.paddingBoxSize(self, axis, owner);
}

/// Document.scrollSize, when self is the root scroller (see viewportAxis).
fn rootScrollSize(self: *Element, frame: *Frame, comptime axis: Axis) ?f64 {
    _ = self.viewportAxis(frame, axis) orelse return null;
    const doc = self.asNode().ownerDocument(frame) orelse return null;
    return @field(doc.scrollSize(), @tagName(axis));
}

fn viewportAxis(self: *Element, frame: *Frame, comptime axis: Axis) ?f64 {
    if (!self.isRootContainer()) {
        return null;
    }
    const tag = self.getTag();
    const doc = self.asNode().ownerDocument(frame) orelse frame.document;
    if ((tag == .body) != doc.isQuirksMode()) {
        return null;
    }
    // In quicks mode, the root element (the body) reports the viewport for
    // clientWidth and clientHeight rather than its own MASSIVE box. This
    // fixes jstracker's uiContourMap which attempts to tile the clientHeight
    // of the body. (https://github.com/lightpanda-io/browser/issues/3251)
    const viewport = (self.ownerFrame(frame) orelse frame).getViewport();
    return @floatFromInt(if (axis == .width) viewport.width else viewport.height);
}

// Caller must have made sure self is visible.
pub fn boxAxis(self: *Element, frame: *Frame, comptime axis: Axis) f64 {
    const owner = self.ownerFrame(frame) orelse return self.getElementAxis(frame, axis).value;
    return switch (axis) {
        .width => layout.boxWidth(self, owner),
        .height => layout.boxHeight(self, owner),
    };
}

// The used width or height, as getComputedStyle reports it: the content box's
// unless box-sizing says otherwise. Caller must have made sure self is visible.
pub fn computedAxis(self: *Element, frame: *Frame, comptime axis: Axis) f64 {
    const owner = self.ownerFrame(frame) orelse return self.getElementAxis(frame, axis).value;
    return layout.declaredBoxSize(self, axis, owner);
}

/// The box's top-left in document coordinates, as every API reporting it
/// reads it (one sum, so they agree to the bit).
fn documentOrigin(self: *Element, frame: *Frame) layout.Origin {
    const owner = self.ownerFrame(frame) orelse return .{};
    return layout.untransformedOrigin(self, owner, frame);
}

/// Where the box is shown, in document coordinates: documentOrigin moved by
/// transforms and by the scroll containers it's in. offsetTop and offsetLeft
/// don't move.
fn shownOrigin(self: *Element, frame: *Frame) layout.Origin {
    const owner = self.ownerFrame(frame) orelse return .{};
    return layout.boxOrigin(self, owner, frame).minus(layout.scrollShift(self, owner));
}

// Plain rect values, no JS-backed allocation: the internal fast path shared by
// getBoundingClientRect, getClientRects, and IntersectionObserver. A DOMRect is
// only materialized at the JS boundary.
pub fn boundingClientRectValues(self: *Element, frame: *Frame) DOMRect.Data {
    if (!self.isVisible(frame)) {
        return .{};
    }
    return self.boundingClientRectValuesForVisible(frame);
}

// Some cases need the bounding rect but have already done the visibility check.
pub fn boundingClientRectValuesForVisible(self: *Element, frame: *Frame) DOMRect.Data {
    const rect = self.untransformedRect(frame);
    const owner = self.ownerFrame(frame) orelse return rect;
    if (owner._style_manager.mayTranslate(self) == false) {
        return rect;
    }
    return transformedRect(self, rect, owner, frame);
}

// The box where layout put it, its translations included
fn untransformedRect(self: *Element, frame: *Frame) DOMRect.Data {
    const origin = self.clientOrigin(frame);
    return .{
        .x = origin.x,
        .y = origin.y,
        .width = self.boxAxis(frame, .width),
        .height = self.boxAxis(frame, .height),
    };
}

// The rect round where the scales, rotations and skews of el and of its
// ancestors take its corners, each round its own transform-origin; its
// translations are in the rect already (layout.translateShift)
fn transformedRect(el: *Element, rect: DOMRect.Data, owner: *Frame, frame: *Frame) DOMRect.Data {
    const style_manager = &owner._style_manager;
    var corners = [4][2]f64{
        .{ rect.x, rect.y },
        .{ rect.x + rect.width, rect.y },
        .{ rect.x, rect.y + rect.height },
        .{ rect.x + rect.width, rect.y + rect.height },
    };
    var moved = false;
    const rules = style_manager.rulesMayTurnBoxes();
    var current: ?*Element = el;
    while (current) |box| : (current = box.asNode().flatTreeParentElement(frame)) {
        if (box.isRootContainer()) break;
        if (rules == false and box._flags.has_inline_transform == false) continue;
        const own = style_manager.transformLinear(box) orelse continue;
        const at = if (box == el) rect else box.untransformedRect(frame);
        const ox = at.x + own.origin[0].of(at.width);
        const oy = at.y + own.origin[1].of(at.height);
        const m = own.linear;
        for (&corners) |*corner| {
            const dx = corner[0] - ox;
            const dy = corner[1] - oy;
            corner.* = .{ ox + m.a * dx + m.c * dy, oy + m.b * dx + m.d * dy };
        }
        moved = true;
    }
    if (moved == false) {
        return rect;
    }
    var left = corners[0][0];
    var right = left;
    var top = corners[0][1];
    var bottom = top;
    for (corners[1..]) |corner| {
        left = @min(left, corner[0]);
        right = @max(right, corner[0]);
        top = @min(top, corner[1]);
        bottom = @max(bottom, corner[1]);
    }
    return .{ .x = left, .y = top, .width = right - left, .height = bottom - top };
}

// Client rects are viewport-relative: offset the faux-layout document
// position by the owning window's scroll position.
pub fn clientOrigin(self: *Element, frame: *Frame) struct { x: f64, y: f64 } {
    const window = (self.ownerFrame(frame) orelse frame).window;
    const origin = self.shownOrigin(frame);
    return .{
        .x = origin.x - @as(f64, @floatFromInt(window.getScrollX())),
        .y = origin.y - @as(f64, @floatFromInt(window.getScrollY())),
    };
}

// Scroll events fire in the element's own frame — not the caller's, which
// differs when a same-origin script scrolls an element in another frame (e.g.
// inside an iframe). All scroll accessors resolve the owner frame first so the
// fired events and the document comparison stay in the element's frame.
pub fn getScrollTop(self: *Element, frame: *Frame) u32 {
    const owner = self.ownerFrame(frame) orelse return 0;
    const pos = owner.page_group.element_scroll_positions.get(self) orelse return 0;
    return pos.y;
}

pub fn setScrollTop(self: *Element, value: i32, frame: *Frame) !void {
    _ = try self.writeScroll(.{ .to = .{ .left = null, .top = value } }, frame);
}

pub fn getScrollLeft(self: *Element, frame: *Frame) u32 {
    const owner = self.ownerFrame(frame) orelse return 0;
    const pos = owner.page_group.element_scroll_positions.get(self) orelse return 0;
    return pos.x;
}

pub fn setScrollLeft(self: *Element, value: i32, frame: *Frame) !void {
    _ = try self.writeScroll(.{ .to = .{ .left = value, .top = null } }, frame);
}

pub const ScrollAxes = struct { x: bool = false, y: bool = false };

/// What a scroll along one axis lands on. html and body scroll the viewport,
/// and so does a detached element.
const ScrollTarget = union(enum) {
    viewport,
    container: *Element,
};

/// Nearest ancestor-or-self scroll container along any of `axes`. The walk
/// is cheap to repeat per axis: the cascade memoizes each element's props.
pub fn scrollContainer(self: *Element, axes: ScrollAxes, frame: *Frame) ScrollTarget {
    if (!axes.x and !axes.y) return .viewport;
    const owner = self.ownerFrame(frame) orelse return .viewport;
    const style_manager = &owner._style_manager;
    var current: ?*Element = self;
    // Shadow content scrolls its host's containers: walk the flat tree.
    while (current) |el| : (current = el.asNode().flatTreeParentElement(frame)) {
        if (el.isRootContainer()) break;
        const scrolls = style_manager.overflowAxes(el);
        if ((axes.x and scrolls.x) or (axes.y and scrolls.y)) {
            return .{ .container = el };
        }
    }
    return .viewport;
}

/// Whether the element's own overscroll-behavior keeps a scroll from chaining
/// out of it.
pub fn containsOverscroll(self: *Element, axes: ScrollAxes, frame: *Frame) bool {
    const owner = self.ownerFrame(frame) orelse return false;
    const contains = owner._style_manager.overscrollContainAxes(self);
    return (axes.x and contains.x) or (axes.y and contains.y);
}

pub fn getScrollHeight(self: *Element, frame: *Frame) f64 {
    if (!self.isVisible(frame)) {
        return 0.0;
    }

    if (self.is(Html.TextArea)) |textarea| {
        return textarea.getScrollHeight(frame);
    }

    const height = self.getElementAxis(frame, .height).value;

    // The root scroller reports what the viewport scrolls over.
    if (self.isRootContainer()) {
        return self.rootScrollSize(frame, .height) orelse height;
    }

    const owner = self.ownerFrame(frame) orelse return height;
    // The box's height, not the declared one: min-height and max-height apply
    return layout.scrollSize(self, .height, owner);
}

pub fn getScrollWidth(self: *Element, frame: *Frame) f64 {
    if (!self.isVisible(frame)) {
        return 0.0;
    }

    const owner = self.ownerFrame(frame) orelse return self.getElementAxis(frame, .width).value;
    // Roots don't sum their children side by side. The root scroller
    // reports what the viewport scrolls over.
    if (self.isRootContainer()) {
        return self.rootScrollSize(frame, .width) orelse layout.boxWidth(self, owner);
    }
    return layout.scrollSize(self, .width, owner);
}

/// How far a scroll can move the element's content: what overflows its
/// client box, 0 when nothing does. Null for html and body, which scroll the
/// viewport, clamped by Window.
fn scrollExtent(self: *Element, frame: *Frame, comptime axis: Axis) ?f64 {
    if (self.isRootContainer()) {
        return null;
    }
    const client = self.clientAxis(frame, axis);
    const content = switch (axis) {
        .width => self.getScrollWidth(frame),
        .height => self.getScrollHeight(frame),
    };
    return @max(0, content - client);
}

// The offset* values are whole pixels, rounded . Unlike clientHeight,
// the root's offsetHeight is the document height.
pub fn getOffsetHeight(self: *Element, frame: *Frame) f64 {
    if (!self.isVisible(frame)) {
        return 0.0;
    }
    return @round(self.boxAxis(frame, .height));
}

pub fn getOffsetWidth(self: *Element, frame: *Frame) f64 {
    if (!self.isVisible(frame)) {
        return 0.0;
    }
    return @round(self.boxAxis(frame, .width));
}

pub fn getOffsetTop(self: *Element, frame: *Frame) f64 {
    return @round(self.offsetOrigin(frame).y);
}

pub fn getOffsetLeft(self: *Element, frame: *Frame) f64 {
    return @round(self.offsetOrigin(frame).x);
}

// From the offsetParent's padding edge, or the document's origin when that's
// body or there's none.
fn offsetOrigin(self: *Element, frame: *Frame) layout.Origin {
    if (!self.isVisible(frame) or isRootBody(self)) {
        return .{};
    }
    const origin = self.documentOrigin(frame);
    const parent = self.getOffsetParent(frame) orelse return origin;
    if (isRootBody(parent)) {
        return origin;
    }
    return origin.minus(parent.documentOrigin(frame)).minus(.{ .x = parent.getClientLeft(frame), .y = parent.getClientTop(frame) });
}

fn isRootBody(self: *const Element) bool {
    return self.getTag() == .body and self.isRootContainer();
}

pub fn getOffsetParent(self: *Element, frame: *Frame) ?*Element {
    if (!self.asNode().isConnected() or !self.isVisible(frame)) {
        return null;
    }

    switch (self.getTag()) {
        .html, .body => return null,
        else => {},
    }

    const self_position = self.computedPosition(frame);
    if (self_position == .fixed) {
        return null;
    }

    var node: ?*Node = self.asNode()._parent;
    while (node) |n| {
        if (n.is(ShadowRoot)) |sr| {
            // this always pokes through the shadow dom
            node = sr.getHost().asNode();
            continue;
        }
        const ancestor = n.is(Element) orelse break;

        const tag = ancestor.getTag();
        if (tag == .body) {
            return ancestor;
        }
        if (ancestor.computedPosition(frame) != .static) {
            return ancestor;
        }
        if (self_position == .static and (tag == .td or tag == .th or tag == .table)) {
            return ancestor;
        }
        node = n._parent;
    }
    return null;
}

// The width of its top and left borders
pub fn getClientTop(self: *Element, frame: *Frame) f64 {
    return self.clientStart(.height, frame);
}

pub fn getClientLeft(self: *Element, frame: *Frame) f64 {
    return self.clientStart(.width, frame);
}

fn clientStart(self: *Element, comptime axis: Axis, frame: *Frame) f64 {
    const owner = self.ownerFrame(frame) orelse return 0;
    if (!self.isVisible(frame) or owner._style_manager.isPlainInline(self)) {
        return 0;
    }
    return layout.borderStart(self, axis, owner);
}

// An element sits to the right of the visible element siblings before it on
// its line. A block-level box takes a line of its own at its parent's left
// edge, as it fills the parent's width (layout.boxWidth); only a flex row's
// items, sized by their content, share a line whatever their display.

// A transform's translation shifts the box and its subtree (a carousel's
// slides, a modal centered with translate(-50%, -50%)): see translateX.
pub fn horizontalPosition(self: *Element, frame: *Frame) f64 {
    return self.horizontalPositionIn(null, frame);
}

// From `ancestor`'s left edge, reading nothing at or above it (see
// layout.Flow.containingOf)
pub fn horizontalPositionIn(self: *Element, ancestor: ?*Element, frame: *Frame) f64 {
    var x: f64 = 0.0;
    var current = self.asNode();
    const owner = self.ownerFrame(frame) orelse return 0;
    if (comptime lp.IS_DEBUG) {
        if (StyleManager.Oracle.top(owner)) |oracle| {
            return oracle.check("horizontalPosition", self, horizontalPositionIn, .{ self, ancestor, frame });
        }
    }
    const stop: ?*Node = if (ancestor) |a| a.asNode() else null;

    while (current != stop) {
        if (current.is(Element)) |el| {
            x += el.translateX(frame);
            // Placed against its containing block, not its line (see
            // layout.boxTop)
            if (layout.Anchor.horizontal(el, owner)) |anchor| {
                x += anchor.offset;
                current = (anchor.base orelse return x).asNode();
                continue;
            }
            x += layout.relativeShift(el, .horizontal, owner) + layout.marginOn(el, .left, owner);
        }
        var parent = current.flatParent(frame) orelse return x;
        if (current.is(Element)) |el| {
            const place = owner._style_manager.placeOf(el);
            if (place.parent) |parent_el| {
                parent = parent_el.asNode();
                x += layout.contentStart(parent_el, .width, owner);
            }
            if (place.alongside == .grid) {
                x += layout.gridItemLeft(el, parent.as(Element), owner);
            } else if (place.alongside == .float) {
                if (place.parent) |parent_el| {
                    x += layout.floatLeft(el, parent_el, owner);
                }
            } else if (LineCursor.Mode.from(place.alongside)) |mode| {
                if (el == self) {
                    // Its own line is the one a caller reads child after
                    // child; an ancestor's would take the one slot from it
                    x += LineCursor.resumed(parent, mode, current, owner, frame);
                } else {
                    var cursor: LineCursor = .init(parent, mode, frame);
                    x += cursor.offsetOf(current, owner);
                }
            }
        }
        current = parent;
    }
    return x;
}

/// How far its transform's translations and its translate property move
/// the box across (see layout.translateShift)
pub fn translateX(self: *Element, frame: *Frame) f64 {
    const owner = self.ownerFrame(frame) orelse return 0;
    return layout.translateShift(self, .horizontal, owner);
}

/// How far a parent's children sit from its left edge, one after the other:
/// asked in document order, each sibling is measured once (a hit test asks
/// for many children of one parent).
pub const LineCursor = struct {
    mode: Mode,
    // Null for the document
    parent: ?*Element,
    next: ?*Node,
    frame: *Frame,
    x: f64 = 0,
    // Text before the box, unwrapped: on its line, or in a row the
    // anonymous item a run of it makes.
    text: ?layout.LineText(.full) = null,
    // Whether the parent's white-space keeps newlines (see layout.ForcedLines)
    keeps_newlines: ?bool = null,
    // Whether the line went into a display: contents child, whose text has
    // its own style (see textOf)
    through: bool = false,
    // A flex row's free space, read at the first offset; null for none
    space: ??layout.RowSpace = null,
    // A row's gap between its items, read at the first offsetOf
    gap: ?f64 = null,
    // In a row: the items before `next`, and, with space to place, their
    // auto margins
    items: f64 = 0,
    autos: f64 = 0,
    // Whether the row's items have an `order`, read at the first offsetOf
    ordered: ?bool = null,
    // Whether the row's items start from its right edge, read with gap. x is
    // then from there.
    reversed: bool = false,

    pub const Mode = enum {
        // a flex row's item, a table cell: beside every sibling before it
        row,
        // an inline-level box: after the boxes and text on its line
        line,

        /// Null for a block-level box, on a line of its own at its parent's
        /// left edge, and for a grid item or a float, which their parent's
        /// layout places.
        pub fn from(alongside: StyleManager.Alongside) ?Mode {
            return switch (alongside) {
                .row => .row,
                .line => .line,
                .block, .grid, .float => null,
            };
        }
    };

    pub fn init(parent: *Node, mode: Mode, frame: *Frame) LineCursor {
        const el = parent.is(Element);
        return .{
            .mode = mode,
            .parent = el,
            .next = parent.flatFirstChild(frame),
            .frame = frame,
            .text = if (el) |p| .{ .parent = p } else null,
        };
    }

    /// offsetOf, going on from the last read of this line when `node` is a
    /// little further along it (see LayoutMemo.LineResume).
    pub fn resumed(parent: *Node, mode: Mode, node: *Node, owner: *Frame, frame: *Frame) f64 {
        const style_manager = &owner._style_manager;
        if (style_manager.layout_memo.lineResume(parent)) |saved| {
            if (saved.mode == mode and saved.reaches(node, owner)) {
                saved.frame = frame;
                return saved.offsetOf(node, owner);
            }
        }
        var cursor: LineCursor = .init(parent, mode, frame);
        const x = cursor.offsetOf(node, owner);
        style_manager.layout_memo.setLineResume(parent, &cursor);
        return x;
    }

    // Whether `node` is among the next few siblings. Bounded, so a read
    // behind the cursor (children read last to first) costs little more
    // than the walk from the first child it then takes.
    fn reaches(self: *const LineCursor, node: *Node, owner: *Frame) bool {
        // The parent's own child that node is, or is in (display: contents)
        var child = node;
        if (self.parent) |parent| {
            while (child.flatParent(owner)) |up| {
                if (up == parent.asNode()) break;
                child = up;
            }
        }
        var next = self.next;
        for (0..64) |_| {
            const sibling = next orelse return false;
            if (sibling == node or sibling == child) {
                return true;
            }
            next = self.after(sibling, false, owner);
        }
        return false;
    }

    // The node after `node`: into a display: contents element (`through`),
    // whose children are on the line or in the row in its place, and back out
    inline fn after(self: *const LineCursor, node: *Node, through: bool, owner: *Frame) ?*Node {
        if (through == false) {
            if (node.flatNextSibling(self.frame)) |next| {
                return next;
            }
        }
        return self.throughNext(node, through, owner);
    }

    // noinline: most steps go to the next sibling
    noinline fn throughNext(self: *const LineCursor, node: *Node, through: bool, owner: *Frame) ?*Node {
        const parent = self.parent orelse return null;
        return layout.flowNext(node, parent, through, owner);
    }

    // Before measuring `node`, a text on the line: in the style of the element
    // it's in, a display: contents one or the line's parent. The text so far
    // goes on when both have the same.
    noinline fn textOf(self: *LineCursor, node: *Node, owner: *Frame) void {
        const parent = (node.flatParent(owner) orelse return).is(Element) orelse return;
        const t = &self.text.?;
        if (t.parent == parent) {
            return;
        }
        if (t.begun() == false) {
            t.* = .{ .parent = parent };
            self.keeps_newlines = null;
            return;
        }
        if (self.mode == .row) {
            // An item's text is one run, in its first text's style
            return;
        }
        t.parent = parent;
        self.keeps_newlines = null;
        const wrap = t.wrap.?;
        const style_manager = &owner._style_manager;
        if (wrap.font_size != style_manager.computedFontSize(parent) or std.meta.eql(wrap.white_space, style_manager.whiteSpace(parent)) == false) {
            self.x += t.widthBefore();
            t.wrap = null;
        }
    }

    /// `node` is a child of the parent, or on a line of a display: contents
    /// one, at or after the last one asked for.
    pub fn offsetOf(self: *LineCursor, node: *Node, owner: *Frame) f64 {
        const style_manager = &owner._style_manager;
        if (self.mode == .row) {
            if (self.parent) |row| {
                if (style_manager.flexWraps(row)) {
                    if (node.is(Element)) |el| {
                        if (layout.wrappedLeft(el, row, owner)) |x| {
                            return x;
                        }
                    }
                }
            }
        }
        if (self.mode == .row) {
            if (self.parent) |row| {
                const ordered = self.ordered orelse layout.hasOrder(row, owner);
                self.ordered = ordered;
                if (ordered) {
                    return layout.orderedLeft(node, row, owner);
                }
            }
        }
        const space: ?layout.RowSpace = self.space orelse blk: {
            const space = if (self.mode == .row and self.parent != null) layout.rowSpace(self.parent.?, owner) else null;
            self.space = space;
            break :blk space;
        };
        if (self.mode == .row and self.gap == null) {
            self.gap = 0;
            if (self.parent) |row| {
                self.gap = style_manager.gap(row, .width);
                self.reversed = if (style_manager.flexRow(row)) |r| r.reversed else false;
            }
        }
        var through = false;
        while (self.next) |s| : (self.next = self.after(s, through, owner)) {
            through = false;
            if (s == node) break;
            const sibling = s.is(Element) orelse {
                if (self.text) |*t| {
                    if (s.is(Node.CData.Text)) |data| {
                        if (self.through) {
                            self.textOf(s, owner);
                        }
                        // A row's text is one item, whatever its newlines
                        var lines: layout.ForcedLines = if (self.mode == .line) .init(data.ownData(), t.parent, &self.keeps_newlines, owner) else .whole(data.ownData());
                        var first = true;
                        while (lines.next()) |segment| : (first = false) {
                            if (first == false) {
                                // A preserved newline ends the line
                                self.x = 0;
                                _ = t.end();
                            }
                            t.add(segment, owner);
                        }
                    }
                }
                continue;
            };
            switch (style_manager.flowRole(sibling)) {
                .none, .out_of_flow => continue,
                .block, .line_break => if (self.mode == .line) {
                    // A block or a <br> ends the line. A <br> is never a row's
                    // item: one is blockified (see StyleManager.flowRole).
                    self.x = 0;
                    if (self.text) |*t| {
                        _ = t.end();
                    }
                    continue;
                },
                .float => if (self.mode == .line) {
                    // The line starts right of a left float. Where the float
                    // went isn't checked: it may sit beside another line.
                    if (style_manager.floatPlacement(sibling).side == .left) {
                        self.x += layout.boxWidth(sibling, owner) + layout.inlineMargins(sibling, owner);
                    }
                    continue;
                },
                .line => {},
            }
            if (comptime lp.IS_TEST) {
                style_manager.line_steps += 1;
            }
            const width = layout.boxWidth(sibling, owner);
            if (width == 0 and self.parent != null and style_manager.flowsThrough(sibling)) {
                through = true;
                self.through = true;
                continue;
            }
            if (self.mode == .row) {
                // The text since the last item is an item of its own
                self.addTextItem();
                if (space != null and space.?.auto != 0) {
                    self.autos += @floatFromInt(style_manager.autoMargins(sibling));
                }
                self.addItem(width + layout.inlineMargins(sibling, owner));
                continue;
            }
            self.x += width + layout.inlineMargins(sibling, owner);
        }
        if (self.mode == .row) {
            // The text goes on into a display: contents node: ending it here
            // would split it for the next read (see resumed)
            const has_text = if (self.text) |t| t.wrap != null else false;
            if (has_text) {
                const goes_on = if (node.is(Element)) |el| style_manager.flowsThrough(el) else false;
                if (goes_on == false) {
                    self.addTextItem();
                }
            }
            // The node goes a gap after the item before it
            const x = if (self.items > 0) self.x + self.gap.? else self.x;
            var from_start = x;
            if (space) |placed| {
                var autos = self.autos;
                if (placed.auto != 0) {
                    if (node.is(Element)) |el| {
                        autos += @floatFromInt(@intFromBool(layout.startMarginAuto(el, self.reversed, owner)));
                    }
                }
                from_start += placed.lead + placed.between * self.items + placed.auto * autos;
            }
            if (self.reversed) {
                // Callers only ask for elements: Range puts a row's text at
                // the row's content start
                return layout.reversedLeft(node.as(Element), self.parent.?, from_start, owner);
            }
            return from_start;
        }
        return self.x + if (self.text) |*t| t.widthBefore() else 0;
    }

    // A row's next item, a gap after the one before it
    fn addItem(self: *LineCursor, width: f64) void {
        if (self.items > 0) {
            self.x += self.gap.?;
        }
        self.x += width;
        self.items += 1;
    }

    // The text since the last item is an item of its own. Snapped to
    // Chrome's 1/64px layout unit, like an element item; it's never shrunk.
    fn addTextItem(self: *LineCursor) void {
        const t = &(self.text orelse return);
        const width = layout.snapWidth(t.end());
        if (width > 0) {
            self.addItem(width);
        }
    }
};

pub fn getElementsByTagName(self: *Element, tag_name: []const u8, frame: *Frame) !*collections.HTMLCollection {
    return self.asNode().getTagNameCollection(tag_name, frame);
}

pub fn getElementsByTagNameNS(self: *Element, namespace: ?[]const u8, local_name: []const u8, frame: *Frame) !collections.NodeLive(.tag_name_ns) {
    return self.asNode().getElementsByTagNameNS(namespace, local_name, frame);
}

pub fn getElementsByClassName(self: *Element, class_name: []const u8, frame: *Frame) !collections.NodeLive(.class_name) {
    return self.asNode().getElementsByClassName(class_name, frame);
}

pub fn clone(self: *Element, deep: bool, document: *const Node.Document, frame: *Frame) !*Node {
    const tag_name = self.getTagNameDump();
    const node = try Frame.node_factory.createElementNS(document, self._namespace, tag_name, &self._attributes);

    // The clone takes our is value, which `new MyButton()` holds without an
    // `is` attribute. TODO: one that disagrees with our `is` attribute should
    // win over it too.
    if (frame.getCustomizedBuiltInDefinition(self)) |definition| {
        const cloned = node.as(Element);
        if (document._frame != null and !cloned._flags.builtin_undefined and !cloned._flags.customized_builtin) {
            try Element.Html.Custom.initBuiltInWithIs(cloned, definition.name, frame);
        }
    }

    // A namespace outside the built-in set lives in a side table; the clone
    // must report the same namespaceURI.
    if (self._namespace == .unknown) {
        const group = document._page_group;
        if (group.element_namespace_uris.get(self)) |uri| {
            try group.element_namespace_uris.put(group.arena, node.as(Element), uri);
        }
    }

    // Allow element-specific types to copy their runtime state
    _ = Element.Build.call(node.as(Element), "cloned", .{ self, node.as(Element), deep, frame }) catch |err| {
        log.err(.dom, "element.clone.failed", .{ .err = err });
    };

    // Per spec, a clonable shadow root is cloned along with its host — its
    // children always deep-cloned, even when the host clone is shallow.
    if (self.hostedShadowRoot(frame)) |shadow| {
        if (shadow._clonable) {
            const cloned_shadow = node.as(Element).attachShadow(.{
                .mode = shadow._mode,
                .clonable = true,
                .delegates_focus = shadow._delegates_focus,
                .slot_assignment = shadow._slot_assignment,
                .serializable = shadow._serializable,
                .declarative = shadow._declarative,
            }, frame) catch return error.CloneError;

            try shadow.asNode().cloneChildrenInto(cloned_shadow.asNode(), document, frame);
        }
    }

    if (deep) {
        try self.asNode().cloneChildrenInto(node, document, frame);
    }

    return node;
}

pub fn scrollIntoViewIfNeeded(self: *Element, center_if_needed: ?bool, frame: *Frame) void {
    // CDP's DOM.scrollIntoViewIfNeeded too: what a driver runs before a click
    const alignment: ScrollAlign = if (center_if_needed orelse true) .center_if_needed else .nearest;
    self.reveal(alignment, alignment, frame);
}

const ScrollIntoViewOpts = union(enum) {
    align_to_top: bool,
    opts: Opts,

    const Opts = struct {
        behavior: []const u8 = "",
        block: []const u8 = "start",
        @"inline": []const u8 = "nearest",
    };
};

// ScrollLogicalPosition, and scrollIntoViewIfNeeded's centering
const ScrollAlign = enum {
    start,
    center,
    end,
    nearest,
    // Nothing when it's all shown, the nearest edge when part of it is,
    // centered when none is
    center_if_needed,

    fn parse(value: []const u8, default: ScrollAlign) ScrollAlign {
        const Logical = enum { start, center, end, nearest };
        return switch (std.meta.stringToEnum(Logical, value) orelse return default) {
            inline else => |logical| @field(ScrollAlign, @tagName(logical)),
        };
    }

    // How far to scroll a scrollport at `port_start` of `port_size` so a box
    // of `size` at `start` sits where this alignment puts it. `nearest`
    // scrolls the least that shows it, whole pixels away from the edge.
    fn delta(self: ScrollAlign, start: f64, size: f64, port_start: f64, port_size: f64) f64 {
        return switch (self) {
            .start => @round(start - port_start),
            .end => @round(start + size - (port_start + port_size)),
            .center => @round(start + size / 2 - (port_start + port_size / 2)),
            .nearest => blk: {
                const from_start = start - port_start;
                const from_end = start + size - (port_start + port_size);
                if ((from_start < 0) == (from_end > 0)) {
                    // everything is shown or it already fills the scrollport
                    break :blk 0;
                }
                const to_start = (from_start < 0) == (size <= port_size);
                break :blk if (to_start) @floor(from_start) else @ceil(from_end);
            },
            .center_if_needed => blk: {
                const end = start + size;
                const port_end = port_start + port_size;
                if (start >= port_start and end <= port_end) {
                    break :blk 0;
                }
                if (end <= port_start or start >= port_end) {
                    break :blk ScrollAlign.center.delta(start, size, port_start, port_size);
                }
                break :blk ScrollAlign.nearest.delta(start, size, port_start, port_size);
            },
        };
    }
};
pub fn scrollIntoView(self: *Element, opts: ?ScrollIntoViewOpts, frame: *Frame) void {
    var block: ScrollAlign = .start;
    var inline_align: ScrollAlign = .nearest;
    if (opts) |o| switch (o) {
        .align_to_top => |top| block = if (top) .start else .end,
        .opts => |d| {
            block = .parse(d.block, .start);
            inline_align = .parse(d.@"inline", .nearest);
        },
    };
    self.reveal(block, inline_align, frame);
}

// Scrolls what the element is in and then the window.
fn reveal(self: *Element, block: ScrollAlign, inline_align: ScrollAlign, frame: *Frame) void {
    if (self.revealInScrollContainers(block, inline_align, frame) == false) {
        return;
    }
    const window = frame.window;
    const origin = self.shownOrigin(frame);
    const left = inline_align.delta(origin.x, self.boxAxis(frame, .width), @floatFromInt(window.getScrollX()), @floatFromInt(window.getInnerWidth()));
    const top = block.delta(origin.y, self.boxAxis(frame, .height), @floatFromInt(window.getScrollY()), @floatFromInt(window.getInnerHeight()));
    window.scrollBy(.{ .opts = .{ .left = std.math.lossyCast(i32, left), .top = std.math.lossyCast(i32, top) } }, null) catch {};
}

// Each scroll container that moves the element, nearest first, scrolls so
// the element's box sits in its own as `block` and `inline` align it. It
// returns whether or not th window's scroll moves it too.
fn revealInScrollContainers(self: *Element, block: ScrollAlign, inline_align: ScrollAlign, frame: *Frame) bool {
    const owner = self.ownerFrame(frame) orelse return false;
    const style_manager = &owner._style_manager;
    var el = self;
    // The boxes whose scroll moves it, as layout.scrollShift walks them
    while (true) {
        const position = style_manager.position(el);
        const container = layout.placingBox(el, position, owner) orelse return position != .fixed;
        el = container;
        if (container.isRootContainer()) {
            return true;
        }
        if (style_manager.isScrollContainer(container) == false or style_manager.hasDisplayContents(container)) {
            continue;
        }
        // Read again after each scroll: the one below moved the element
        const target = self.shownOrigin(frame);
        const box = container.shownOrigin(frame);
        const left = inline_align.delta(target.x, self.boxAxis(frame, .width), box.x, container.clientAxis(frame, .width));
        const top = block.delta(target.y, self.boxAxis(frame, .height), box.y, container.clientAxis(frame, .height));
        if (left != 0 or top != 0) {
            _ = container.writeScroll(.{ .by = .{
                .left = if (left != 0) std.math.lossyCast(i32, left) else null,
                .top = if (top != 0) std.math.lossyCast(i32, top) else null,
            } }, frame) catch {};
        }
    }
}

// The scrollTo/scrollBy argument shape shared with Window: positional (x, y)
// or a dictionary.
pub const ScrollToOpts = union(enum) {
    x: i32,
    opts: Opts,

    pub const Opts = struct {
        behavior: []const u8 = "",
        left: ?i32 = null,
        top: ?i32 = null,
    };

    pub const Offsets = struct { left: ?i32, top: ?i32 };

    /// Per-axis values; null leaves that axis where it is. Only the dictionary
    /// form can omit an axis.
    pub fn offsets(self: ScrollToOpts, y: ?i32) Offsets {
        return switch (self) {
            .x => |x| .{ .left = x, .top = y orelse 0 },
            .opts => |o| .{ .left = o.left, .top = o.top },
        };
    }
};

pub fn scrollTo(self: *Element, opts: ?ScrollToOpts, y: ?i32, frame: *Frame) !void {
    const o = (opts orelse return).offsets(y);
    _ = try self.writeScroll(.{ .to = o }, frame);
}

// scrollBy(): like scrollTo() but relative to the current position.
pub fn scrollBy(self: *Element, opts: ?ScrollToOpts, y: ?i32, frame: *Frame) !void {
    const o = (opts orelse return).offsets(y);
    _ = try self.writeScroll(.{ .by = o }, frame);
}

/// Reports whether the container moved: a wheel walks outward until one does.
pub fn scrollByAxis(self: *Element, comptime axis: Axis, delta: i32, frame: *Frame) !bool {
    return self.writeScroll(.{ .by = switch (axis) {
        .width => .{ .left = delta, .top = null },
        .height => .{ .left = null, .top = delta },
    } }, frame);
}

const ScrollWrite = union(enum) {
    to: ScrollToOpts.Offsets,
    by: ScrollToOpts.Offsets,

    // Null leaves that axis alone.
    fn target(self: ScrollWrite, comptime axis: Axis, current: u32) ?i64 {
        const offsets = switch (self) {
            inline else => |o| o,
        };
        const value = switch (axis) {
            .width => offsets.left,
            .height => offsets.top,
        } orelse return null;
        return switch (self) {
            .to => value,
            .by => @as(i64, current) + value,
        };
    }
};

/// Every scroll write goes through here. Reports whether anything moved; one
/// that lands where the offsets already are doesn't even take a map entry.
fn writeScroll(self: *Element, write: ScrollWrite, frame: *Frame) !bool {
    const owner = self.ownerFrame(frame) orelse return false;
    const current: ScrollPosition = owner.page_group.element_scroll_positions.get(self) orelse .{};

    var x = current.x;
    var y = current.y;
    if (write.target(.width, current.x)) |target| {
        x = self.clampScroll(frame, .width, target);
    }
    if (write.target(.height, current.y)) |target| {
        y = self.clampScroll(frame, .height, target);
    }
    if (x == current.x and y == current.y) {
        return false;
    }

    const gop = try owner.page_group.element_scroll_positions.getOrPut(owner.page.arena, self);
    if (!gop.found_existing) {
        gop.value_ptr.* = .{};
    }
    gop.value_ptr.x = x;
    gop.value_ptr.y = y;
    owner._style_manager.elementScrolled();
    Frame.observers.intersectionScrolled(owner);
    try self.scheduleScrollEvents(gop.value_ptr, owner);
    return true;
}

fn clampScroll(self: *Element, frame: *Frame, comptime axis: Axis, target: i64) u32 {
    var clamped = target;
    if (clamped < 0) {
        clamped = 0;
    } else if (self.scrollExtent(frame, axis)) |extent| {
        clamped = @min(clamped, std.math.lossyCast(i64, @floor(extent)));
    }
    return @intCast(@min(clamped, std.math.maxInt(u32)));
}

// Scrolling an element fires a scroll event and then a scrollend event,
// asynchronously and throttled, mirroring Window.scrollTo. Scrolls of the
// scrolling element (the root) are fired at the document instead.
// `frame` is the element's owner frame and `pos` its entry there, both
// resolved by writeScroll.
fn scheduleScrollEvents(self: *Element, pos: *ScrollPosition, frame: *Frame) !void {
    const task_pending = pos.state != .done;
    pos.state = .scroll;
    if (task_pending) {
        return;
    }

    const task = try frame._factory.create(ScrollEventTask{ .frame = frame, .element = self });
    errdefer {
        pos.state = .done;
        frame._factory.destroy(task);
    }
    try frame.js.scheduler.add(task, ScrollEventTask.run, 10, .{
        .name = "element.scrollEvents",
        .blocks_done = false,
        .finalizer = ScrollEventTask.cancelled,
    });
}

const ScrollEventTask = struct {
    frame: *Frame,
    element: *Element,

    fn eventTarget(self: *ScrollEventTask) *@import("EventTarget.zig") {
        if (self.frame.document.getDocumentElement() == self.element) {
            return self.frame.document.asEventTarget();
        }
        return self.element.asEventTarget();
    }

    // Scroll events fired at an element don't bubble; only document-level
    // scrolls (the scrolling element, dispatched at the document) do.
    fn bubbles(self: *ScrollEventTask) bool {
        return self.frame.document.getDocumentElement() == self.element;
    }

    fn cancelled(ptr: *anyopaque) void {
        const self: *ScrollEventTask = @ptrCast(@alignCast(ptr));
        if (self.frame.page_group.element_scroll_positions.getPtr(self.element)) |pos| {
            pos.state = .done;
        }
        self.frame._factory.destroy(self);
    }

    fn run(ptr: *anyopaque) anyerror!?u32 {
        const self: *ScrollEventTask = @ptrCast(@alignCast(ptr));
        const f = self.frame;
        const pos = f.page_group.element_scroll_positions.getPtr(self.element) orelse {
            f._factory.destroy(self);
            return null;
        };
        if (pos.state != .scroll) {
            f._factory.destroy(self);
            pos.state = .done;
            return null;
        }

        // Like Chrome, scroll and scrollend fire in the same rendering update.
        // A scroll from either handler is reported by one pair in the next update.
        pos.state = .end;
        self.dispatchEvent(comptime .wrap("scroll"));
        self.dispatchEvent(comptime .wrap("scrollend"));

        // A handler can scroll other elements: the map may have grown.
        const pos_after = f.page_group.element_scroll_positions.getPtr(self.element) orelse {
            f._factory.destroy(self);
            return null;
        };
        if (pos_after.state == .scroll) {
            return 10;
        }
        pos_after.state = .done;
        f._factory.destroy(self);
        return null;
    }

    fn dispatchEvent(self: *ScrollEventTask, comptime event_type: String) void {
        const Event = @import("Event.zig");
        const event = Event.initTrusted(event_type, .{ .bubbles = self.bubbles() }, self.frame.page) catch |err| {
            log.debug(.dom, "element.scroll.event", .{ .err = err });
            return;
        };
        self.frame._event_manager.dispatch(self.eventTarget(), event) catch |err| {
            log.debug(.dom, "element.scroll.dispatch", .{ .err = err });
        };
    }
};

pub fn format(self: *Element, writer: *std.Io.Writer) !void {
    try writer.writeByte('<');
    try writer.writeAll(self.getTagNameDump());

    for (self._attributes.entries()) |*attr| {
        try writer.print(" {f}", .{attr});
    }
    try writer.writeByte('>');
}

// Falls back to the stored name when the copy can't be allocated, e.g. a long
// name and a caller's fixed buffer.
fn upperTagName(tag_name: *String, allocator: Allocator) []const u8 {
    const tag = tag_name.str();
    return std.ascii.allocUpperString(allocator, tag) catch {
        log.info(.dom, "tag.long.name", .{ .name = tag });
        return tag;
    };
}

// For the element types that store a Tag, whose name is always @tagName(tag).
fn upperTag(tag: Tag) []const u8 {
    @setEvalBranchQuota(10_000);
    return switch (tag) {
        inline else => |t| comptime upperLiteral(@tagName(t)),
    };
}

fn upperLiteral(comptime lower: []const u8) *const [lower.len]u8 {
    comptime {
        var upper: [lower.len]u8 = undefined;
        _ = std.ascii.upperString(&upper, lower);
        const final = upper;
        return &final;
    }
}

pub fn getTag(self: *const Element) Tag {
    return switch (self._type) {
        .html => blk: {
            const he = self.subtype(Html);
            // Single-tag types share the tag's value (see Html.Type)
            const raw = @backingInt(he._type);
            if (raw < tag_count) {
                break :blk @fromBackingInt(@intCast(raw));
            }
            break :blk switch (he._type) {
                .generic => he.subtype(Html.Generic)._tag,
                .heading => he.subtype(Html.Heading)._tag,
                .media => switch (he.subtype(Html.Media)._type) {
                    .audio => .audio,
                    .video => .video,
                    .generic => .media,
                },
                .mod => he.subtype(Html.Mod)._tag,
                .quote => he.subtype(Html.Quote)._tag,
                .table_cell => he.subtype(Html.TableCell)._tag,
                .table_col => he.subtype(Html.TableCol)._tag,
                .table_section => he.subtype(Html.TableSection)._tag,
                else => unreachable,
            };
        },
        .svg => self.subtype(Svg).getTag(),
    };
}

pub fn setPointerCapture(self: *Element, pointer_id: i32, frame: *Frame) !void {
    return user_input.setPointerCapture(self, pointer_id, frame);
}

pub fn releasePointerCapture(self: *Element, pointer_id: i32, frame: *Frame) !void {
    return user_input.releasePointerCapture(self, pointer_id, frame);
}

pub fn hasPointerCapture(self: *Element, pointer_id: i32, frame: *Frame) bool {
    return user_input.hasPointerCapture(self, pointer_id, frame);
}

pub fn ownerFrame(self: *const Element, frame: *const Frame) ?*Frame {
    return self.asConstNode().ownerFrame(frame);
}

pub const tag_count = @typeInfo(Tag).@"enum".field_names.len;

pub const Tag = enum {
    a,
    abbr,
    acronym,
    address,
    audio,
    area,
    aside,
    article,
    b,
    blockquote,
    body,
    br,
    button,
    base,
    basefont,
    bdi,
    bdo,
    big,
    canvas,
    caption,
    center,
    circle,
    cite,
    code,
    col,
    colgroup,
    custom,
    data,
    datalist,
    dd,
    details,
    del,
    dfn,
    dialog,
    dir,
    div,
    dl,
    dt,
    embed,
    ellipse,
    em,
    fieldset,
    figcaption,
    figure,
    frame,
    frameset,
    form,
    font,
    footer,
    g,
    h1,
    h2,
    h3,
    h4,
    h5,
    h6,
    head,
    header,
    heading,
    hgroup,
    hr,
    html,
    i,
    iframe,
    img,
    input,
    ins,
    kbd,
    label,
    legend,
    li,
    line,
    link,
    main,
    map,
    mark,
    marquee,
    media,
    menu,
    meta,
    meter,
    nav,
    nobr,
    noembed,
    noframes,
    noscript,
    object,
    ol,
    optgroup,
    option,
    output,
    p,
    path,
    param,
    picture,
    plaintext,
    polygon,
    polyline,
    pre,
    progress,
    q,
    rb,
    rect,
    rp,
    rt,
    rtc,
    ruby,
    s,
    samp,
    script,
    search,
    section,
    select,
    slot,
    small,
    source,
    span,
    strike,
    strong,
    style,
    sub,
    summary,
    sup,
    svg,
    table,
    time,
    tbody,
    td,
    text,
    template,
    textarea,
    tfoot,
    th,
    thead,
    title,
    tr,
    track,
    tt,
    u,
    ul,
    @"var",
    video,
    wbr,
    unknown,

    // If the tag is "unknown", we can't use the optimized tag matching, but
    // need to fallback to the actual tag name
    pub fn parseForMatch(lower: []const u8) ?Tag {
        const tag = std.meta.stringToEnum(Tag, lower) orelse return null;
        return switch (tag) {
            .unknown, .custom => null,
            // groupings, not element names (h1-h6, audio/video)
            .heading, .media => null,
            else => tag,
        };
    }

    pub fn isBlock(self: Tag) bool {
        // zig fmt: off
        return switch (self) {
            // Semantic Layout
            .article, .aside, .footer, .header, .main, .nav, .section,
            // Grouping / Containers
            .address, .center, .div, .fieldset, .figcaption, .figure, .p, .search,
            // Headings
            .h1, .h2, .h3, .h4, .h5, .h6,
            // Lists
            .dl, .ol, .ul,
            // Preformatted / Quotes
            .blockquote, .plaintext, .pre,
            // Tables
            .table,
            // Other
            .hr,
            => true,
            else => false,
        };
        // zig fmt: on
    }

    // Replaced elements and form controls: sized by what they show, never
    // stretched to their container.
    pub fn isReplacedOrControl(self: Tag) bool {
        return switch (self) {
            .img, .iframe, .canvas, .video, .audio, .media, .object, .embed, .svg, .input, .select, .textarea, .button, .meter, .progress => true,
            else => false,
        };
    }

    pub fn isMetadata(self: Tag) bool {
        return switch (self) {
            .base, .head, .link, .meta, .noscript, .script, .style, .template, .title => true,
            else => false,
        };
    }

    // UA stylesheet display:none defaults per HTML Rendering §15.3.1
    // "Hidden elements" (https://html.spec.whatwg.org/multipage/rendering.html#hidden-elements).
    pub fn isHiddenByUaStylesheet(self: Tag) bool {
        return switch (self) {
            .area,
            .base,
            .basefont,
            .datalist,
            .head,
            .link,
            .meta,
            .noembed,
            .noframes,
            .noscript,
            .param,
            .rp,
            .script,
            .style,
            .template,
            .title,
            => true,
            else => false,
        };
    }
};

// Node.getTagNameCollection keeps these names in a map key without copying
// them, so they have to fit inline in a String.
comptime {
    @setEvalBranchQuota(100_000);
    for (std.enums.values(Tag)) |tag| {
        const name = @tagName(tag);
        if (name.len > 12 and Tag.parseForMatch(name) != null) {
            @compileError("Tag '" ++ name ++ "' doesn't fit inline in a String, see Node.getTagNameCollection");
        }
    }
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Element);

    pub const Meta = struct {
        pub const name = "Element";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const tagName = bridge.accessor(_tagName, null, .{});
    fn _tagName(self: *Element, frame: *Frame) []const u8 {
        return self.getTagNameSpec(frame.local_arena);
    }
    // the frame-aware variant returns the original URI for namespaces
    // outside the built-in set instead of the placeholder
    pub const namespaceURI = bridge.accessor(Element.getNamespaceUri, null, .{});

    pub const outerHTML = bridge.accessor(_getOuterHTML, _setOuterHTML, .{ .ce_reactions = true });
    fn _getOuterHTML(self: *Element, frame: *Frame) ![]const u8 {
        // local_arena: serialization is read-only and the returned string is
        // converted to v8 before this call returns. No JS runs in between.
        var buf = std.Io.Writer.Allocating.init(frame.local_arena);
        try self.getOuterHTML(&buf.writer, frame);
        return buf.written();
    }
    fn _setOuterHTML(self: *Element, value: js.Value, frame: *Frame) !void {
        // `[LegacyNullToEmptyString] DOMString`: a JS null becomes "", not "null".
        return self.setOuterHTML(if (value.isNull()) "" else try value.toZig([]const u8), frame);
    }

    pub const innerHTML = bridge.accessor(_getInnerHTML, _setInnerHTML, .{ .ce_reactions = true });
    fn _getInnerHTML(self: *Element, frame: *Frame) ![]const u8 {
        // local_arena: read-only serialization, result converted to v8 before
        // returning; no JS runs in between.
        var buf = std.Io.Writer.Allocating.init(frame.local_arena);
        try self.getInnerHTML(&buf.writer, frame);
        return buf.written();
    }
    fn _setInnerHTML(self: *Element, value: js.Value, frame: *Frame) !void {
        // `[LegacyNullToEmptyString] DOMString`: a JS null becomes "", not "null".
        return self.setInnerHTML(if (value.isNull()) "" else try value.toZig([]const u8), frame);
    }

    pub const getHTML = bridge.function(_getHTML, .{});
    const GetHTMLOpts = struct {
        serializableShadowRoots: bool = false,
        shadowRoots: []const *ShadowRoot = &.{},
    };
    fn _getHTML(self: *Element, opts_: ?GetHTMLOpts, frame: *Frame) ![]const u8 {
        const opts = opts_ orelse GetHTMLOpts{};
        var buf = std.Io.Writer.Allocating.init(frame.local_arena);
        try self.getHTML(.{
            .shadow_roots = opts.shadowRoots,
            .serializable_shadow_roots = opts.serializableShadowRoots,
        }, &buf.writer, frame);
        return buf.written();
    }

    pub const prefix = bridge.accessor(Element._prefix, null, .{});

    pub const setAttribute = bridge.function(_setAttribute, .{ .ce_reactions = true });
    fn _setAttribute(self: *Element, name: String, value: js.Value, frame: *Frame) !void {
        return self.setAttribute(name, .wrap(try value.toStringSlice()), frame);
    }

    pub const setAttributeNS = bridge.function(_setAttributeNS, .{ .ce_reactions = true });
    fn _setAttributeNS(self: *Element, maybe_ns: ?[]const u8, qn: []const u8, value: js.Value, frame: *Frame) !void {
        return self.setAttributeNS(maybe_ns, qn, .wrap(try value.toStringSlice()), frame);
    }

    pub const localName = bridge.accessor(Element.getLocalName, null, .{});
    pub const id = bridge.accessor(struct {
        fn wrap(self: *const Element) []const u8 {
            return self.getId() orelse "";
        }
    }.wrap, Element.setId, .{ .ce_reactions = true });
    pub const slot = bridge.accessor(struct {
        fn wrap(self: *const Element) []const u8 {
            return self.getSlot() orelse "";
        }
    }.wrap, Element.setSlot, .{ .ce_reactions = true, .unscopable = true });
    pub const role = ariaAccessor("role");
    pub const ariaAtomic = ariaAccessor("aria-atomic");
    pub const ariaAutoComplete = ariaAccessor("aria-autocomplete");
    pub const ariaBrailleLabel = ariaAccessor("aria-braillelabel");
    pub const ariaBrailleRoleDescription = ariaAccessor("aria-brailleroledescription");
    pub const ariaBusy = ariaAccessor("aria-busy");
    pub const ariaChecked = ariaAccessor("aria-checked");
    pub const ariaColCount = ariaAccessor("aria-colcount");
    pub const ariaColIndex = ariaAccessor("aria-colindex");
    pub const ariaColIndexText = ariaAccessor("aria-colindextext");
    pub const ariaColSpan = ariaAccessor("aria-colspan");
    pub const ariaCurrent = ariaAccessor("aria-current");
    pub const ariaDescription = ariaAccessor("aria-description");
    pub const ariaDisabled = ariaAccessor("aria-disabled");
    pub const ariaExpanded = ariaAccessor("aria-expanded");
    pub const ariaHasPopup = ariaAccessor("aria-haspopup");
    pub const ariaHidden = ariaAccessor("aria-hidden");
    pub const ariaInvalid = ariaAccessor("aria-invalid");
    pub const ariaKeyShortcuts = ariaAccessor("aria-keyshortcuts");
    pub const ariaLabel = ariaAccessor("aria-label");
    pub const ariaLevel = ariaAccessor("aria-level");
    pub const ariaLive = ariaAccessor("aria-live");
    pub const ariaModal = ariaAccessor("aria-modal");
    pub const ariaMultiLine = ariaAccessor("aria-multiline");
    pub const ariaMultiSelectable = ariaAccessor("aria-multiselectable");
    pub const ariaOrientation = ariaAccessor("aria-orientation");
    pub const ariaPlaceholder = ariaAccessor("aria-placeholder");
    pub const ariaPosInSet = ariaAccessor("aria-posinset");
    pub const ariaPressed = ariaAccessor("aria-pressed");
    pub const ariaReadOnly = ariaAccessor("aria-readonly");
    pub const ariaRelevant = ariaAccessor("aria-relevant");
    pub const ariaRequired = ariaAccessor("aria-required");
    pub const ariaRoleDescription = ariaAccessor("aria-roledescription");
    pub const ariaRowCount = ariaAccessor("aria-rowcount");
    pub const ariaRowIndex = ariaAccessor("aria-rowindex");
    pub const ariaRowIndexText = ariaAccessor("aria-rowindextext");
    pub const ariaRowSpan = ariaAccessor("aria-rowspan");
    pub const ariaSelected = ariaAccessor("aria-selected");
    pub const ariaSetSize = ariaAccessor("aria-setsize");
    pub const ariaSort = ariaAccessor("aria-sort");
    pub const ariaValueMax = ariaAccessor("aria-valuemax");
    pub const ariaValueMin = ariaAccessor("aria-valuemin");
    pub const ariaValueNow = ariaAccessor("aria-valuenow");
    pub const ariaValueText = ariaAccessor("aria-valuetext");
    pub const className = bridge.accessor(struct {
        fn wrap(self: *const Element) []const u8 {
            return self.getClassName() orelse "";
        }
    }.wrap, Element.setClassName, .{ .ce_reactions = true });
    pub const classList = bridge.accessor(Element.getClassList, Element.setClassList, .{ .ce_reactions = true });
    pub const part = bridge.accessor(Element.getPartList, Element.setPartList, .{ .ce_reactions = true });
    pub const attributes = bridge.accessor(Element.getAttributeNamedNodeMap, null, .{});
    pub const hasAttribute = bridge.function(Element.hasAttribute, .{});
    pub const hasAttributeNS = bridge.function(Element.hasAttributeNS, .{});
    pub const hasAttributes = bridge.function(Element.hasAttributes, .{});
    pub const getAttribute = bridge.function(Element.getAttribute, .{});
    pub const getAttributeNS = bridge.function(Element.getAttributeNS, .{});
    pub const getAttributeNode = bridge.function(Element.getAttributeNode, .{});
    pub const getAttributeNodeNS = bridge.function(Element.getAttributeNodeNS, .{});
    pub const setAttributeNode = bridge.function(Element.setAttributeNode, .{ .ce_reactions = true });
    // Attributes don't carry a namespace, so this is setAttributeNode.
    pub const setAttributeNodeNS = bridge.function(Element.setAttributeNode, .{ .ce_reactions = true });
    pub const removeAttribute = bridge.function(Element.removeAttribute, .{ .ce_reactions = true });
    pub const removeAttributeNS = bridge.function(Element.removeAttributeNS, .{ .ce_reactions = true });
    pub const toggleAttribute = bridge.function(Element.toggleAttribute, .{ .ce_reactions = true });
    pub const getAttributeNames = bridge.function(Element.getAttributeNames, .{});
    pub const removeAttributeNode = bridge.function(Element.removeAttributeNode, .{ .ce_reactions = true });
    pub const shadowRoot = bridge.accessor(Element.getShadowRoot, null, .{});
    pub const assignedSlot = bridge.accessor(Element.getAssignedSlot, null, .{});
    pub const attachShadow = bridge.function(_attachShadow, .{});
    pub const insertAdjacentHTML = bridge.function(Element.insertAdjacentHTML, .{ .ce_reactions = true });
    pub const setHTML = bridge.function(Element.setHTML, .{ .ce_reactions = true });
    pub const setHTMLUnsafe = bridge.function(Element.setHTMLUnsafe, .{ .ce_reactions = true });
    pub const insertAdjacentElement = bridge.function(Element.insertAdjacentElement, .{ .ce_reactions = true });
    pub const insertAdjacentText = bridge.function(Element.insertAdjacentText, .{ .ce_reactions = true });

    const ShadowRootInit = struct {
        clonable: bool = false,
        delegatesFocus: bool = false,
        mode: String,
        serializable: bool = false,
        slotAssignment: ?String = null,
    };
    fn _attachShadow(self: *Element, init: ShadowRootInit, frame: *Frame) !*ShadowRoot {
        const mode: ShadowRoot.Mode = blk: {
            if (init.mode.eql(comptime .wrap("open"))) break :blk .open;
            if (init.mode.eql(comptime .wrap("closed"))) break :blk .closed;
            return error.InvalidArgument;
        };
        const slot_assignment: ShadowRoot.SlotAssignment = blk: {
            const sa = init.slotAssignment orelse break :blk .named;
            if (sa.eql(comptime .wrap("named"))) break :blk .named;
            if (sa.eql(comptime .wrap("manual"))) break :blk .manual;
            return error.InvalidArgument;
        };
        return self.attachShadow(.{
            .mode = mode,
            .delegates_focus = init.delegatesFocus,
            .slot_assignment = slot_assignment,
            .clonable = init.clonable,
            .serializable = init.serializable,
        }, frame);
    }
    pub const replaceChildren = bridge.function(Element.replaceChildren, .{ .ce_reactions = true, .unscopable = true });
    pub const replaceWith = bridge.function(Element.replaceWith, .{ .ce_reactions = true, .unscopable = true });
    pub const remove = bridge.function(Element.remove, .{ .ce_reactions = true, .unscopable = true });
    pub const append = bridge.function(Element.append, .{ .ce_reactions = true, .unscopable = true });
    pub const prepend = bridge.function(Element.prepend, .{ .ce_reactions = true, .unscopable = true });
    pub const moveBefore = bridge.function(Element.moveBefore, .{ .ce_reactions = true });
    pub const before = bridge.function(Element.before, .{ .ce_reactions = true, .unscopable = true });
    pub const after = bridge.function(Element.after, .{ .ce_reactions = true, .unscopable = true });
    pub const firstElementChild = bridge.accessor(Element.firstElementChild, null, .{});
    pub const lastElementChild = bridge.accessor(Element.lastElementChild, null, .{});
    pub const nextElementSibling = bridge.accessor(Element.nextElementSibling, null, .{});
    pub const previousElementSibling = bridge.accessor(Element.previousElementSibling, null, .{});
    pub const childElementCount = bridge.accessor(Element.getChildElementCount, null, .{});
    pub const matches = bridge.function(Element.matches, .{});
    pub const webkitMatchesSelector = bridge.function(Element.matches, .{});
    pub const querySelector = bridge.function(Element.querySelector, .{});
    pub const querySelectorAll = bridge.function(Element.querySelectorAll, .{});
    pub const closest = bridge.function(Element.closest, .{});
    pub const getAnimations = bridge.function(Element.getAnimations, .{});
    pub const animate = bridge.function(Element.animate, .{});
    pub const checkVisibility = bridge.function(Element.checkVisibility, .{});
    pub const requestFullscreen = bridge.function(Element.requestFullscreen, .{});
    pub const onfullscreenchange = EventTarget.handlerAccessor(Element, "fullscreenchange");
    pub const onfullscreenerror = EventTarget.handlerAccessor(Element, "fullscreenerror");
    pub const clientWidth = bridge.accessor(Element.getClientWidth, null, .{});
    pub const clientHeight = bridge.accessor(Element.getClientHeight, null, .{});
    pub const clientTop = bridge.accessor(Element.getClientTop, null, .{});
    pub const clientLeft = bridge.accessor(Element.getClientLeft, null, .{});
    pub const scrollTop = bridge.accessor(Element.getScrollTop, Element.setScrollTop, .{});
    pub const scrollLeft = bridge.accessor(Element.getScrollLeft, Element.setScrollLeft, .{});
    pub const scrollHeight = bridge.accessor(Element.getScrollHeight, null, .{});
    pub const scrollWidth = bridge.accessor(Element.getScrollWidth, null, .{});
    pub const getClientRects = bridge.function(struct {
        fn wrap(self: *Element, frame: *Frame) ![]js.NoIdentity(DOMRect) {
            if (!self.isVisible(frame)) {
                return &.{};
            }
            const rects = try frame.local_arena.alloc(js.NoIdentity(DOMRect), 1);
            rects[0] = .wrap(try DOMRect.create(self.boundingClientRectValuesForVisible(frame), frame._factory));
            return rects;
        }
    }.wrap, .{});
    pub const getBoundingClientRect = bridge.function(struct {
        fn wrap(self: *Element, frame: *Frame) !js.NoIdentity(DOMRect) {
            return .wrap(try DOMRect.create(self.boundingClientRectValues(frame), frame._factory));
        }
    }.wrap, .{});
    pub const getElementsByTagName = bridge.function(Element.getElementsByTagName, .{});
    pub const getElementsByTagNameNS = bridge.function(Element.getElementsByTagNameNS, .{});
    pub const getElementsByClassName = bridge.function(Element.getElementsByClassName, .{});
    pub const children = bridge.accessor(Element.getChildren, null, .{ .cache = .{ .private = "children" } });
    pub const setPointerCapture = bridge.function(Element.setPointerCapture, .{});
    pub const releasePointerCapture = bridge.function(Element.releasePointerCapture, .{});
    pub const hasPointerCapture = bridge.function(Element.hasPointerCapture, .{});
    pub const scrollIntoView = bridge.function(Element.scrollIntoView, .{});
    pub const scrollIntoViewIfNeeded = bridge.function(Element.scrollIntoViewIfNeeded, .{});
    pub const scroll = bridge.function(Element.scrollTo, .{});
    pub const scrollTo = bridge.function(Element.scrollTo, .{});
    pub const scrollBy = bridge.function(Element.scrollBy, .{});

    fn ariaAccessor(comptime attr: []const u8) js.bridge.Accessor {
        const R = struct {
            pub fn get(self: *const Element) ?[]const u8 {
                return self.getAttributeSafe(.wrap(attr));
            }

            pub fn set(self: *Element, value: ?[]const u8, frame: *Frame) !void {
                if (value) |v| {
                    try self.setAttributeSafe(.wrap(attr), .wrap(v), frame);
                } else {
                    try self.removeAttribute(.wrap(attr), frame);
                }
            }
        };
        return bridge.accessor(R.get, R.set, .{ .ce_reactions = true });
    }
};

pub const Build = struct {
    // Calls `func_name` with `args` on the most specific type where it is
    // implement. This could be on the Element itself.
    pub fn call(self: *const Element, comptime func_name: []const u8, args: anytype) !bool {
        switch (self._type) {
            inline else => |tag| {
                const S = Subtype(tag);
                if (@hasDecl(S, "Build")) {
                    // The inner type has its own "call" method. Defer to it.
                    if (@hasDecl(S.Build, "call")) {
                        return S.Build.call(self.subtype(S), func_name, args);
                    }

                    // The inner type implements this function. Call it and we're done.
                    if (@hasDecl(S, func_name)) {
                        return @call(.auto, @field(S, func_name), args);
                    }
                }
            },
        }

        if (@hasDecl(Element.Build, func_name)) {
            // Our last resort - the element implements this function.
            try @call(.auto, @field(Element.Build, func_name), args);
            return true;
        }

        // inform our caller (the Node) that we didn't find anything that implemented
        // func_name and it should keep searching for a match.
        return false;
    }
};

const testing = @import("../../testing.zig");
test "WebApi: Element" {
    try testing.htmlRunner("element", .{});
}

test "Element: scroll extent" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const root = try frame.window._document.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, root.asNode(),
        \\<div style="height: 100px; overflow: auto"><div style="height: 500px"></div></div>
        \\<div style="height: 100px; overflow: auto">text, and no element child to measure</div>
    );
    const box = root.asNode().firstChild().?.as(Element);
    const text = box.nextElementSibling().?;

    try box.setScrollTop(9999, frame);
    try testing.expectEqual(400, box.getScrollTop(frame));
    try box.setScrollTop(-1, frame);
    try testing.expectEqual(0, box.getScrollTop(frame));

    // Its text fits: nothing to scroll
    try text.setScrollTop(9999, frame);
    try testing.expectEqual(0, text.getScrollTop(frame));
}

test "Element: getTag for every tag name" {
    // getTag casts Html.Type to Tag, so the two enums must stay aligned. Names
    // that aren't HTML elements (svg tags, internal ones) create an unknown
    // element.
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var matched: usize = 0;
    inline for (@typeInfo(Tag).@"enum".field_names) |name| {
        const el = try frame.window._document.createElement(name, null, frame);
        const tag = el.getTag();
        if (tag == @field(Tag, name)) {
            matched += 1;
        } else if (tag != .unknown) {
            std.debug.print("createElement(\"{s}\") has tag {t}\n", .{ name, tag });
            return error.TagMismatch;
        }
    }
    // Most names are HTML elements, so the check above isn't vacuous
    try testing.expect(matched > 100);
}

test "Element: div chain slot size" {
    // Guard against accidental growth: new Element fields (e.g. _flags) must
    // fit in existing padding. Debug is larger from the _proto_canary fields.
    const Div = @import("element/html/Div.zig");
    const slot = comptime Factory.chainOffsetOf(Div, Div) + @sizeOf(Div);
    try testing.expectEqual(if (comptime lp.IS_DEBUG) 80 else 60, slot);
}
