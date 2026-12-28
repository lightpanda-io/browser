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

//! Media-query evaluator for inline `<style>` @media rules and
//! `window.matchMedia()`. Deliberately narrow scope: external
//! `<link rel="stylesheet">` fetch is not implemented and not in scope here.
//!
//! Spec subset (Media Queries Level 4 §3) sufficient for the responsive
//! patterns observed in agentic-AI / scraping targets:
//!   - Media types: `all`, `screen`, `print`, `speech`, `tv`
//!   - Features: `width` / `min-width` / `max-width`,
//!               `height` / `min-height` / `max-height`,
//!               `device-width` / `min-device-width` / `max-device-width`,
//!               `device-height` / `min-device-height` / `max-device-height`,
//!               `orientation` (portrait | landscape).
//!   - User preferences (Media Queries Level 5 §12), at the values of a
//!     browser with none set: `prefers-color-scheme` (light),
//!     `prefers-reduced-motion` and `prefers-contrast` (no-preference).
//!   - Range form for `width` / `height` / `device-*`: `(width >= 600px)`,
//!     `(600px < width)`, `(400px <= width < 800px)`.
//!   - Length values: `px` and the other absolute units, `em` / `rem`
//!     (1em = 16px), `vw` / `vh`, and bare `0`.
//!   - Operators: `,` (OR), `and`, `not`, `only`.
//!
//! Per spec, any unrecognized media type, unsupported feature, or malformed
//! value evaluates the containing query to `false`. The remaining
//! comma-separated branches are still evaluated independently.
//!
//! See lightpanda-io/browser#2363 sibling and the surrounding discussion
//! around C10 (inline-only narrow scope, no external CSS fetch).

const std = @import("std");

const Viewport = @import("../Viewport.zig");
const units = @import("units.zig");

const range = @import("range.zig");
const Tokenizer = @import("Tokenizer.zig");

/// Returns true if `query` matches the given viewport. Comma-separated
/// queries are evaluated independently and combined with OR.
pub fn matches(query: []const u8, viewport: Viewport) bool {
    if (hasUnterminatedComment(query)) {
        // Reject any input with an unbalanced `/* ...` before parsing. Every
        // downstream scanner is comment-aware but only on the assumption that
        // each comment is closed; an unterminated one would otherwise silently
        // swallow the rest of the input and could flip a partially-parsed query
        // to `true`.
        return false;
    }

    if (trimWsAndComments(query).len == 0) {
        // An empty media query list matches everything
        return true;
    }

    var it = ListIterator.init(query);
    while (it.next()) |piece| {
        if (matchesSingle(piece, viewport)) {
            return true;
        }
    }
    return false;
}

/// The queries of a comma-separated media query list
pub const ListIterator = struct {
    rest: []const u8,

    pub fn init(list: []const u8) ListIterator {
        return .{ .rest = list };
    }

    pub fn next(self: *ListIterator) ?[]const u8 {
        while (self.rest.len > 0) {
            const cut = nextTopLevelComma(self.rest);
            const piece = trimWsAndComments(self.rest[0..cut]);
            self.rest = if (cut == self.rest.len) "" else self.rest[cut + 1 ..];
            if (piece.len > 0) {
                return piece;
            }
        }
        return null;
    }
};

/// Returns true if `s` contains an opening `/*` without a matching `*/`.
/// Called once at the top of `matches`; lets every other scanner trust that
/// comments are balanced.
fn hasUnterminatedComment(s: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < s.len) {
        if (s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return true;
            i = close + 2;
            continue;
        }
        i += 1;
    }
    return false;
}

/// Advance `i` past any whitespace and `/* ... */` comments. Assumes
/// comments are balanced (see `hasUnterminatedComment`); an unterminated
/// comment encountered defensively returns `s.len` so the caller breaks out.
fn skipWsAndComments(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len) {
        if (std.ascii.isWhitespace(s[i])) {
            i += 1;
        } else if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return s.len;
            i = close + 2;
        } else break;
    }
    return i;
}

/// Strip leading and trailing whitespace and `/* ... */` comments from `s`.
/// Interior trivia is preserved; token-by-token scanners skip it as they go.
fn trimWsAndComments(s: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = s.len;
    while (start < end) {
        if (std.ascii.isWhitespace(s[start])) {
            start += 1;
        } else if (start + 1 < end and s[start] == '/' and s[start + 1] == '*') {
            const close = std.mem.findPos(u8, s, start + 2, "*/") orelse return s[start..end];
            start = close + 2;
        } else break;
    }
    while (end > start) {
        if (std.ascii.isWhitespace(s[end - 1])) {
            end -= 1;
        } else if (end >= start + 2 and s[end - 1] == '/' and s[end - 2] == '*') {
            const open_rel = std.mem.findLast(u8, s[start .. end - 2], "/*") orelse return s[start..end];
            end = start + open_rel;
        } else break;
    }
    return s[start..end];
}

