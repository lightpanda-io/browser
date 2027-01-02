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

const js = @import("../../js/js.zig");
const color = @import("../../color.zig");
const Frame = @import("../../Frame.zig");
const layout = @import("../../layout.zig");
const StyleManager = @import("../../StyleManager.zig");

const image = @import("../../css/image.zig");
const escape = @import("../../css/escape.zig");
const grammar = @import("../../css/grammar.zig");
const lengths = @import("../../css/lengths.zig");
const Cascade = @import("../../css/Cascade.zig");
const CssParser = @import("../../css/Parser.zig");
const Tokenizer = @import("../../css/Tokenizer.zig");
const properties = @import("../../css/properties.zig");
const shorthands = @import("../../css/shorthands.zig");
const position_area = @import("../../css/position_area.zig");
const DeclarationBlock = @import("../../css/DeclarationBlock.zig");

const Element = @import("../Element.zig");
const DOMMatrixReadOnly = @import("../DOMMatrixReadOnly.zig");

const CSSStyleRule = @import("CSSStyleRule.zig");

const Allocator = std.mem.Allocator;

const CSSStyleDeclaration = @This();

_owner: Owner = .none,
// On the factory's storage allocator. Unused for a rule's style.
_declarations: DeclarationBlock = .{},
_syncing: bool = false,

/// Who the declarations bleong to
pub const Owner = union(enum) {
    // A bare block: parseBlock/formatBlock scratch, tests
    none,

    // el.style: writes sync the element's style attribute
    inline_style: *Element,

    // getComputedStyle(el): read-only
    computed: *Element,

    // rule.style: the declarations are the rule's
    rule: *CSSStyleRule,
};

const Entry = DeclarationBlock.Entry;

// Parse the element's existing style attribute into _declarations so that
// subsequent JS reads and writes see all CSS properties, not just newly
// added ones.  Computed styles have no inline attribute to parse.
pub fn parseInlineStyle(self: *CSSStyleDeclaration, frame: *Frame) !void {
    const el = switch (self._owner) {
        .inline_style => |el| el,
        else => return,
    };
    const attr_value = el.getAttributeInterned("style") orelse return;
    try self.applyDeclarations(CssParser.parseDeclarationsList(attr_value), frame);
}

fn applyDeclarations(self: *CSSStyleDeclaration, declarations: CssParser.DeclarationsIterator, frame: *Frame) !void {
    var it = declarations;
    while (it.next()) |declaration| {
        try self.applyParsedDeclaration(declaration, frame);
    }
    try self.storage().trim(frame.page_group.recycling);
}

pub fn length(self: *const CSSStyleDeclaration) u32 {
    return self.storage().length();
}

pub fn item(self: *const CSSStyleDeclaration, index: u32, frame: *const Frame) []const u8 {
    const all = self.storage().entries();
    if (index >= all.len) {
        return "";
    }
    return all[index].name(&frame.page_group.css_custom_names);
}

pub fn getPropertyValue(self: *const CSSStyleDeclaration, property_name: []const u8, frame: *Frame) []const u8 {
    const normalized = normalizePropertyName(frame.local_arena, property_name);
    if (lookupId(normalized, frame)) |id| {
        const value = self.getKnownPropertyValue(id, frame);
        // A custom property's empty value is stored as whitespace
        return if (properties.knownName(id) == null) std.mem.trim(u8, value, &std.ascii.whitespace) else value;
    }
    if (self._owner != .computed or isCustomProperty(normalized) == false) {
        return "";
    }

    // A custom name the page hasn't numbered yet can still be declared in a
    // sheet not yet rebuilt or a style attribute not yet parsed.
    const element = self._owner.computed;
    const owner = element.ownerFrame(frame) orelse return "";
    const style_manager = &owner._style_manager;
    const id = style_manager.customPropertyId(element, normalized) orelse return "";
    return std.mem.trim(u8, style_manager.customPropertyValue(frame.local_arena, element, id) orelse "", &std.ascii.whitespace);
}

pub fn getKnownPropertyValue(self: *const CSSStyleDeclaration, id: properties.Id, frame: *Frame) []const u8 {
    const value = self.cascadedValue(id, frame);

    if (self._owner != .computed) {
        return value;
    }

    if (id == .transform) {
        // The resolved transform is always a matrix: animation libraries
        // (popmotion) regex it as matrix()/matrix3d() and crash on anything
        // else.
        return resolvedTransform(value, frame);
    }

    if (properties.boxShorthand(id)) |shorthand| {
        // From its sides, whatever declares them
        var sides: [4][]const u8 = undefined;
        for (shorthand.sides, &sides) |side, *text| {
            text.* = self.getKnownPropertyValue(side, frame);
        }
        var buf = std.Io.Writer.Allocating.init(frame.local_arena);
        writeBoxSides(sides, &buf.writer) catch return value;
        return buf.written();
    }

    // A color property set to currentcolor is the element's color
    if (id != .color and isColorProperty(id) and std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, &std.ascii.whitespace), "currentcolor")) {
        return self.getKnownPropertyValue(.color, frame);
    }

    if (isColorProperty(id)) {
        return computedColor(value, frame);
    }

    if (id == .@"background-image") {
        const element = self._owner.computed;
        const owner = element.ownerFrame(frame) orelse frame;
        return image.computed(frame.local_arena, value, owner.base());
    }

    if (id == .@"position-area") {
        var buf = std.Io.Writer.Allocating.init(frame.local_arena);
        position_area.writeComputed(value, &buf.writer) catch return value;
        return buf.written();
    }

    return value;
}

/// `content` serialized as Chrome computes it: strings in double quotes, one
/// space between components and none inside parentheses, keywords and
/// function names in lowercase.
fn computedContent(value: []const u8, frame: *Frame) []const u8 {
    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    writeComputedContent(&buf.writer, value) catch return value;
    return buf.written();
}

fn writeComputedContent(writer: *std.Io.Writer, value: []const u8) !void {
    var tokenizer: Tokenizer = .{ .input = value };
    var start: usize = 0;
    var depth: usize = 0;
    var spaced = false;
    while (tokenizer.next()) |token| : (start = tokenizer.position) {
        switch (token) {
            .white_space, .comment => continue,
            .bad_string, .bad_url => return error.Invalid,
            .close_parenthesis => {
                depth -|= 1;
                try writer.writeByte(')');
                spaced = true;
                continue;
            },
            .comma => {
                try writer.writeByte(',');
                spaced = true;
                continue;
            },
            else => {},
        }
        if (spaced) {
            try writer.writeByte(' ');
        }
        spaced = true;
        switch (token) {
            .string => |raw| try escape.writeString(writer, raw),
            .function => |name| {
                try writeLowercase(writer, name);
                try writer.writeByte('(');
                depth += 1;
                spaced = false;
            },
            .parenthesis_block => {
                try writer.writeByte('(');
                depth += 1;
                spaced = false;
            },
            // A counter's name keeps its case.
            .ident => |name| if (depth == 0) try writeLowercase(writer, name) else try writer.writeAll(name),
            else => try writer.writeAll(tokenizer.input[start..tokenizer.position]),
        }
    }
}

fn writeLowercase(writer: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| {
        try writer.writeByte(std.ascii.toLower(c));
    }
}

fn computedColor(value: []const u8, frame: *Frame) []const u8 {
    const parsed = switch (color.parse(frame.local_arena, value) catch return value) {
        .value => |v| v,
        .invalid, .unsupported => return value,
    };
    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    parsed.writeComputed(&buf.writer) catch return value;
    return buf.written();
}

fn cascadedValue(self: *const CSSStyleDeclaration, id: properties.Id, frame: *Frame) []const u8 {

    // Computed styles must reflect stylesheet rules, not just the element's
    // inline `style=` attribute. Limited to display/visibility — what aria
    // tree builders (Playwright ariaSnapshot) consult on every element —
    // pointer-events and text-transform, which innerText applies, and
    // position, which offsetParent consults.
    if (self._owner == .computed) computed: {
        const element = self._owner.computed;
        const owner = element.ownerFrame(frame) orelse break :computed;
        const style_manager = &owner._style_manager;
        switch (id) {
            .display => {
                const value = computedDisplay(style_manager, element, owner);
                return if (style_manager.isBlockified(element)) blockified(value) else value;
            },
            .visibility => if (style_manager.hasVisibilityHiddenInherited(element)) {
                return "hidden";
            },
            .@"pointer-events" => if (style_manager.hasPointerEventsNone(element)) {
                return "none";
            },
            .@"content-visibility" => if (style_manager.hasContentVisibilityHidden(element)) {
                return "hidden";
            },
            // Inherited: the nearest declaration up the tree wins.
            .@"text-transform" => return style_manager.textTransform(element).keyword(),
            .position => return style_manager.position(element).keyword(),
            .direction => return if (style_manager.isRtl(element)) "rtl" else "ltr",
            // Inherited, a table's 2px or its cellspacing attribute's
            .@"border-spacing" => {
                const spacing = style_manager.borderSpacing(element).spacing;
                if (spacing.across == spacing.down) {
                    return frame.local_arena.print("{d}px", .{spacing.width()}) catch "0px";
                }
                return frame.local_arena.print("{d}px {d}px", .{ spacing.width(), spacing.height() }) catch "0px";
            },
            .@"border-collapse" => return if (style_manager.borderSpacing(element).collapse) "collapse" else "separate",
            else => {},
        }
    }

    if (self.declaredValue(id, frame)) |value| {
        return value;
    }

    // Only return default values for computed styles
    if (self._owner != .computed) {
        return "";
    }
    const element = self._owner.computed;
    const owner = element.ownerFrame(frame) orelse {
        return uaDefaultValue(frame.local_arena, element, id, null, frame) orelse initialValue(id);
    };
    const style_manager = &owner._style_manager;

    if (properties.knownName(id) == null) {
        return style_manager.customPropertyValue(frame.local_arena, element, id) orelse "";
    }

    switch (id) {
        .content => return cascadedContent(style_manager, element, owner, frame),
        .@"font-size" => {
            var buf = std.Io.Writer.Allocating.init(frame.local_arena);
            lengths.writeNumber(&buf.writer, style_manager.cascadedFontSize(frame.local_arena, element)) catch return "16px";
            buf.writer.writeAll("px") catch return "16px";
            return buf.written();
        },
        // As a number: bold, bolder, lighter and a <b>'s or a heading's resolved
        .@"font-weight" => return frame.local_arena.print("{d}", .{style_manager.computedFontWeight(frame.local_arena, element)}) catch "400",
        else => {},
    }

    switch (id) {
        .width, .height, .@"margin-top", .@"margin-right", .@"margin-bottom", .@"margin-left" => {
            // What getComputedStyle reports in pixels for a laid out element,
            // `auto` and percentages resolved. When the element isn't visible
            // nothing is laid out, and it's the declaredOrInherited.
            if (element.isVisible(frame)) {
                const used = switch (id) {
                    // Computed width/height must agree with the synthetic layout metrics.
                    .width => element.computedAxis(frame, .width),
                    .height => element.computedAxis(frame, .height),
                    .@"margin-top" => layout.marginOn(element, .top, owner),
                    .@"margin-right" => layout.marginOn(element, .right, owner),
                    .@"margin-bottom" => layout.marginOn(element, .bottom, owner),
                    .@"margin-left" => layout.marginOn(element, .left, owner),
                    else => unreachable,
                };
                if (id == .width or id == .height) {
                    return frame.local_arena.print("{d}px", .{used}) catch "0px";
                }
                // Margins are stored as f32: printed at that precision,
                // 21.44 reads as 21.44
                return frame.local_arena.print("{d}px", .{@as(f32, @floatCast(used))}) catch "0px";
            }
        },
        .top => if (computedInset(.vertical, .start, element, style_manager, owner, frame)) |value| return value,
        .bottom => if (computedInset(.vertical, .end, element, style_manager, owner, frame)) |value| return value,
        .left => if (computedInset(.horizontal, .start, element, style_manager, owner, frame)) |value| return value,
        .right => if (computedInset(.horizontal, .end, element, style_manager, owner, frame)) |value| return value,
        else => {},
    }
    const inherited = declaredOrInherited(frame.local_arena, style_manager, element, id, owner);
    if (id == .@"box-shadow" or id == .@"text-shadow") {
        return self.computedShadow(id, inherited, style_manager, owner, frame);
    }
    if (lengths.kind(id) != null) {
        return computedLength(id, inherited, element, style_manager, owner, frame);
    }
    return inherited.value;
}

