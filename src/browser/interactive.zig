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

const Frame = @import("Frame.zig");
const URL = @import("URL.zig");
const Regex = @import("../Regex.zig");
const TreeWalker = @import("webapi/TreeWalker.zig");
const Label = @import("webapi/element/html/Label.zig");
const AXNode = @import("../server/cdp/AXNode.zig");
const Element = @import("webapi/Element.zig");
const Node = @import("webapi/Node.zig");
const EventTarget = @import("webapi/EventTarget.zig");
const popover = @import("webapi/element/popover.zig");
const EventManagerBase = @import("EventManagerBase.zig");
const truncateUtf8 = @import("../string.zig").truncateUtf8;

/// Longest accessible name serialized in JSON output. Matching in
/// `findInteractiveElements` still runs against the full `name`.
pub const max_name_bytes = 120;

const Allocator = std.mem.Allocator;

const InteractivityType = enum {
    native,
    aria,
    contenteditable,
    listener,
    focusable,
};

/// Whether a control sits in something drawn over the page.
const Overlay = struct {
    /// In a `position: fixed` box.
    fixed: bool = false,
    /// In an open `<dialog>`, a `role=dialog`/`alertdialog` subtree, an
    /// `aria-modal` one, or an open popover.
    dialog: bool = false,

    pub fn any(self: Overlay) bool {
        return self.fixed or self.dialog;
    }
};

pub const InteractiveElement = struct {
    backendNodeId: ?u32 = null,
    node: *Node,
    tag_name: []const u8,
    role: ?[]const u8,
    name: ?[]const u8,
    interactivity_type: InteractivityType,
    listener_types: []const []const u8,
    disabled: bool,
    tab_index: i32,
    id: ?[]const u8,
    class: ?[]const u8,
    href: ?[]const u8,
    input_type: ?[]const u8,
    value: ?[]const u8,
    element_name: ?[]const u8,
    placeholder: ?[]const u8,
    overlay: Overlay,

    pub fn jsonStringify(self: *const InteractiveElement, jw: anytype) !void {
        try jw.beginObject();

        if (self.backendNodeId) |id| {
            try jw.objectField("backendNodeId");
            try jw.write(id);
        }

        try jw.objectField("tagName");
        try jw.write(self.tag_name);

        try jw.objectField("role");
        try jw.write(self.role);

        try jw.objectField("name");
        try jw.write(if (self.name) |n| truncateUtf8(n, max_name_bytes) else null);

        try jw.objectField("type");
        try jw.write(@tagName(self.interactivity_type));

        if (self.listener_types.len > 0) {
            try jw.objectField("listeners");
            try jw.beginArray();
            for (self.listener_types) |lt| {
                try jw.write(lt);
            }
            try jw.endArray();
        }

        if (self.disabled) {
            try jw.objectField("disabled");
            try jw.write(true);
        }

        if (self.overlay.any()) {
            try jw.objectField("overlay");
            try jw.write(self.overlay);
        }

        try jw.objectField("tabIndex");
        try jw.write(self.tab_index);

        if (self.id) |v| {
            try jw.objectField("id");
            try jw.write(v);
        }

        if (self.class) |v| {
            try jw.objectField("class");
            try jw.write(v);
        }

        if (self.href) |v| {
            try jw.objectField("href");
            try jw.write(v);
        }

        if (self.input_type) |v| {
            try jw.objectField("inputType");
            try jw.write(v);
        }

        if (self.value) |v| {
            try jw.objectField("value");
            try jw.write(v);
        }

        if (self.element_name) |v| {
            try jw.objectField("elementName");
            try jw.write(v);
        }

        if (self.placeholder) |v| {
            try jw.objectField("placeholder");
            try jw.write(v);
        }

        try jw.endObject();
    }
};

/// Populate backendNodeId on each interactive element by registering
/// their nodes in the given registry. Works with both CDP and MCP registries.
pub fn registerNodes(elements: []InteractiveElement, registry: anytype) !void {
    for (elements) |*el| {
        const registered = try registry.register(el.node);
        el.backendNodeId = registered.id;
    }
}

/// Collect all interactive elements under `root`.
pub fn collectInteractiveElements(
    root: *Node,
    arena: Allocator,
    frame: *Frame,
) ![]InteractiveElement {
    return walkInteractive(root, arena, frame, .{});
}

pub const Name = union(enum) {
    /// Case-insensitive.
    substring: []const u8,
    /// Unanchored.
    regex: Regex,
};

const FindFilter = struct {
    /// Exact role match (case-insensitive). When null, role is not filtered.
    role: ?[]const u8 = null,
    /// Accessible-name match. When null, name is not filtered.
    name: ?Name = null,
    /// Stop walking once this many matches accumulate. When null, walks the full subtree.
    max: ?usize = null,
};

