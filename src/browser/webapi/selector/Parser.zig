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

const Node = @import("../Node.zig");
const Attribute = @import("../element/Attribute.zig");
const escape = @import("../../css/escape.zig");

const Selector = @import("Selector.zig");

const Part = Selector.Part;
const Segment = Selector.Segment;
const Combinator = Selector.Combinator;
const Allocator = std.mem.Allocator;

const Parser = @This();

input: []const u8,
/// How many functional pseudo-classes enclose `input`.
depth: u8 = 0,

/// This has to stay above `StyleManager.MAX_AT_RULE_NESTING`. Nested style
/// rule resolves to at least one `:is()` per level.
const max_depth: u8 = 64;

// need an explicit error set because the function is recursive
const ParseError = error{
    OutOfMemory,
    InvalidIDSelector,
    InvalidClassSelector,
    InvalidAttributeSelector,
    InvalidPseudoClass,
    InvalidNthPattern,
    UnknownPseudoClass,
    InvalidTagSelector,
    InvalidSelector,
    StringTooLarge,
};

// CSS Syntax preprocessing: normalize line endings (CRLF → LF, CR → LF)
// https://drafts.csswg.org/css-syntax/#input-preprocessing
fn preprocessInput(arena: Allocator, input: []const u8) ![]const u8 {
    var i = std.mem.findScalar(u8, input, '\r') orelse return input;

    var result = try std.ArrayList(u8).initCapacity(arena, input.len);
    result.appendSliceAssumeCapacity(input[0..i]);

    while (i < input.len) {
        const c = input[i];
        if (c == '\r') {
            result.appendAssumeCapacity('\n');
            i += 1;
            if (i < input.len and input[i] == '\n') {
                i += 1;
            }
        } else {
            result.appendAssumeCapacity(c);
            i += 1;
        }
    }

    return result.items;
}

/// The selectors of a list that can match an element. Given `a:hover, b` we
/// only get `b` back (the parser knows we don't support :hover, so it drops it)
/// This isn't an error, it's an optimization.
pub fn parseList(arena: Allocator, input: []const u8) ParseError![]const Selector.Selector {
    return parseSelectors(arena, input, false);
}

pub fn parseAll(arena: Allocator, input: []const u8) ParseError![]const Selector.Selector {
    return parseSelectors(arena, input, true);
}

fn parseSelectors(arena: Allocator, input: []const u8, keep_never_matching: bool) ParseError![]const Selector.Selector {
    // Preprocess input to normalize line endings
    const preprocessed = try preprocessInput(arena, input);

    var selectors: Scratch(Selector.Selector) = .{};

    var remaining = preprocessed;
    while (true) {
        const trimmed = std.mem.trimStart(u8, remaining, &std.ascii.whitespace);
        if (trimmed.len == 0) {
            // Either an empty selector or a dangling comma ("div,"): both are
            // parse errors per the selector-list grammar.
            return error.InvalidSelector;
        }

        var comma_pos: usize = trimmed.len;
        var depth: usize = 0;
        var in_quote: u8 = 0; // 0 = not in quotes, '"' or '\'' = in that quote type
        var i: usize = 0;
        while (i < trimmed.len) {
            const c = trimmed[i];
            if (in_quote != 0) {
                // Inside a quoted string
                if (c == '\\') {
                    // Skip escape sequence inside quotes
                    i += 1;
                    if (i < trimmed.len) i += 1;
                } else if (c == in_quote) {
                    // Closing quote
                    in_quote = 0;
                    i += 1;
                } else {
                    i += 1;
                }
                continue;
            }
            switch (c) {
                '\\' => {
                    // Skip escape sequence (backslash + next character)
                    i += 1;
                    if (i < trimmed.len) i += 1;
                },
                '"', '\'' => {
                    in_quote = c;
                    i += 1;
                },
                '(' => {
                    depth += 1;
                    i += 1;
                },
                ')' => {
                    if (depth > 0) depth -= 1;
                    i += 1;
                },
                ',' => {
                    if (depth == 0) {
                        comma_pos = i;
                        break;
                    }
                    i += 1;
                },
                else => {
                    i += 1;
                },
            }
        }

        const selector_input = std.mem.trimEnd(u8, trimmed[0..comma_pos], &std.ascii.whitespace);

        if (selector_input.len == 0) {
            // An empty segment between commas (",div") is a parse error.
            return error.InvalidSelector;
        }
        const selector = try parse(arena, selector_input);
        // Only here: an argument of :is(), :not() or :has() still counts
        // toward the specificity
        if (keep_never_matching or neverMatches(selector) == false) {
            try selectors.append(arena, selector);
        }

        if (comma_pos >= trimmed.len) break;
        remaining = trimmed[comma_pos + 1 ..];
    }

    return selectors.toSlice(arena);
}

fn parse(arena: Allocator, input: []const u8) ParseError!Selector.Selector {
    return parseAtDepth(arena, input, 0);
}

fn parseAtDepth(arena: Allocator, input: []const u8, depth: u8) ParseError!Selector.Selector {
    var parser = Parser{ .input = input, .depth = depth };
    const first = try parser.parseCompound(arena);

    var segments: Scratch(Segment) = .{};
    while (parser.skipSpaces()) {
        const combinator = parser.parseCombinator();
        if (segments.len == Selector.Selector.max_len) {
            return error.InvalidSelector;
        }
        try segments.append(arena, .init(combinator, try parser.parseCompound(arena)));
    }

    return .init(first, try segments.toSlice(arena));
}

// Small stack buffer to collect things without havnig to dynamically allocate
// and grow into an ArrayList (where the first growth is sized to the cache line).
// Most parts/segments only hold 1 or 2 values.
fn Scratch(comptime T: type) type {
    return struct {
        len: usize = 0,
        buf: [inline_len]T = undefined,
        // Used, and then holding every item, once buf is full
        overflow: std.ArrayList(T) = .empty,

        const Self = @This();
        const inline_len = 8;

        fn append(self: *Self, arena: Allocator, value: T) !void {
            if (self.len < inline_len) {
                self.buf[self.len] = value;
            } else {
                if (self.len == inline_len) {
                    try self.overflow.ensureTotalCapacity(arena, inline_len * 2);
                    self.overflow.appendSliceAssumeCapacity(&self.buf);
                }
                try self.overflow.append(arena, value);
            }
            self.len += 1;
        }

        fn toSlice(self: *const Self, arena: Allocator) ![]const T {
            if (self.len > inline_len) {
                return self.overflow.items;
            }
            return arena.dupe(T, self.buf[0..self.len]);
        }
    };
}

// Whether no element can match the selector: one of its compounds has a part
// List.matchesPart always fails.
fn neverMatches(selector: Selector.Selector) bool {
    if (compoundNeverMatches(selector.first())) {
        return true;
    }
    for (selector.segments()) |segment| {
        if (compoundNeverMatches(segment.compound())) {
            return true;
        }
    }
    return false;
}

fn compoundNeverMatches(compound: Selector.Compound) bool {
    for (compound.parts) |part| {
        switch (part) {
            .never => return true,
            .pseudo_class => |pseudo| switch (pseudo) {
                // Unsupported interaction states and history
                .active, .visited => return true,
                .host_matching => |argument| {
                    if (compoundNeverMatches(argument)) {
                        return true;
                    }
                },
                // One argument has to match. Not :not(): it matches when
                // its arguments don't.
                .is, .where, .has => |list| {
                    for (list) |argument| {
                        if (neverMatches(argument) == false) {
                            break;
                        }
                    } else {
                        return true;
                    }
                },
                else => {},
            },
            else => {},
        }
    }
    return false;
}

// Parts written with no whitespace between them ("div.a#b") form a compound.
fn parseCompound(self: *Parser, arena: Allocator) ParseError!Selector.Compound {
    _ = self.skipSpaces();
    var parts: Scratch(Part) = .{};
    while (true) {
        if (parts.len == Selector.Selector.max_len) {
            return error.InvalidSelector;
        }
        try parts.append(arena, try self.parsePart(arena));
        if (!isStartOfPart(self.peek())) break;
    }
    return .{ .parts = try parts.toSlice(arena) };
}

// Whitespace alone, already skipped by the caller, is a descendant combinator.
fn parseCombinator(self: *Parser) Combinator {
    const c: Combinator = switch (self.peek()) {
        '>' => .child,
        '+' => .next_sibling,
        '~' => .subsequent_sibling,
        else => return .descendant,
    };
    self.input = self.input[1..];
    return c;
}

// :has() arguments are relative selectors. Absolutize them at parse time by
// prepending a :scope anchor, e.g. ":has(~ .a .b)" is stored as
// ":scope ~ .a .b". Matching then reuses the regular segment walk, binding
// :scope to the element :has() is evaluated against.
// https://drafts.csswg.org/selectors-4/#absolutizing
const scope_anchor = [_]Part{.{ .pseudo_class = .scope }};

fn absolutize(arena: Allocator, selector: Selector.Selector, combinator: Combinator) !Selector.Selector {
    const following = selector.segments();
    if (following.len == Selector.Selector.max_len) {
        return error.InvalidSelector;
    }
    const segments = try arena.alloc(Segment, following.len + 1);
    segments[0] = .init(combinator, selector.first());
    @memcpy(segments[1..], following);

    return .init(.{ .parts = &scope_anchor }, segments);
}

