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

//! `@container` preludes (css-conditional-5 §6). Size features only; writing
//! modes aren't modelled, so the inline axis is the width. `style()`,
//! `scroll-state()` and anything else invalidate the prelude: like Chrome with
//! a feature it doesn't know, the rule never applies.

const std = @import("std");

const Tokenizer = @import("Tokenizer.zig");
const units = @import("units.zig");

const Allocator = std.mem.Allocator;

pub const Query = struct {
    name: ?[]const u8,
    // Wyhash of `name` (0 when unnamed), matching StyleManager.Container.Names
    name_hash: u32,
    // Pre-compiled condition nodes; empty for a name-only query.
    // Root is the last node (nodes[nodes.len - 1]).
    nodes: []const Node,
    axes: Axes,
    font_needs: FontNeeds,

    pub fn isNameOnly(self: *const Query) bool {
        return self.nodes.len == 0;
    }

    pub fn matches(self: *const Query, context: Context) bool {
        if (self.nodes.len == 0) {
            return true;
        }
        return evalNode(self.nodes, @intCast(self.nodes.len - 1), context);
    }
};

pub const Axes = packed struct(u2) {
    width: bool = false,
    height: bool = false,
};

pub const FontNeeds = packed struct(u2) {
    em: bool = false,
    rem: bool = false,
};

pub const Context = struct {
    width: f64,
    height: f64,
    viewport_width: f64,
    viewport_height: f64,
    // The container's, for em
    font_size: f64,
    root_font_size: f64,
};

pub const Node = union(enum) {
    not: u16,
    @"and": Pair,
    @"or": Pair,
    holds: Feature,
    length: LengthCompare,
    ratio: RatioCompare,
    orientation: Orientation,

    const Pair = struct { lhs: u16, rhs: u16 };

    const LengthCompare = struct {
        axis: Axis,
        op: Op,
        unit: LengthUnit,
        value: f64,
    };

    const RatioCompare = struct {
        op: Op,
        numerator: f64,
        denominator: f64,
    };

    const Axis = enum(u1) { width, height };
    const LengthUnit = enum(u3) { px, em, rem, vw, vh };
    const Orientation = enum(u1) { portrait, landscape };
};

fn evalNode(nodes: []const Node, index: u16, context: Context) bool {
    return switch (nodes[index]) {
        .not => |child| !evalNode(nodes, child, context),
        .@"and" => |pair| evalNode(nodes, pair.lhs, context) and evalNode(nodes, pair.rhs, context),
        .@"or" => |pair| evalNode(nodes, pair.lhs, context) or evalNode(nodes, pair.rhs, context),
        .holds => |f| switch (f) {
            .width => context.width != 0,
            .height => context.height != 0,
            .aspect_ratio => context.width != 0 and context.height != 0,
            .orientation => true,
        },
        .length => |cmp| {
            const actual = switch (cmp.axis) {
                .width => context.width,
                .height => context.height,
            };
            const target = switch (cmp.unit) {
                .px => cmp.value,
                .em => cmp.value * context.font_size,
                .rem => cmp.value * context.root_font_size,
                .vw => cmp.value * context.viewport_width / 100,
                .vh => cmp.value * context.viewport_height / 100,
            };
            return cmp.op.compare(actual, target);
        },
        .ratio => |cmp| cmp.op.compare(context.width * cmp.denominator, cmp.numerator * context.height),
        .orientation => |o| switch (o) {
            .portrait => context.height >= context.width,
            .landscape => context.width > context.height,
        },
    };
}

pub fn hashName(name: []const u8) u32 {
    return @truncate(std.hash.Wyhash.hash(0, name));
}

/// Null when invalid.
pub fn parseList(allocator: Allocator, prelude: []const u8) Allocator.Error!?[]const Query {
    var queries: std.ArrayList(Query) = .empty;
    errdefer {
        for (queries.items) |q| {
            if (q.nodes.len != 0) allocator.free(q.nodes);
        }
        queries.deinit(allocator);
    }
    var rest = prelude;
    while (true) {
        const comma = nextTopLevelComma(rest);
        const query = try parseQuery(allocator, rest[0..comma]) orelse {
            for (queries.items) |q| {
                if (q.nodes.len != 0) allocator.free(q.nodes);
            }
            queries.deinit(allocator);
            return null;
        };
        try queries.append(allocator, query);
        if (comma == rest.len) {
            break;
        }
        rest = rest[comma + 1 ..];
    }
    return try queries.toOwnedSlice(allocator);
}