/// First occurrence of `needle` in `s` that is not inside a `/* ... */`
/// comment. Comments are assumed balanced (see `hasUnterminatedComment`).
fn indexOfScalarSkippingComments(s: []const u8, needle: u8) ?usize {
    var i: usize = 0;
    while (i < s.len) {
        if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return null;
            i = close + 2;
            continue;
        }
        if (s[i] == needle) return i;
        i += 1;
    }
    return null;
}

fn nextTopLevelComma(s: []const u8) usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return s.len;
            i = close + 2;
            continue;
        }
        switch (s[i]) {
            '(' => depth += 1,
            ')' => if (depth > 0) {
                depth -= 1;
            },
            ',' => if (depth == 0) return i,
            else => {},
        }
        i += 1;
    }
    return s.len;
}

const MediaType = enum { all, screen, print, speech, tv };

fn parseMediaType(word: []const u8) ?MediaType {
    if (std.mem.eql(u8, word, "all")) return .all;
    if (std.mem.eql(u8, word, "screen")) return .screen;
    if (std.mem.eql(u8, word, "print")) return .print;
    if (std.mem.eql(u8, word, "speech")) return .speech;
    if (std.mem.eql(u8, word, "tv")) return .tv;
    return null;
}

fn matchesSingle(query: []const u8, viewport: Viewport) bool {
    var negate = false;
    var type_set: ?MediaType = null;
    var features_match = true;
    var saw_token = false;

    var i: usize = 0;
    while (i < query.len) {
        i = skipWsAndComments(query, i);
        if (i >= query.len) break;

        if (query[i] == '(') {
            const end = findClosingParen(query, i) orelse return false;
            const inner = query[i + 1 .. end];
            if (!evalFeature(inner, viewport)) features_match = false;
            saw_token = true;
            i = end + 1;
            continue;
        }

        const start = i;
        while (i < query.len and isIdentChar(query[i])) {
            i += 1;
        }

        const len = i - start;
        if (len < 2 or len > 16) {
            return false;
        }

        var word_buf: [16]u8 = undefined;
        const word = std.ascii.lowerString(&word_buf, query[start..i]);

        saw_token = true;
        if (std.mem.eql(u8, word, "not")) {
            negate = true;
        } else if (std.mem.eql(u8, word, "only")) {
            // 'only' is a hint to legacy parsers — treat as a no-op qualifier.
        } else if (std.mem.eql(u8, word, "and")) {
            // separator between media-type and feature, or between features.
        } else if (parseMediaType(word)) |t| {
            type_set = t;
        } else {
            // Unknown ident in media-type position: per spec the whole query
            // is treated as a non-matching type.
            return false;
        }
    }

    if (!saw_token) {
        return false;
    }

    const type_matches = if (type_set) |t|
        switch (t) {
            .all, .screen => true,
            .print, .speech, .tv => false,
        }
    else
        true;

    const result = type_matches and features_match;
    return if (negate) !result else result;
}

fn findClosingParen(s: []const u8, open: usize) ?usize {
    std.debug.assert(s[open] == '(');
    var depth: usize = 1;
    var i = open + 1;
    while (i < s.len) {
        if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return null;
            i = close + 2;
            continue;
        }
        if (s[i] == '(') {
            depth += 1;
        } else if (s[i] == ')') {
            depth -= 1;
            if (depth == 0) return i;
        }
        i += 1;
    }
    return null;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
}

fn evalFeature(text: []const u8, viewport: Viewport) bool {
    const trimmed = trimWsAndComments(text);
    if (trimmed.len == 0) return false;

    if (indexOfScalarSkippingComments(trimmed, ':')) |colon| {
        const name = trimWsAndComments(trimmed[0..colon]);
        const value = trimWsAndComments(trimmed[colon + 1 ..]);
        return evalNameValue(name, value, viewport);
    }

    for (trimmed) |c| {
        if (!isIdentChar(c)) {
            return evalRange(trimmed, viewport);
        }
    }
    return evalBoolean(trimmed, viewport);
}