/// Like `collectInteractiveElements` but filters by role and/or accessible
/// name during the walk and can stop early at `filter.max`. Skips the expensive
/// accessible-name resolution for elements that already fail the role filter.
pub fn findInteractiveElements(
    root: *Node,
    arena: Allocator,
    frame: *Frame,
    filter: FindFilter,
) ![]InteractiveElement {
    return walkInteractive(root, arena, frame, filter);
}

fn walkInteractive(
    root: *Node,
    arena: Allocator,
    frame: *Frame,
    filter: FindFilter,
) ![]InteractiveElement {
    // Pre-build a map of event_target pointer → event type names,
    // so classify and getListenerTypes are both O(1) per element.
    const listener_targets = try buildListenerTargetMap(frame, arena);

    var label_index: Label.LabelByForIndex = .{};

    var results: std.ArrayList(InteractiveElement) = .empty;

    if (root.is(Element)) |root_el| {
        // root is outside of the tree walk, so check its visibility upfront.
        if (!root_el.isVisible(frame)) {
            return &.{};
        }
    }

    // The flat tree, as the semantic tree walks it: shadow content counts.
    var tw = TreeWalker.Flat.init(root, .{ .frame = frame });
    while (tw.next()) |node| {
        const el = node.is(Element) orelse continue;

        switch (el.getTag()) {
            .script, .style, .link, .meta, .head, .noscript, .template => {
                // Skip non-visual elements (and their children) that are never
                // user-interactive.
                tw.skipChildren();
                continue;
            },
            else => {},
        }

        // Not just the element's own display: a slotted element inherits
        // from its slot.
        const owner = el.ownerFrame(frame) orelse {
            tw.skipChildren();
            continue;
        };
        switch (owner._style_manager.rendering(el)) {
            .none => {
                tw.skipChildren();
                continue;
            },
            // A descendant can set visibility back to visible.
            .invisible => continue,
            .visible => {},
        }

        const html_el = el.is(Element.Html) orelse continue;

        const itype = classifyInteractivity(frame, el, html_el, listener_targets) orelse continue;

        const axn = AXNode.fromNode(node);
        const role = axRole(axn);
        if (filter.role) |rf| {
            const r = role orelse continue;
            if (!std.ascii.eqlIgnoreCase(r, rf)) continue;
        }

        // Names walk labels and text; filter on role first. Role-less elements
        // (listener/tabindex only) sit outside AccName; their text is the only handle.
        const name = try axn.getName(frame, arena, &label_index) orelse
            if (role == null) try getTextContent(node, arena) else null;
        if (filter.name) |nf| {
            const n = name orelse continue;
            const hit = switch (nf) {
                .substring => |s| std.ascii.findIgnoreCase(n, s) != null,
                .regex => |re| re.matches(n),
            };
            if (!hit) continue;
        }

        const listener_types = getListenerTypes(el.asEventTarget(), listener_targets);

        try results.append(arena, .{
            .node = node,
            .tag_name = el.getTagNameLower(),
            .role = role,
            .name = name,
            .interactivity_type = itype,
            .listener_types = listener_types,
            .disabled = el.isDisabled() or el.asNode().isAriaDisabled(owner),
            .tab_index = html_el.getTabIndex(),
            .id = el.getId(),
            .class = el.getClassName(),
            .href = if (el.getAttributeInterned("href")) |href|
                URL.resolve(arena, frame.base(), href, .{ .encoding = frame.charset }) catch href
            else
                null,
            .input_type = getInputType(el),
            .value = getInputValue(el),
            .element_name = el.getName(),
            .placeholder = el.getAttributeInterned("placeholder"),
            .overlay = overlayOf(el, owner),
        });

        if (filter.max) |m| {
            if (results.items.len >= m) break;
        }
    }

    return results.items;
}

pub const ListenerTargetMap = std.AutoHashMapUnmanaged(usize, std.ArrayList([]const u8));

/// Pre-build a map from event_target pointer → list of event type names.
/// This lets both classifyInteractivity (O(1) "has any?") and
/// getListenerTypes (O(1) "which ones?") avoid re-iterating per element.
pub fn buildListenerTargetMap(frame: *Frame, arena: Allocator) !ListenerTargetMap {
    var map = ListenerTargetMap{};

    // Listeners, event handlers (onclick, ...) included
    var it = frame.page_group.event_listeners.lookup.iterator();
    while (it.next()) |entry| {
        var next: ?*EventManagerBase.TypeListeners = entry.value_ptr.*;
        while (next) |type_listeners| : (next = type_listeners.next) {
            if (type_listeners.list.first != null) {
                const gop = try map.getOrPut(arena, entry.key_ptr.*);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(arena, type_listeners.typ.str());
            }
        }
    }

    return map;
}