fn parsePart(self: *Parser, arena: Allocator) !Part {
    return switch (self.peek()) {
        '#' => .{ .id = try self.id(arena) },
        '.' => blk: {
            const name = try self.class(arena);
            // An escaped separator (.a\20 b): no class has one in its name
            break :blk if (std.mem.findAny(u8, name, "\t\n\x0C\r ") != null) .never else .{ .class = name };
        },
        '*' => blk: {
            self.input = self.input[1..];
            break :blk .universal;
        },
        '[' => try self.attribute(arena),
        ':' => if (self.isPseudoElementStart()) blk: {
            break :blk .{ .pseudo_element = try self.pseudoElement() };
        } else .{ .pseudo_class = try self.pseudoClass(arena) },
        'a'...'z', 'A'...'Z', '_', '\\', 0x80...0xFF => blk: {
            // Use parseIdentifier for full escape support
            const tag_name = try self.parseIdentifier(arena, error.InvalidTagSelector);
            if (tag_name.len > 256) {
                return error.InvalidTagSelector;
            }
            var buf: [256]u8 = undefined;
            // Try to match as a known tag enum for optimization
            const lower = std.ascii.lowerString(&buf, tag_name);
            if (Node.Element.Tag.parseForMatch(lower)) |known_tag| {
                break :blk .{ .tag = known_tag };
            }
            // Store lowercased for fast comparison
            const lower_tag = try arena.dupe(u8, lower);
            break :blk .{ .tag_name = lower_tag };
        },
        else => error.InvalidSelector,
    };
}

fn isStartOfPart(c: u8) bool {
    return switch (c) {
        '#', '.', '*', '[', ':', 'a'...'z', 'A'...'Z', '_' => true,
        else => false,
    };
}

// Returns true if there's more input after trimming whitespace
fn skipSpaces(self: *Parser) bool {
    const trimmed = std.mem.trimStart(u8, self.input, &std.ascii.whitespace);
    self.input = trimmed;
    return trimmed.len > 0;
}

// Returns true if whitespace was actually removed
fn skipSpacesConsumed(self: *Parser) bool {
    const original_len = self.input.len;
    const trimmed = std.mem.trimStart(u8, self.input, &std.ascii.whitespace);
    self.input = trimmed;
    return trimmed.len < original_len;
}

fn peek(self: *const Parser) u8 {
    const input = self.input;
    if (input.len == 0) {
        return 0;
    }
    return input[0];
}

fn parseArgument(self: *Parser, arena: Allocator) ParseError!Selector.Selector {
    if (self.depth >= max_depth) {
        return error.InvalidSelector;
    }
    // One selector of a functional pseudo-class's argument list, up to its `,` or `)`.
    return parseAtDepth(arena, self.consumeUntilCommaOrParen(), self.depth + 1);
}

fn consumeUntilCommaOrParen(self: *Parser) []const u8 {
    const input = self.input;
    var depth: usize = 0;
    var i: usize = 0;

    while (i < input.len) : (i += 1) {
        const c = input[i];
        switch (c) {
            '(' => depth += 1,
            ')' => {
                if (depth == 0) break;
                depth -= 1;
            },
            ',' => {
                if (depth == 0) break;
            },
            else => {},
        }
    }

    const result = input[0..i];
    self.input = input[i..];
    return result;
}

const pseudo_elements = [_][]const u8{
    "after",         "backdrop",            "before",          "checkmark",
    "column",        "cue",                 "details-content", "file-selector-button",
    "first-letter",  "first-line",          "grammar-error",   "interest-button",
    "marker",        "permission-icon",     "picker-icon",     "placeholder",
    "scroll-marker", "scroll-marker-group", "search-text",     "select-listbox",
    "selection",     "spelling-error",      "target-text",     "view-transition",
};
const functional_pseudo_elements = [_][]const u8{
    "cue",                            "highlight",                  "part",
    "picker",                         "slotted",                    "view-transition-group",
    "view-transition-group-children", "view-transition-image-pair", "view-transition-new",
    "view-transition-old",
};
// Any other -webkit- name is an unknown, valid pseudo-element.
const webkit_pseudo_classes = [_][]const u8{
    "-webkit-any-link",        "-webkit-autofill",    "-webkit-drag",
    "-webkit-full-page-media", "-webkit-full-screen", "-webkit-full-screen-ancestor",
};
const legacy_pseudo_elements = [_][]const u8{ "before", "after", "first-line", "first-letter" };

fn isPseudoElementStart(self: *const Parser) bool {
    const input = self.input;
    if (std.mem.startsWith(u8, input, "::")) return true;
    if (self.peek() != ':') return false;
    const name = pseudoName(input[1..]);
    const rest = input[1 + name.len ..];
    return inList(name, &legacy_pseudo_elements) and !std.mem.startsWith(u8, rest, "(");
}

fn pseudoName(input: []const u8) []const u8 {
    var i: usize = 0;
    while (i < input.len and (std.ascii.isAlphanumeric(input[i]) or input[i] == '-' or input[i] == '_')) : (i += 1) {}
    return input[0..i];
}

fn inList(name: []const u8, list: []const []const u8) bool {
    for (list) |entry| {
        if (std.ascii.eqlIgnoreCase(name, entry)) return true;
    }
    return false;
}

fn pseudoElement(self: *Parser) !Selector.PseudoElement {
    var current = try self.onePseudoElement();
    var kind: Selector.PseudoElement = if (current.is("before")) .before else if (current.is("after")) .after else .other;
    while (self.peek() == ':') {
        // ::before::marker, ::before:hover: not that box, or not always
        kind = .other;
        if (self.isPseudoElementStart()) {
            const next = try self.onePseudoElement();
            if (!current.allowsPseudoElement(next)) return error.InvalidSelector;
            current = next;
            continue;
        }
        self.input = self.input[1..];
        const name = pseudoName(self.input);
        self.input = self.input[name.len..];
        if (self.peek() == '(') {
            const args = try self.arguments();
            const forgiving = (std.ascii.eqlIgnoreCase(name, "is") or std.ascii.eqlIgnoreCase(name, "where")) and
                !current.is("column") and !current.is("slotted");
            if (!forgiving and (args.len == 0 or !current.allowsFunctionalPseudoClass(name))) {
                return error.InvalidSelector;
            }
        } else if (!current.allowsPseudoClass(name)) {
            return error.InvalidSelector;
        }
    }
    if (self.skipSpaces()) return error.InvalidSelector;
    return kind;
}

fn isUnknownWebkit(name: []const u8) bool {
    return name.len > "-webkit-".len and std.ascii.startsWithIgnoreCase(name, "-webkit-") and
        !inList(name, &webkit_pseudo_classes);
}

const tree_abiding_pseudo_elements = [_][]const u8{
    "after",                          "backdrop",                   "before",
    "checkmark",                      "details-content",            "file-selector-button",
    "interest-button",                "marker",                     "permission-icon",
    "picker",                         "picker-icon",                "placeholder",
    "select-listbox",                 "view-transition",            "view-transition-group",
    "view-transition-group-children", "view-transition-image-pair", "view-transition-new",
    "view-transition-old",
};
const element_backed_pseudo_elements = [_][]const u8{ "part", "details-content", "select-listbox", "permission-icon", "picker" };
const scrollbar_pseudo_elements = [_][]const u8{
    "-webkit-resizer",         "-webkit-scrollbar",       "-webkit-scrollbar-button",      "-webkit-scrollbar-corner",
    "-webkit-scrollbar-thumb", "-webkit-scrollbar-track", "-webkit-scrollbar-track-piece",
};
const user_action_pseudo_classes = [_][]const u8{ "active", "focus", "focus-visible", "focus-within", "hover" };
const scrollbar_pseudo_classes = [_][]const u8{
    "active",    "corner-present", "decrement",  "disabled", "double-button",
    "enabled",   "end",            "horizontal", "hover",    "increment",
    "no-button", "single-button",  "start",      "vertical", "window-inactive",
};
const after_part_pseudo_classes = webkit_pseudo_classes ++ [_][]const u8{
    "active",            "active-view-transition",
    "any-link",          "autofill",
    "checked",           "default",
    "defined",           "disabled",
    "enabled",           "focus",
    "focus-visible",     "focus-within",
    "fullscreen",        "future",
    "granted",           "hover",
    "in-range",          "indeterminate",
    "interest-source",   "interest-target",
    "invalid",           "link",
    "modal",             "open",
    "optional",          "out-of-range",
    "past",              "picture-in-picture",
    "placeholder-shown", "popover-open",
    "read-only",         "read-write",
    "required",          "target",
    "target-after",      "target-before",
    "target-current",    "unbounded",
    "user-invalid",      "user-valid",
    "valid",             "visited",
    "window-inactive",   "xr-overlay",
};
const after_part_functional_pseudo_classes = [_][]const u8{ "active-view-transition-type", "dir", "lang", "state" };

const PseudoElement = struct {
    name: []const u8,
    functional: bool,

    fn is(self: PseudoElement, name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(self.name, name);
    }

    fn isElementBacked(self: PseudoElement) bool {
        return inList(self.name, &element_backed_pseudo_elements);
    }

    fn allowsPseudoElement(self: PseudoElement, next: PseudoElement) bool {
        if (self.isElementBacked()) return !next.is("part") and !next.is("slotted") and !(next.is("cue") and next.functional);
        if (self.is("slotted")) return inList(next.name, &tree_abiding_pseudo_elements);
        if (self.is("before") or self.is("after")) return next.is("marker");
        if (self.is("column")) return next.is("scroll-marker");
        return false;
    }

    fn allowsFunctionalPseudoClass(self: PseudoElement, name: []const u8) bool {
        return self.isElementBacked() and inList(name, &after_part_functional_pseudo_classes);
    }

    fn allowsPseudoClass(self: PseudoElement, name: []const u8) bool {
        if (self.isElementBacked()) return inList(name, &after_part_pseudo_classes);
        if (inList(self.name, &scrollbar_pseudo_elements)) return inList(name, &scrollbar_pseudo_classes);
        if (self.is("file-selector-button") or (self.is("cue") and !self.functional) or isUnknownWebkit(self.name)) {
            return inList(name, &user_action_pseudo_classes);
        }
        if (self.is("selection")) return std.ascii.eqlIgnoreCase(name, "window-inactive");
        if (std.ascii.startsWithIgnoreCase(self.name, "view-transition-")) {
            return std.ascii.eqlIgnoreCase(name, "only-child");
        }
        if (self.is("search-text")) return std.ascii.eqlIgnoreCase(name, "current");
        if (self.is("scroll-marker")) {
            return inList(name, &user_action_pseudo_classes) or inList(name, &.{ "target-current", "target-before", "target-after" });
        }
        if (self.is("scroll-marker-group")) return inList(name, &.{ "hover", "focus-within" });
        return false;
    }
};