fn parseQuery(allocator: Allocator, text: []const u8) Allocator.Error!?Query {
    var nodes: std.ArrayList(Node) = .empty;
    errdefer nodes.deinit(allocator);

    var parser: Parser = .{
        .allocator = allocator,
        .tokenizer = .{ .input = text },
        .nodes = &nodes,
    };
    var name: ?[]const u8 = null;
    const before_name = parser.tokenizer;
    if (parser.nextSignificant()) |token| {
        if (token == .ident and isContainerName(token.ident)) {
            name = token.ident;
        } else {
            parser.tokenizer = before_name;
        }
    }

    if (parser.atEnd()) {
        if (name == null) {
            return null;
        }
        return .{
            .name = name,
            .name_hash = hashName(name.?),
            .nodes = &.{},
            .axes = .{},
            .font_needs = .{},
        };
    }
    if ((try parser.condition()) == null or parser.atEnd() == false) {
        nodes.deinit(allocator);
        return null;
    }
    return .{
        .name = name,
        .name_hash = if (name) |n| hashName(n) else 0,
        .nodes = try nodes.toOwnedSlice(allocator),
        .axes = parser.axes,
        .font_needs = parser.font_needs,
    };
}

pub fn isContainerName(ident: []const u8) bool {
    for ([_][]const u8{ "none", "and", "not", "or", "initial", "inherit", "unset", "revert", "revert-layer", "default" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(ident, reserved)) {
            return false;
        }
    }
    return true;
}

