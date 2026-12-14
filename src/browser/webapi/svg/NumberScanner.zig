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

// Numbers in an SVG attribute, separated by whitespace and/or one comma:
// "1 2", "1,2", "1 , 2", "1-2". Rejects anything else.
const NumberScanner = @This();

input: []const u8,
index: usize = 0,
first: bool = true,

pub fn next(self: *NumberScanner) !?f64 {
    var had_whitespace = false;
    while (self.index < self.input.len and std.ascii.isWhitespace(self.input[self.index])) {
        had_whitespace = true;
        self.index += 1;
    }

    if (!self.first and self.index < self.input.len and self.input[self.index] == ',') {
        self.index += 1;
        while (self.index < self.input.len and std.ascii.isWhitespace(self.input[self.index])) self.index += 1;
    } else if (!self.first and self.index < self.input.len and !had_whitespace and
        self.input[self.index] != '+' and self.input[self.index] != '-')
    {
        return error.SyntaxError;
    }

    if (self.index == self.input.len) return null;
    const start = self.index;
    if (self.input[self.index] == '+' or self.input[self.index] == '-') self.index += 1;

    var digits: usize = 0;
    while (self.index < self.input.len and std.ascii.isDigit(self.input[self.index])) : (self.index += 1) digits += 1;
    if (self.index < self.input.len and self.input[self.index] == '.') {
        self.index += 1;
        while (self.index < self.input.len and std.ascii.isDigit(self.input[self.index])) : (self.index += 1) digits += 1;
    }
    if (digits == 0) return error.SyntaxError;

    if (self.index < self.input.len and (self.input[self.index] == 'e' or self.input[self.index] == 'E')) {
        self.index += 1;
        if (self.index < self.input.len and (self.input[self.index] == '+' or self.input[self.index] == '-')) self.index += 1;
        const exponent_start = self.index;
        while (self.index < self.input.len and std.ascii.isDigit(self.input[self.index])) self.index += 1;
        if (self.index == exponent_start) return error.SyntaxError;
    }

    const value = std.fmt.parseFloat(f64, self.input[start..self.index]) catch return error.SyntaxError;
    if (!std.math.isFinite(value)) return error.SyntaxError;
    self.first = false;
    return value;
}