/// The range form of Media Queries 4: `(width >= 600px)`, `(600px < width)`
/// or `(400px <= width < 800px)`. Tailwind 4 emits its breakpoints this way.
fn evalRange(text: []const u8, viewport: Viewport) bool {
    var tokenizer: Tokenizer = .{ .input = text };
    const first = range.nextSignificant(&tokenizer) orelse return false;
    if (first == .ident) {
        const size = viewportSize(first.ident, viewport) orelse return false;
        const op = range.operator(&tokenizer) orelse return false;
        const px = lengthPx(range.nextSignificant(&tokenizer) orelse return false, viewport) orelse return false;
        if (range.nextSignificant(&tokenizer) != null) return false;
        return op.compare(size, px);
    }

    const left_px = lengthPx(first, viewport) orelse return false;
    const left_op = range.operator(&tokenizer) orelse return false;
    const name = range.nextSignificant(&tokenizer) orelse return false;
    if (name != .ident) return false;
    const size = viewportSize(name.ident, viewport) orelse return false;
    const left = left_op.flip().compare(size, left_px);
    var probe = tokenizer;
    if (range.nextSignificant(&probe) == null) {
        return left;
    }

    const right_op = range.operator(&tokenizer) orelse return false;
    if (left_op.chains(right_op) == false) return false;
    const right_px = lengthPx(range.nextSignificant(&tokenizer) orelse return false, viewport) orelse return false;
    if (range.nextSignificant(&tokenizer) != null) return false;
    return left and right_op.compare(size, right_px);
}

fn viewportSize(name: []const u8, viewport: Viewport) ?f64 {
    return switch (features.get(name) orelse return null) {
        .width => @floatFromInt(viewport.width),
        .height => @floatFromInt(viewport.height),
        else => null,
    };
}

const Feature = enum {
    width,
    min_width,
    max_width,
    height,
    min_height,
    max_height,
    orientation,
    prefers_color_scheme,
    prefers_reduced_motion,
    prefers_contrast,
};

// The deprecated `device-*` features map onto their viewport counterparts.
// `device-width` is the width of the output device; we have no separate
// screen geometry, and `window.screen.width` already reports the viewport
// (see webapi/Screen.zig), so both stay consistent.
const features = std.StaticStringMapWithEql(Feature, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
    .{ "width", .width },
    .{ "device-width", .width },
    .{ "min-width", .min_width },
    .{ "min-device-width", .min_width },
    .{ "max-width", .max_width },
    .{ "max-device-width", .max_width },
    .{ "height", .height },
    .{ "device-height", .height },
    .{ "min-height", .min_height },
    .{ "min-device-height", .min_height },
    .{ "max-height", .max_height },
    .{ "max-device-height", .max_height },
    .{ "orientation", .orientation },
    .{ "prefers-color-scheme", .prefers_color_scheme },
    .{ "prefers-reduced-motion", .prefers_reduced_motion },
    .{ "prefers-contrast", .prefers_contrast },
});

// User preferences report the values of a browser whose user has set none,
// as Chrome does by default.
fn evalNameValue(name: []const u8, value: []const u8, viewport: Viewport) bool {
    const width: f64 = @floatFromInt(viewport.width);
    const height: f64 = @floatFromInt(viewport.height);
    return switch (features.get(name) orelse return false) {
        .width => width == (parseLengthPx(value, viewport) orelse return false),
        .min_width => width >= (parseLengthPx(value, viewport) orelse return false),
        .max_width => width <= (parseLengthPx(value, viewport) orelse return false),
        .height => height == (parseLengthPx(value, viewport) orelse return false),
        .min_height => height >= (parseLengthPx(value, viewport) orelse return false),
        .max_height => height <= (parseLengthPx(value, viewport) orelse return false),
        .orientation => {
            if (std.ascii.eqlIgnoreCase(value, "landscape")) return viewport.width >= viewport.height;
            if (std.ascii.eqlIgnoreCase(value, "portrait")) return viewport.height > viewport.width;
            return false;
        },
        .prefers_color_scheme => std.ascii.eqlIgnoreCase(value, "light"),
        .prefers_reduced_motion, .prefers_contrast => std.ascii.eqlIgnoreCase(value, "no-preference"),
    };
}

fn evalBoolean(name: []const u8, viewport: Viewport) bool {
    return switch (features.get(name) orelse return false) {
        .width => viewport.width > 0,
        .height => viewport.height > 0,
        .orientation, .prefers_color_scheme => true,
        // `no-preference` is the false value of these features in a boolean
        // context (Media Queries 5 §12).
        .prefers_reduced_motion, .prefers_contrast => false,
        // A range prefix needs a value.
        .min_width, .max_width, .min_height, .max_height => false,
    };
}