fn arguments(self: *Parser) ![]const u8 {
    const input = self.input[1..];
    var depth: usize = 0;
    for (input, 0..) |c, i| switch (c) {
        '(' => depth += 1,
        ')' => {
            if (depth == 0) {
                self.input = input[i + 1 ..];
                return std.mem.trim(u8, input[0..i], &std.ascii.whitespace);
            }
            depth -= 1;
        },
        else => {},
    };
    return error.InvalidSelector;
}

fn onePseudoElement(self: *Parser) !PseudoElement {
    const double = std.mem.startsWith(u8, self.input, "::");
    self.input = self.input[if (double) 2 else 1..];
    const name = pseudoName(self.input);
    self.input = self.input[name.len..];

    if (!double) {
        return .{ .name = name, .functional = false };
    }
    if (self.peek() == '(') {
        if (!inList(name, &functional_pseudo_elements)) return error.InvalidSelector;
        const args = try self.arguments();
        if (args.len == 0) return error.InvalidSelector;
        if (std.ascii.eqlIgnoreCase(name, "picker") and !std.ascii.eqlIgnoreCase(args, "select")) {
            return error.InvalidSelector;
        }
        return .{ .name = name, .functional = true };
    }
    if (!inList(name, &pseudo_elements) and !isUnknownWebkit(name)) {
        return error.InvalidSelector;
    }
    return .{ .name = name, .functional = false };
}

fn pseudoClass(self: *Parser, arena: Allocator) !Selector.PseudoClass {
    if (comptime lp.IS_DEBUG) {
        // Should have been verified by caller
        std.debug.assert(self.peek() == ':');
    }

    self.input = self.input[1..];

    const name = pseudoName(self.input);
    if (name.len == 0) {
        return error.InvalidPseudoClass;
    }
    self.input = self.input[name.len..];

    const next = self.peek();

    // Check for functional pseudo-classes like :nth-child(2n+1) or :not(...)
    if (next == '(') {
        self.input = self.input[1..]; // Skip '('

        if (std.mem.eql(u8, name, "nth-child")) {
            const pattern = try self.parseNthPattern();
            const of = try self.parseNthOf(arena);
            _ = self.skipSpaces();
            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];
            if (of) |selectors| return .{ .nth_child_of = .{ .pattern = pattern, .selectors = selectors } };
            return .{ .nth_child = pattern };
        }

        if (std.mem.eql(u8, name, "nth-last-child")) {
            const pattern = try self.parseNthPattern();
            const of = try self.parseNthOf(arena);
            _ = self.skipSpaces();
            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];
            if (of) |selectors| return .{ .nth_last_child_of = .{ .pattern = pattern, .selectors = selectors } };
            return .{ .nth_last_child = pattern };
        }

        if (std.mem.eql(u8, name, "nth-of-type")) {
            const pattern = try self.parseNthPattern();
            _ = self.skipSpaces();
            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];
            return .{ .nth_of_type = pattern };
        }

        if (std.mem.eql(u8, name, "nth-last-of-type")) {
            const pattern = try self.parseNthPattern();
            _ = self.skipSpaces();
            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];
            return .{ .nth_last_of_type = pattern };
        }

        if (std.mem.eql(u8, name, "not")) {
            // CSS Level 4: :not() can contain a full selector list (comma-separated selectors)
            // e.g., :not(div, .class, #id > span)
            var selectors: Scratch(Selector.Selector) = .{};

            _ = self.skipSpaces();

            // Parse comma-separated selectors
            while (true) {
                if (self.peek() == ')') break;
                if (self.peek() == 0) return error.InvalidPseudoClass;

                // Parse a full selector (with potential combinators and compounds)
                const selector = try self.parseArgument(arena);
                if (selector.hasPseudoElement()) return error.InvalidPseudoClass;
                try selectors.append(arena, selector);

                _ = self.skipSpaces();
                if (self.peek() == ',') {
                    self.input = self.input[1..]; // Skip comma
                    _ = self.skipSpaces();
                    continue;
                }
                break;
            }

            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..]; // Skip ')'

            if (selectors.len == 0) return error.InvalidPseudoClass;
            return .{ .not = try selectors.toSlice(arena) };
        }

        if (std.mem.eql(u8, name, "host")) {
            // :host(<compound-selector>)
            _ = self.skipSpaces();
            const selector = try self.parseArgument(arena);
            if (selector.segments().len != 0 or selector.hasPseudoElement()) {
                return error.InvalidPseudoClass;
            }
            _ = self.skipSpaces();
            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];
            return .{ .host_matching = selector.first() };
        }

        if (std.mem.eql(u8, name, "is")) {
            var selectors: Scratch(Selector.Selector) = .{};

            _ = self.skipSpaces();
            while (true) {
                if (self.peek() == ')') break;
                if (self.peek() == 0) return error.InvalidPseudoClass;

                const selector = try self.parseArgument(arena);
                // Invalid here, so the forgiving list drops it.
                if (!selector.hasPseudoElement()) try selectors.append(arena, selector);

                _ = self.skipSpaces();
                if (self.peek() == ',') {
                    self.input = self.input[1..];
                    _ = self.skipSpaces();
                    continue;
                }
                break;
            }

            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];

            // Empty :is() is valid per spec - matches nothing
            return .{ .is = try selectors.toSlice(arena) };
        }

        if (std.mem.eql(u8, name, "where")) {
            var selectors: Scratch(Selector.Selector) = .{};

            _ = self.skipSpaces();
            while (true) {
                if (self.peek() == ')') break;
                if (self.peek() == 0) return error.InvalidPseudoClass;

                const selector = try self.parseArgument(arena);
                if (!selector.hasPseudoElement()) try selectors.append(arena, selector);

                _ = self.skipSpaces();
                if (self.peek() == ',') {
                    self.input = self.input[1..];
                    _ = self.skipSpaces();
                    continue;
                }
                break;
            }

            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];

            // Empty :where() is valid per spec - matches nothing
            return .{ .where = try selectors.toSlice(arena) };
        }

        if (std.mem.eql(u8, name, "has")) {
            var selectors: Scratch(Selector.Selector) = .{};

            _ = self.skipSpaces();
            while (true) {
                if (self.peek() == ')') break;
                if (self.peek() == 0) return error.InvalidPseudoClass;

                // :has() takes a <relative-selector-list>: each argument may
                // start with an explicit combinator (":has(> div)", ":has(~ p)")
                // and is anchored at the element being matched, with an implied
                // descendant combinator when none is written.
                // https://drafts.csswg.org/selectors-4/#relational
                const combinator = self.parseCombinator();

                const selector = try self.parseArgument(arena);
                if (selector.hasPseudoElement()) return error.InvalidPseudoClass;
                try selectors.append(arena, try absolutize(arena, selector, combinator));

                _ = self.skipSpaces();
                if (self.peek() == ',') {
                    self.input = self.input[1..];
                    _ = self.skipSpaces();
                    continue;
                }
                break;
            }

            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];

            if (selectors.len == 0) return error.InvalidPseudoClass;
            return .{ .has = try selectors.toSlice(arena) };
        }

        if (std.mem.eql(u8, name, "lang")) {
            _ = self.skipSpaces();
            const lang_start = self.input;
            var lang_i: usize = 0;
            while (lang_i < lang_start.len and lang_start[lang_i] != ')') : (lang_i += 1) {}
            if (lang_i == 0 or self.peek() == 0) return error.InvalidPseudoClass;

            const lang = try arena.dupe(u8, std.mem.trim(u8, lang_start[0..lang_i], &std.ascii.whitespace));
            self.input = lang_start[lang_i..];

            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];

            return .{ .lang = lang };
        }

        // https://drafts.csswg.org/selectors-4/#the-dir-pseudo
        if (std.mem.eql(u8, name, "dir")) {
            _ = self.skipSpaces();
            const start = self.input;
            var i: usize = 0;
            while (i < start.len and start[i] != ')') : (i += 1) {}
            if (i == start.len) return error.InvalidPseudoClass;

            const dir = std.mem.trim(u8, start[0..i], &std.ascii.whitespace);
            if (dir.len == 0 or std.mem.indexOfAny(u8, dir, &std.ascii.whitespace) != null) {
                return error.InvalidPseudoClass;
            }
            self.input = start[i + 1 ..];
            return .{ .dir = try arena.dupe(u8, dir) };
        }

        return error.UnknownPseudoClass;
    }

    switch (name.len) {
        4 => switch (@as(u32, @bitCast(name[0..4].*))) {
            asUint("root") => return .root,
            asUint("link") => return .link,
            asUint("host") => return .host,
            else => {},
        },
        5 => switch (@as(u40, @bitCast(name[0..5].*))) {
            asUint("modal") => return .modal,
            asUint("hover") => return .hover,
            asUint("focus") => return .focus,
            asUint("scope") => return .scope,
            asUint("empty") => return .empty,
            asUint("valid") => return .valid,
            else => {},
        },
        6 => switch (@as(u48, @bitCast(name[0..6].*))) {
            asUint("active") => return .active,
            asUint("target") => return .target,
            else => {},
        },
        7 => switch (@as(u56, @bitCast(name[0..7].*))) {
            asUint("checked") => return .checked,
            asUint("visited") => return .visited,
            asUint("enabled") => return .enabled,
            asUint("invalid") => return .invalid,
            asUint("default") => return .default,
            asUint("defined") => return .defined,
            else => {},
        },
        8 => switch (@as(u64, @bitCast(name[0..8].*))) {
            asUint("disabled") => return .disabled,
            asUint("required") => return .required,
            asUint("optional") => return .optional,
            asUint("any-link") => return .any_link,
            asUint("in-range") => return .in_range,
            else => {},
        },
        9 => switch (@as(u72, @bitCast(name[0..9].*))) {
            asUint("read-only") => return .read_only,
            else => {},
        },
        10 => switch (@as(u80, @bitCast(name[0..10].*))) {
            asUint("only-child") => return .only_child,
            asUint("last-child") => return .last_child,
            asUint("read-write") => return .read_write,
            else => {},
        },
        11 => switch (@as(u88, @bitCast(name[0..11].*))) {
            asUint("first-child") => return .first_child,
            else => {},
        },
        12 => switch (@as(u96, @bitCast(name[0..12].*))) {
            asUint("only-of-type") => return .only_of_type,
            asUint("last-of-type") => return .last_of_type,
            asUint("focus-within") => return .focus_within,
            asUint("out-of-range") => return .out_of_range,
            asUint("popover-open") => return .popover_open,
            else => {},
        },
        13 => switch (@as(u104, @bitCast(name[0..13].*))) {
            asUint("first-of-type") => return .first_of_type,
            asUint("focus-visible") => return .focus_visible,
            asUint("indeterminate") => return .indeterminate,
            else => {},
        },
        17 => switch (@as(u136, @bitCast(name[0..17].*))) {
            asUint("placeholder-shown") => return .placeholder_shown,
            else => {},
        },
        else => {},
    }

    return error.UnknownPseudoClass;
}