pub fn classifyInteractivity(
    frame: *Frame,
    el: *Element,
    html_el: *Element.Html,
    listener_targets: ListenerTargetMap,
) ?InteractivityType {
    if (el.hasPointerEventsNone(frame)) return null;

    // 1. Native interactive by tag
    switch (el.getTag()) {
        .button, .summary, .details, .select, .textarea => return .native,
        .a, .area => {
            if (el.getAttributeInterned("href") != null) return .native;
        },
        .input => {
            if (el.is(Element.Html.Input)) |input| {
                if (input._input_type != .hidden) return .native;
            }
        },
        else => {},
    }

    // 2. ARIA interactive role
    if (explicitRole(el)) |role| {
        if (isInteractiveRole(role)) return .aria;
    }

    // 3. contenteditable
    if (el.getAttributeInterned("contenteditable")) |ce| {
        if (ce.len == 0 or std.ascii.eqlIgnoreCase(ce, "true")) return .contenteditable;
    }

    // 4. Event listeners (addEventListener or inline handlers)
    const et_ptr = @intFromPtr(html_el.asEventTarget());
    if (listener_targets.get(et_ptr) != null) return .listener;

    // 5. Explicitly focusable via tabindex.
    // Only count elements with an EXPLICIT tabindex attribute,
    // since getTabIndex() returns 0 for all interactive tags by default
    // (including anchors without href and hidden inputs).
    if (el.getAttributeInterned("tabindex")) |_| {
        if (html_el.getTabIndex() >= 0) return .focusable;
    }

    return null;
}

pub fn isInteractiveRole(role: []const u8) bool {
    const MAX_LEN = "menuitemcheckbox".len;
    if (role.len > MAX_LEN) return false;
    var buf: [MAX_LEN]u8 = undefined;
    const lowered = std.ascii.lowerString(&buf, role);
    const interactive_roles = std.StaticStringMap(void).initComptime(.{
        .{ "button", {} },
        .{ "checkbox", {} },
        .{ "combobox", {} },
        .{ "iframe", {} },
        .{ "link", {} },
        .{ "listbox", {} },
        .{ "menuitem", {} },
        .{ "menuitemcheckbox", {} },
        .{ "menuitemradio", {} },
        .{ "option", {} },
        .{ "radio", {} },
        .{ "searchbox", {} },
        .{ "slider", {} },
        .{ "spinbutton", {} },
        .{ "switch", {} },
        .{ "tab", {} },
        .{ "textbox", {} },
        .{ "treeitem", {} },
    });
    return interactive_roles.has(lowered);
}

pub fn isContentRole(role: []const u8) bool {
    const MAX_LEN = "columnheader".len;
    if (role.len > MAX_LEN) return false;
    var buf: [MAX_LEN]u8 = undefined;
    const lowered = std.ascii.lowerString(&buf, role);
    const content_roles = std.StaticStringMap(void).initComptime(.{
        .{ "article", {} },
        .{ "cell", {} },
        .{ "columnheader", {} },
        .{ "gridcell", {} },
        .{ "heading", {} },
        .{ "listitem", {} },
        .{ "main", {} },
        .{ "navigation", {} },
        .{ "region", {} },
        .{ "rowheader", {} },
    });
    return content_roles.has(lowered);
}

/// The `position` half comes from the cascade, which resolves it down the
/// tree; the dialog half walks up, since a dialog is a subtree and not a
/// style.
fn overlayOf(el: *Element, owner: *Frame) Overlay {
    var out: Overlay = .{ .fixed = owner._style_manager.inFixedBox(el) };
    var current: ?*Element = el;
    while (current) |ancestor| : (current = ancestor.asNode().flatTreeParentElement(owner)) {
        if (isDialog(ancestor, owner)) {
            out.dialog = true;
            break;
        }
    }
    return out;
}

fn isDialog(el: *Element, frame: *Frame) bool {
    if (el.is(Element.Html.Dialog)) |dialog| {
        return dialog.getOpen();
    }
    if (popover.isOpen(el, frame)) {
        return true;
    }
    if (explicitRole(el)) |role| {
        if (std.ascii.eqlIgnoreCase(role, "dialog") or std.ascii.eqlIgnoreCase(role, "alertdialog")) return true;
    }
    const modal = el.getAttributeSafe(comptime .wrap("aria-modal")) orelse return false;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, modal, &std.ascii.whitespace), "true");
}