/// Parse a `<length>`: a single dimension or zero number token. Negative lengths are rejected per
/// the Media Queries spec (`<length>` in media features may not be negative).
/// Returns null on any other form.
fn parseLengthPx(value: []const u8, viewport: Viewport) ?f64 {
    const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
    var tokenizer: Tokenizer = .{ .input = trimmed };
    const px = lengthPx(tokenizer.next() orelse return null, viewport) orelse return null;
    if (tokenizer.next() != null) return null;
    return px;
}

// Viewport units resolve against the viewport (Media Queries 4 §1.3),
// font-relative ones against the initial font size.
fn lengthPx(token: Tokenizer.Token, viewport: Viewport) ?f64 {
    return switch (token) {
        .number => |n| if (n.value == 0) 0 else null,
        .dimension => |d| {
            if (d.value < 0) return null;
            const v: f64 = d.value;
            const unit = units.lookup(d.unit) orelse return null;
            return switch (unit) {
                .em, .rem => v * 16,
                .ex, .rex => v * 8,
                .ch, .rch => v * 16 * units.ch_factor,
                .vw => v * @as(f64, @floatFromInt(viewport.width)) / 100,
                .vh => v * @as(f64, @floatFromInt(viewport.height)) / 100,
                .vmin => v * @as(f64, @floatFromInt(@min(viewport.width, viewport.height))) / 100,
                .vmax => v * @as(f64, @floatFromInt(@max(viewport.width, viewport.height))) / 100,
                else => v * (units.absoluteLengthFactor(unit) orelse return null),
            };
        },
        else => null,
    };
}

const testing = std.testing;

test "MediaQuery: empty query list is true" {
    try testing.expect(matches("", Viewport.default));
    try testing.expect(matches("   ", Viewport.default));
    try testing.expect(matches("/* c */", Viewport.default));
    try testing.expect(!matches(",", Viewport.default));
    try testing.expect(!matches(" , ", Viewport.default));
}

test "MediaQuery: ListIterator" {
    var it = ListIterator.init(" screen , (min-width: calc(1px, 2px)) /* c */,, print ");
    try testing.expectEqualStrings("screen", it.next().?);
    try testing.expectEqualStrings("(min-width: calc(1px, 2px))", it.next().?);
    try testing.expectEqualStrings("print", it.next().?);
    try testing.expect(it.next() == null);
}

test "MediaQuery: bare media types" {
    const v = Viewport.default;
    try testing.expect(matches("all", v));
    try testing.expect(matches("screen", v));
    try testing.expect(matches("ALL", v));
    try testing.expect(matches("Screen", v));
    try testing.expect(!matches("print", v));
    try testing.expect(!matches("speech", v));
    try testing.expect(!matches("tv", v));
}

test "MediaQuery: unknown ident is false" {
    try testing.expect(!matches("foo", Viewport.default));
    try testing.expect(!matches("braille", Viewport.default));
}

test "MediaQuery: min-width on 1920x1080 viewport" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 1px)", v));
    try testing.expect(matches("(min-width: 600px)", v));
    try testing.expect(matches("(min-width: 1920px)", v));
    try testing.expect(!matches("(min-width: 1921px)", v));
    try testing.expect(!matches("(min-width: 3000px)", v));
}

test "MediaQuery: max-width" {
    const v = Viewport.default;
    try testing.expect(matches("(max-width: 1920px)", v));
    try testing.expect(matches("(max-width: 2000px)", v));
    try testing.expect(!matches("(max-width: 1919px)", v));
    try testing.expect(!matches("(max-width: 0)", v));
}

test "MediaQuery: width (exact)" {
    const v = Viewport.default;
    try testing.expect(matches("(width: 1920px)", v));
    try testing.expect(!matches("(width: 1921px)", v));
    try testing.expect(!matches("(width: 1919px)", v));
}

test "MediaQuery: min-height / max-height / height" {
    const v = Viewport.default;
    try testing.expect(matches("(min-height: 1080px)", v));
    try testing.expect(!matches("(min-height: 1081px)", v));
    try testing.expect(matches("(max-height: 1080px)", v));
    try testing.expect(!matches("(max-height: 1079px)", v));
    try testing.expect(matches("(height: 1080px)", v));
    try testing.expect(!matches("(height: 1081px)", v));
}