/// A box-shadow or text-shadow as Chrome computes it: each shadow's color
/// first (the element's when it has none), then all its lengths in px, `inset`
/// last. What doesn't parse is returned as written.
fn computedShadow(self: *const CSSStyleDeclaration, id: properties.Id, inherited: Inherited, style_manager: *StyleManager, owner: *Frame, frame: *Frame) []const u8 {
    const value = inherited.value;
    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, &std.ascii.whitespace), "none")) {
        return "none";
    }

    const arena = frame.local_arena;
    const ctx: LengthContext = .{
        .style_manager = style_manager,
        .element = inherited.from,
        .box = self._owner.computed,
        .arena = arena,
        .owner = owner,
    };
    const max_lengths: usize = if (id == .@"box-shadow") 4 else 3;

    var buf = std.Io.Writer.Allocating.init(arena);
    var it: grammar.Components = .init(value);
    while (true) {
        var inset = false;
        var shadow_color: ?[]const u8 = null;
        var px: [4]f64 = @splat(0);
        var len: usize = 0;
        const more = while (it.next()) |component| {
            if (component.token == .comma) {
                break true;
            }
            if (id == .@"box-shadow" and component.isKeyword(&.{"inset"})) {
                if (inset) return value;
                inset = true;
            } else if (lengths.toPx(component.text, null, .standards, ctx)) |component_px| {
                if (len == max_lengths) return value;
                px[len] = component_px;
                len += 1;
            } else {
                if (shadow_color != null) return value;
                if (component.isKeyword(&.{"currentcolor"})) {
                    shadow_color = self.getKnownPropertyValue(.color, frame);
                } else {
                    const parsed = switch (color.parse(arena, component.text) catch return value) {
                        .value => |v| v,
                        .invalid, .unsupported => return value,
                    };
                    var color_buf = std.Io.Writer.Allocating.init(arena);
                    parsed.writeComputed(&color_buf.writer) catch return value;
                    shadow_color = color_buf.written();
                }
            }
        } else false;

        if (len < 2) {
            return value;
        }
        buf.writer.writeAll(shadow_color orelse self.getKnownPropertyValue(.color, frame)) catch return value;
        for (px[0..max_lengths]) |n| {
            buf.writer.writeByte(' ') catch return value;
            lengths.writeNumber(&buf.writer, n) catch return value;
            buf.writer.writeAll("px") catch return value;
        }
        if (inset) {
            buf.writer.writeAll(" inset") catch return value;
        }
        if (more == false) {
            return buf.written();
        }
        buf.writer.writeAll(", ") catch return value;
    }
}

/// A length property's value in px
fn computedLength(id: properties.Id, inherited_: Inherited, element: *Element, style_manager: *StyleManager, owner: *Frame, frame: *Frame) []const u8 {
    var inherited = inherited_;
    const arena = frame.local_arena;
    if (lengths.lineStyle(id)) |style_id| {
        if (lengths.isNoLine(declaredOrInherited(arena, style_manager, element, style_id, owner).value)) {
            return "0px";
        }
        if (inherited.initial) {
            // initialValue has a line-less box's
            inherited.value = "medium";
        }
    }
    // A line-height number is inherited as it is, then sized by each element
    const is_number = id == .@"line-height" and if (std.fmt.parseFloat(f64, std.mem.trim(u8, inherited.value, &std.ascii.whitespace))) |_| true else |_| false;
    const ctx: LengthContext = .{
        .style_manager = style_manager,
        .element = if (is_number) element else inherited.from,
        .box = element,
        .arena = arena,
        .owner = owner,
    };
    return lengths.computed(arena, id, inherited.value, Cascade.grammarMode(id, owner), ctx) catch inherited.value;
}

const InsetEnd = enum { start, end };

/// A positioned box's inset in px. Null means the value should be read as it's
/// declared.
fn computedInset(comptime axis: layout.Axis, comptime end: InsetEnd, element: *Element, style_manager: *StyleManager, owner: *Frame, frame: *Frame) ?[]const u8 {
    const position = style_manager.position(element);
    if (position == .static) {
        return null;
    }
    if (style_manager.isHidden(element, .{}) or style_manager.hasDisplayContents(element)) {
        return null;
    }
    if (element._type == .svg) {
        const parent = element.asNode().parentElement() orelse return null;
        if (parent._type == .svg) {
            // svg box value is kept as-is
            return null;
        }
    }

    const ids: [2]properties.Id = switch (axis) {
        .vertical => .{ .top, .bottom },
        .horizontal => .{ .left, .right },
    };
    const own = insetPx(axis, ids[@backingInt(end)], element, style_manager, owner, frame);
    const used = switch (own) {
        .px => |px| px,
        .other => return null,
        .auto => switch (position) {
            .static, .sticky => return null,
            .relative => switch (insetPx(axis, ids[1 - @backingInt(end)], element, style_manager, owner, frame)) {
                .px => |px| -px,
                .auto => 0,
                .other => return null,
            },
            .absolute, .fixed => layout.placedInsets(element, axis, owner)[@backingInt(end)],
        },
    };
    return lengths.pxString(frame.local_arena, used) catch null;
}

const Inset = union(enum) {
    px: f64,
    auto,
    // what we can't size
    other,
};

fn insetPx(comptime axis: layout.Axis, id: properties.Id, element: *Element, style_manager: *StyleManager, owner: *Frame, frame: *Frame) Inset {
    const arena = frame.local_arena;
    const inherited = declaredOrInherited(arena, style_manager, element, id, owner);
    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, inherited.value, &std.ascii.whitespace), "auto")) {
        return .auto;
    }
    const ctx: LengthContext = .{
        .style_manager = style_manager,
        .element = inherited.from,
        .box = element,
        .arena = arena,
        .owner = owner,
    };
    const mode = Cascade.grammarMode(id, owner);
    if (std.mem.indexOfScalar(u8, inherited.value, '%') == null) {
        const px = lengths.toPx(inherited.value, null, mode, ctx) orelse return .other;
        return .{ .px = px };
    }
    const base = layout.insetBase(element, axis, owner) orelse {
        // A percentage of a height that isn't definite
        return if (lengths.toPx(inherited.value, 0, mode, ctx) != null) .auto else .other;
    };
    const px = lengths.toPx(inherited.value, base, mode, ctx) orelse return .other;
    return .{ .px = px };
}

pub const LengthContext = struct {
    owner: *Frame,
    arena: Allocator,
    // whose font sizes an em
    element: *Element,
    // whose value it is
    box: *Element,
    style_manager: *StyleManager,

    pub fn em(self: LengthContext) f64 {
        return self.style_manager.cascadedFontSize(self.arena, self.element);
    }

    pub fn rem(self: LengthContext) f64 {
        const root = self.owner.document.getDocumentElement() orelse return StyleManager.DEFAULT_FONT_SIZE;
        return self.style_manager.cascadedFontSize(self.arena, root);
    }

    pub fn vw(self: LengthContext) f64 {
        return self.style_manager.viewportUnit(.width);
    }

    pub fn vh(self: LengthContext) f64 {
        return self.style_manager.viewportUnit(.height);
    }

    pub fn paddingBase(self: LengthContext) ?f64 {
        const box = self.box;
        const style_manager = self.style_manager;
        if (style_manager.isHidden(box, .{}) or style_manager.hasDisplayContents(box) or style_manager.isPlainInline(box)) {
            // kept as-is
            return null;
        }

        if (box._type == .svg) {
            const parent = box.asNode().parentElement() orelse return null;
            if (parent._type == .svg) {
                // svg box value is kept as-is
                return null;
            }
        }
        return layout.containingBlockWidth(box, self.owner);
    }
};

const CssWideKeyword = enum {
    initial,
    inherit,
    unset,
    revert,

    fn parse(value: []const u8) ?CssWideKeyword {
        const map = std.StaticStringMap(CssWideKeyword).initComptime(.{
            .{ "initial", .initial },
            .{ "inherit", .inherit },
            .{ "unset", .unset },
            .{ "revert", .revert },
            .{ "revert-layer", .revert },
        });
        var buf: [16]u8 = undefined;
        if (value.len > buf.len) {
            return null;
        }
        return map.get(std.ascii.lowerString(&buf, value));
    }
};

