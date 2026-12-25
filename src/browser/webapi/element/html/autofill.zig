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

//! The autocomplete IDL attribute of input, select and textarea: the
//! attribute's tokens as the autofill processing model reads them (HTML
//! §4.10.18.7.1), lowercased, or "" when they don't make a valid detail.

const std = @import("std");

const Element = @import("../../Element.zig");
const Allocator = std.mem.Allocator;

// Fields that take no contact hint
const normal_fields = std.StaticStringMap(void).initComptime(.{
    .{"name"},           .{"honorific-prefix"}, .{"given-name"},           .{"additional-name"},
    .{"family-name"},    .{"honorific-suffix"}, .{"nickname"},             .{"username"},
    .{"new-password"},   .{"current-password"}, .{"one-time-code"},        .{"organization-title"},
    .{"organization"},   .{"street-address"},   .{"address-line1"},        .{"address-line2"},
    .{"address-line3"},  .{"address-level4"},   .{"address-level3"},       .{"address-level2"},
    .{"address-level1"}, .{"country"},          .{"country-name"},         .{"postal-code"},
    .{"cc-name"},        .{"cc-given-name"},    .{"cc-additional-name"},   .{"cc-family-name"},
    .{"cc-number"},      .{"cc-exp"},           .{"cc-exp-month"},         .{"cc-exp-year"},
    .{"cc-csc"},         .{"cc-type"},          .{"transaction-currency"}, .{"transaction-amount"},
    .{"language"},       .{"bday"},             .{"bday-day"},             .{"bday-month"},
    .{"bday-year"},      .{"sex"},              .{"url"},                  .{"photo"},
});

// Fields that can follow home, work, mobile, fax or pager
const contact_fields = std.StaticStringMap(void).initComptime(.{
    .{"tel"},       .{"tel-country-code"}, .{"tel-national"},     .{"tel-area-code"},
    .{"tel-local"}, .{"tel-local-prefix"}, .{"tel-local-suffix"}, .{"tel-extension"},
    .{"email"},     .{"impp"},
});

const contact_hints = std.StaticStringMap(void).initComptime(.{ .{"home"}, .{"work"}, .{"mobile"}, .{"fax"}, .{"pager"} });

// More than a valid detail has: section, mode, hint, field, webauthn
const max_tokens = 5;

/// The element's IDL-exposed autofill value. `hidden`: an input of type
/// hidden, which can't be on or off.
pub fn idlValue(element: *const Element, hidden: bool, arena: Allocator) ![]const u8 {
    const attr = element.getAttributeSafe(comptime .wrap("autocomplete")) orelse return "";
    var tokens: [max_tokens][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.tokenizeAny(u8, attr, "\t\n\x0c\r ");
    while (it.next()) |token| {
        if (count == max_tokens) return "";
        tokens[count] = token;
        count += 1;
    }
    if (count == 0) return "";
    if (valid(tokens[0..count], hidden) == false) return "";

    var out: std.ArrayList(u8) = .empty;
    for (tokens[0..count], 0..) |token, i| {
        if (i > 0) try out.append(arena, ' ');
        const start = out.items.len;
        try out.appendSlice(arena, token);
        _ = std.ascii.lowerString(out.items[start..], out.items[start..]);
    }
    return out.items;
}

fn valid(tokens: []const []const u8, hidden: bool) bool {
    var index = tokens.len;
    // An optional webauthn at the end, also alone (as Chrome has it)
    if (eql(tokens[index - 1], "webauthn")) {
        index -= 1;
        if (index == 0) return true;
    }
    index -= 1;
    const field = tokens[index];
    if (eql(field, "on") or eql(field, "off")) {
        return tokens.len == 1 and hidden == false;
    }
    var lower: [32]u8 = undefined;
    if (field.len > lower.len) return false;
    const name = std.ascii.lowerString(&lower, field);
    const contact = contact_fields.has(name);
    if (contact == false and normal_fields.has(name) == false) return false;
    if (index == 0) return true;

    index -= 1;
    if (contact and isHint(tokens[index])) {
        if (index == 0) return true;
        index -= 1;
    }
    if (eql(tokens[index], "shipping") or eql(tokens[index], "billing")) {
        if (index == 0) return true;
        index -= 1;
    }
    return index == 0 and std.ascii.startsWithIgnoreCase(tokens[0], "section-");
}

fn isHint(token: []const u8) bool {
    var lower: [8]u8 = undefined;
    if (token.len > lower.len) return false;
    return contact_hints.has(std.ascii.lowerString(&lower, token));
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}