test "MediaQuery: device-width / device-height" {
    const v = Viewport.default;
    try testing.expect(matches("(min-device-width: 1px)", v));
    try testing.expect(matches("(min-device-width: 1920px)", v));
    try testing.expect(!matches("(min-device-width: 1921px)", v));
    try testing.expect(matches("(max-device-width: 1920px)", v));
    try testing.expect(!matches("(max-device-width: 1919px)", v));
    try testing.expect(matches("(device-width: 1920px)", v));
    try testing.expect(!matches("(device-width: 1919px)", v));

    try testing.expect(matches("(min-device-height: 1080px)", v));
    try testing.expect(!matches("(min-device-height: 1081px)", v));
    try testing.expect(matches("(max-device-height: 1080px)", v));
    try testing.expect(!matches("(max-device-height: 1079px)", v));
    try testing.expect(matches("(device-height: 1080px)", v));
    try testing.expect(!matches("(device-height: 1081px)", v));

    // boolean form and case-insensitivity
    try testing.expect(matches("(device-width)", v));
    try testing.expect(matches("(device-height)", v));
    try testing.expect(matches("(MIN-DEVICE-WIDTH: 1px)", v));

    // same unit and malformed-value handling as the non-device features
    try testing.expect(matches("(min-device-width: 120em)", v)); // 1920px
    try testing.expect(!matches("(min-device-width: 121em)", v));
    try testing.expect(!matches("(min-device-width: -1999px)", v));
    try testing.expect(!matches("(min-device-width: foo)", v));
    try testing.expect(matches("(min-device-width: 0)", v));

    // `device-*` on a viewport smaller than the query, and combined queries
    const small = Viewport{ .width = 375, .height = 667 };
    try testing.expect(!matches("(min-device-width: 1024px)", small));
    try testing.expect(matches("(max-device-width: 480px) and (orientation: portrait)", small));
}

test "MediaQuery: orientation" {
    const v = Viewport.default;
    try testing.expect(matches("(orientation: landscape)", v));
    try testing.expect(!matches("(orientation: portrait)", v));

    const portrait: Viewport = .{ .width = 600, .height = 800 };
    try testing.expect(!matches("(orientation: landscape)", portrait));
    try testing.expect(matches("(orientation: portrait)", portrait));

    const square: Viewport = .{ .width = 500, .height = 500 };
    try testing.expect(matches("(orientation: landscape)", square));
    try testing.expect(!matches("(orientation: portrait)", square));
}

test "MediaQuery: combined with `and`" {
    const v = Viewport.default;
    try testing.expect(matches("screen and (min-width: 600px)", v));
    try testing.expect(!matches("print and (min-width: 600px)", v));
    try testing.expect(matches("(min-width: 600px) and (max-width: 2000px)", v));
    try testing.expect(!matches("(min-width: 600px) and (max-width: 1000px)", v));
    try testing.expect(matches("all and (orientation: landscape)", v));
}

test "MediaQuery: `not` negates" {
    const v = Viewport.default;
    try testing.expect(matches("not print", v));
    try testing.expect(!matches("not screen", v));
    try testing.expect(!matches("not (min-width: 600px)", v));
    try testing.expect(matches("not (min-width: 3000px)", v));
}

test "MediaQuery: comma is OR" {
    const v = Viewport.default;
    try testing.expect(matches("print, screen", v));
    try testing.expect(matches("(max-width: 100px), (min-width: 600px)", v));
    try testing.expect(!matches("(max-width: 100px), (min-width: 3000px)", v));
    try testing.expect(matches("foo, screen", v));
}

test "MediaQuery: `only` is no-op" {
    const v = Viewport.default;
    try testing.expect(matches("only screen", v));
    try testing.expect(matches("only screen and (min-width: 600px)", v));
    try testing.expect(!matches("only print", v));
}

test "MediaQuery: em units (1em=16px)" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 30em)", v)); // 480px <= 1920px
    try testing.expect(matches("(min-width: 120em)", v)); // 1920px == 1920
    try testing.expect(!matches("(min-width: 121em)", v)); // 1936px > 1920
}

test "MediaQuery: rem treated as em" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 30rem)", v));
    try testing.expect(!matches("(min-width: 121rem)", v));
}

test "MediaQuery: bare 0 is valid" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 0)", v));
    try testing.expect(!matches("(max-width: 0)", v));
}

test "MediaQuery: unknown feature is false" {
    const v = Viewport.default;
    try testing.expect(!matches("(monochrome)", v));
    try testing.expect(!matches("(prefers-reduced-transparency: reduce)", v));
    try testing.expect(!matches("(hover: hover)", v));
    try testing.expect(!matches("(color)", v));
}