const Parser = struct {
    allocator: Allocator,
    tokenizer: Tokenizer,
    nodes: *std.ArrayList(Node),
    // The axes the features read
    axes: Axes = .{},
    font_needs: FontNeeds = .{},
    // Parentheses nest by recursion: cap them for the stack
    depth: u8 = 0,

    fn emit(self: *Parser, node: Node) Allocator.Error!?u16 {
        if (self.nodes.items.len >= std.math.maxInt(u16)) {
            return null;
        }
        const index: u16 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.allocator, node);
        return index;
    }

    fn atEnd(self: *Parser) bool {
        return self.peekSignificant() == null;
    }

    fn nextSignificant(self: *Parser) ?Tokenizer.Token {
        while (self.tokenizer.next()) |token| {
            switch (token) {
                .white_space, .comment => continue,
                else => return token,
            }
        }
        return null;
    }

    fn peekSignificant(self: *Parser) ?Tokenizer.Token {
        var probe = self.tokenizer;
        while (probe.next()) |token| {
            switch (token) {
                .white_space, .comment => continue,
                else => return token,
            }
        }
        return null;
    }

    // <container-condition> = not <query-in-parens>
    //     | <query-in-parens> [ [ and <query-in-parens> ]* | [ or <query-in-parens> ]* ]
    fn condition(self: *Parser) Allocator.Error!?u16 {
        const first = self.nextSignificant() orelse return null;
        if (first == .ident and std.ascii.eqlIgnoreCase(first.ident, "not")) {
            const child = try self.inParens(self.nextSignificant() orelse return null) orelse return null;
            return try self.emit(.{ .not = child });
        }
        var result = try self.inParens(first) orelse return null;
        var combinator: ?enum { @"and", @"or" } = null;
        while (self.peekSignificant()) |token| {
            if (token != .ident) {
                break;
            }
            const this: @TypeOf(combinator.?) = if (std.ascii.eqlIgnoreCase(token.ident, "and"))
                .@"and"
            else if (std.ascii.eqlIgnoreCase(token.ident, "or"))
                .@"or"
            else
                return null;
            // `and` and `or` don't mix without parentheses
            if (combinator != null and combinator.? != this) {
                return null;
            }
            combinator = this;
            _ = self.nextSignificant();
            const next = try self.inParens(self.nextSignificant() orelse return null) orelse return null;
            result = try self.emit(switch (this) {
                .@"and" => .{ .@"and" = .{ .lhs = result, .rhs = next } },
                .@"or" => .{ .@"or" = .{ .lhs = result, .rhs = next } },
            }) orelse return null;
        }
        return result;
    }

    // <query-in-parens> = ( <container-condition> ) | ( <size-feature> )
    fn inParens(self: *Parser, first: Tokenizer.Token) Allocator.Error!?u16 {
        if (first != .parenthesis_block or self.depth == 32) {
            return null;
        }
        self.depth += 1;
        defer self.depth -= 1;
        const saved_tokenizer = self.tokenizer;
        const saved_axes = self.axes;
        const saved_font_needs = self.font_needs;
        const saved_nodes_len = self.nodes.items.len;
        if (try self.feature()) |result| {
            if (self.nextSignificant()) |close| {
                if (close == .close_parenthesis) {
                    return result;
                }
            }
        }
        self.tokenizer = saved_tokenizer;
        self.axes = saved_axes;
        self.font_needs = saved_font_needs;
        self.nodes.shrinkRetainingCapacity(saved_nodes_len);
        const result = try self.condition() orelse return null;
        const close = self.nextSignificant() orelse return null;
        return if (close == .close_parenthesis) result else null;
    }

    // `name`, `name: value`, `name op value`, `value op name` or
    // `value op name op value`. Orientation only takes `name: value`.
    fn feature(self: *Parser) Allocator.Error!?u16 {
        const first = self.nextSignificant() orelse return null;
        if (first == .ident) {
            const next = self.peekSignificant() orelse return null;
            if (next == .colon) {
                _ = self.nextSignificant();
                const prefixed = Prefixed.parse(first.ident) orelse return null;
                const value = self.featureValue(prefixed.feature) orelse return null;
                return try self.emitCompare(prefixed.feature, prefixed.op, value);
            }
            const f = Feature.parse(first.ident) orelse return null;
            if (next == .close_parenthesis) {
                self.read(f);
                return try self.emit(.{ .holds = f });
            }
            if (f == .orientation) {
                return null;
            }
            const op = self.operator() orelse return null;
            return try self.emitCompare(f, op, self.featureValue(f) orelse return null);
        }

        const left_value = self.valueFrom(first) orelse return null;
        const left_op = self.operator() orelse return null;
        const ident = self.nextSignificant() orelse return null;
        if (ident != .ident) {
            return null;
        }
        const f = Feature.parse(ident.ident) orelse return null;
        if (f == .orientation or left_value.isCompatible(f) == false) {
            return null;
        }
        const left = try self.emitCompare(f, left_op.flip(), left_value) orelse return null;
        const next = self.peekSignificant() orelse return null;
        if (next == .close_parenthesis) {
            return left;
        }
        const right_op = self.operator() orelse return null;
        // Both point the same way: `a < x <= b`, never `a < x > b`
        if (left_op.isLess() != right_op.isLess() or left_op == .eq or right_op == .eq) {
            return null;
        }
        const right = try self.emitCompare(f, right_op, self.featureValue(f) orelse return null) orelse return null;
        return try self.emit(.{ .@"and" = .{ .lhs = left, .rhs = right } });
    }

    fn read(self: *Parser, f: Feature) void {
        switch (f) {
            .width => self.axes.width = true,
            .height => self.axes.height = true,
            .aspect_ratio, .orientation => {
                self.axes.width = true;
                self.axes.height = true;
            },
        }
    }

    fn emitCompare(self: *Parser, f: Feature, op: Op, v: Value) Allocator.Error!?u16 {
        self.read(f);
        const node: Node = switch (f) {
            .width, .height => blk: {
                const axis: Node.Axis = if (f == .width) .width else .height;
                const unit: Node.LengthUnit, const value: f64 = switch (v) {
                    .dimension => |d| switch (d.unit) {
                        .em => blk2: {
                            self.font_needs.em = true;
                            break :blk2 .{ .em, d.value };
                        },
                        .rem => blk2: {
                            self.font_needs.rem = true;
                            break :blk2 .{ .rem, d.value };
                        },
                        .vw => .{ .vw, d.value },
                        .vh => .{ .vh, d.value },
                        else => .{ .px, d.value * (units.absoluteLengthFactor(d.unit) orelse 0) },
                    },
                    .number => |n| .{ .px, n },
                    .ratio, .orientation => unreachable,
                };
                break :blk .{ .length = .{ .axis = axis, .op = op, .unit = unit, .value = value } };
            },
            .aspect_ratio => switch (v) {
                .ratio => |r| .{ .ratio = .{ .op = op, .numerator = r.numerator, .denominator = r.denominator } },
                .number => |n| .{ .ratio = .{ .op = op, .numerator = n, .denominator = 1 } },
                else => unreachable,
            },
            .orientation => .{ .orientation = v.orientation },
        };
        return try self.emit(node);
    }

    fn operator(self: *Parser) ?Op {
        const token = self.nextSignificant() orelse return null;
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
        var probe = self.tokenizer;
        if (probe.next()) |after| {
            if (after == .delim and after.delim == '=') {
                self.tokenizer = probe;
                return if (c == '<') .le else .ge;
            }
        }
        return if (c == '<') .lt else .gt;
    }

    fn featureValue(self: *Parser, f: Feature) ?Value {
        const token = self.nextSignificant() orelse return null;
        const v = self.valueFrom(token) orelse return null;
        return if (v.isCompatible(f)) v else null;
    }

    fn valueFrom(self: *Parser, token: Tokenizer.Token) ?Value {
        switch (token) {
            .dimension => |d| {
                return .{ .dimension = .{ .value = d.value, .unit = units.lookup(d.unit) orelse return null } };
            },
            .number => |n| {
                if (n.value < 0) {
                    return null;
                }
                var probe = self.tokenizer;
                const slash = blk: {
                    while (probe.next()) |t| {
                        switch (t) {
                            .white_space, .comment => continue,
                            else => break :blk t,
                        }
                    }
                    break :blk null;
                };
                if (slash) |s| {
                    if (s == .delim and s.delim == '/') {
                        const denominator = blk: {
                            while (probe.next()) |t| {
                                switch (t) {
                                    .white_space, .comment => continue,
                                    else => break :blk t,
                                }
                            }
                            break :blk null;
                        } orelse return null;
                        if (denominator != .number or denominator.number.value < 0) {
                            return null;
                        }
                        self.tokenizer = probe;
                        return .{ .ratio = .{ .numerator = n.value, .denominator = denominator.number.value } };
                    }
                }
                return .{ .number = n.value };
            },
            .ident => |ident| {
                if (std.ascii.eqlIgnoreCase(ident, "portrait")) return .{ .orientation = .portrait };
                if (std.ascii.eqlIgnoreCase(ident, "landscape")) return .{ .orientation = .landscape };
                return null;
            },
            else => return null,
        }
    }
};