/// The computed `content`. It doesn't inherit, so only an explicit `inherit`
/// reads the parent's. No UA style sets it on an element, so `revert` reads
/// like `unset`: the initial `normal`.
fn cascadedContent(style_manager: *StyleManager, element: *Element, owner: *Frame, frame: *Frame) []const u8 {
    var current = element;
    while (true) {
        const value = style_manager.contentValue(current) orelse return "normal";
        // On an element, `none` computes to `normal`.
        if (std.ascii.eqlIgnoreCase(value, "none")) {
            return "normal";
        }
        const keyword = CssWideKeyword.parse(value) orelse return computedContent(value, frame);
        switch (keyword) {
            .initial, .unset, .revert => return "normal",
            .inherit => current = current.asNode().flatTreeParentElement(owner) orelse return "normal",
        }
    }
}

/// The value `element` declares, as written, or the one it inherits
const Inherited = struct {
    value: []const u8,
    from: *Element, // The element whose value it is
    initial: bool = false, // The property's initial value
};

fn declaredOrInherited(arena: Allocator, style_manager: *StyleManager, element: *Element, id: properties.Id, frame: *Frame) Inherited {
    const inherited = if (properties.propertyOf(id)) |p| p.inherited else false;
    var current = element;
    while (true) {
        // Nothing declared reads like `revert`: the UA default, or else what
        // the property does by default.
        const keyword: CssWideKeyword = blk: {
            const value = style_manager.cascadedValue(arena, current, id) orelse break :blk .revert;
            break :blk CssWideKeyword.parse(value) orelse return .{ .value = value, .from = current };
        };
        switch (keyword) {
            .initial => return .{ .value = initialValue(id), .from = current, .initial = true },
            .inherit => {},
            .unset => if (inherited == false) return .{ .value = initialValue(id), .from = current, .initial = true },
            .revert => {
                if (uaDefaultValue(arena, current, id, style_manager, frame)) |value| {
                    return .{ .value = value, .from = current };
                }
                if (inherited == false) {
                    return .{ .value = initialValue(id), .from = current, .initial = true };
                }
            },
        }
        current = current.asNode().flatTreeParentElement(frame) orelse return .{ .value = initialValue(id), .from = current, .initial = true };
    }
}

/// The value of a declared property, or null when it isn't declared. An axis
/// or four-side shorthand reads as its longhands when all are present with the
/// same priority, the way the CSSOM serializes a shorthand.
pub fn declaredValue(self: *const CSSStyleDeclaration, id: properties.Id, frame: *Frame) ?[]const u8 {
    if (properties.boxShorthand(id)) |shorthand| {
        if (self.storedBox(shorthand)) |stored| {
            return stored.value();
        }
        return self.boxValue(shorthand, frame);
    }
    if (properties.axisShorthand(id)) |shorthand| {
        const x = self.findProperty(shorthand.x) orelse return null;
        const pair = self.axisPair(x) orelse return null;
        var buf = std.Io.Writer.Allocating.init(frame.local_arena);
        pair.formatValue(&buf.writer) catch return null;
        return buf.written();
    }
    const prop = self.findProperty(id) orelse return null;
    return prop.value();
}

pub const Declared = struct {
    value: []const u8,
    important: bool,
};

/// The declaration stored under `id`. A shorthand only has one when kept as
/// written, see declaredValue; a custom property or `content` always does.
pub fn storedDeclaration(self: *const CSSStyleDeclaration, id: properties.Id) ?Declared {
    const entry = self.findProperty(id) orelse return null;
    return .{ .value = entry.value(), .important = entry._important };
}

/// A four-side shorthand kept as written because its value uses var(), while
/// none of its sides has been declared since.
fn storedBox(self: *const CSSStyleDeclaration, shorthand: properties.BoxShorthand) ?*const Entry {
    const stored = self.findProperty(shorthand.name) orelse return null;
    for (shorthand.sides) |side| {
        if (self.findProperty(side) != null) {
            return null;
        }
    }
    return stored;
}

/// Whether any side of a four-side shorthand is declared !important.
fn boxSideImportant(self: *const CSSStyleDeclaration, shorthand: properties.BoxShorthand) bool {
    for (shorthand.sides) |side| {
        if (self.findProperty(side)) |prop| {
            if (prop._important) {
                return true;
            }
        }
    }
    return false;
}

/// The four longhands of a four-side shorthand, when all are declared with the
/// same priority.
fn boxSides(self: *const CSSStyleDeclaration, shorthand: properties.BoxShorthand) ?[4]*const Entry {
    var sides: [4]*const Entry = undefined;
    for (shorthand.sides, &sides) |side, *entry| {
        entry.* = self.findProperty(side) orelse return null;
        if (entry.*._important != sides[0]._important) {
            return null;
        }
    }
    return sides;
}

/// The side values of a four-side shorthand, or null if any is invalid: an
/// invalid declaration writes none of them.
fn boxSideValues(shorthand: properties.BoxShorthand, value: []const u8, frame: *Frame) !?[4][]const u8 {
    const values = CssParser.splitBoxSides(value) orelse return null;
    for (shorthand.sides, values) |side, side_value| {
        if (isColorProperty(side) and try color.parse(frame.local_arena, side_value) == .invalid) {
            return null;
        }
        if (Cascade.acceptsLength(side, side_value, frame) == false) {
            return null;
        }
    }
    return values;
}

/// A four-side shorthand in its shortest form: "1px", "1px 2px", "1px 2px 3px"
/// or all four.
fn formatBoxValue(sides: [4]*const Entry, writer: *std.Io.Writer) !void {
    return writeBoxSides(.{ sides[0].value(), sides[1].value(), sides[2].value(), sides[3].value() }, writer);
}

fn writeBoxSides(sides: [4][]const u8, writer: *std.Io.Writer) !void {
    const count: usize = if (!std.mem.eql(u8, sides[3], sides[1]))
        4
    else if (!std.mem.eql(u8, sides[2], sides[0]))
        3
    else if (!std.mem.eql(u8, sides[1], sides[0]))
        2
    else
        1;
    for (sides[0..count], 0..) |side, i| {
        if (i > 0) try writer.writeByte(' ');
        try writer.writeAll(side);
    }
}

fn boxValue(self: *const CSSStyleDeclaration, shorthand: properties.BoxShorthand, frame: *Frame) ?[]const u8 {
    const sides = self.boxSides(shorthand) orelse return null;
    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    formatBoxValue(sides, &buf.writer) catch return null;
    return buf.written();
}

/// Both longhands of an axis shorthand, declared with the same priority: the
/// pair reads and serializes as the shorthand.
const AxisPair = struct {
    name: []const u8,
    x: *const Entry,
    y: *const Entry,

    fn formatValue(self: AxisPair, writer: *std.Io.Writer) !void {
        try writer.writeAll(self.x.value());
        if (!std.mem.eql(u8, self.x.value(), self.y.value())) {
            try writer.writeByte(' ');
            try writer.writeAll(self.y.value());
        }
    }

    fn format(self: AxisPair, writer: *std.Io.Writer) !void {
        try writer.writeAll(self.name);
        try writer.writeAll(": ");
        try self.formatValue(writer);
        try formatDeclarationEnd(self.x._important, writer);
    }
};

/// The pair `prop` belongs to, when it is an axis longhand and the other is
/// declared with the same priority.
fn axisPair(self: *const CSSStyleDeclaration, prop: *const Entry) ?AxisPair {
    const longhand = properties.axisLonghand(prop._id) orelse return null;
    const partner = self.findProperty(longhand.partner()) orelse return null;
    if (partner._important != prop._important) {
        return null;
    }
    const name = properties.knownName(longhand.shorthand.name).?;
    return if (longhand.is_x) .{ .name = name, .x = prop, .y = partner } else .{ .name = name, .x = partner, .y = prop };
}

// "none", or the transform list collapsed into one matrix() / matrix3d(),
// like Chrome. A value that doesn't parse resolves to "none", as an invalid
// declaration never applies.
fn resolvedTransform(value: []const u8, frame: *Frame) []const u8 {
    var m = DOMMatrixReadOnly.identity();
    var is_2d = true;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "none")) {
        return "none";
    }
    DOMMatrixReadOnly.parseTransformList(trimmed, &m, &is_2d) catch return "none";

    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    const writer = &buf.writer;
    const components: []const usize = if (is_2d) &.{ 0, 1, 4, 5, 12, 13 } else &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    writer.writeAll(if (is_2d) "matrix(" else "matrix3d(") catch return "none";
    for (components, 0..) |c, i| {
        if (i > 0) {
            writer.writeAll(", ") catch return "none";
        }
        lengths.writeNumber(writer, m[c]) catch return "none";
    }
    writer.writeByte(')') catch return "none";
    return buf.written();
}

pub fn getPropertyPriority(self: *const CSSStyleDeclaration, property_name: []const u8, frame: *Frame) []const u8 {
    const normalized = normalizePropertyName(frame.local_arena, property_name);
    const id = lookupId(normalized, frame) orelse return "";
    return if (self.declaredImportant(id)) "important" else "";
}

/// Whether a declared property is !important; false when it isn't declared.
pub fn declaredImportant(self: *const CSSStyleDeclaration, id: properties.Id) bool {
    if (properties.boxShorthand(id)) |shorthand| {
        if (self.storedBox(shorthand)) |stored| {
            return stored._important;
        }
        const sides = self.boxSides(shorthand) orelse return false;
        return sides[0]._important;
    }
    if (properties.axisShorthand(id)) |shorthand| {
        const x = self.findProperty(shorthand.x) orelse return false;
        const pair = self.axisPair(x) orelse return false;
        return pair.x._important;
    }
    const prop = self.findProperty(id) orelse return false;
    return prop._important;
}