test "MediaQuery: user preferences report no preference" {
    const v = Viewport.default;
    try testing.expect(matches("(prefers-color-scheme: light)", v));
    try testing.expect(matches("(PREFERS-COLOR-SCHEME: Light)", v));
    try testing.expect(matches("(prefers-color-scheme)", v));
    try testing.expect(!matches("(prefers-color-scheme: dark)", v));
    try testing.expect(!matches("(prefers-color-scheme: no-preference)", v));
    try testing.expect(!matches("(prefers-color-scheme: blue)", v));
    try testing.expect(matches("not all and (prefers-color-scheme: dark)", v));
    try testing.expect(matches("screen and (prefers-color-scheme: light)", v));

    try testing.expect(matches("(prefers-reduced-motion: no-preference)", v));
    try testing.expect(!matches("(prefers-reduced-motion: reduce)", v));
    try testing.expect(!matches("(prefers-reduced-motion)", v));

    try testing.expect(matches("(prefers-contrast: no-preference)", v));
    try testing.expect(!matches("(prefers-contrast: more)", v));
    try testing.expect(!matches("(prefers-contrast)", v));
}

test "MediaQuery: malformed value is false" {
    const v = Viewport.default;
    try testing.expect(!matches("(min-width: foo)", v));
    try testing.expect(!matches("(min-width:)", v));
    try testing.expect(!matches("(min-width: -100px)", v));
    try testing.expect(!matches("(min-width: 100xx)", v));
}

test "MediaQuery: boolean form (feature presence)" {
    const v = Viewport.default;
    try testing.expect(matches("(width)", v));
    try testing.expect(matches("(height)", v));
    try testing.expect(matches("(orientation)", v));
    try testing.expect(!matches("(monochrome)", v));
    try testing.expect(!matches("(color)", v));
}

test "MediaQuery: viewport-default values" {
    const v = Viewport.default;
    try testing.expectEqual(@as(u32, 1920), v.width);
    try testing.expectEqual(@as(u32, 1080), v.height);
}

test "MediaQuery: leading whitespace and case" {
    const v = Viewport.default;
    try testing.expect(matches("  (MIN-WIDTH: 600PX)  ", v));
    try testing.expect(matches("SCREEN AND (Min-Width: 600px)", v));
}

test "MediaQuery: malformed query is false" {
    const v = Viewport.default;
    try testing.expect(!matches("(", v));
    try testing.expect(!matches("(min-width: 600px", v));
    try testing.expect(!matches("@@@", v));
}

test "MediaQuery: not print is true on screen viewport" {
    // Common pattern: `<style media="not print">`
    const v = Viewport.default;
    try testing.expect(matches("not print", v));
}

test "MediaQuery: common responsive breakpoint" {
    // Pattern: hide one of mobile/desktop CTA duplicates above a breakpoint.
    const v = Viewport.default; // 1920×1080 — desktop side.
    try testing.expect(matches("(min-width: 768px)", v));
    try testing.expect(!matches("(max-width: 767px)", v));
}

test "MediaQuery: comments are stripped" {
    const v = Viewport.default;
    // Comment between tokens.
    try testing.expect(matches("screen and /*hidden*/ (min-width: 1px)", v));
    // Comment at the start.
    try testing.expect(matches("/* leading */ screen", v));
    // Comment that would otherwise change parens depth.
    try testing.expect(matches("(min-width: /* hi */ 600px)", v));
    // Comment containing a comma — must not split the query.
    try testing.expect(matches("screen /*, print*/", v));
    // Unclosed comment falls through to the parser, which fails closed.
    try testing.expect(!matches("/* unterminated", v));
}

test "MediaQuery: huge em / rem lengths do not wrap" {
    const v = Viewport.default;
    // 268435456 × 16 is past u32; the length stays huge instead of wrapping.
    try testing.expect(!matches("(min-width: 268435456em)", v));
    try testing.expect(!matches("(min-width: 268435456rem)", v));
    try testing.expect(matches("(max-width: 268435456em)", v));
}