// Parses the optional "of S" part of :nth-child() and :nth-last-child()
fn parseNthOf(self: *Parser, arena: Allocator) !?[]const Selector.Selector {
    // "of" needs whitespace before it; parseNthPattern may already have skipped it
    const spaced = std.ascii.isWhitespace((self.input.ptr - 1)[0]);
    if (!self.skipSpacesConsumed() and !spaced) {
        return null;
    }
    const input = self.input;
    if (input.len < 3 or !std.ascii.eqlIgnoreCase(input[0..2], "of")) {
        return null;
    }
    // "of" followed by a name character is a longer identifier, not the keyword
    const c = input[2];
    if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '\\' or c >= 0x80) {
        return null;
    }
    self.input = input[2..];
    _ = self.skipSpaces();

    var selectors: Scratch(Selector.Selector) = .{};
    while (true) {
        if (self.peek() == ')' or self.peek() == 0) return error.InvalidPseudoClass;

        const selector = try self.parseArgument(arena);
        if (selector.hasPseudoElement()) return error.InvalidPseudoClass;
        try selectors.append(arena, selector);

        _ = self.skipSpaces();
        if (self.peek() != ',') break;
        self.input = self.input[1..];
        _ = self.skipSpaces();
    }
    return try selectors.toSlice(arena);
}

fn parseNthPattern(self: *Parser) !Selector.NthPattern {
    _ = self.skipSpaces();

    const start = self.input;

    // Check for special keywords
    if (std.mem.startsWith(u8, start, "odd")) {
        self.input = start[3..];
        return .{ .a = 2, .b = 1 };
    }

    if (std.mem.startsWith(u8, start, "even")) {
        self.input = start[4..];
        return .{ .a = 2, .b = 0 };
    }

    // Parse An+B notation
    var a: i32 = 0;
    var b: i32 = 0;
    var has_n = false;

    // Try to parse coefficient 'a'
    var p = self.peek();
    const sign_a: i32 = if (p == '-') blk: {
        self.input = self.input[1..];
        break :blk -1;
    } else if (p == '+') blk: {
        self.input = self.input[1..];
        break :blk 1;
    } else 1;

    p = self.peek();
    if (p == 'n' or p == 'N') {
        // Just 'n' means a=1
        a = sign_a;
        has_n = true;
        self.input = self.input[1..];
    } else {
        // Parse numeric coefficient
        if (self.nthDigits()) |num| {
            p = self.peek();
            if (p == 'n' or p == 'N') {
                a = nthInteger(sign_a, num);
                has_n = true;
                self.input = self.input[1..];
            } else {
                // Just a number, no 'n', so this is 'b'
                b = nthInteger(sign_a, num);
                return .{ .a = 0, .b = b };
            }
        } else if (sign_a != 1) {
            // We had a sign but no number and no 'n'
            return error.InvalidNthPattern;
        }
    }

    if (!has_n) {
        return error.InvalidNthPattern;
    }

    // Parse offset 'b'
    var spaced = self.skipSpacesConsumed();
    p = self.peek();
    if (p == '+' or p == '-') {
        const sign_b: i32 = if (p == '-') -1 else 1;
        self.input = self.input[1..];
        if (self.skipSpacesConsumed()) {
            spaced = true;
        }

        const num = self.nthDigits() orelse return error.InvalidNthPattern;

        // "n-123" written without a space is a single <ident-token> so they
        // aren't clamped. A selector is invalid when they don't fit an i32.
        if (sign_b == -1 and !spaced and num > -std.math.minInt(i32)) {
            return error.InvalidNthPattern;
        }

        b = nthInteger(sign_b, num);
    }

    return .{ .a = a, .b = b };
}

// Consumes a run of ASCII digits in saturating fashion, null if there's none.
fn nthDigits(self: *Parser) ?u32 {
    const input = self.input;
    var num: u32 = 0;
    var i: usize = 0;
    while (i < input.len and std.ascii.isDigit(input[i])) : (i += 1) {
        num = num *| 10 +| (input[i] - '0');
    }
    if (i == 0) {
        return null;
    }
    self.input = input[i..];
    return num;
}

// A CSS <integer> beyond the i32 range is clamped to it, as in Blink.
fn nthInteger(sign: i32, magnitude: u32) i32 {
    return std.math.lossyCast(i32, @as(i64, sign) * magnitude);
}

pub fn id(self: *Parser, arena: Allocator) ![]const u8 {
    if (comptime lp.IS_DEBUG) {
        // should have been verified by caller
        std.debug.assert(self.peek() == '#');
    }

    self.input = self.input[1..]; // Skip '#'
    return self.parseIdentifier(arena, error.InvalidIDSelector);
}

fn class(self: *Parser, arena: Allocator) ![]const u8 {
    if (comptime lp.IS_DEBUG) {
        // should have been verified by caller
        std.debug.assert(self.peek() == '.');
    }

    self.input = self.input[1..]; // Skip '.'
    return self.parseIdentifier(arena, error.InvalidClassSelector);
}

// Parse a CSS identifier (used by id and class selectors)
fn parseIdentifier(self: *Parser, arena: Allocator, err: ParseError) ParseError![]const u8 {
    const input = self.input;

    if (input.len == 0) {
        @branchHint(.cold);
        return err;
    }

    var i: usize = 0;
    const first = input[0];

    if (first == '\\' or first == 0) {
        // First char needs special processing - go straight to slow path
    } else if (first >= 0x80 or std.ascii.isAlphabetic(first) or first == '_') {
        // Valid first char
        i = 1;
    } else if (first == '-') {
        // Dash must be followed by dash, letter, underscore, escape, or non-ASCII
        if (input.len < 2) {
            @branchHint(.cold);
            return err;
        }
        const second = input[1];
        if (second == '-' or second == '\\' or std.ascii.isAlphabetic(second) or second == '_' or second >= 0x80) {
            i = 1; // First char validated, start scanning from position 1
        } else {
            @branchHint(.cold);
            return err;
        }
    } else {
        @branchHint(.cold);
        return err;
    }

    // Fast scan remaining characters (no escapes/nulls)
    while (i < input.len) {
        const b = input[i];

        if (b == '\\' or b == 0) {
            // Stop at escape or null - need slow path
            break;
        }

        // Check if valid identifier character
        switch (b) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
            0x80...0xFF => {},
            ' ', '\t', '\n', '\r', '.', '#', '>', '+', '~', '[', ':', ')', ']' => break,
            else => {
                @branchHint(.cold);
                return err;
            },
        }
        i += 1;
    }

    // Fast path: no escapes/nulls found
    if (i == input.len or (i > 0 and input[i] != '\\' and input[i] != 0)) {
        if (i == 0) {
            @branchHint(.cold);
            return err;
        }
        self.input = input[i..];
        return input[0..i];
    }

    // Slow path: has escapes or nulls
    return self.consumeEscapedIdentTail(arena, i, err);
}

// Decode the tail of an <ident-token> that contains escape sequences or null.
// The caller is expecteed to have already done a "fast path" scan, and
// `prefix_len` is the part of `self.input` that needs to this "slow path" for
// decoding
fn consumeEscapedIdentTail(self: *Parser, arena: Allocator, prefix_len: usize, err: ParseError) ![]const u8 {
    const input = self.input;

    var result = try std.ArrayList(u8).initCapacity(arena, input.len);
    result.appendSliceAssumeCapacity(input[0..prefix_len]);

    var j = prefix_len;
    while (j < input.len) {
        const b = input[j];

        if (b == '\\') {
            if (j + 1 < input.len) switch (input[j + 1]) {
                // Not a valid escape: the ident ends before the backslash.
                // https://drafts.csswg.org/css-syntax/#starts-with-a-valid-escape
                '\n', '\r', '\x0C' => break,
                else => {},
            };
            j += 1;
            j += try appendEscape(&result, arena, input[j..]);
            continue;
        }

        if (b == 0) {
            try result.appendSlice(arena, "\u{FFFD}");
            j += 1;
            continue;
        }

        switch (b) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
            0x80...0xFF => {},
            else => break,
        }
        try result.append(arena, b);
        j += 1;
    }

    if (result.items.len == 0) {
        @branchHint(.cold);
        return err;
    }

    self.input = input[j..];
    return result.items;
}