const Op = enum(u3) {
    eq,
    lt,
    le,
    gt,
    ge,

    fn isLess(self: Op) bool {
        return self == .lt or self == .le;
    }

    fn flip(self: Op) Op {
        return switch (self) {
            .lt => .gt,
            .le => .ge,
            .gt => .lt,
            .ge => .le,
            .eq => .eq,
        };
    }

    inline fn compare(self: Op, a: f64, b: f64) bool {
        return switch (self) {
            .eq => a == b,
            .lt => a < b,
            .le => a <= b,
            .gt => a > b,
            .ge => a >= b,
        };
    }
};

const Value = union(enum) {
    dimension: struct { value: f64, unit: units.Unit },
    number: f64,
    ratio: struct { numerator: f64, denominator: f64 },
    orientation: Node.Orientation,

    fn isCompatible(self: Value, f: Feature) bool {
        return switch (f) {
            .width, .height => switch (self) {
                .dimension => |d| switch (d.unit) {
                    .em, .rem, .vw, .vh => true,
                    else => units.absoluteLengthFactor(d.unit) != null,
                },
                // Only 0 is a length without a unit
                .number => |n| n == 0,
                else => false,
            },
            .aspect_ratio => self == .ratio or self == .number,
            .orientation => self == .orientation,
        };
    }
};

