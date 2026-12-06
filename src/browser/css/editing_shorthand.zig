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
const color = @import("../color.zig");
const properties = @import("properties.zig");
const Tokenizer = @import("Tokenizer.zig");

pub fn forProperty(id: properties.Id) ?properties.Id {
    return switch (id) {
        .@"font-family", .@"font-size", .@"font-style", .@"font-variant-caps", .@"font-weight" => .font,
        .@"background-color" => .background,
        .@"text-decoration-line" => .@"text-decoration",
        else => null,
    };
}

// Inspect the winning shorthand after variable substitution. Keep functions
// and quoted family names together when scanning its components.
pub fn component(arena: std.mem.Allocator, id: properties.Id, shorthand: properties.Id, raw: []const u8) ?[]const u8 {
    for ([_][]const u8{ "inherit", "initial", "unset", "revert", "revert-layer" }) |keyword| {
        if (std.ascii.eqlIgnoreCase(raw, keyword)) return raw;
    }
    if (shorthand == .@"text-decoration") return raw;
    var tokens: Tokenizer = .{ .input = raw };
    while (tokens.position < raw.len) {
        const start = tokens.position;
        const token = tokens.next() orelse break;
        switch (token) {
            .white_space, .comment => continue,
            .function => {
                var depth: usize = 1;
                while (depth > 0) {
                    switch (tokens.next() orelse return null) {
                        .function, .parenthesis_block => depth += 1,
                        .close_parenthesis => depth -= 1,
                        else => {},
                    }
                }
            },
            else => {},
        }
        const word = raw[start..tokens.position];
        if (shorthand == .background) {
            if ((color.parse(arena, word) catch return null) == .value) return word;
            continue;
        }
        if (token == .dimension or token == .percentage or size_keywords.has(word) or (token == .number and token.number.value == 0)) {
            if (id == .@"font-size") return word;
            if (id == .@"font-family") {
                var rest = std.mem.trimStart(u8, raw[tokens.position..], &std.ascii.whitespace);
                if (rest.len > 0 and rest[0] == '/') {
                    rest = std.mem.trimStart(u8, rest[1..], &std.ascii.whitespace);
                    var line_height: Tokenizer = .{ .input = rest };
                    _ = line_height.next();
                    rest = std.mem.trimStart(u8, rest[line_height.position..], &std.ascii.whitespace);
                }
                return rest;
            }
            break;
        }
        switch (id) {
            .@"font-weight" => if (token == .number or std.ascii.eqlIgnoreCase(word, "bold") or std.ascii.eqlIgnoreCase(word, "bolder") or std.ascii.eqlIgnoreCase(word, "lighter")) return word,
            .@"font-style" => if (std.ascii.eqlIgnoreCase(word, "italic") or std.ascii.eqlIgnoreCase(word, "oblique")) return word,
            .@"font-variant-caps" => if (std.ascii.eqlIgnoreCase(word, "small-caps")) return word,
            else => {},
        }
    }
    return "initial";
}

const size_keywords = std.StaticStringMapWithEql(void, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
    .{"xx-small"}, .{"x-small"}, .{"small"}, .{"medium"}, .{"large"}, .{"x-large"}, .{"xx-large"}, .{"xxx-large"}, .{"larger"}, .{"smaller"},
});