/// The first token of the `role` fallback list that names an ARIA role, in
/// lowercase. Like Chrome, unknown tokens are skipped and deprecated synonyms
/// resolve to their replacement.
pub fn explicitRole(el: *Element) ?[]const u8 {
    // ElementInternals.role is a custom element's default role.
    const attr = el.getAttributeInterned("role") orelse blk: {
        const custom = el.is(Element.Html.Custom) orelse return null;
        const internals = custom._internals orelse return null;
        break :blk internals.getAria("role") orelse return null;
    };
    var it = std.mem.tokenizeAny(u8, attr, &std.ascii.whitespace);
    while (it.next()) |token| {
        if (ariaRole(token)) |role| return role;
    }
    return null;
}

fn ariaRole(token: []const u8) ?[]const u8 {
    // Non-abstract roles of Chrome's aria_properties.json5.
    const roles = std.StaticStringMap(void).initComptime(.{
        .{"alert"},
        .{"alertdialog"},
        .{"application"},
        .{"article"},
        .{"banner"},
        .{"blockquote"},
        .{"button"},
        .{"caption"},
        .{"cell"},
        .{"checkbox"},
        .{"code"},
        .{"columnheader"},
        .{"combobox"},
        .{"comment"},
        .{"complementary"},
        .{"contentinfo"},
        .{"definition"},
        .{"deletion"},
        .{"dialog"},
        .{"doc-abstract"},
        .{"doc-acknowledgments"},
        .{"doc-afterword"},
        .{"doc-appendix"},
        .{"doc-backlink"},
        .{"doc-biblioentry"},
        .{"doc-bibliography"},
        .{"doc-biblioref"},
        .{"doc-chapter"},
        .{"doc-colophon"},
        .{"doc-conclusion"},
        .{"doc-cover"},
        .{"doc-credit"},
        .{"doc-credits"},
        .{"doc-dedication"},
        .{"doc-endnote"},
        .{"doc-endnotes"},
        .{"doc-epigraph"},
        .{"doc-epilogue"},
        .{"doc-errata"},
        .{"doc-example"},
        .{"doc-footnote"},
        .{"doc-foreword"},
        .{"doc-glossary"},
        .{"doc-glossref"},
        .{"doc-index"},
        .{"doc-introduction"},
        .{"doc-noteref"},
        .{"doc-notice"},
        .{"doc-pagebreak"},
        .{"doc-pagefooter"},
        .{"doc-pageheader"},
        .{"doc-pagelist"},
        .{"doc-part"},
        .{"doc-preface"},
        .{"doc-prologue"},
        .{"doc-pullquote"},
        .{"doc-qna"},
        .{"doc-subtitle"},
        .{"doc-tip"},
        .{"doc-toc"},
        .{"document"},
        .{"emphasis"},
        .{"feed"},
        .{"figure"},
        .{"form"},
        .{"generic"},
        .{"graphics-document"},
        .{"graphics-object"},
        .{"graphics-symbol"},
        .{"grid"},
        .{"gridcell"},
        .{"group"},
        .{"heading"},
        .{"image"},
        .{"insertion"},
        .{"link"},
        .{"list"},
        .{"listbox"},
        .{"listitem"},
        .{"log"},
        .{"main"},
        .{"mark"},
        .{"marquee"},
        .{"math"},
        .{"menu"},
        .{"menubar"},
        .{"menuitem"},
        .{"menuitemcheckbox"},
        .{"menuitemradio"},
        .{"meter"},
        .{"navigation"},
        .{"none"},
        .{"note"},
        .{"option"},
        .{"paragraph"},
        .{"progressbar"},
        .{"radio"},
        .{"radiogroup"},
        .{"region"},
        .{"row"},
        .{"rowgroup"},
        .{"rowheader"},
        .{"scrollbar"},
        .{"search"},
        .{"searchbox"},
        .{"sectionfooter"},
        .{"sectionheader"},
        .{"separator"},
        .{"slider"},
        .{"spinbutton"},
        .{"status"},
        .{"strong"},
        .{"subscript"},
        .{"suggestion"},
        .{"superscript"},
        .{"switch"},
        .{"tab"},
        .{"table"},
        .{"tablist"},
        .{"tabpanel"},
        .{"term"},
        .{"textbox"},
        .{"time"},
        .{"timer"},
        .{"toolbar"},
        .{"tooltip"},
        .{"tree"},
        .{"treegrid"},
        .{"treeitem"},
    });
    const max_len = "doc-acknowledgments".len;
    if (token.len > max_len) return null;
    var buf: [max_len]u8 = undefined;
    const lowered = std.ascii.lowerString(&buf, token);
    if (roles.getIndex(lowered)) |i| return roles.keys()[i];
    if (std.mem.eql(u8, lowered, "directory")) return "list";
    if (std.mem.eql(u8, lowered, "img")) return "image";
    if (std.mem.eql(u8, lowered, "presentation")) return "none";
    return null;
}