const Feature = enum(u2) {
    width,
    height,
    aspect_ratio,
    orientation,

    fn parse(name: []const u8) ?Feature {
        const eql = std.ascii.eqlIgnoreCase;
        if (eql(name, "width") or eql(name, "inline-size")) return .width;
        if (eql(name, "height") or eql(name, "block-size")) return .height;
        if (eql(name, "aspect-ratio")) return .aspect_ratio;
        if (eql(name, "orientation")) return .orientation;
        return null;
    }
};

// `min-width: 1px` is `width >= 1px`
const Prefixed = struct {
    op: Op,
    feature: Feature,

    fn parse(name: []const u8) ?Prefixed {
        const op: Op, const rest = if (std.ascii.startsWithIgnoreCase(name, "min-"))
            .{ .ge, name[4..] }
        else if (std.ascii.startsWithIgnoreCase(name, "max-"))
            .{ .le, name[4..] }
        else
            .{ .eq, name };
        const f = Feature.parse(rest) orelse return null;
        if (f == .orientation and op != .eq) {
            return null;
        }
        return .{ .op = op, .feature = f };
    }
};

/// The first top-level comma, or the end.
fn nextTopLevelComma(text: []const u8) usize {
    var tokenizer: Tokenizer = .{ .input = text };
    var depth: usize = 0;
    var at: usize = 0;
    while (tokenizer.next()) |token| {
        switch (token) {
            .parenthesis_block, .function => depth += 1,
            .close_parenthesis => depth -|= 1,
            .comma => if (depth == 0) return at,
            else => {},
        }
        at = tokenizer.position;
    }
    return text.len;
}

const testing = std.testing;

fn freeQueries(allocator: Allocator, queries: []const Query) void {
    for (queries) |q| {
        if (q.nodes.len != 0) allocator.free(q.nodes);
    }
    allocator.free(queries);
}

fn expectMatch(expected: bool, prelude: []const u8, width: f64, height: f64) !void {
    const queries = (try parseList(testing.allocator, prelude)) orelse return error.Invalid;
    defer freeQueries(testing.allocator, queries);
    const context: Context = .{ .width = width, .height = height, .viewport_width = 1000, .viewport_height = 800, .font_size = 16, .root_font_size = 16 };
    var any = false;
    for (queries) |*query| {
        if (query.matches(context)) {
            any = true;
        }
    }
    try testing.expectEqual(expected, any);
}

test "ContainerQuery: prefixed and range features" {
    try expectMatch(true, "(min-width: 400px)", 400, 0);
    try expectMatch(false, "(min-width: 400px)", 399, 0);
    try expectMatch(true, "(max-width: 25rem)", 400, 0);
    try expectMatch(true, "(width >= 400px)", 400, 0);
    try expectMatch(false, "(width > 400px)", 400, 0);
    try expectMatch(true, "(400px < width)", 401, 0);
    try expectMatch(true, "(400px <= width < 800px)", 400, 0);
    try expectMatch(false, "(400px <= width < 800px)", 800, 0);
    try expectMatch(true, "(width = 50vw)", 500, 0);
    try expectMatch(true, "(inline-size > 0)", 1, 0);
    try expectMatch(true, "(width)", 1, 0);
    try expectMatch(false, "(width)", 0, 0);
    try expectMatch(true, "(1in = width)", 96, 0);
    try expectMatch(true, "(MIN-WIDTH: 400PX)", 400, 0);
    // Negative lengths are valid in size queries, matching Chrome
    try expectMatch(true, "(min-width: -1px)", 0, 0);
    try expectMatch(true, "(width > -10px)", 0, 0);
    try expectMatch(false, "(width: -1px)", 0, 0);
    try expectMatch(true, "not (width: -1px)", 0, 0);
}

test "ContainerQuery: em is the container's font size, rem the root's" {
    const context: Context = .{ .width = 200, .height = 0, .viewport_width = 0, .viewport_height = 0, .font_size = 20, .root_font_size = 10 };
    const em_q = (try parseList(testing.allocator, "(width = 10em)")).?;
    defer freeQueries(testing.allocator, em_q);
    try testing.expect(em_q[0].font_needs.em);
    try testing.expect(!em_q[0].font_needs.rem);
    try testing.expect(em_q[0].matches(context));

    const rem_q = (try parseList(testing.allocator, "(width = 20rem)")).?;
    defer freeQueries(testing.allocator, rem_q);
    try testing.expect(!rem_q[0].font_needs.em);
    try testing.expect(rem_q[0].font_needs.rem);
    try testing.expect(rem_q[0].matches(context));
}