test "MediaQuery: absolute and viewport units" {
    const v = Viewport.default; // 1920x1080
    try testing.expect(matches("(min-width: 5cm)", v));
    try testing.expect(matches("(min-width: 20in) and (max-width: 20in)", v));
    try testing.expect(!matches("(min-width: 21in)", v));
    try testing.expect(matches("(max-width: 51cm)", v));
    try testing.expect(!matches("(max-width: 50cm)", v));
    try testing.expect(matches("(max-width: 508mm)", v));
    try testing.expect(!matches("(max-width: 507mm)", v));
    try testing.expect(matches("(width: 1440pt)", v));
    try testing.expect(matches("(width: 120pc)", v));
    try testing.expect(matches("(width: 100vw)", v));
    try testing.expect(!matches("(min-width: 101vw)", v));
    try testing.expect(matches("(height: 100vh)", v));
    try testing.expect(matches("(50vw < width <= 100vw)", v));

    // Font-relative ex and ch units resolve against the 16px initial font size.
    try testing.expect(matches("(min-width: 1ex)", v));
    try testing.expect(!matches("(min-width: 1000ex)", v));
    try testing.expect(matches("(min-width: 1ch)", v));
    try testing.expect(!matches("(min-width: 1000ch)", v));

    // Not lengths, or units we don't resolve: fail closed.
    try testing.expect(!matches("(min-width: 5deg)", v));
    try testing.expect(!matches("(min-width: 5%)", v));
    try testing.expect(!matches("(min-width: 5foo)", v));
}

test "MediaQuery: range syntax" {
    const v = Viewport.default;
    try testing.expect(matches("(width >= 600px)", v));
    try testing.expect(matches("(width >= 1920px)", v));
    try testing.expect(!matches("(width > 1920px)", v));
    try testing.expect(!matches("(width <= 600px)", v));
    try testing.expect(matches("(width <= 1920px)", v));
    try testing.expect(!matches("(width < 1920px)", v));
    try testing.expect(matches("(width = 1920px)", v));
    try testing.expect(matches("(height < 1081px)", v));
    try testing.expect(matches("(device-width > 100px)", v));

    // value on the left
    try testing.expect(matches("(600px <= width)", v));
    try testing.expect(!matches("(600px >= width)", v));
    try testing.expect(matches("(1920px = width)", v));

    // two-sided
    try testing.expect(matches("(600px <= width <= 1920px)", v));
    try testing.expect(!matches("(600px <= width < 1920px)", v));
    try testing.expect(matches("(2000px > width > 1000px)", v));
    try testing.expect(!matches("(1000px > width > 600px)", v));

    // Tailwind 4 breakpoints, whitespace, case, comments, combined
    try testing.expect(matches("(width >= 40rem)", v));
    try testing.expect(!matches("(width < 40rem)", v));
    try testing.expect(matches("(width>=40rem)", v));
    try testing.expect(matches("(WIDTH >= 40REM)", v));
    try testing.expect(matches("(width /* c */ >= 40rem)", v));
    try testing.expect(matches("screen and (width >= 40rem) and (orientation: landscape)", v));
    try testing.expect(!matches("not all and (width >= 40rem)", v));

    const small = Viewport{ .width = 375, .height = 667 };
    try testing.expect(!matches("(width >= 40rem)", small));
    try testing.expect(matches("(width < 40rem)", small));
    try testing.expect(matches("(320px <= width < 40rem)", small));
}

test "MediaQuery: malformed range syntax is false" {
    const v = Viewport.default;
    try testing.expect(!matches("(width >= )", v));
    try testing.expect(!matches("(width => 10px)", v));
    try testing.expect(!matches("(width == 1920px)", v));
    try testing.expect(!matches("(width > = 10px)", v));
    try testing.expect(!matches("(width >= 10px 20px)", v));
    try testing.expect(!matches("(width >= 10)", v));
    try testing.expect(!matches("(10px <= width >= 5px)", v));
    try testing.expect(!matches("(10px = width < 5000px)", v));
    try testing.expect(!matches("(10px <= width <= )", v));
    try testing.expect(!matches("(10px <= 20px)", v));
    try testing.expect(!matches("(10px <= color)", v));
    try testing.expect(!matches("(color >= 1px)", v));
    try testing.expect(!matches("(orientation = landscape)", v));
}

test "MediaQuery: decimal lengths" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 600.5px)", v));
    try testing.expect(matches("(min-width: .5em)", v));
    try testing.expect(matches("(width: 1920.0px)", v));
    try testing.expect(!matches("(min-width: 1920.01px)", v));
    try testing.expect(!matches("(max-width: 1919.98px)", v));
    try testing.expect(!matches("(min-width: 120.0625em)", v)); // 1921px
}