pub fn setProperty(self: *CSSStyleDeclaration, property_name: []const u8, value: []const u8, priority_: ?[]const u8, frame: *Frame) !void {
    if (self._owner == .computed) {
        return error.NoModificationAllowed;
    }

    // Validate priority
    const priority = priority_ orelse "";
    const important = if (priority.len > 0) blk: {
        if (!std.ascii.eqlIgnoreCase(priority, "important")) {
            return;
        }
        break :blk true;
    } else false;

    const normalized = normalizePropertyName(frame.local_arena, property_name);
    const id = (try writeId(normalized, value, frame)) orelse return;
    if (try self.setPropertyImpl(id, value, important, frame)) {
        // Such a shorthand can take out the longhands it overrides
        try self.syncStyleAttribute(if (shorthands.isShorthand(id)) null else id, frame);
    }
}

/// Apply one declaration parsed from a `style=` block. Unlike the imperative
/// setProperty path, within a single declaration block a normal declaration must
/// not override an earlier !important one (CSS cascade precedence).
fn applyParsedDeclaration(self: *CSSStyleDeclaration, declaration: CssParser.Declaration, frame: *Frame) !void {
    const normalized = normalizePropertyName(frame.local_arena, declaration.name);
    const id = (try writeId(normalized, declaration.value, frame)) orelse return;
    try self.applyParsed(id, declaration.value, declaration.important, frame);
}

fn applyParsed(self: *CSSStyleDeclaration, id: properties.Id, value: []const u8, important: bool, frame: *Frame) !void {
    if (properties.boxShorthand(id)) |shorthand| {
        if (!important) {
            if (self.findProperty(shorthand.name)) |stored| {
                if (stored._important) return;
            }
        }
        if (color.usesSubstitution(value)) {
            // Its sides aren't known, so an !important side keeps it out whole
            if (!important and self.boxSideImportant(shorthand)) return;
        } else {
            const values = try boxSideValues(shorthand, value, frame) orelse return;
            _ = try self.removeDeclared(shorthand.name, frame);
            for (shorthand.sides, values) |side, side_value| {
                try self.applyParsed(side, side_value, important, frame);
            }
            return;
        }
    }
    if (properties.axisShorthand(id)) |shorthand| {
        const values = CssParser.splitAxisPair(value) orelse return;
        try self.applyParsed(shorthand.x, values.x, important, frame);
        try self.applyParsed(shorthand.y, values.y, important, frame);
        return;
    }
    if (!important) {
        if (self.findProperty(id)) |existing| {
            if (existing._important) return;
        }
    }
    _ = try self.setPropertyImpl(id, value, important, frame);
}

fn setPropertyImpl(self: *CSSStyleDeclaration, id: properties.Id, value: []const u8, important: bool, frame: *Frame) !bool {
    if (value.len == 0) {
        return (try self.removePropertyImpl(id, frame)) != null;
    }

    if (properties.boxShorthand(id)) |shorthand| {
        if (color.usesSubstitution(value)) {
            // Stored as written, below: its sides aren't known yet.
            for (shorthand.sides) |side| {
                _ = try self.removeDeclared(side, frame);
            }
        } else {
            const values = try boxSideValues(shorthand, value, frame) orelse return false;
            var changed = (try self.removeDeclared(shorthand.name, frame)) != null;
            for (shorthand.sides, values) |side, side_value| {
                changed = try self.setPropertyImpl(side, side_value, important, frame) or changed;
            }
            return changed;
        }
    }
    if (properties.axisShorthand(id)) |shorthand| {
        const values = CssParser.splitAxisPair(value) orelse return false;
        const x = try self.setPropertyImpl(shorthand.x, values.x, important, frame);
        const y = try self.setPropertyImpl(shorthand.y, values.y, important, frame);
        return x or y;
    }

    if (id == .display and color.usesSubstitution(value) == false and StyleManager.DisplayKeyword.isValid(value) == false) {
        // An invalid value leaves the declaration as it was
        return false;
    }
    if (Cascade.acceptsLength(id, value, frame) == false) {
        return false;
    }
    if ((id == .container or id == .@"container-type" or id == .@"container-name") and color.usesSubstitution(value) == false and StyleManager.Container.Declared.accepts(id, value) == false) {
        return false;
    }
    if (id == .order and color.usesSubstitution(value) == false and StyleManager.Grid.Declared.accepts(id, value) == false) {
        return false;
    }

    // A shorthand kept as written, rather than as its longhands
    var overrode = false;
    if (shorthands.isShorthand(id)) {
        if (color.usesSubstitution(value) == false and shorthands.accepts(id, value) == false) {
            // An invalid value leaves the declaration as it was
            return false;
        }
        overrode = self.removeOverridden(id, important, frame);
    }

    // Normalize the value for canonical serialization
    const normalized_value = blk: {
        if (isColorProperty(id)) {
            switch (try color.parse(frame.local_arena, value)) {
                // An invalid value leaves the declaration as it was.
                .invalid => return false,
                .value => |parsed| {
                    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
                    try parsed.writeSpecified(&buf.writer);
                    break :blk buf.written();
                },
                .unsupported => {},
            }
        }
        if (id == .@"position-area" and color.usesSubstitution(value) == false and CssWideKeyword.parse(std.mem.trim(u8, value, &std.ascii.whitespace)) == null) {
            var buf = std.Io.Writer.Allocating.init(frame.local_arena);
            if (try position_area.writeSpecified(value, &buf.writer) == false) {
                // An invalid value leaves the declaration as it was.
                return false;
            }
            break :blk buf.written();
        }
        break :blk try normalizePropertyValue(frame.local_arena, id, value);
    };

    const allocator = frame.page_group.recycling;
    const moved = self.moveAfterAliases(id);
    if (self.findProperty(id)) |existing| {
        if (!std.mem.eql(u8, existing.value(), normalized_value)) {
            try existing.setValue(allocator, normalized_value);
        } else if (existing._important == important) {
            return overrode or moved;
        }
        existing._important = important;
        return true;
    }

    try self.storage().append(allocator, id, normalized_value, important);
    return true;
}

pub fn removeProperty(self: *CSSStyleDeclaration, property_name: []const u8, frame: *Frame) ![]const u8 {
    if (self._owner == .computed) {
        return error.NoModificationAllowed;
    }
    const normalized = normalizePropertyName(frame.local_arena, property_name);
    const id = lookupId(normalized, frame) orelse return "";
    const result = (try self.removePropertyImpl(id, frame)) orelse return "";
    try self.syncStyleAttribute(id, frame);
    return result;
}

fn removePropertyImpl(self: *CSSStyleDeclaration, id: properties.Id, frame: *Frame) !?[]const u8 {
    if (properties.boxShorthand(id)) |shorthand| {
        const declared = self.declaredValue(shorthand.name, frame) orelse "";
        // the stored shorthand's value is freed with it
        const old_value = try frame.call_arena.dupe(u8, declared);
        var removed = (try self.removeDeclared(shorthand.name, frame)) != null;
        for (shorthand.sides) |side| {
            removed = (try self.removePropertyImpl(side, frame)) != null or removed;
        }
        return if (removed) old_value else null;
    }
    if (properties.axisShorthand(id)) |shorthand| {
        const old_value = self.declaredValue(shorthand.name, frame) orelse "";
        const x = try self.removePropertyImpl(shorthand.x, frame);
        const y = try self.removePropertyImpl(shorthand.y, frame);
        if (x == null and y == null) {
            return null;
        }
        return old_value;
    }
    return self.removeDeclared(id, frame);
}

/// Removes what `shorthand` sets, declared before it: it overwrites them, an
/// !important one only when it's !important too.
fn removeOverridden(self: *CSSStyleDeclaration, shorthand: properties.Id, important: bool, frame: *Frame) bool {
    const block = self.storage();
    var removed = false;
    var i: usize = 0;
    while (i < block.length()) {
        const entry = &block.entries()[i];
        if (shorthands.overrides(shorthand, entry._id) and (important or entry._important == false)) {
            block.removeAt(frame.page_group.recycling, i);
            removed = true;
            continue;
        }
        i += 1;
    }
    return removed;
}

// Between a physical side and its logical name the last declared wins, so a
// declaration written again goes after the other name's. So does a border
// one, after any that sets a part of what it does (border-top, border-width),
// and `all` and what it resets, after each other:
// https://drafts.csswg.org/cssom/#set-a-css-declaration
fn moveAfterAliases(self: *CSSStyleDeclaration, id: properties.Id) bool {
    const group = properties.sideGroup(id);
    const parts = properties.borderParts(id);
    const reset = properties.resetByAll(id);
    if (group == null and parts == null and reset == false) {
        return false;
    }
    const block = self.storage();
    const index = block.findIndex(id) orelse return false;
    for (block.entries()[index + 1 ..]) |*entry| {
        const covers = if (id == .all)
            properties.resetByAll(entry._id)
        else if (reset and entry._id == .all)
            true
        else if (group) |g|
            (if (properties.sideGroup(entry._id)) |other| g.aliases(other) else false)
        else
            (properties.borderParts(entry._id) orelse 0) & (parts orelse 0) != 0;
        if (covers) {
            block.moveToEnd(index);
            return true;
        }
    }
    return false;
}

/// Removes the declaration of exactly `id`, without expanding a shorthand.
fn removeDeclared(self: *CSSStyleDeclaration, id: properties.Id, frame: *Frame) !?[]const u8 {
    const index = self.storage().findIndex(id) orelse return null;
    // freed with the entry
    const old_value = try frame.call_arena.dupe(u8, self.storage().entries()[index].value());
    self.storage().removeAt(frame.page_group.recycling, index);
    return old_value;
}

// Serialize current properties back to the element's style attribute so that
// DOM serialization (outerHTML, getAttribute) reflects JS-modified styles.
// `changed` is the one property written, when that's all that changed.
fn syncStyleAttribute(self: *CSSStyleDeclaration, changed: ?properties.Id, frame: *Frame) !void {
    const element = switch (self._owner) {
        .inline_style => |el| el,
        .rule => |rule| return rule.asCSSRule().changed(frame),
        .none, .computed => return,
    };
    const css_text = try self.getCssText(frame);
    self._syncing = true;
    defer self._syncing = false;
    if (changed) |id| {
        if (element.ownerFrame(frame)) |owner| {
            // Carousels write a transform or an opacity on every slide each
            // frame: one doesn't need every cached style and width recomputed.
            if (owner._style_manager.inlineStyleWritten(element, id)) {
                return element._attributes.putInertStyle(.wrap(css_text), element, frame);
            }
        }
    }
    try element.setAttributeSafe(comptime .wrap("style"), .wrap(css_text), frame);
}