test "ContainerQuery: boolean logic" {
    try expectMatch(true, "not (min-width: 400px)", 300, 0);
    try expectMatch(false, "not (min-width: 400px)", 500, 0);
    try expectMatch(true, "(min-width: 100px) and (max-width: 200px)", 150, 0);
    try expectMatch(false, "(min-width: 100px) and (max-width: 200px)", 250, 0);
    try expectMatch(true, "(max-width: 100px) or (min-width: 200px)", 250, 0);
    try expectMatch(true, "((min-width: 100px) and (max-width: 200px)) or (width > 1000px)", 1500, 0);
    try expectMatch(true, "(width < 10px), (width > 100px)", 150, 0);
}

test "ContainerQuery: height, aspect-ratio and orientation" {
    try expectMatch(true, "(height > 100px)", 0, 150);
    try expectMatch(true, "(block-size <= 100px)", 0, 100);
    try expectMatch(true, "(aspect-ratio > 1/1)", 200, 100);
    try expectMatch(true, "(min-aspect-ratio: 16 / 9)", 1600, 900);
    try expectMatch(true, "(orientation: portrait)", 100, 200);
    try expectMatch(true, "(orientation: landscape)", 200, 100);
    // 0/0 compares equal to every ratio, like in Chrome and Firefox
    try expectMatch(true, "(min-aspect-ratio: 16/9)", 0, 0);
    try expectMatch(true, "(max-aspect-ratio: 1/1)", 0, 0);
}

fn nested(comptime depth: usize) []const u8 {
    const open: [depth]u8 = @splat('(');
    const close: [depth]u8 = @splat(')');
    return &open ++ "width > 1px" ++ &close;
}

test "ContainerQuery: nesting depth" {
    try expectMatch(true, comptime nested(32), 2, 0);
    try testing.expectEqual(null, try parseList(testing.allocator, comptime nested(33)));
}

test "ContainerQuery: names and axes" {
    const queries = (try parseList(testing.allocator, "card (min-width: 1px), sidebar, (height > 2px)")).?;
    defer freeQueries(testing.allocator, queries);
    try testing.expectEqual(3, queries.len);
    try testing.expectEqualStrings("card", queries[0].name.?);
    try testing.expectEqual(false, queries[0].isNameOnly());
    try testing.expectEqual(Axes{ .width = true }, queries[0].axes);
    try testing.expectEqualStrings("sidebar", queries[1].name.?);
    try testing.expectEqual(true, queries[1].isNameOnly());
    try testing.expectEqual(null, queries[2].name);
    try testing.expectEqual(Axes{ .height = true }, queries[2].axes);

    const ratio = (try parseList(testing.allocator, "(orientation: portrait)")).?;
    defer freeQueries(testing.allocator, ratio);
    try testing.expectEqual(Axes{ .width = true, .height = true }, ratio[0].axes);
}

test "ContainerQuery: invalid preludes" {
    for ([_][]const u8{
        "",
        "none",
        "(min-width: 400px) and (max-width: 500px) or (width: 1px)",
        "(min-width > 400px)",
        "(400px < width > 800px)",
        "(min-orientation: portrait)",
        "(orientation = portrait)",
        "(width < $CONTAINER_WIDTH_SMALL)",
        "(width: 10%)",
        "(width: 10)",
        "(color)",
        "style(--x: y)",
        "scroll-state(stuck: top)",
        "card card (width > 1px)",
        "(width > 1px),",
        "(width > 1px",
        "(aspect-ratio > -1/1)",
        "(aspect-ratio > -1)",
    }) |prelude| {
        const queries = try parseList(testing.allocator, prelude);
        if (queries) |q| {
            freeQueries(testing.allocator, q);
            std.debug.print("expected invalid: {s}\n", .{prelude});
            return error.TestUnexpectedResult;
        }
    }
}