fn tag(self: *Parser) ![]const u8 {
    var input = self.input;

    // First character: must be letter, underscore, or non-ASCII (>= 0x80)
    // Can also be hyphen if not followed by digit or another hyphen
    const first = input[0];
    if (first == '-') {
        if (input.len < 2) {
            @branchHint(.cold);
            return error.InvalidTagSelector;
        }
        const second = input[1];
        if (second == '-' or std.ascii.isDigit(second)) {
            @branchHint(.cold);
            return error.InvalidTagSelector;
        }
    } else if (!std.ascii.isAlphabetic(first) and first != '_' and first < 0x80) {
        @branchHint(.cold);
        return error.InvalidTagSelector;
    }

    var i: usize = 1;
    for (input[1..]) |b| {
        switch (b) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
            0x80...0xFF => {}, // non-ASCII characters
            ' ', '\t', '\n', '\r' => break,
            // Stop at selector delimiters
            '.', '#', '>', '+', '~', '[', ':', ')', ']' => break,
            else => {
                @branchHint(.cold);
                return error.InvalidTagSelector;
            },
        }
        i += 1;
    }

    self.input = input[i..];
    return input[0..i];
}

fn attribute(self: *Parser, arena: Allocator) !Selector.Part {
    if (comptime lp.IS_DEBUG) {
        // should have been verified by caller
        std.debug.assert(self.peek() == '[');
    }

    self.input = self.input[1..];
    _ = self.skipSpaces();

    // Optional namespace component: `*|name` (any namespace) or `|name`
    // (no namespace). Attributes are stored by qualified name and almost
    // never namespaced, so both forms match by name.
    if (self.peek() == '*' and self.input.len > 1 and self.input[1] == '|') {
        self.input = self.input[2..];
    } else if (self.peek() == '|' and self.input.len > 1 and self.input[1] != '=') {
        self.input = self.input[1..];
    }

    // Kept as-written in original_name for the case-sensitive match on
    // foreign elements; like the rest of the AST, it borrows the input.
    const attr_name = try self.attributeName(arena);

    // Normalize the name to lowercase for fast matching (consistent with Attribute.normalizeNameForLookup)
    const name = if (Attribute.needsLowerCasing(attr_name))
        try Attribute.normalizeNameForLookupAlloc(arena, .wrap(attr_name))
    else
        lp.String.wrap(attr_name);

    _ = self.skipSpaces();

    // Unexpected EOF closes all open constructs per CSS Syntax, so a
    // dangling `[foo` is a valid presence selector.
    if (self.peek() == ']' or self.peek() == 0) {
        if (self.peek() == ']') {
            self.input = self.input[1..];
        }
        const attr = try arena.create(Selector.Attribute);
        attr.* = .{
            .name = name,
            .matcher = .presence,
            .original_name = .wrap(attr_name),
            .value_case = .sensitive,
        };
        return .{ .attribute = attr };
    }

    const matcher_type = try self.attributeMatcher();
    _ = self.skipSpaces();

    const value = try self.attributeValue(arena);
    _ = self.skipSpaces();

    // Parse optional case-sensitivity flag
    var value_case: Selector.AttributeValueCase = if (case_insensitive_html_attributes.has(name.str())) .html_legacy else .sensitive;
    if (std.ascii.toLower(self.peek()) == 'i') {
        self.input = self.input[1..];
        value_case = .insensitive;
        _ = self.skipSpaces();
    } else if (std.ascii.toLower(self.peek()) == 's') {
        // 's' flag means case-sensitive (explicit)
        self.input = self.input[1..];
        value_case = .sensitive;
        _ = self.skipSpaces();
    }

    // As above, EOF stands in for the closing bracket ([align="center").
    if (self.peek() == ']') {
        self.input = self.input[1..];
    } else if (self.peek() != 0) {
        return error.InvalidAttributeSelector;
    }

    const never = switch (matcher_type) {
        .starts_with, .ends_with, .substring => value.len == 0,
        .word => value.len == 0 or std.mem.findAny(u8, value, &std.ascii.whitespace) != null,
        .exact, .prefix_dash, .presence => false,
    };
    if (never) {
        return .never;
    }

    const matcher: Selector.AttributeMatcher = switch (matcher_type) {
        .exact => .{ .exact = value },
        .word => .{ .word = value },
        .prefix_dash => .{ .prefix_dash = value },
        .starts_with => .{ .starts_with = value },
        .ends_with => .{ .ends_with = value },
        .substring => .{ .substring = value },
        .presence => unreachable,
    };

    const attr = try arena.create(Selector.Attribute);
    attr.* = .{
        .name = name,
        .matcher = matcher,
        .original_name = .wrap(attr_name),
        .value_case = value_case,
    };
    return .{ .attribute = attr };
}

// Attributes whose values match ASCII case-insensitively on HTML elements
// unless the selector has an `s` flag.
// https://html.spec.whatwg.org/multipage/semantics-other.html#case-sensitivity-of-selectors
const case_insensitive_html_attributes = std.StaticStringMap(void).initComptime(.{
    .{ "accept", {} },
    .{ "accept-charset", {} },
    .{ "align", {} },
    .{ "alink", {} },
    .{ "axis", {} },
    .{ "bgcolor", {} },
    .{ "charset", {} },
    .{ "checked", {} },
    .{ "clear", {} },
    .{ "codetype", {} },
    .{ "color", {} },
    .{ "compact", {} },
    .{ "declare", {} },
    .{ "defer", {} },
    .{ "dir", {} },
    .{ "direction", {} },
    .{ "disabled", {} },
    .{ "enctype", {} },
    .{ "face", {} },
    .{ "frame", {} },
    .{ "hreflang", {} },
    .{ "http-equiv", {} },
    .{ "lang", {} },
    .{ "language", {} },
    .{ "link", {} },
    .{ "media", {} },
    .{ "method", {} },
    .{ "multiple", {} },
    .{ "nohref", {} },
    .{ "noresize", {} },
    .{ "noshade", {} },
    .{ "nowrap", {} },
    .{ "readonly", {} },
    .{ "rel", {} },
    .{ "rev", {} },
    .{ "rules", {} },
    .{ "scope", {} },
    .{ "scrolling", {} },
    .{ "selected", {} },
    .{ "shape", {} },
    .{ "target", {} },
    .{ "text", {} },
    .{ "type", {} },
    .{ "valign", {} },
    .{ "valuetype", {} },
    .{ "vlink", {} },
});

fn attributeName(self: *Parser, arena: Allocator) ![]const u8 {
    const input = self.input;
    if (input.len == 0) {
        return error.InvalidAttributeSelector;
    }

    const first = input[0];
    if (first != '\\' and first != 0 and !std.ascii.isAlphabetic(first) and first != '_' and first < 0x80) {
        return error.InvalidAttributeSelector;
    }

    // Fast scan until we hit a character that needs special handling
    var i: usize = if (first == '\\' or first == 0) 0 else 1;
    while (i < input.len) : (i += 1) {
        switch (input[i]) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
            0x80...0xFF => {},
            else => break,
        }
    }

    if (i == input.len or (input[i] != '\\' and input[i] != 0)) {
        // Fast path fully completed (no escapes/nulls in the name)
        if (i == 0) {
            @branchHint(.cold);
            return error.InvalidAttributeSelector;
        }
        self.input = input[i..];
        return input[0..i];
    }

    // Slow path: decode escape sequences (and null -> U+FFFD).
    return self.consumeEscapedIdentTail(arena, i, error.InvalidAttributeSelector);
}

fn attributeMatcher(self: *Parser) !std.meta.FieldEnum(Selector.AttributeMatcher) {
    const input = self.input;
    if (input.len < 2) {
        return error.InvalidAttributeSelector;
    }

    if (input[0] == '=') {
        self.input = input[1..];
        return .exact;
    }

    self.input = input[2..];
    return switch (@as(u16, @bitCast(input[0..2].*))) {
        asUint("~=") => .word,
        asUint("|=") => .prefix_dash,
        asUint("^=") => .starts_with,
        asUint("$=") => .ends_with,
        asUint("*=") => .substring,
        else => return error.InvalidAttributeSelector,
    };
}

fn attributeValue(self: *Parser, arena: Allocator) ![]const u8 {
    const input = self.input;
    if (input.len == 0) {
        return error.InvalidAttributeSelector;
    }

    const quote = input[0];
    if (quote == '"' or quote == '\'') {
        // Walk the string respecting backslash escapes per CSS Syntax Level 3 §4.3.5.
        // Decode \\ \" \' and \<hex digits>, treat \<newline> as a line continuation,
        // and stop at the matching unescaped closing quote.
        // https://drafts.csswg.org/css-syntax/#consume-string-token
        var result = try std.ArrayList(u8).initCapacity(arena, input.len);
        var i: usize = 1;
        while (i < input.len and input[i] != quote) {
            const b = input[i];
            if (b == '\\') {
                if (i + 1 >= input.len) {
                    // Backslash at EOF inside a string is a parse error per spec;
                    // surface it as a missing closing quote.
                    return error.InvalidAttributeSelector;
                }
                const newline = escape.newlineLen(input[i + 1 ..]);
                if (newline > 0) {
                    // Escaped newline inside a string is a line continuation: drop both.
                    i += 1 + newline;
                    continue;
                }
                i += 1 + try appendEscape(&result, arena, input[i + 1 ..]);
                continue;
            }
            if (b == '\n') {
                // Bare newline terminates a string token (parse error).
                return error.InvalidAttributeSelector;
            }
            try result.append(arena, b);
            i += 1;
        }
        if (i >= input.len) return error.InvalidAttributeSelector;
        self.input = input[i + 1 ..];
        return result.items;
    }

    // An unquoted value is an <ident-token>: [x=1] and [x=-1] are invalid.
    return self.parseIdentifier(arena, error.InvalidAttributeSelector);
}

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

/// Appends the code point of the escape `input` starts with, right after its
/// backslash. Returns how many bytes of `input` the escape spans.
fn appendEscape(result: *std.ArrayList(u8), arena: Allocator, input: []const u8) !usize {
    const decoded = escape.decode(input);
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(decoded.codepoint, &buf) catch unreachable;
    try result.appendSlice(arena, buf[0..len]);
    return decoded.len;
}