// The element's style attribute changed (null: removed)
pub fn styleAttributeChanged(self: *CSSStyleDeclaration, text: ?[]const u8, frame: *Frame) !void {
    if (self._syncing) {
        // this was us making the change internally, automatically in-sync
        return;
    }
    // ok, this change was from the outside, e.g. via setAttribute('style', ....)
    // we need to get this declaration back in sync
    self.clearProperties(frame);
    if (text) |t| {
        try self.applyDeclarations(CssParser.parseDeclarationsList(t), frame);
    }
}

// Keeps the capacity: a new set of declarations usually follows.
fn clearProperties(self: *CSSStyleDeclaration, frame: *Frame) void {
    self.storage().clear(frame.page_group.recycling);
}

fn getFloat(self: *const CSSStyleDeclaration, frame: *Frame) []const u8 {
    return self.getKnownPropertyValue(.float, frame);
}

fn setFloat(self: *CSSStyleDeclaration, value: js.Value, frame: *Frame) !void {
    if (self._owner == .computed) {
        return error.NoModificationAllowed;
    }
    // `[LegacyNullToEmptyString] CSSOMString`: null becomes "", undefined becomes "undefined".
    const str = if (value.isNull()) "" else try value.toZig([]const u8);
    if (try self.setPropertyImpl(.float, str, false, frame)) {
        try self.syncStyleAttribute(null, frame);
    }
}

fn getCssText(self: *const CSSStyleDeclaration, frame: *Frame) ![]const u8 {
    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    try self.format(&buf.writer, frame);
    return buf.written();
}

pub fn setCssText(self: *CSSStyleDeclaration, text: []const u8, frame: *Frame) !void {
    if (self._owner == .computed) {
        return error.NoModificationAllowed;
    }
    try self.replaceDeclarations(CssParser.parseDeclarationsList(text), frame);
}

fn replaceDeclarations(self: *CSSStyleDeclaration, declarations: CssParser.DeclarationsIterator, frame: *Frame) !void {
    self.clearProperties(frame);

    try self.applyDeclarations(declarations, frame);
    try self.syncStyleAttribute(null, frame);
}

pub fn format(self: *const CSSStyleDeclaration, writer: *std.Io.Writer, frame: *const Frame) !void {
    var first = true;
    // An axis pair serializes once, where its first longhand sits.
    var skip: ?*const Entry = null;
    // As does a four-side shorthand with all four sides declared.
    var boxes_written: std.StaticBitSet(properties.box_shorthands.len) = .empty;
    for (self.storage().entries()) |*prop| {
        if (prop == skip) {
            continue;
        }
        // A shorthand kept as written is overridden once all four sides are set.
        if (properties.boxShorthand(prop._id)) |shorthand| {
            if (self.boxSides(shorthand) != null) continue;
        }
        const box = if (properties.boxLonghandIndex(prop._id)) |i| blk: {
            const sides = self.boxSides(properties.box_shorthands[i]) orelse break :blk null;
            if (boxes_written.isSet(i)) continue;
            boxes_written.set(i);
            break :blk .{ .index = i, .sides = sides };
        } else null;
        if (!first) {
            try writer.writeByte(' ');
        }
        first = false;
        if (box) |b| {
            try writer.writeAll(properties.knownName(properties.box_shorthands[b.index].name).?);
            try writer.writeAll(": ");
            try formatBoxValue(b.sides, writer);
            try formatDeclarationEnd(b.sides[0]._important, writer);
        } else if (self.axisPair(prop)) |pair| {
            try pair.format(writer);
            skip = if (pair.x == prop) pair.y else pair.x;
        } else {
            try formatEntry(prop, writer, frame);
        }
    }
}

pub fn declarationBlock(self: *const CSSStyleDeclaration) *const DeclarationBlock {
    return self.storage();
}

// A rule's block is only valid until its sheet's rules next change.
fn storage(self: *const CSSStyleDeclaration) *DeclarationBlock {
    return switch (self._owner) {
        .rule => |rule| &rule.asCSSRule().entry()._block,
        .none, .inline_style, .computed => @constCast(&self._declarations),
    };
}

/// A style rule's block as a sheet stores it.
pub fn parseBlock(text: []const u8, frame: *Frame) !DeclarationBlock {
    var parsed: CSSStyleDeclaration = .{};
    errdefer parsed._declarations.deinit(frame.page_group.recycling);
    try parsed.applyDeclarations(CssParser.parseStyleBlock(text), frame);
    return parsed._declarations;
}

pub fn formatBlock(declarations: *const DeclarationBlock, writer: *std.Io.Writer, frame: *const Frame) !void {
    const view: CSSStyleDeclaration = .{ ._declarations = declarations.* };
    return view.format(writer, frame);
}

fn findProperty(self: *const CSSStyleDeclaration, id: properties.Id) ?*Entry {
    return self.storage().find(id);
}

/// The id of a known or custom property, null when no declaration can have it.
fn lookupId(name: []const u8, frame: *const Frame) ?properties.Id {
    // Most names are known ones
    if (properties.idOf(name)) |id| {
        return id;
    }
    if (isCustomProperty(name) == false) {
        return null;
    }
    return frame.page_group.css_custom_names.lookup(name);
}

/// The id a write of `value` to `name` goes to, null when it can't apply.
/// Removing (an empty value) never numbers a custom name.
fn writeId(name: []const u8, value: []const u8, frame: *Frame) !?properties.Id {
    if (value.len == 0) {
        return lookupId(name, frame);
    }
    // A declaration of a property we don't know is dropped, as in Chrome.
    return declarationId(name, frame);
}

/// The id a declaration of `name` is stored under, null when it's dropped: an
/// unknown property, or a custom one past what the page can number.
fn declarationId(name: []const u8, frame: *Frame) !?properties.Id {
    if (properties.idOf(name)) |id| {
        return id;
    }
    if (isCustomProperty(name) == false) {
        return null;
    }
    const page = frame.page;
    return page.group.css_custom_names.intern(page.arena, name);
}

fn normalizePropertyName(allocator: Allocator, name: []const u8) []const u8 {
    if (isCustomProperty(name)) {
        // Custom properties are case-sensitive
        return name;
    }

    // Internal lookups (layout, CDP) pass lowercase names, often outside of a
    // JS call where nothing resets local_arena.
    if (!Element.Attribute.needsLowerCasing(name)) {
        return name;
    }
    return std.ascii.allocLowerString(allocator, name) catch name;
}

fn isColorProperty(id: properties.Id) bool {
    return switch (id) {
        .@"background-color", .@"border-block-end-color", .@"border-block-start-color", .@"border-bottom-color", .@"border-inline-end-color", .@"border-inline-start-color", .@"border-left-color", .@"border-right-color", .@"border-top-color", .color, .@"column-rule-color", .@"flood-color", .@"lighting-color", .@"outline-color", .@"stop-color", .@"text-decoration-color", .@"text-emphasis-color", .@"-webkit-text-fill-color" => true,
        else => false,
    };
}

fn isCustomProperty(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "--");
}

// Normalize CSS property values for canonical serialization
fn normalizePropertyValue(arena: Allocator, id: properties.Id, raw_value: []const u8) ![]const u8 {
    const value = try normalizeLeadingZeros(arena, raw_value);

    // Per CSSOM spec, unitless zero in length properties should serialize as "0px"
    if (std.mem.eql(u8, value, "0") and isLengthProperty(id)) {
        return "0px";
    }

    // "first baseline" serializes canonically as "baseline" (first is the default)
    if (std.ascii.startsWithIgnoreCase(value, "first baseline")) {
        if (value.len == 14) {
            // Exact match "first baseline"
            return "baseline";
        }
        if (value.len > 14 and value[14] == ' ') {
            // "first baseline X" -> "baseline X"
            return try std.mem.concat(arena, u8, &.{ "baseline", value[14..] });
        }
    }

    // For 2-value shorthand properties, collapse "X X" to "X"
    if (isTwoValueShorthand(id)) {
        if (collapseDuplicateValue(value)) |single| {
            return single;
        }
    }

    // Canonicalize anchor-size() function: anchor name (dashed ident) comes before size keyword
    if (std.mem.find(u8, value, "anchor-size(")) |idx| {
        return canonicalizeAnchorSize(arena, value, idx);
    }

    // Canonicalize anchor() function: anchor name (dashed ident) comes before position keyword
    // Note: indexOf finds first occurrence, so we check it's not part of "anchor-size("
    if (std.mem.find(u8, value, "anchor(")) |idx| {
        if (idx == 0 or value[idx - 1] != '-') {
            return canonicalizeAnchor(arena, value, idx);
        }
    }

    return value;
}

// Insert a leading "0" before any bare ".<digit>". A value might have multiple
// such bare digits
fn normalizeLeadingZeros(arena: Allocator, value: []const u8) ![]const u8 {
    // A bare ".<digit>" needs at least 2 chars, and a trailing "." can never be
    // followed by a digit. So we only ever scan up to value.len - 1, which lets
    // us index value[i + 1] without a bounds check.
    if (value.len < 2) {
        return value;
    }

    var inserts: usize = 0;
    for (value[0 .. value.len - 1], 0..) |c, i| {
        if (c != '.') {
            continue;
        }
        if (!std.ascii.isDigit(value[i + 1])) {
            // next value isn't a digit
            continue;
        }
        if (i > 0 and std.ascii.isDigit(value[i - 1])) {
            // previous value is a digit
            continue;
        }
        inserts += 1;
    }
    if (inserts == 0) {
        return value;
    }

    const buf = try arena.alloc(u8, value.len + inserts);
    var w: usize = 0;
    for (value[0 .. value.len - 1], 0..) |c, i| {
        if (c == '.' and std.ascii.isDigit(value[i + 1]) and (i == 0 or !std.ascii.isDigit(value[i - 1]))) {
            buf[w] = '0';
            w += 1;
        }
        buf[w] = c;
        w += 1;
    }
    // The last char is copied unconditionally: it can't start a bare ".<digit>".
    buf[w] = value[value.len - 1];
    w += 1;
    return buf[0..w];
}

