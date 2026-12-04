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

//! The range form shared by media and container queries: `(width >= 600px)`,
//! `(600px < width)` and `(400px <= width < 800px)`.

const Tokenizer = @import("Tokenizer.zig");

pub const Op = enum(u3) {
    eq,
    lt,
    le,
    gt,
    ge,

    fn isLess(self: Op) bool {
        return self == .lt or self == .le;
    }

    // For `value op name`, the op that reads `name op' value`
    pub fn flip(self: Op) Op {
        return switch (self) {
            .lt => .gt,
            .le => .ge,
            .gt => .lt,
            .ge => .le,
            .eq => .eq,
        };
    }

    // `a < x <= b`: both point the same way and neither is `=`
    pub fn chains(left: Op, right: Op) bool {
        return left != .eq and right != .eq and left.isLess() == right.isLess();
    }

    pub inline fn compare(self: Op, a: f64, b: f64) bool {
        return switch (self) {
            .eq => a == b,
            .lt => a < b,
            .le => a <= b,
            .gt => a > b,
            .ge => a >= b,
        };
    }
};

pub fn nextSignificant(tokenizer: *Tokenizer) ?Tokenizer.Token {
    while (tokenizer.next()) |token| {
        switch (token) {
            .white_space, .comment => continue,
            else => return token,
        }
    }
    return null;
}

pub fn operator(tokenizer: *Tokenizer) ?Op {
    const token = nextSignificant(tokenizer) orelse return null;
    if (token != .delim) {
        return null;
    }
    const c = token.delim;
    if (c == '=') {
        return .eq;
    }
    if (c != '<' and c != '>') {
        return null;
    }
    // `<=` is two tokens, with nothing between them
    var probe = tokenizer.*;
    if (probe.next()) |after| {
        if (after == .delim and after.delim == '=') {
            tokenizer.* = probe;
            return if (c == '<') .le else .ge;
        }
    }
    return if (c == '<') .lt else .gt;
}