const testing = @import("../../../testing.zig");
test "Selector: Parser.ID" {
    const arena = testing.allocator;

    {
        var parser = Parser{ .input = "#" };
        try testing.expectError(error.InvalidIDSelector, parser.id(arena));
    }

    {
        var parser = Parser{ .input = "# " };
        try testing.expectError(error.InvalidIDSelector, parser.id(arena));
    }

    {
        var parser = Parser{ .input = "#1" };
        try testing.expectError(error.InvalidIDSelector, parser.id(arena));
    }

    {
        var parser = Parser{ .input = "#9abc" };
        try testing.expectError(error.InvalidIDSelector, parser.id(arena));
    }

    {
        var parser = Parser{ .input = "#-1" };
        try testing.expectError(error.InvalidIDSelector, parser.id(arena));
    }

    {
        var parser = Parser{ .input = "#-5abc" };
        try testing.expectError(error.InvalidIDSelector, parser.id(arena));
    }

    {
        var parser = Parser{ .input = "#--" };
        try testing.expectEqual("--", try parser.id(arena));
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = "#--test" };
        try testing.expectEqual("--test", try parser.id(arena));
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = "#-" };
        try testing.expectError(error.InvalidIDSelector, parser.id(arena));
    }

    {
        var parser = Parser{ .input = "#over" };
        try testing.expectEqual("over", try parser.id(arena));
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = "#myID123" };
        try testing.expectEqual("myID123", try parser.id(arena));
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = "#_test" };
        try testing.expectEqual("_test", try parser.id(arena));
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = "#test_123" };
        try testing.expectEqual("test_123", try parser.id(arena));
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = "#-test" };
        try testing.expectEqual("-test", try parser.id(arena));
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = "#my-id" };
        try testing.expectEqual("my-id", try parser.id(arena));
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = "#test other" };
        try testing.expectEqual("test", try parser.id(arena));
        try testing.expectEqual(" other", parser.input);
    }

    {
        var parser = Parser{ .input = "#id.class" };
        try testing.expectEqual("id", try parser.id(arena));
        try testing.expectEqual(".class", parser.input);
    }

    {
        var parser = Parser{ .input = "#id:hover" };
        try testing.expectEqual("id", try parser.id(arena));
        try testing.expectEqual(":hover", parser.input);
    }

    {
        var parser = Parser{ .input = "#id>child" };
        try testing.expectEqual("id", try parser.id(arena));
        try testing.expectEqual(">child", parser.input);
    }

    {
        var parser = Parser{ .input = "#id[attr]" };
        try testing.expectEqual("id", try parser.id(arena));
        try testing.expectEqual("[attr]", parser.input);
    }
}

test "Selector: Parser.class" {
    const arena = testing.allocator;

    {
        var parser = Parser{ .input = "." };
        try testing.expectError(error.InvalidClassSelector, parser.class(arena));
    }

    {
        var parser = Parser{ .input = ". " };
        try testing.expectError(error.InvalidClassSelector, parser.class(arena));
    }

    {
        var parser = Parser{ .input = ".1" };
        try testing.expectError(error.InvalidClassSelector, parser.class(arena));
    }

    {
        var parser = Parser{ .input = ".9abc" };
        try testing.expectError(error.InvalidClassSelector, parser.class(arena));
    }

    {
        var parser = Parser{ .input = ".-1" };
        try testing.expectError(error.InvalidClassSelector, parser.class(arena));
    }

    {
        var parser = Parser{ .input = ".-5abc" };
        try testing.expectError(error.InvalidClassSelector, parser.class(arena));
    }

    {
        var parser = Parser{ .input = ".--" };
        try testing.expectEqual("--", try parser.class(arena));
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = ".--test" };
        try testing.expectEqual("--test", try parser.class(arena));
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = ".-" };
        try testing.expectError(error.InvalidClassSelector, parser.class(arena));
    }

    {
        var parser = Parser{ .input = ".active" };
        try testing.expectEqual("active", try parser.class(arena));
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = ".myClass123" };
        try testing.expectEqual("myClass123", try parser.class(arena));
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = "._test" };
        try testing.expectEqual("_test", try parser.class(arena));
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = ".test_123" };
        try testing.expectEqual("test_123", try parser.class(arena));
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = ".-test" };
        try testing.expectEqual("-test", try parser.class(arena));
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = ".my-class" };
        try testing.expectEqual("my-class", try parser.class(arena));
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = ".test other" };
        try testing.expectEqual("test", try parser.class(arena));
        try testing.expectEqual(" other", parser.input);
    }

    {
        var parser = Parser{ .input = ".class1.class2" };
        try testing.expectEqual("class1", try parser.class(arena));
        try testing.expectEqual(".class2", parser.input);
    }

    {
        var parser = Parser{ .input = ".class:hover" };
        try testing.expectEqual("class", try parser.class(arena));
        try testing.expectEqual(":hover", parser.input);
    }

    {
        var parser = Parser{ .input = ".class>child" };
        try testing.expectEqual("class", try parser.class(arena));
        try testing.expectEqual(">child", parser.input);
    }

    {
        var parser = Parser{ .input = ".class[attr]" };
        try testing.expectEqual("class", try parser.class(arena));
        try testing.expectEqual("[attr]", parser.input);
    }
}

test "Selector: Parser.tag" {
    {
        var parser = Parser{ .input = "1" };
        try testing.expectError(error.InvalidTagSelector, parser.tag());
    }

    {
        var parser = Parser{ .input = "9abc" };
        try testing.expectError(error.InvalidTagSelector, parser.tag());
    }

    {
        var parser = Parser{ .input = "-1" };
        try testing.expectError(error.InvalidTagSelector, parser.tag());
    }

    {
        var parser = Parser{ .input = "-5abc" };
        try testing.expectError(error.InvalidTagSelector, parser.tag());
    }

    {
        var parser = Parser{ .input = "--" };
        try testing.expectError(error.InvalidTagSelector, parser.tag());
    }

    {
        var parser = Parser{ .input = "--test" };
        try testing.expectError(error.InvalidTagSelector, parser.tag());
    }

    {
        var parser = Parser{ .input = "-" };
        try testing.expectError(error.InvalidTagSelector, parser.tag());
    }

    {
        var parser = Parser{ .input = "div" };
        try testing.expectEqual("div", try parser.tag());
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = "p" };
        try testing.expectEqual("p", try parser.tag());
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = "MyCustomElement" };
        try testing.expectEqual("MyCustomElement", try parser.tag());
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = "_test" };
        try testing.expectEqual("_test", try parser.tag());
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = "test_123" };
        try testing.expectEqual("test_123", try parser.tag());
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = "-test" };
        try testing.expectEqual("-test", try parser.tag());
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = "my-element" };
        try testing.expectEqual("my-element", try parser.tag());
        try testing.expectEqual("", parser.input);
    }

    {
        var parser = Parser{ .input = "div other" };
        try testing.expectEqual("div", try parser.tag());
        try testing.expectEqual(" other", parser.input);
    }

    {
        var parser = Parser{ .input = "div.class" };
        try testing.expectEqual("div", try parser.tag());
        try testing.expectEqual(".class", parser.input);
    }

    {
        var parser = Parser{ .input = "div#id" };
        try testing.expectEqual("div", try parser.tag());
        try testing.expectEqual("#id", parser.input);
    }

    {
        var parser = Parser{ .input = "div:hover" };
        try testing.expectEqual("div", try parser.tag());
        try testing.expectEqual(":hover", parser.input);
    }

    {
        var parser = Parser{ .input = "div>child" };
        try testing.expectEqual("div", try parser.tag());
        try testing.expectEqual(">child", parser.input);
    }

    {
        var parser = Parser{ .input = "div[attr]" };
        try testing.expectEqual("div", try parser.tag());
        try testing.expectEqual("[attr]", parser.input);
    }
}