// Canonicalize anchor-size() so that the dashed ident (anchor name) comes before the size keyword.
// e.g. "anchor-size(width --foo)" -> "anchor-size(--foo width)"
fn canonicalizeAnchorSize(arena: Allocator, value: []const u8, start_index: usize) ![]const u8 {
    var buf = std.Io.Writer.Allocating.init(arena);

    // Copy everything before the first anchor-size(
    try buf.writer.writeAll(value[0..start_index]);

    var i: usize = start_index;

    while (i < value.len) {
        // Look for "anchor-size("
        if (std.mem.startsWith(u8, value[i..], "anchor-size(")) {
            try buf.writer.writeAll("anchor-size(");
            i += "anchor-size(".len;

            // Parse and canonicalize the arguments
            i = try canonicalizeAnchorFnArgs(value, i, &buf.writer, .anchor_size);
        } else {
            try buf.writer.writeByte(value[i]);
            i += 1;
        }
    }

    return buf.written();
}

const AnchorFnKind = enum { anchor, anchor_size };

// Parse anchor/anchor-size arguments and write them in canonical order
fn canonicalizeAnchorFnArgs(value: []const u8, start: usize, writer: *std.Io.Writer, kind: AnchorFnKind) !usize {
    var i = start;
    var depth: usize = 1;

    // Skip leading whitespace
    while (i < value.len and value[i] == ' ') : (i += 1) {}

    var token_count: usize = 0;
    var comma_pos: ?usize = null;

    var first_token_end: usize = 0;
    var first_token_start: ?usize = null;

    var second_token_end: usize = 0;
    var second_token_start: ?usize = null;

    const args_start = i;
    var in_token = false;

    // First pass: find the structure of arguments before comma/closing paren at depth 1
    while (i < value.len and depth > 0) {
        const c = value[i];

        if (c == '(') {
            depth += 1;
            in_token = true;
            i += 1;
        } else if (c == ')') {
            depth -= 1;
            if (depth == 0) {
                if (in_token) {
                    if (token_count == 0) {
                        first_token_end = i;
                    } else if (token_count == 1) {
                        second_token_end = i;
                    }
                }
                break;
            }
            i += 1;
        } else if (c == ',' and depth == 1) {
            if (in_token) {
                if (token_count == 0) {
                    first_token_end = i;
                } else if (token_count == 1) {
                    second_token_end = i;
                }
            }
            comma_pos = i;
            break;
        } else if (c == ' ') {
            if (in_token and depth == 1) {
                if (token_count == 0) {
                    first_token_end = i;
                    token_count = 1;
                } else if (token_count == 1 and second_token_start != null) {
                    second_token_end = i;
                    token_count = 2;
                }
                in_token = false;
            }
            i += 1;
        } else {
            if (!in_token and depth == 1) {
                if (token_count == 0) {
                    first_token_start = i;
                } else if (token_count == 1) {
                    second_token_start = i;
                }
                in_token = true;
            }
            i += 1;
        }
    }

    // Handle end of tokens
    if (in_token and token_count == 1 and second_token_start != null) {
        second_token_end = i;
        token_count = 2;
    } else if (in_token and token_count == 0) {
        first_token_end = i;
        token_count = 1;
    }

    // Check if we have exactly two tokens that need reordering
    if (token_count == 2) {
        const first_start = first_token_start orelse args_start;
        const second_start = second_token_start orelse first_token_end;

        const first_token = value[first_start..first_token_end];
        const second_token = value[second_start..second_token_end];

        // If second token is a dashed ident, it should come first
        // For anchor-size, also check that first token is a size keyword
        const should_swap = std.mem.startsWith(u8, second_token, "--") and
            (kind == .anchor or isAnchorSizeKeyword(first_token));

        if (should_swap) {
            try writer.writeAll(second_token);
            try writer.writeByte(' ');
            try writer.writeAll(first_token);
        } else {
            try writer.writeAll(first_token);
            try writer.writeByte(' ');
            try writer.writeAll(second_token);
        }
    } else if (first_token_start) |fts| {
        // Single token, just copy it
        try writer.writeAll(value[fts..first_token_end]);
    }

    // Handle comma and fallback value (may contain nested functions)
    if (comma_pos) |cp| {
        try writer.writeAll(", ");
        i = cp + 1;
        // Skip whitespace after comma
        while (i < value.len and value[i] == ' ') : (i += 1) {}

        // Copy the fallback, recursively handling nested anchor/anchor-size
        while (i < value.len and depth > 0) {
            if (std.mem.startsWith(u8, value[i..], "anchor-size(")) {
                try writer.writeAll("anchor-size(");
                i += "anchor-size(".len;
                depth += 1;
                i = try canonicalizeAnchorFnArgs(value, i, writer, .anchor_size);
                depth -= 1;
            } else if (std.mem.startsWith(u8, value[i..], "anchor(")) {
                try writer.writeAll("anchor(");
                i += "anchor(".len;
                depth += 1;
                i = try canonicalizeAnchorFnArgs(value, i, writer, .anchor);
                depth -= 1;
            } else if (value[i] == '(') {
                depth += 1;
                try writer.writeByte(value[i]);
                i += 1;
            } else if (value[i] == ')') {
                depth -= 1;
                if (depth == 0) break;
                try writer.writeByte(value[i]);
                i += 1;
            } else {
                try writer.writeByte(value[i]);
                i += 1;
            }
        }
    }

    // Write closing paren
    try writer.writeByte(')');

    return i + 1; // Skip past the closing paren
}

fn isAnchorSizeKeyword(token: []const u8) bool {
    const keywords = std.StaticStringMap(void).initComptime(.{
        .{ "width", {} },
        .{ "height", {} },
        .{ "block", {} },
        .{ "inline", {} },
        .{ "self-block", {} },
        .{ "self-inline", {} },
    });
    return keywords.has(token);
}

// Canonicalize anchor() so that the dashed ident (anchor name) comes before the position keyword.
// e.g. "anchor(left --foo)" -> "anchor(--foo left)"
fn canonicalizeAnchor(arena: Allocator, value: []const u8, start_index: usize) ![]const u8 {
    var buf = std.Io.Writer.Allocating.init(arena);

    // Copy everything before the first anchor(
    try buf.writer.writeAll(value[0..start_index]);

    var i: usize = start_index;

    while (i < value.len) {
        // Look for "anchor(" but not "anchor-size("
        if (std.mem.startsWith(u8, value[i..], "anchor(") and (i == 0 or value[i - 1] != '-')) {
            try buf.writer.writeAll("anchor(");
            i += "anchor(".len;

            // Parse and canonicalize the arguments
            i = try canonicalizeAnchorFnArgs(value, i, &buf.writer, .anchor);
        } else {
            try buf.writer.writeByte(value[i]);
            i += 1;
        }
    }

    return buf.written();
}

// Check if a value is "X X" (duplicate) and return just "X"
fn collapseDuplicateValue(value: []const u8) ?[]const u8 {
    const space_idx = std.mem.findScalar(u8, value, ' ') orelse return null;
    if (space_idx == 0 or space_idx >= value.len - 1) return null;

    const first = value[0..space_idx];
    const rest = std.mem.trimStart(u8, value[space_idx + 1 ..], " ");

    // Check if there's only one more value (no additional spaces)
    if (std.mem.findScalar(u8, rest, ' ') != null) return null;

    if (std.mem.eql(u8, first, rest)) {
        return first;
    }
    return null;
}

fn isTwoValueShorthand(id: properties.Id) bool {
    return switch (id) {
        .@"place-content",
        .@"place-items",
        .@"place-self",
        .@"margin-block",
        .@"margin-inline",
        .@"padding-block",
        .@"padding-inline",
        .@"inset-block",
        .@"inset-inline",
        .@"border-block-style",
        .@"border-inline-style",
        .@"border-block-width",
        .@"border-inline-width",
        .@"border-block-color",
        .@"border-inline-color",
        .@"overscroll-behavior",
        .gap,
        .@"grid-gap",
        // Scroll
        .@"scroll-padding-block",
        .@"scroll-padding-inline",
        .@"scroll-snap-align",
        // Background/Mask
        .@"background-size",
        .@"border-image-repeat",
        .@"mask-repeat",
        .@"mask-size",
        => true,
        else => false,
    };
}

fn isLengthProperty(id: properties.Id) bool {
    // Properties that accept <length> or <length-percentage> values
    return switch (id) {
        // Sizing
        .width,
        .height,
        .@"min-width",
        .@"min-height",
        .@"max-width",
        .@"max-height",
        // Margins
        .margin,
        .@"margin-top",
        .@"margin-right",
        .@"margin-bottom",
        .@"margin-left",
        .@"margin-block",
        .@"margin-block-start",
        .@"margin-block-end",
        .@"margin-inline",
        .@"margin-inline-start",
        .@"margin-inline-end",
        // Padding
        .padding,
        .@"padding-top",
        .@"padding-right",
        .@"padding-bottom",
        .@"padding-left",
        .@"padding-block",
        .@"padding-block-start",
        .@"padding-block-end",
        .@"padding-inline",
        .@"padding-inline-start",
        .@"padding-inline-end",
        // Positioning
        .top,
        .right,
        .bottom,
        .left,
        .inset,
        .@"inset-block",
        .@"inset-block-start",
        .@"inset-block-end",
        .@"inset-inline",
        .@"inset-inline-start",
        .@"inset-inline-end",
        // Border
        .@"border-width",
        .@"border-top-width",
        .@"border-right-width",
        .@"border-bottom-width",
        .@"border-left-width",
        .@"border-block-width",
        .@"border-block-start-width",
        .@"border-block-end-width",
        .@"border-inline-width",
        .@"border-inline-start-width",
        .@"border-inline-end-width",
        .@"border-radius",
        .@"border-top-left-radius",
        .@"border-top-right-radius",
        .@"border-bottom-left-radius",
        .@"border-bottom-right-radius",
        // Text
        .@"font-size",
        .@"letter-spacing",
        .@"word-spacing",
        .@"text-indent",
        // Flexbox/Grid
        .gap,
        .@"row-gap",
        .@"column-gap",
        .@"flex-basis",
        // Legacy grid aliases
        .@"grid-column-gap",
        .@"grid-row-gap",
        // Outline
        .outline,
        .@"outline-width",
        .@"outline-offset",
        // Multi-column
        .@"column-rule-width",
        .@"column-width",
        // Scroll
        .@"scroll-margin",
        .@"scroll-margin-top",
        .@"scroll-margin-right",
        .@"scroll-margin-bottom",
        .@"scroll-margin-left",
        .@"scroll-padding",
        .@"scroll-padding-top",
        .@"scroll-padding-right",
        .@"scroll-padding-bottom",
        .@"scroll-padding-left",
        // Shapes
        .@"shape-margin",
        // Motion path
        .@"offset-distance",
        // Transforms
        .translate,
        // Animations
        .@"animation-range-end",
        .@"animation-range-start",
        // Other
        .@"border-spacing",
        .@"text-shadow",
        .@"box-shadow",
        .@"baseline-shift",
        .@"vertical-align",
        => true,
        else => false,
    };
}