/// Null for elements with no role (interactive only by listener or tabindex).
fn axRole(axn: AXNode) ?[]const u8 {
    const role = axn.getRole() catch return null;
    return if (std.mem.eql(u8, role, "none")) null else role;
}

pub fn getTextContent(node: *Node, arena: Allocator) !?[]const u8 {
    var tw: TreeWalker.FullExcludeSelf = .init(node, .{});

    var arr: std.ArrayList(u8) = .empty;
    var single_chunk: ?[]const u8 = null;

    while (tw.next()) |child| {
        // Skip text inside script/style elements.
        if (child.is(Element)) |el| {
            switch (el.getTag()) {
                .script, .style => {
                    tw.skipChildren();
                    continue;
                },
                else => {},
            }
        }
        if (child.is(Node.CData)) |cdata| {
            if (cdata.is(Node.CData.Text)) |text| {
                const content = std.mem.trim(u8, text.ownData(), &std.ascii.whitespace);
                if (content.len > 0) {
                    if (single_chunk == null and arr.items.len == 0) {
                        single_chunk = content;
                    } else {
                        if (single_chunk) |sc| {
                            try arr.appendSlice(arena, sc);
                            try arr.append(arena, ' ');
                            single_chunk = null;
                        }
                        try arr.appendSlice(arena, content);
                        try arr.append(arena, ' ');
                    }
                }
            }
        }
    }

    if (single_chunk) |sc| return sc;
    if (arr.items.len == 0) return null;

    // strip out trailing space
    return arr.items[0 .. arr.items.len - 1];
}

fn getInputType(el: *Element) ?[]const u8 {
    if (el.is(Element.Html.Input)) |input| {
        return input._input_type.toString();
    }
    return null;
}

fn getInputValue(el: *Element) ?[]const u8 {
    if (el.is(Element.Html.Input)) |input| {
        return input.getRedactedValue();
    }
    return null;
}

/// Get all event listener types registered on this target.
fn getListenerTypes(target: *EventTarget, listener_targets: ListenerTargetMap) []const []const u8 {
    if (listener_targets.get(@intFromPtr(target))) |types| return types.items;
    return &.{};
}

const testing = @import("../testing.zig");

fn testInteractive(html: []const u8) ![]InteractiveElement {
    const frame = try testing.createFrame();
    errdefer testing.test_session.closeAllPages();

    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), html);

    return collectInteractiveElements(div.asNode(), frame.call_arena, frame);
}

/// Attached to the document so `<label for>` resolves.
fn testInteractiveInBody(html: []const u8) ![]InteractiveElement {
    const frame = try testing.createFrame();
    errdefer testing.test_session.closeAllPages();

    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    _ = try doc.asNode().appendChild(div.asNode(), frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), html);

    return collectInteractiveElements(div.asNode(), frame.call_arena, frame);
}

test "browser.interactive: a name regex filters the walk" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), "<button>Add to cart</button><button>Cart</button><a href=\"#\">Add item</a>");

    const context = testing.test_app.regex_context;
    const options: Regex.Options = .{ .case_insensitive = true, .unicode = true };

    const starts_add = try context.compile("^add", options, null);
    defer starts_add.deinit();
    const found_add = try findInteractiveElements(div.asNode(), frame.call_arena, frame, .{ .name = .{ .regex = starts_add } });
    try testing.expectEqual(2, found_add.len);
    try testing.expectEqual("Add to cart", found_add[0].name.?);
    try testing.expectEqual("Add item", found_add[1].name.?);

    const only_cart = try context.compile("^cart$", options, null);
    defer only_cart.deinit();
    const found_cart = try findInteractiveElements(div.asNode(), frame.call_arena, frame, .{ .name = .{ .regex = only_cart } });
    try testing.expectEqual(1, found_cart.len);
    try testing.expectEqual("Cart", found_cart[0].name.?);
}