test "Selector: Parser.parseNthPattern" {
    {
        var parser = Parser{ .input = "odd)" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(2, pattern.a);
        try testing.expectEqual(1, pattern.b);
        try testing.expectEqual(")", parser.input);
    }

    {
        var parser = Parser{ .input = "even)" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(2, pattern.a);
        try testing.expectEqual(0, pattern.b);
        try testing.expectEqual(")", parser.input);
    }

    {
        var parser = Parser{ .input = "3)" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(0, pattern.a);
        try testing.expectEqual(3, pattern.b);
        try testing.expectEqual(")", parser.input);
    }

    {
        var parser = Parser{ .input = "2n)" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(2, pattern.a);
        try testing.expectEqual(0, pattern.b);
        try testing.expectEqual(")", parser.input);
    }

    {
        var parser = Parser{ .input = "2n+1)" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(2, pattern.a);
        try testing.expectEqual(1, pattern.b);
        try testing.expectEqual(")", parser.input);
    }

    {
        var parser = Parser{ .input = "3n-2)" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(3, pattern.a);
        try testing.expectEqual(-2, pattern.b);
        try testing.expectEqual(")", parser.input);
    }

    {
        var parser = Parser{ .input = "n)" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(1, pattern.a);
        try testing.expectEqual(0, pattern.b);
        try testing.expectEqual(")", parser.input);
    }

    {
        var parser = Parser{ .input = "-n)" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(-1, pattern.a);
        try testing.expectEqual(0, pattern.b);
        try testing.expectEqual(")", parser.input);
    }

    {
        var parser = Parser{ .input = "  2n + 1  )" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(2, pattern.a);
        try testing.expectEqual(1, pattern.b);
        try testing.expectEqual("  )", parser.input);
    }

    // An integer beyond the i32 range is clamped to it
    const max = std.math.maxInt(i32);
    const min = std.math.minInt(i32);
    {
        var parser = Parser{ .input = "2147483647n+2147483647)" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(max, pattern.a);
        try testing.expectEqual(max, pattern.b);
        try testing.expectEqual(")", parser.input);
    }

    {
        var parser = Parser{ .input = "2147483648)" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(0, pattern.a);
        try testing.expectEqual(max, pattern.b);
        try testing.expectEqual(")", parser.input);
    }

    {
        var parser = Parser{ .input = "-2147483649)" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(0, pattern.a);
        try testing.expectEqual(min, pattern.b);
        try testing.expectEqual(")", parser.input);
    }

    {
        // 2^32 and 2^64, which wrap a u32 and a u64 to 0
        var parser = Parser{ .input = "4294967296n+18446744073709551616)" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(max, pattern.a);
        try testing.expectEqual(max, pattern.b);
        try testing.expectEqual(")", parser.input);
    }

    {
        var parser = Parser{ .input = "-1111111111111111111111111111111111111111n - 1111111111111111111111111111111111111111)" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(min, pattern.a);
        try testing.expectEqual(min, pattern.b);
        try testing.expectEqual(")", parser.input);
    }

    // "n-<digits>" without a space is one identifier: its digits aren't
    // clamped, they have to fit
    {
        var parser = Parser{ .input = "-n-2147483648)" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(-1, pattern.a);
        try testing.expectEqual(min, pattern.b);
        try testing.expectEqual(")", parser.input);
    }

    {
        var parser = Parser{ .input = "n-2147483649)" };
        try testing.expectError(error.InvalidNthPattern, parser.parseNthPattern());
    }

    {
        var parser = Parser{ .input = "2n-1111111111111111111111111111111111111111)" };
        try testing.expectError(error.InvalidNthPattern, parser.parseNthPattern());
    }

    {
        var parser = Parser{ .input = "n- 2147483649)" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(1, pattern.a);
        try testing.expectEqual(min, pattern.b);
        try testing.expectEqual(")", parser.input);
    }

    {
        var parser = Parser{ .input = "n -2147483649)" };
        const pattern = try parser.parseNthPattern();
        try testing.expectEqual(1, pattern.a);
        try testing.expectEqual(min, pattern.b);
        try testing.expectEqual(")", parser.input);
    }
}

test "Selector: Parser.attributeValue" {
    const arena = testing.arena_allocator;

    // Unquoted identifier value (unchanged path).
    {
        var parser = Parser{ .input = "abc]" };
        try testing.expectEqual("abc", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Plain double-quoted value with no escapes.
    {
        var parser = Parser{ .input = "\"abc\"]" };
        try testing.expectEqual("abc", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Plain single-quoted value with no escapes.
    {
        var parser = Parser{ .input = "'abc']" };
        try testing.expectEqual("abc", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Escaped backslash inside a double-quoted value: "abc\\def" -> abc\def.
    {
        var parser = Parser{ .input = "\"abc\\\\def\"]" };
        try testing.expectEqual("abc\\def", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Escaped quote inside a double-quoted value: "foo\"bar" -> foo"bar.
    {
        var parser = Parser{ .input = "\"foo\\\"bar\"]" };
        try testing.expectEqual("foo\"bar", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Escaped single quote inside a single-quoted value: 'foo\'bar' -> foo'bar.
    {
        var parser = Parser{ .input = "'foo\\'bar']" };
        try testing.expectEqual("foo'bar", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Hex escape with explicit space terminator: "\41 B" -> "AB" (space is consumed).
    {
        var parser = Parser{ .input = "\"\\41 B\"]" };
        try testing.expectEqual("AB", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Hex escape consumes up to 6 hex digits with no delimiter: "\41B" -> "ƛ" (U+041B).
    {
        var parser = Parser{ .input = "\"\\41B\"]" };
        try testing.expectEqual("\u{041B}", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Hex escape decoding to a multi-byte UTF-8 sequence: "\1F3A8" -> "🎨".
    {
        var parser = Parser{ .input = "\"\\1F3A8\"]" };
        try testing.expectEqual("🎨", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Escaped newline inside a string is a line continuation (drops the newline).
    for ([_][]const u8{ "\"foo\\\nbar\"]", "\"foo\\\x0Cbar\"]", "\"foo\\\rbar\"]", "\"foo\\\r\nbar\"]" }) |input| {
        var parser = Parser{ .input = input };
        try testing.expectEqual("foobar", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Missing closing quote.
    {
        var parser = Parser{ .input = "\"abc" };
        try testing.expectError(error.InvalidAttributeSelector, parser.attributeValue(arena));
    }

    // Unescaped newline inside a string terminates with a parse error.
    {
        var parser = Parser{ .input = "\"abc\ndef\"]" };
        try testing.expectError(error.InvalidAttributeSelector, parser.attributeValue(arena));
    }

    // Trailing backslash before EOF is a parse error.
    {
        var parser = Parser{ .input = "\"abc\\" };
        try testing.expectError(error.InvalidAttributeSelector, parser.attributeValue(arena));
    }

    // An unquoted value must start like an ident.
    for ([_][]const u8{ "1]", "-1]", "-]", "+a]" }) |input| {
        var parser = Parser{ .input = input };
        try testing.expectError(error.InvalidAttributeSelector, parser.attributeValue(arena));
    }

    {
        var parser = Parser{ .input = "--1]" };
        try testing.expectEqual("--1", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // An escaped digit is a valid ident start.
    {
        var parser = Parser{ .input = "\\31 ]" };
        try testing.expectEqual("1", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Unquoted values are idents and may hold escapes: tel\: -> tel:
    {
        var parser = Parser{ .input = "tel\\:]" };
        try testing.expectEqual("tel:", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Escape in the middle of an unquoted value.
    {
        var parser = Parser{ .input = "a\\:b]" };
        try testing.expectEqual("a:b", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Escape as the first character of an unquoted value.
    {
        var parser = Parser{ .input = "\\:a]" };
        try testing.expectEqual(":a", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Hex escape in an unquoted value consumes its terminating space.
    {
        var parser = Parser{ .input = "tel\\3a 1]" };
        try testing.expectEqual("tel:1", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Escaped ordinary letter decodes to itself.
    {
        var parser = Parser{ .input = "te\\l]" };
        try testing.expectEqual("tel", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Unquoted value stops before a following flag.
    {
        var parser = Parser{ .input = "a\\:b i]" };
        try testing.expectEqual("a:b", try parser.attributeValue(arena));
        try testing.expectEqual(" i]", parser.input);
    }

    // A null in an unquoted value is U+FFFD.
    {
        var parser = Parser{ .input = "a\x00b]" };
        try testing.expectEqual("a\u{FFFD}b", try parser.attributeValue(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Backslash at EOF in an unquoted value is U+FFFD.
    {
        var parser = Parser{ .input = "abc\\" };
        try testing.expectEqual("abc\u{FFFD}", try parser.attributeValue(arena));
        try testing.expectEqual("", parser.input);
    }

    // An unescaped colon still ends the unquoted value.
    {
        var parser = Parser{ .input = "a:b]" };
        try testing.expectEqual("a", try parser.attributeValue(arena));
        try testing.expectEqual(":b]", parser.input);
    }
}

test "Selector: Parser escaped newline ends an identifier" {
    const arena = testing.arena_allocator;

    // A backslash followed by a newline is not a valid escape: the ident
    // ends before the backslash.
    // https://drafts.csswg.org/css-syntax/#starts-with-a-valid-escape
    {
        var parser = Parser{ .input = ".a\\\nb" };
        try testing.expectEqual("a", try parser.class(arena));
        try testing.expectEqual("\\\nb", parser.input);
    }

    {
        var parser = Parser{ .input = "#a\\\x0Cb" };
        try testing.expectEqual("a", try parser.id(arena));
        try testing.expectEqual("\\\x0Cb", parser.input);
    }

    {
        var parser = Parser{ .input = "a\\\nb]" };
        try testing.expectEqual("a", try parser.attributeName(arena));
        try testing.expectEqual("\\\nb]", parser.input);
    }

    {
        var parser = Parser{ .input = "a\\\rb]" };
        try testing.expectEqual("a", try parser.attributeValue(arena));
        try testing.expectEqual("\\\rb]", parser.input);
    }

    // Nothing before the backslash: no ident at all.
    {
        var parser = Parser{ .input = ".\\\nb" };
        try testing.expectError(error.InvalidClassSelector, parser.class(arena));
    }

    {
        var parser = Parser{ .input = "\\\n]" };
        try testing.expectError(error.InvalidAttributeSelector, parser.attributeValue(arena));
    }

    // The stray backslash makes the whole selector invalid.
    const invalid = [_][]const u8{
        ".a\\\nb",
        "#a\\\nb",
        "[a\\\nb]",
        "[x=a\\\nb]",
        "[x=a\\\r\nb]",
        "[x=a\\\x0Cb]",
    };
    for (invalid) |input| {
        if (parseList(arena, input)) |_| {
            return error.TestExpectedError;
        } else |_| {}
    }

    // In a quoted value, a backslash and a newline are a line continuation.
    {
        const selectors = try parseList(arena, "[x=\"a\\\nb\"]");
        try testing.expectEqual(1, selectors.len);
    }
}

test "Selector: Parser.parts that can never match" {
    const arena = testing.arena_allocator;

    const never = [_][]const u8{ "[a^=\"\"]", "[a$=\"\"]", "[a*=\"\" i]", "[a~=\"\"]", "[a~=\"b c\"]", "[a~=\"b\\9 c\"]" };
    for (never) |input| {
        var parser = Parser{ .input = input };
        const part = try parser.attribute(arena);
        try testing.expectEqual(.never, std.meta.activeTag(part));
    }

    const never_class = [_][]const u8{ ".a\\ b", ".a\\20 b", ".\\9 a" };
    for (never_class) |input| {
        var parser = Parser{ .input = input };
        try testing.expectEqual(.never, std.meta.activeTag(try parser.parsePart(arena)));
    }

    // = and |= with an empty value can still match an empty attribute
    const kept = [_]struct { []const u8, std.meta.Tag(Selector.AttributeMatcher) }{
        .{ "[a=\"\"]", .exact },
        .{ "[a|=\"\"]", .prefix_dash },
        .{ "[a~=b]", .word },
    };
    for (kept) |case| {
        var parser = Parser{ .input = case[0] };
        const attr = (try parser.attribute(arena)).attribute;
        try testing.expectEqual(case[1], std.meta.activeTag(attr.matcher));
    }
}

test "Selector: Parser.attribute unquoted escaped values" {
    const arena = testing.arena_allocator;

    const cases = [_]struct { []const u8, std.meta.Tag(Selector.AttributeMatcher) }{
        .{ "[href=tel\\:]", .exact },
        .{ "[href~=tel\\:]", .word },
        .{ "[href|=tel\\:]", .prefix_dash },
        .{ "[href^=tel\\:]", .starts_with },
        .{ "[href$=tel\\:]", .ends_with },
        .{ "[href*=tel\\:]", .substring },
    };
    for (cases) |case| {
        var parser = Parser{ .input = case[0] };
        const attr = (try parser.attribute(arena)).attribute;
        try testing.expectEqual(case[1], std.meta.activeTag(attr.matcher));
        const value = switch (attr.matcher) {
            .presence => unreachable,
            inline else => |v| v,
        };
        try testing.expectEqual("tel:", value);
        try testing.expectEqual("", parser.input);
    }

    // An unescaped colon in an unquoted value is still invalid.
    {
        var parser = Parser{ .input = "[x=a:b]" };
        try testing.expectError(error.InvalidAttributeSelector, parser.attribute(arena));
    }
}

test "Selector: Parser.attributeName" {
    const arena = testing.arena_allocator;

    // Plain name (fast path).
    {
        var parser = Parser{ .input = "ng-app]" };
        try testing.expectEqual("ng-app", try parser.attributeName(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Escaped colon in the name: [ng\:jq] -> attribute literally named "ng:jq".
    // AngularJS probes for these during bootstrap; rejecting them aborts the
    // whole framework. (see workingnomads.com regression)
    {
        var parser = Parser{ .input = "ng\\:jq]" };
        try testing.expectEqual("ng:jq", try parser.attributeName(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Escape as the very first character.
    {
        var parser = Parser{ .input = "\\:foo]" };
        try testing.expectEqual(":foo", try parser.attributeName(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Hex escape: [\41 bc] -> "Abc" (space terminates the hex escape).
    {
        var parser = Parser{ .input = "\\41 bc]" };
        try testing.expectEqual("Abc", try parser.attributeName(arena));
        try testing.expectEqual("]", parser.input);
    }

    // Name followed by a matcher stops at the matcher (fast path, no escape).
    {
        var parser = Parser{ .input = "data-ng-csp=foo]" };
        try testing.expectEqual("data-ng-csp", try parser.attributeName(arena));
        try testing.expectEqual("=foo]", parser.input);
    }

    // Escaped name followed by a matcher.
    {
        var parser = Parser{ .input = "ng\\:csp~=foo]" };
        try testing.expectEqual("ng:csp", try parser.attributeName(arena));
        try testing.expectEqual("~=foo]", parser.input);
    }

    // Invalid first character.
    {
        var parser = Parser{ .input = "=foo]" };
        try testing.expectError(error.InvalidAttributeSelector, parser.attributeName(arena));
    }
}

test "Selector: Parser.has" {
    const arena = testing.arena_allocator;

    // No leading combinator: absolutized with an implied descendant combinator.
    {
        const selector = try parse(arena, "div:has(p)");
        const args = selector.first().parts[1].pseudo_class.has;
        try testing.expectEqual(1, args.len);
        try testing.expectEqual(true, args[0].first().parts[0].pseudo_class == .scope);
        try testing.expectEqual(1, args[0].segments().len);
        try testing.expectEqual(.descendant, args[0].segments()[0].combinator);
        try testing.expectEqual(.p, args[0].segments()[0].compound().parts[0].tag);
    }

    // Explicit leading combinators.
    {
        const selector = try parse(arena, "div:has(> p)");
        const arg = selector.first().parts[1].pseudo_class.has[0];
        try testing.expectEqual(true, arg.first().parts[0].pseudo_class == .scope);
        try testing.expectEqual(.child, arg.segments()[0].combinator);
    }

    {
        const selector = try parse(arena, "li:has(~ li.active)");
        const arg = selector.first().parts[1].pseudo_class.has[0];
        try testing.expectEqual(.subsequent_sibling, arg.segments()[0].combinator);
        try testing.expectEqual(.li, arg.segments()[0].compound().parts[0].tag);
        try testing.expectEqual("active", arg.segments()[0].compound().parts[1].class);
    }

    {
        const selector = try parse(arena, "span:has(+em)");
        const arg = selector.first().parts[1].pseudo_class.has[0];
        try testing.expectEqual(.next_sibling, arg.segments()[0].combinator);
    }

    // The argument's own combinators are preserved after the anchor segment.
    {
        const selector = try parse(arena, "div:has(~ p a)");
        const arg = selector.first().parts[1].pseudo_class.has[0];
        try testing.expectEqual(2, arg.segments().len);
        try testing.expectEqual(.subsequent_sibling, arg.segments()[0].combinator);
        try testing.expectEqual(.descendant, arg.segments()[1].combinator);
    }

    // Comma-separated relative selector list.
    {
        const selector = try parse(arena, "div:has(> p, ~ a)");
        const args = selector.first().parts[1].pseudo_class.has;
        try testing.expectEqual(2, args.len);
        try testing.expectEqual(.child, args[0].segments()[0].combinator);
        try testing.expectEqual(.subsequent_sibling, args[1].segments()[0].combinator);
    }

    // A combinator with nothing after it is invalid.
    {
        try testing.expectError(error.InvalidSelector, parse(arena, "div:has(>)"));
        try testing.expectError(error.InvalidSelector, parse(arena, "div:has(~ )"));
    }

    // Empty :has() stays invalid.
    {
        try testing.expectError(error.InvalidPseudoClass, parse(arena, "div:has()"));
    }
}

test "Selector: Parser caps parts and segments at Selector.max_len" {
    const arena = testing.arena_allocator;
    const max = Selector.Selector.max_len;

    try testing.expectEqual(24, @sizeOf(Selector.Selector));
    try testing.expectEqual(16, @sizeOf(Segment));
    try testing.expectEqual(40, @sizeOf(Part));

    {
        const input = try arena.alloc(u8, (max + 1) * 2);
        for (0..max + 1) |i| {
            input[i * 2 ..][0..2].* = ".a".*;
        }
        const selector = try parse(arena, input[0 .. max * 2]);
        try testing.expectEqual(max, selector.first().parts.len);
        try testing.expectError(error.InvalidSelector, parse(arena, input));
    }

    {
        // "a" then max + 1 times " a"
        const input = try arena.alloc(u8, 1 + (max + 1) * 2);
        input[0] = 'a';
        for (0..max + 1) |i| {
            input[1 + i * 2 ..][0..2].* = " a".*;
        }
        const longest = input[0 .. 1 + max * 2];
        const selector = try parse(arena, longest);
        try testing.expectEqual(max, selector.segments().len);
        try testing.expectEqual(.a, selector.rightmost().parts[0].tag);
        try testing.expectError(error.InvalidSelector, parse(arena, input));

        // :has() adds the :scope anchor's segment
        const has = try std.mem.concat(arena, u8, &.{ "div:has(", longest, ")" });
        try testing.expectError(error.InvalidSelector, parse(arena, has));
    }
}

test "Selector: Parser flags a selector no element can match" {
    const arena = testing.arena_allocator;
    const cases = [_]struct { []const u8, bool }{
        .{ "a:hover", false },
        .{ "a:active", true },
        .{ ".a:active", true },
        .{ ":focus-visible", false },
        .{ "a:visited", true },
        // the host, from its shadow tree's sheets
        .{ ":host", false },
        .{ ":host(.a) .b", false },
        .{ ":host(:active)", true },
        // in any compound
        .{ ".menu:hover .item", false },
        .{ ".menu:active .item", true },
        .{ ".a:active > .b", true },
        .{ ".a:active + .b ~ .c", true },
        // an :is(), :where() or :has() whose every argument is one
        .{ ":where(.a:active)", true },
        .{ ":is(.a:active, .b:active) .c", true },
        .{ ".a:has(.b:active)", true },
        .{ ".a:has(> .b:active, ~ .c:active)", true },
        .{ ":where(:is(.a:active))", true },
        .{ ":where(.a, .b:active)", false },
        .{ ":is(.a:active, .a:focus-within) .b", false },
        .{ ".a:has(.b:active, .c)", false },
        // :not() matches when its argument doesn't
        .{ ".a:not(:active)", false },
        .{ ":not(:where(.a:active))", false },
        // these do match
        .{ "input:focus", false },
        .{ ".a:focus-within .b", false },
        .{ ":target", false },
        .{ "a:link", false },
        .{ ".a .b > .c", false },
    };
    for (cases) |case| {
        const all = try parseAll(arena, case[0]);
        const matchable = try parseList(arena, case[0]);
        errdefer std.debug.print("\nselector: {s}\n", .{case[0]});
        try testing.expectEqual(1, all.len);
        try testing.expectEqual(case[1], neverMatches(all[0]));
        try testing.expectEqual(@intFromBool(case[1] == false), matchable.len);
    }

    // an attribute value that can't match
    try testing.expectEqual(0, (try parseList(arena, "a[href^=\"\"] b")).len);

    // parseList keeps the selectors of a list that can match, in order
    const list = try parseList(arena, "a:active, b, .c:active .d, i");
    try testing.expectEqual(2, list.len);
    try testing.expectEqual(.b, list[0].first().parts[0].tag);
    try testing.expectEqual(.i, list[1].first().parts[0].tag);
    try testing.expectEqual(4, (try parseAll(arena, "a:active, b, .c:active .d, i")).len);

    // an argument stays, for the specificity
    const nested = try parseList(arena, ":is(.a, #b:active)");
    try testing.expectEqual(2, nested[0].first().parts[0].pseudo_class.is.len);

    // dropped, not forgiven
    try testing.expectError(error.InvalidSelector, parseList(arena, "a:active,"));
    try testing.expectError(error.InvalidSelector, parseList(arena, "a:active, ,b"));
}