/// Computed value of `initial`, '' for a custom property
fn initialValue(id: properties.Id) []const u8 {
    if (properties.propertyOf(id)) |property| {
        if (property.initial) |value| {
            return value;
        }
    }

    // shorthand initial value
    return switch (id) {
        .margin, .padding, .@"border-width", .@"border-radius" => "0px",
        .@"border-style" => "none",
        .gap => "normal",
        else => "",
    };
}

// The cascade's `display`, resolved: `display` doesn't inherit, so only an
// explicit `inherit` reads the parent's.
fn computedDisplay(style_manager: *StyleManager, element: *Element, frame: *Frame) []const u8 {
    var current = element;
    while (true) {
        // Also the UA's hidden elements, and an ancestor's none an inherit
        // reaches. A <noscript> or a closed <details>' content has no box
        // whatever its display, but reports the author's (Chrome).
        if (style_manager.hasDisplayNone(current)) {
            if (StyleManager.neverRendered(current) == false) return "none";
            if (style_manager.displayKeyword(current) == .ua and StyleManager.neverRenderedReportsNone(current, frame)) return "none";
        }
        if (style_manager.hasDisplayContents(current)) {
            return "contents";
        }
        switch (style_manager.displayKeyword(current)) {
            .ua => return getDefaultDisplay(current),
            .inherit => current = current.asNode().flatTreeParentElement(frame) orelse return initialValue(.display),
            // Only the root gets here with contents: it computes to block there
            .contents => return "block",
            else => |keyword| return keyword.computed().?,
        }
    }
}

/// details > summary:first-of-type { display: list-item }
fn isDetailsSummary(element: *const Element) bool {
    const parent = element.asConstNode().parentElement() orelse return false;
    const details = parent.is(Element.Html.Details) orelse return false;
    return details.summary() == element;
}

/// The UA stylesheet's value for `element`, when it isn't the initial value.
fn uaDefaultValue(arena: Allocator, element: *Element, id: properties.Id, style_manager: ?*StyleManager, frame: *const Frame) ?[]const u8 {
    if (properties.borderParts(id) != null) {
        return uaBorderValue(arena, element, id);
    }
    const margin: bool, var side: usize = switch (id) {
        .display => return getDefaultDisplay(element),
        .@"box-sizing" => return if (StyleManager.uaBorderBox(element)) "border-box" else null,
        // A width or height attribute is an author-level hint, under any rule
        .width, .height => {
            const hint = (if (id == .width) StyleManager.dimensionAttribute(element, .width) else StyleManager.dimensionAttribute(element, .height)) orelse return null;
            return printLength(arena, hint);
        },
        .color => return getDefaultColor(element),
        .@"list-style-type" => return defaultListStyleType(element),
        .@"margin-top" => .{ true, 0 },
        .@"margin-right" => .{ true, 1 },
        .@"margin-bottom" => .{ true, 2 },
        .@"margin-left" => .{ true, 3 },
        .@"padding-top" => .{ false, 0 },
        .@"padding-right" => .{ false, 1 },
        .@"padding-bottom" => .{ false, 2 },
        .@"padding-left" => .{ false, 3 },
        .@"margin-block-start" => .{ true, 0 },
        .@"margin-block-end" => .{ true, 2 },
        .@"padding-block-start" => .{ false, 0 },
        .@"padding-block-end" => .{ false, 2 },
        // left to right; swapped below
        .@"margin-inline-start" => .{ true, 3 },
        .@"margin-inline-end" => .{ true, 1 },
        .@"padding-inline-start" => .{ false, 3 },
        .@"padding-inline-end" => .{ false, 1 },
        else => return null,
    };
    const ua = StyleManager.uaEdges(element, frame) orelse return null;
    if (side % 2 == 1 and isPhysical(id)) {
        // The UA sheet's inline sides are logical (padding-inline-start:
        // 40px), uaEdges' left to right
        if (style_manager) |sm| {
            if (sm.isRtl(element)) {
                side = 4 - side;
            }
        }
    }
    const edge = if (margin) ua.margin[side] else ua.padding[side];
    return switch (edge.unit) {
        .px => if (edge.value == 0) null else arena.print("{d}px", .{edge.value}) catch null,
        .em => arena.print("{d}em", .{edge.value}) catch null,
        .percent => arena.print("{d}%", .{edge.value}) catch null,
        // A margin's; a padding's is 0
        .auto => if (margin) "auto" else null,
        else => null,
    };
}

fn uaBorderValue(arena: Allocator, element: *Element, id: properties.Id) ?[]const u8 {
    const ua = StyleManager.uaBorder(element) orelse return null;
    return switch (id) {
        .@"border-bottom-width", .@"border-block-end-width" => arena.print("{d}px", .{ua.bottom}) catch null,
        .@"border-top-width", .@"border-right-width", .@"border-left-width", .@"border-block-start-width", .@"border-inline-start-width", .@"border-inline-end-width" => arena.print("{d}px", .{ua.width}) catch null,
        .@"border-top-style", .@"border-right-style", .@"border-bottom-style", .@"border-left-style", .@"border-block-start-style", .@"border-block-end-style", .@"border-inline-start-style", .@"border-inline-end-style" => ua.style,
        .@"border-top-color", .@"border-right-color", .@"border-bottom-color", .@"border-left-color", .@"border-block-start-color", .@"border-block-end-color", .@"border-inline-start-color", .@"border-inline-end-color" => ua.color,
        else => null,
    };
}

fn isPhysical(id: properties.Id) bool {
    return switch (id) {
        .@"margin-left", .@"margin-right", .@"padding-left", .@"padding-right" => true,
        else => false,
    };
}

fn printLength(arena: Allocator, value: StyleManager.Length) ?[]const u8 {
    return switch (value.unit) {
        .px => arena.print("{d}px", .{value.value}) catch null,
        .percent => arena.print("{d}%", .{value.value}) catch null,
        else => null,
    };
}

// The UA style sheet's list-style-type for `element`, and the one its type
// attribute gives as a presentational hint (HTML §15.3.8). Null when it
// inherits.
fn defaultListStyleType(element: *Element) ?[]const u8 {
    if (element._type == .svg) {
        return null;
    }
    const tag = element.getTag();
    if (tag == .ol or tag == .ul or tag == .li) {
        if (element.getAttributeSafe(comptime .wrap("type"))) |kind| {
            // An ol's are case-sensitive, a ul's aren't; an li takes both
            if (tag != .ul) {
                const ordered = std.StaticStringMap([]const u8).initComptime(.{
                    .{ "1", "decimal" },     .{ "a", "lower-alpha" }, .{ "A", "upper-alpha" },
                    .{ "i", "lower-roman" }, .{ "I", "upper-roman" },
                });
                if (ordered.get(kind)) |value| return value;
            }
            if (tag != .ol) {
                inline for (.{ "none", "disc", "circle", "square" }) |keyword| {
                    if (std.ascii.eqlIgnoreCase(kind, keyword)) return keyword;
                }
            }
        }
    }
    return switch (tag) {
        .ol => "decimal",
        // disc, a circle inside another list, a square in two
        .ul, .menu, .dir => {
            var depth: usize = 0;
            var parent = element.asNode().parentElement();
            while (parent) |p| : (parent = p.asNode().parentElement()) {
                if (p._type == .svg) continue;
                switch (p.getTag()) {
                    .ol, .ul, .menu, .dir => {
                        depth += 1;
                        if (depth == 2) return "square";
                    },
                    else => {},
                }
            }
            return if (depth == 1) "circle" else "disc";
        },
        else => null,
    };
}

fn blockified(value: []const u8) []const u8 {
    const map = std.StaticStringMap([]const u8).initComptime(.{
        .{ "inline", "block" },
        .{ "inline-block", "block" },
        .{ "inline-flex", "flex" },
        .{ "inline-grid", "grid" },
        .{ "inline-table", "table" },
        .{ "-webkit-inline-box", "-webkit-box" },
        .{ "ruby", "block" },
        .{ "ruby-text", "block" },
    });
    if (map.get(value)) |block| {
        return block;
    }
    if (std.mem.startsWith(u8, value, "table-")) {
        return "block";
    }
    if (std.mem.startsWith(u8, value, "inline ")) {
        return value["inline ".len..];
    }
    return value;
}

fn getDefaultDisplay(element: *const Element) []const u8 {
    // getTag is namespace-blind: an svg <section> is still inline
    if (element._type == .svg) {
        return "inline";
    }
    if (element.getTag() == .unknown) {
        const name = element.getTagNameLower();
        if (std.mem.eql(u8, name, "xmp") or std.mem.eql(u8, name, "listing")) {
            return "block";
        }
    }
    return switch (element.getTag()) {
        // zig fmt: off
        .html, .body, .address, .article, .aside, .blockquote, .center, .details,
        .dialog, .dd, .dir, .div, .dl, .dt, .fieldset, .figcaption, .figure,
        .footer, .form, .frame, .frameset, .h1, .h2, .h3, .h4, .h5, .h6, .header,
        .heading, .hgroup, .hr, .legend, .main, .menu, .nav, .ol, .optgroup,
        .option, .p, .plaintext, .pre, .search, .section, .ul,
        => "block",
        // zig fmt: on
        .li => "list-item",
        .summary => if (isDetailsSummary(element)) "list-item" else "block",
        .button, .input, .marquee, .meter, .progress, .select, .textarea => "inline-block",
        .table => "table",
        .caption => "table-caption",
        .colgroup => "table-column-group",
        .col => "table-column",
        .thead => "table-header-group",
        .tbody => "table-row-group",
        .tfoot => "table-footer-group",
        .tr => "table-row",
        .td, .th => "table-cell",
        .slot => "contents",
        .ruby => "ruby",
        .rt => "ruby-text",
        // Phrasing content, replaced elements, svg, unknown and custom elements
        else => "inline",
    };
}