test "MediaQuery: exponent lengths" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 1e2px)", v));
    try testing.expect(matches("(min-width: 1E2px)", v));
    try testing.expect(matches("(min-width: +1e2px)", v));
    try testing.expect(matches("(width: 1.92e3px)", v));
    try testing.expect(matches("(width: 19200e-1px)", v));
}

test "MediaQuery: malformed numbers fail closed" {
    const v = Viewport.default;
    try testing.expect(!matches("(min-width: 600.px)", v));
    try testing.expect(!matches("(min-width: 1.2.3px)", v));
    try testing.expect(!matches("(min-width: 1e)", v));
    try testing.expect(!matches("(min-width: 1e+px)", v));
    try testing.expect(!matches("(min-width: e2px)", v));
    try testing.expect(!matches("(min-width: -1e2px)", v));
    // A number, whitespace, then an ident: not a dimension.
    try testing.expect(!matches("(min-width: 600.5 px)", v));
}

test "MediaQuery: negative zero is zero" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: -0px)", v));
    try testing.expect(matches("(min-width: -0)", v));
}

test "MediaQuery: breakpoint ranges with .98 / .02 maxima" {
    // Bootstrap writes `max-width: 767.98px`; @artsy/fresnel writes
    // `(min-width: Npx) and (max-width: M - 0.02px)`.
    const v = Viewport{ .width = 1024, .height = 768 };
    try testing.expect(matches("(min-width:1023px) and (max-width:1199.98px)", v));
    try testing.expect(!matches("(min-width:992px) and (max-width:1022.98px)", v));
}

test "MediaQuery: whitespace-tight and -loose features" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width:600px)", v));
    try testing.expect(matches("( min-width : 600px )", v));
    try testing.expect(matches("(  min-width  :  600px  )", v));
}

test "MediaQuery: additional comment placements" {
    const v = Viewport.default;
    // Two adjacent comments between tokens.
    try testing.expect(matches("screen /*a*/ /*b*/ and (min-width: 1px)", v));
    // Comments on both sides of the feature content.
    try testing.expect(matches("(/*a*/ min-width: 600px /*b*/)", v));
    // Comment that contains a colon — must not be confused with the
    // feature's `:` separator.
    try testing.expect(matches("(/* foo:bar */ min-width: 600px)", v));
    // Comment that contains parens — must not derail paren matching.
    try testing.expect(matches("(min-width: 600px /* ) ( */ )", v));
}

test "MediaQuery: large lengths" {
    const v = Viewport.default;
    try testing.expect(!matches("(min-width: 4294967296px)", v));
    try testing.expect(!matches("(min-width: 9999999999px)", v));
}

test "MediaQuery: empty parens" {
    const v = Viewport.default;
    try testing.expect(!matches("()", v));
    try testing.expect(!matches("(   )", v));
    try testing.expect(!matches("screen and ()", v));
}

test "MediaQuery: long AND chains" {
    const v = Viewport.default;
    try testing.expect(matches(
        "screen and (min-width: 600px) and (max-width: 2000px) and (orientation: landscape)",
        v,
    ));
    try testing.expect(!matches(
        "screen and (min-width: 600px) and (max-width: 1000px) and (orientation: landscape)",
        v,
    ));
}

test "MediaQuery: not all is always false" {
    try testing.expect(!matches("not all", Viewport.default));
}

test "MediaQuery: not applies to the whole query" {
    const v = Viewport.default;
    // For 1920×1080: (min-width:3000px)=false, (orientation:landscape)=true.
    // Combined feature match is false; `not` flips it to true.
    try testing.expect(matches("not (min-width: 3000px) and (orientation: landscape)", v));
    // Both branches true → combined true → `not` flips to false.
    try testing.expect(!matches("not (min-width: 1px) and (orientation: landscape)", v));
}

test "MediaQuery: multibyte UTF-8 tokens fail closed" {
    const v = Viewport.default;
    // Unsupported feature name with a multi-byte character.
    try testing.expect(!matches("(café-width: 600px)", v));
    // Multi-byte identifier in media-type position.
    try testing.expect(!matches("café", v));
}

test "MediaQuery: trailing unterminated comment fails closed" {
    const v = Viewport.default;
    // A valid prefix followed by an unbalanced `/* ...` must still evaluate
    // to false. Without an explicit guard, the inline comment-skipper would
    // silently consume the rest of the input and return whatever the prefix
    // already parsed to.
    try testing.expect(!matches("screen /* unterminated", v));
    try testing.expect(!matches("(min-width: 600px) /* unterminated", v));
    // Terminated then unterminated.
    try testing.expect(!matches("screen /* a */ /* b", v));
}