test "browser.interactive: walks the flat tree" {
    var page = try testing.pageTest("cdp/shadow_dom.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const elements = try collectInteractiveElements(frame.window._document.asNode(), frame.call_arena, frame);
    const expected = [_][]const u8{ "Coupon code", "Apply", "in-closed", "in-closed-link" };
    try testing.expectEqual(expected.len, elements.len);
    for (expected, elements) |name, el| try testing.expectEqual(name, el.name.?);
}

test "browser.interactive: a label's `for` stays in its tree" {
    var page = try testing.pageTest("cdp/shadow_dom_refs.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const elements = try collectInteractiveElements(frame.window._document.asNode(), frame.call_arena, frame);
    const expected = [_][]const u8{ "Document label", "shadow-btn", "light-btn", "Shadow label" };
    try testing.expectEqual(expected.len, elements.len);
    for (expected, elements) |name, el| try testing.expectEqual(name, el.name.?);
}

test "browser.interactive: names come from labels, like the tree" {
    const elements = try testInteractiveInBody(
        \\<label for="email">Email address</label><input id="email" type="text">
        \\<label>Password <input type="password"></label>
        \\<span id="q-label">Search</span><input type="search" aria-labelledby="q-label">
        \\<input type="text" placeholder="City">
    );
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(4, elements.len);
    try testing.expectEqual("textbox", elements[0].role.?);
    try testing.expectEqual("Email address", elements[0].name.?);
    try testing.expectEqual("textbox", elements[1].role.?);
    try testing.expectEqual("Password", elements[1].name.?);
    try testing.expectEqual("searchbox", elements[2].role.?);
    try testing.expectEqual("Search", elements[2].name.?);
    try testing.expectEqual("City", elements[3].name.?);
}

test "browser.interactive: an element with no role keeps its text as name" {
    const elements = try testInteractive("<div tabindex=\"0\">Open menu</div>");
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(1, elements.len);
    try testing.expectEqual(null, elements[0].role);
    try testing.expectEqual("Open menu", elements[0].name.?);
}

test "browser.interactive: an element with a role takes only its accessible name" {
    const elements = try testInteractive(
        \\<select><option>Red</option></select>
        \\<textarea>draft</textarea>
        \\<details><summary>More</summary><p>Content</p></details>
    );
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(4, elements.len);
    try testing.expectEqual("combobox", elements[0].role.?);
    try testing.expectEqual(null, elements[0].name);
    try testing.expectEqual("textbox", elements[1].role.?);
    try testing.expectEqual(null, elements[1].name);
    try testing.expectEqual("group", elements[2].role.?);
    try testing.expectEqual(null, elements[2].name);
    try testing.expectEqual("button", elements[3].role.?);
    try testing.expectEqual("More", elements[3].name.?);
}

test "browser.interactive: roles match like Chrome" {
    const elements = try testInteractive(
        \\<div role="BUTTON" tabindex="0">Save</div>
        \\<span role="foo Link">Docs</span>
        \\<div role="foo" tabindex="0">Plain</div>
    );
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(3, elements.len);
    try testing.expectEqual("button", elements[0].role.?);
    try testing.expectEqual("Save", elements[0].name.?);
    try testing.expectEqual("link", elements[1].role.?);
    try testing.expectEqual("Docs", elements[1].name.?);
    try testing.expectEqual(null, elements[2].role);
    try testing.expectEqual("Plain", elements[2].name.?);

    const frame = testing.test_session.currentFrame().?;
    const div = try frame.window._document.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<p role="IMG"></p><p role="Presentation"></p><p role="directory"></p><p role="doc-Acknowledgments"></p><p role=" "></p>
    );
    const expected = [_][]const u8{ "image", "none", "list", "doc-acknowledgments", "" };
    var child = div.firstElementChild();
    for (expected) |role| {
        try testing.expectEqual(role, explicitRole(child.?) orelse "");
        child = child.?.nextElementSibling();
    }
}

test "browser.interactive: button" {
    const elements = try testInteractive("<button>Click me</button>");
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(1, elements.len);
    try testing.expectEqual("button", elements[0].tag_name);
    try testing.expectEqual("button", elements[0].role.?);
    try testing.expectEqual("Click me", elements[0].name.?);
    try testing.expectEqual(InteractivityType.native, elements[0].interactivity_type);
}

test "browser.interactive: anchor with href" {
    const elements = try testInteractive("<a href=\"/page\">Link</a>");
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(1, elements.len);
    try testing.expectEqual("a", elements[0].tag_name);
    try testing.expectEqual("link", elements[0].role.?);
    try testing.expectEqual("Link", elements[0].name.?);
}

test "browser.interactive: anchor without href" {
    const elements = try testInteractive("<a>Not a link</a>");
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(0, elements.len);
}

test "browser.interactive: input types" {
    const elements = try testInteractive(
        \\<input type="text" placeholder="Search">
        \\<input type="hidden" name="csrf">
    );
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(1, elements.len);
    try testing.expectEqual("input", elements[0].tag_name);
    try testing.expectEqual("text", elements[0].input_type.?);
    try testing.expectEqual("Search", elements[0].placeholder.?);
}

test "browser.interactive: select and textarea" {
    const elements = try testInteractive(
        \\<select name="color"><option>Red</option></select>
        \\<textarea name="msg"></textarea>
    );
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(2, elements.len);
    try testing.expectEqual("select", elements[0].tag_name);
    try testing.expectEqual("textarea", elements[1].tag_name);
}

test "browser.interactive: aria role" {
    const elements = try testInteractive("<div role=\"button\">Custom</div>");
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(1, elements.len);
    try testing.expectEqual("div", elements[0].tag_name);
    try testing.expectEqual("button", elements[0].role.?);
    try testing.expectEqual(InteractivityType.aria, elements[0].interactivity_type);
}

test "browser.interactive: aria role token list" {
    const elements = try testInteractive(
        \\<div role="switch checkbox">Fallback</div>
        \\<div role=" button ">Padded</div>
        \\<div role="">Empty</div>
        \\<button role="  ">Blank</button>
    );
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(3, elements.len);
    try testing.expectEqual("switch", elements[0].role.?);
    try testing.expectEqual(InteractivityType.aria, elements[0].interactivity_type);
    try testing.expectEqual("button", elements[1].role.?);
    try testing.expectEqual(InteractivityType.aria, elements[1].interactivity_type);
    try testing.expectEqual("button", elements[2].tag_name);
    try testing.expectEqual("button", elements[2].role.?);
}

test "browser.interactive: contenteditable" {
    const elements = try testInteractive("<div contenteditable=\"true\">Edit me</div>");
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(1, elements.len);
    try testing.expectEqual(InteractivityType.contenteditable, elements[0].interactivity_type);
}

test "browser.interactive: tabindex" {
    const elements = try testInteractive("<div tabindex=\"0\">Focusable</div>");
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(1, elements.len);
    try testing.expectEqual(InteractivityType.focusable, elements[0].interactivity_type);
    try testing.expectEqual(@as(i32, 0), elements[0].tab_index);
}

test "browser.interactive: disabled" {
    const elements = try testInteractive("<button disabled>Off</button>");
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(1, elements.len);
    try testing.expect(elements[0].disabled);
}

test "browser.interactive: disabled by fieldset" {
    const elements = try testInteractive(
        \\<fieldset disabled>
        \\  <button>Disabled</button>
        \\  <legend><button>In legend</button></legend>
        \\</fieldset>
    );
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(2, elements.len);
    // Button outside legend is disabled by fieldset
    try testing.expect(elements[0].disabled);
    // Button inside first legend is NOT disabled
    try testing.expect(!elements[1].disabled);
}

test "browser.interactive: a slotted element inherits its slot's display" {
    var page = try testing.pageTest("cdp/slotted_hidden.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const elements = try collectInteractiveElements(frame.window._document.asNode(), frame.call_arena, frame);
    try testing.expectEqual(1, elements.len);
    try testing.expectEqual("slotted-shown", elements[0].name.?);
}

test "browser.interactive: pointer-events none" {
    const elements = try testInteractive("<button style=\"pointer-events: none;\">Click me</button>");
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(0, elements.len);
}

test "browser.interactive: pointer-events none is case-insensitive" {
    const elements = try testInteractive("<button style=\"pointer-events: NONE;\">Click me</button>");
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(0, elements.len);
}

test "browser.interactive: non-interactive div" {
    const elements = try testInteractive("<div>Just text</div>");
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(0, elements.len);
}

test "browser.interactive: details and summary" {
    const elements = try testInteractive("<details><summary>More</summary><p>Content</p></details>");
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(2, elements.len);
    try testing.expectEqual("details", elements[0].tag_name);
    try testing.expectEqual("summary", elements[1].tag_name);
}

test "browser.interactive: mixed elements" {
    const elements = try testInteractive(
        \\<div>
        \\  <a href="/home">Home</a>
        \\  <p>Some text</p>
        \\  <button id="btn1">Submit</button>
        \\  <input type="email" placeholder="Email">
        \\  <div>Not interactive</div>
        \\  <div role="tab">Tab</div>
        \\</div>
    );
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(4, elements.len);
}

test "browser.interactive: hidden elements are skipped" {
    const elements = try testInteractive(
        \\<button style="display:none">Inline</button>
        \\<button hidden>Attribute</button>
        \\<div style="display:none"><a href="/x">Ancestor</a><input type="text"></div>
        \\<div hidden><button>Ancestor attribute</button></div>
        \\<svg style="display:none"><foreignObject><button>Foreign</button></foreignObject></svg>
        \\<button>Visible</button>
    );
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(1, elements.len);
    try testing.expectEqual("button", elements[0].tag_name);
    try testing.expectEqual("Visible", elements[0].name.?);
}

test "browser.interactive: visibility:hidden elements are skipped" {
    const elements = try testInteractive(
        \\<button style="visibility:hidden">Inline</button>
        \\<div style="visibility:hidden"><a href="/x">Ancestor</a><button style="visibility:visible">Visible again</button></div>
        \\<button style="opacity:0">Transparent</button>
    );
    defer testing.test_session.closeAllPages();
    try testing.expectEqual(2, elements.len);
    try testing.expectEqual("Visible again", elements[0].name.?);
    try testing.expectEqual("Transparent", elements[1].name.?);
}

test "browser.interactive: a control in a fixed box is in an overlay" {
    defer testing.test_session.closeAllPages();
    const elements = try testInteractive(
        \\<div style="position: fixed"><div><button>Accept</button></div></div>
        \\<div style="position: sticky"><button>Menu</button></div>
        \\<div style="position: absolute"><button>Tooltip</button></div>
        \\<div style="position: relative"><button>In the page</button></div>
        \\<button style="position: fixed">Pinned itself</button>
    );

    try testing.expectEqual(5, elements.len);
    try testing.expect(elements[0].overlay.fixed);
    // Only `fixed` is pinned to the viewport. A sticky box lays out in flow and
    // an absolute one scrolls away, so neither counts.
    try testing.expect(!elements[1].overlay.fixed);
    try testing.expect(!elements[2].overlay.fixed);
    try testing.expect(!elements[3].overlay.fixed);
    try testing.expect(elements[4].overlay.fixed);

    for (elements) |el| {
        try testing.expect(!el.overlay.dialog);
    }
}

test "browser.interactive: a control in a dialog is in an overlay" {
    defer testing.test_session.closeAllPages();
    const elements = try testInteractiveInBody(
        \\<dialog open><button>Dismiss</button></dialog>
        \\<div role="dialog"><button>Close</button></div>
        \\<div role="alertdialog"><button>Got it</button></div>
        \\<div aria-modal="true"><button>OK</button></div>
        \\<div aria-modal="false"><button>Not modal</button></div>
        \\<dialog><button>Never shown</button></dialog>
    );

    // A closed dialog is display:none, so its button is not a candidate.
    try testing.expectEqual(5, elements.len);
    for (elements[0..4]) |el| {
        try testing.expect(el.overlay.dialog);
    }
    try testing.expect(!elements[4].overlay.dialog);

    for (elements) |el| {
        try testing.expect(!el.overlay.fixed);
    }
}

test "browser.interactive: jsonStringify caps long names on a UTF-8 boundary while search uses full text" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    // 119 ASCII bytes + 2-byte 'é' splits at max_name_bytes (120), followed by a token past the cap.
    const prefix: [max_name_bytes - 1]u8 = @splat('a');
    const html = "<button>" ++ &prefix ++ "é needle</button>";
    try Frame.parse.htmlAsChildren(frame, div.asNode(), html);

    const found = try findInteractiveElements(div.asNode(), frame.call_arena, frame, .{ .name = .{ .substring = "needle" } });
    try testing.expectEqual(1, found.len);
    try testing.expectEqual(&prefix ++ "é needle", found[0].name.?);

    const json = try std.json.Stringify.valueAlloc(frame.call_arena, found, .{});
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, frame.call_arena, json, .{});
    const name_json = parsed.array.items[0].object.get("name").?.string;
    try testing.expect(std.unicode.utf8ValidateSlice(name_json));
    try testing.expectEqual(&prefix, name_json);
}

test "browser.interactive: aria-disabled propagates from element and ancestors" {
    defer testing.test_session.closeAllPages();
    const elements = try testInteractive(
        \\<button aria-disabled="true">Direct</button>
        \\<div role="button" tabindex="0" aria-disabled="TRUE">Custom</div>
        \\<div aria-disabled="true">
        \\  <button>Nested</button>
        \\  <button aria-disabled="false">Nested False</button>
        \\  <div aria-disabled="false">
        \\    <button>Intermediate False</button>
        \\    <div aria-disabled="true"><button>Re-Disabled</button></div>
        \\  </div>
        \\</div>
        \\<button aria-disabled="false">Enabled</button>
    );

    try testing.expectEqual(7, elements.len);
    try testing.expect(elements[0].disabled);
    try testing.expect(elements[1].disabled);
    try testing.expect(elements[2].disabled);
    try testing.expect(!elements[3].disabled);
    try testing.expect(!elements[4].disabled);
    try testing.expect(elements[5].disabled);
    try testing.expect(!elements[6].disabled);
}