pub fn getDefaultColor(element: *const Element) ?[]const u8 {
    switch (element._type) {
        .html => {
            switch (element.getTag()) {
                .hr => return "rgb(128, 128, 128)",
                .dialog => return "rgb(0, 0, 0)",
                else => {},
            }
            return switch (element.subtype(Element.Html)._type) {
                // a:link, blue; an anchor without href isn't a link
                .anchor => if (element.hasAttributeInterned("href")) "rgb(0, 0, 238)" else null,
                else => null,
            };
        },
        .svg => return null,
    }
}

fn formatEntry(entry: *const Entry, writer: *std.Io.Writer, frame: *const Frame) !void {
    try writer.writeAll(entry.name(&frame.page_group.css_custom_names));
    try writer.writeAll(": ");
    // nothing for a custom property's empty value, stored as whitespace
    try writer.writeAll(std.mem.trim(u8, entry.value(), &std.ascii.whitespace));
    try formatDeclarationEnd(entry._important, writer);
}

fn formatDeclarationEnd(important: bool, writer: *std.Io.Writer) !void {
    if (important) {
        try writer.writeAll(" !important");
    }
    try writer.writeByte(';');
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CSSStyleDeclaration);

    pub const Meta = struct {
        pub const name = "CSSStyleDeclaration";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const cssText = bridge.accessor(CSSStyleDeclaration.getCssText, CSSStyleDeclaration.setCssText, .{ .ce_reactions = true });
    pub const length = bridge.accessor(CSSStyleDeclaration.length, null, .{});
    pub const item = bridge.function(CSSStyleDeclaration.item, .{});

    // The indexed getter is on CSSStyleProperties: every instance is one, and
    // V8 doesn't give a subclass its parent's interceptors.
    pub const array_iterator = bridge.arrayIterator(.{ .iterable = false });

    pub const getPropertyValue = bridge.function(CSSStyleDeclaration.getPropertyValue, .{});
    pub const getPropertyPriority = bridge.function(CSSStyleDeclaration.getPropertyPriority, .{});
    pub const setProperty = bridge.function(_setProperty, .{ .ce_reactions = true });
    fn _setProperty(self: *CSSStyleDeclaration, property_name: []const u8, value: js.Value, priority_: ?[]const u8, frame: *Frame) !void {
        // `[LegacyNullToEmptyString] CSSOMString value`: a JS null becomes "", not "null".
        return self.setProperty(property_name, if (value.isNull()) "" else try value.toZig([]const u8), priority_, frame);
    }
    pub const removeProperty = bridge.function(CSSStyleDeclaration.removeProperty, .{ .ce_reactions = true });
    pub const cssFloat = bridge.accessor(CSSStyleDeclaration.getFloat, CSSStyleDeclaration.setFloat, .{ .ce_reactions = true });
};

const testing = @import("../../../testing.zig");
test "WebApi: CSSStyleDeclaration computed transform" {
    try testing.htmlRunner("css/computed_transform.html", .{});
}

test "WebApi: CSSStyleDeclaration computed content" {
    try testing.htmlRunner("css/computed_content.html", .{});
}

test "WebApi: CSSStyleDeclaration computed display" {
    try testing.htmlRunner("css/computed_display.html", .{});
}

test "WebApi: CSSStyleDeclaration logical and physical sides" {
    try testing.htmlRunner("css/logical_sides.html", .{});
}

test "WebApi: CSSStyleDeclaration computed inheritance" {
    try testing.htmlRunner("css/computed_inheritance.html", .{});
}

test "WebApi: CSSStyleDeclaration computed direction" {
    try testing.htmlRunner("css/direction.html", .{});
}

test "WebApi: CSSStyleDeclaration content-visibility" {
    try testing.htmlRunner("css/content_visibility.html", .{});
}

test "CSS property value storage is reused" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var style = CSSStyleDeclaration{};
    defer style.clearProperties(frame);

    try testing.expect(try style.setPropertyImpl(.transform, "translate3d(1px,0,0)", false, frame));
    const first_ptr = style.findProperty(.transform).?._value_ptr;
    try testing.expect(try style.setPropertyImpl(.transform, "translate3d(2px,0,0)", false, frame));
    try testing.expect(try style.setPropertyImpl(.transform, "translate3d(3px,0,0)", false, frame));

    const property = style.findProperty(.transform).?;
    try std.testing.expectEqual(first_ptr, property._value_ptr);
    try std.testing.expectEqualStrings("translate3d(3px,0,0)", property.value());
}

test "CSS declarations: order, names and value storage" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var style = CSSStyleDeclaration{};
    defer style.clearProperties(frame);

    // A parsed block is sized exactly: grown to 10, trimmed to 5.
    try style.setCssText("color: red; --gap: 4px; display: none; width: 123px; opacity: 0.5", frame);
    try testing.expectEqual(5, style._declarations._len);
    try testing.expectEqual(5, style._declarations._cap);

    // A known property has the table's id, a custom one the page's.
    try testing.expectEqual(.display, style._declarations._entries[2]._id);
    try testing.expectEqual(null, properties.knownName(style._declarations._entries[1]._id));
    try testing.expectEqual("--gap", style.item(1, frame));

    // A custom name has one id across the page's declarations.
    var other = CSSStyleDeclaration{};
    defer other.clearProperties(frame);
    try other.setCssText("--gap: 8px", frame);
    try testing.expectEqual(style._declarations._entries[1]._id, other._declarations._entries[0]._id);

    // Reading one the page never declared doesn't number it.
    const custom_count = frame.page_group.css_custom_names._names.count();
    try testing.expectEqual("", style.getPropertyValue("--never-declared", frame));
    try testing.expectEqual("", try style.removeProperty("--never-declared", frame));
    try testing.expectEqual(custom_count, frame.page_group.css_custom_names._names.count());

    // A common value is static, any other ours to free.
    try testing.expectEqual(false, style.findProperty(.display).?._value_owned);
    try testing.expectEqual(true, style.findProperty(.width).?._value_owned);

    // Removing keeps the others in order; setting again appends.
    try testing.expectEqual("red", try style.removeProperty("color", frame));
    try style.setProperty("color", "blue", null, frame);
    try testing.expectEqual("--gap: 4px; display: none; width: 123px; opacity: 0.5; color: blue;", try style.getCssText(frame));

    // A custom property declared later keeps its place too.
    try style.setProperty("--Pad", "1px", null, frame);
    try testing.expectEqual("--gap: 4px; display: none; width: 123px; opacity: 0.5; color: blue; --Pad: 1px;", try style.getCssText(frame));
    try testing.expectEqual("1px", style.getPropertyValue("--Pad", frame));
    try testing.expectEqual("", style.getPropertyValue("--pad", frame));
    try testing.expectEqual("1px", try style.removeProperty("--Pad", frame));

    // An unknown property is dropped.
    try style.setProperty("not-a-property", "1", null, frame);
    try testing.expectEqual(5, style.length());
}

test "normalizePropertyValue: unitless zero to 0px" {
    const cases = .{
        .{ "width", "0", "0px" },
        .{ "height", "0", "0px" },
        .{ "scroll-margin-top", "0", "0px" },
        .{ "scroll-padding-bottom", "0", "0px" },
        .{ "column-width", "0", "0px" },
        .{ "column-rule-width", "0", "0px" },
        .{ "outline", "0", "0px" },
        .{ "shape-margin", "0", "0px" },
        .{ "offset-distance", "0", "0px" },
        .{ "translate", "0", "0px" },
        .{ "grid-column-gap", "0", "0px" },
        .{ "grid-row-gap", "0", "0px" },
        // Non-length properties should NOT normalize
        .{ "opacity", "0", "0" },
        .{ "z-index", "0", "0" },
    };
    inline for (cases) |case| {
        const result = try normalizePropertyValue(testing.allocator, @field(properties.Id, case[0]), case[1]);
        try testing.expectEqual(case[2], result);
    }
}

test "normalizePropertyValue: first baseline to baseline" {
    const result = try normalizePropertyValue(testing.allocator, .@"align-items", "first baseline");
    try testing.expectEqual("baseline", result);

    const result2 = try normalizePropertyValue(testing.allocator, .@"align-self", "last baseline");
    try testing.expectEqual("last baseline", result2);
}

test "normalizePropertyValue: collapse duplicate two-value shorthands" {
    const cases = .{
        .{ "gap", "10px 10px", "10px" },
        .{ "scroll-snap-align", "start start", "start" },
        .{ "scroll-padding-block", "5px 5px", "5px" },
        .{ "background-size", "auto auto", "auto" },
        .{ "overscroll-behavior", "auto auto", "auto" },
        // Different values should NOT collapse
        .{ "gap", "10px 20px", "10px 20px" },
    };
    inline for (cases) |case| {
        const result = try normalizePropertyValue(testing.allocator, @field(properties.Id, case[0]), case[1]);
        try testing.expectEqual(case[2], result);
    }
}

test "normalizePropertyValue: anchor() canonical order" {
    const cases = .{
        // Dashed ident should come before keyword
        .{ "left", "anchor(left --foo)", "anchor(--foo left)" },
        .{ "left", "anchor(inside --foo)", "anchor(--foo inside)" },
        .{ "left", "anchor(50% --foo)", "anchor(--foo 50%)" },
        // Already canonical order - keep as-is
        .{ "left", "anchor(--foo left)", "anchor(--foo left)" },
        .{ "left", "anchor(left)", "anchor(left)" },
        // With fallback
        .{ "left", "anchor(left --foo, 1px)", "anchor(--foo left, 1px)" },
        // Nested anchor in fallback
        .{ "left", "anchor(left --foo, anchor(right --bar))", "anchor(--foo left, anchor(--bar right))" },
    };
    inline for (cases) |case| {
        const result = try normalizePropertyValue(testing.arena_allocator, @field(properties.Id, case[0]), case[1]);
        try testing.expectEqual(case[2], result);
    }
}
