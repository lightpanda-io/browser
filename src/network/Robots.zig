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

const ClockCache = @import("../ClockCache.zig").ClockCache;

const log = lp.log;

const CompiledPattern = struct {
    pattern: []const u8,
    ty: enum {
        prefix, // "/admin/" - prefix match
        exact, // "/admin$" - exact match
        wildcard, // any pattern that contains *
    },

    fn compile(pattern: []const u8) CompiledPattern {
        if (pattern.len == 0) {
            return .{
                .pattern = pattern,
                .ty = .prefix,
            };
        }

        const is_wildcard = std.mem.findScalar(u8, pattern, '*') != null;

        if (is_wildcard) {
            return .{
                .pattern = pattern,
                .ty = .wildcard,
            };
        }

        const has_end_anchor = pattern[pattern.len - 1] == '$';
        return .{
            .pattern = pattern,
            .ty = if (has_end_anchor) .exact else .prefix,
        };
    }
};

const Rule = union(enum) {
    allow: CompiledPattern,
    disallow: CompiledPattern,

    fn allowRule(pattern: []const u8) Rule {
        return .{ .allow = CompiledPattern.compile(pattern) };
    }

    fn disallowRule(pattern: []const u8) Rule {
        return .{ .disallow = CompiledPattern.compile(pattern) };
    }
};

pub const Key = enum {
    @"user-agent",
    allow,
    disallow,
    @"content-signal",
};

/// A declared content-usage preference from a `Content-Signal:` robots.txt
/// directive (https://contentsignals.org), e.g. name="ai-train" value="no".
/// Advisory metadata surfaced to the agent — it never affects crawl gating.
pub const ContentSignal = struct {
    name: []const u8,
    value: []const u8,
};

/// https://www.rfc-editor.org/rfc/rfc9309.html
pub const Robots = @This();
pub const empty: Robots = .{ .rules = &.{}, .content_signals = &.{} };

pub const RobotStore = struct {
    //a cached robots.txt SHOULD NOT be used for more than 24h.
    const max_age_s = 24 * 60 * 60;
    pub const timed_out_max_age_s = 5 * 60;

    const RobotsEntry = struct {
        result: Result,
        expires_at: u64,

        const Result = union(enum) {
            present: Robots,
            allowed,
            robots_unreachable,
        };
    };

    allocator: std.mem.Allocator,
    map: ClockCache(RobotsEntry),
    mutex: std.Io.Mutex = .init,

    pub fn init(allocator: std.mem.Allocator, capacity: u32) RobotStore {
        return .{
            .allocator = allocator,
            .map = .init(allocator, capacity),
        };
    }

    pub fn deinit(self: *RobotStore) void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);

        for (self.map.entries()) |*entry| {
            self.freeEntry(&entry.value);
        }
        self.map.deinit();
    }

    fn freeEntry(self: *RobotStore, entry: *RobotsEntry) void {
        switch (entry.result) {
            .present => |*robots| robots.deinit(self.allocator),
            .allowed, .robots_unreachable => {},
        }
    }

    pub const Decision = enum { allowed, blocked, robots_unreachable };

    pub fn checkPath(self: *RobotStore, url: []const u8, path: []const u8) ?Decision {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);

        const entry = self.getLive(url) orelse return null;
        return switch (entry.result) {
            .allowed => .allowed,
            .robots_unreachable => .robots_unreachable,
            .present => |robots| if (robots.isAllowed(path)) .allowed else .blocked,
        };
    }

    pub fn robotsFromBytes(self: *RobotStore, user_agent: []const u8, bytes: []const u8) !Robots {
        return try Robots.fromBytes(self.allocator, user_agent, bytes);
    }

    pub fn put(self: *RobotStore, url: []const u8, robots: Robots) !void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);

        if (try self.insert(url, .{ .present = robots }, max_age_s)) return;

        var discarded = robots;
        discarded.deinit(self.allocator);
    }

    pub fn getContentSignals(
        self: *RobotStore,
        allocator: std.mem.Allocator,
        url: []const u8,
    ) !?[]const ContentSignal {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);

        const entry = self.getLive(url) orelse return null;
        const signals = switch (entry.result) {
            .present => |robots| robots.content_signals,
            .allowed, .robots_unreachable => return null,
        };

        const out = try allocator.alloc(ContentSignal, signals.len);
        for (signals, 0..) |signal, i| {
            out[i] = .{
                .name = try allocator.dupe(u8, signal.name),
                .value = try allocator.dupe(u8, signal.value),
            };
        }
        return out;
    }

    /// This URL has no restrictions on crawling.
    pub fn putAllowed(self: *RobotStore, url: []const u8) !void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);
        _ = try self.insert(url, .allowed, max_age_s);
    }

    /// robots.txt could not be fetched or verified; crawling is denied.
    pub fn putUnreachable(self: *RobotStore, url: []const u8) !void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);
        _ = try self.insert(url, .robots_unreachable, max_age_s);
    }

    pub fn putTimedOut(self: *RobotStore, url: []const u8) !void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);
        _ = try self.insert(url, .robots_unreachable, timed_out_max_age_s);
    }

    // Caller holds the mutex.
    fn getLive(self: *RobotStore, url: []const u8) ?*RobotsEntry {
        const entry = self.map.get(url) orelse return null;
        if (entry.expires_at > lp.datetime.timestamp(.real)) {
            return entry;
        }
        var expired = self.map.remove(url).?;
        self.freeEntry(&expired);
        return null;
    }

    fn insert(self: *RobotStore, url: []const u8, result: RobotsEntry.Result, entry_max_age_s: u64) !bool {
        const entry: RobotsEntry = .{
            .result = result,
            .expires_at = lp.datetime.timestamp(.real) + entry_max_age_s,
        };
        switch (try self.map.insert(url, entry)) {
            .exists => return false,
            .inserted => |evicted| {
                if (evicted) |value| {
                    lp.metrics.robots_evictions.incr();
                    var e = value;
                    self.freeEntry(&e);
                }
                return true;
            },
        }
    }
};

rules: []const Rule,
content_signals: []const ContentSignal = &.{},

/// Result of parsing a robots.txt for one user-agent: the applicable crawl
/// rules plus any advisory `Content-Signal` preferences. The two are kept
/// distinct so content signals can never reach `isAllowed`.
const ParseResult = struct {
    rules: []Rule,
    content_signals: []ContentSignal,
};

const State = struct {
    entry: enum {
        not_in_entry,
        in_other_entry,
        in_our_entry,
        in_wildcard_entry,
    },
    has_rules: bool = false,
};

fn freeRulesInList(allocator: std.mem.Allocator, rules: []const Rule) void {
    for (rules) |rule| {
        switch (rule) {
            .allow => |compiled| allocator.free(compiled.pattern),
            .disallow => |compiled| allocator.free(compiled.pattern),
        }
    }
}

fn freeContentSignals(allocator: std.mem.Allocator, signals: []const ContentSignal) void {
    for (signals) |signal| {
        allocator.free(signal.name);
        allocator.free(signal.value);
    }
}

/// Parse a `Content-Signal:` value — a comma-separated list of `name=value`
/// pairs (e.g. `ai-train=no, search=yes`) — into the given list. Names and
/// values are lower-cased and owned by `allocator`.
fn appendContentSignals(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(ContentSignal),
    value: []const u8,
) !void {
    var iter = std.mem.splitScalar(u8, value, ',');
    while (iter.next()) |raw_pair| {
        const pair = std.mem.trim(u8, raw_pair, &std.ascii.whitespace);
        const eq = std.mem.findScalarPos(u8, pair, 0, '=') orelse continue;

        const name_raw = std.mem.trim(u8, pair[0..eq], &std.ascii.whitespace);
        const value_raw = std.mem.trim(u8, pair[eq + 1 ..], &std.ascii.whitespace);
        if (name_raw.len == 0) {
            continue;
        }

        const name = try std.ascii.allocLowerString(allocator, name_raw);
        errdefer allocator.free(name);

        const val = try std.ascii.allocLowerString(allocator, value_raw);
        errdefer allocator.free(val);

        try list.append(allocator, .{ .name = name, .value = val });
    }
}

fn parseRulesWithUserAgent(
    allocator: std.mem.Allocator,
    user_agent: []const u8,
    raw_bytes: []const u8,
) !ParseResult {
    var rules: std.ArrayList(Rule) = .empty;
    defer rules.deinit(allocator);

    var wildcard_rules: std.ArrayList(Rule) = .empty;
    defer wildcard_rules.deinit(allocator);

    var content_signals: std.ArrayList(ContentSignal) = .empty;
    defer content_signals.deinit(allocator);

    var wildcard_content_signals: std.ArrayList(ContentSignal) = .empty;
    defer wildcard_content_signals.deinit(allocator);

    var saw_our_agent = false;
    var state: State = .{ .entry = .not_in_entry, .has_rules = false };

    const product_token = productToken(user_agent);

    // https://en.wikipedia.org/wiki/Byte_order_mark
    const UTF8_BOM: []const u8 = &.{ 0xEF, 0xBB, 0xBF };

    // Strip UTF8 BOM
    const bytes = if (std.mem.startsWith(u8, raw_bytes, UTF8_BOM))
        raw_bytes[3..]
    else
        raw_bytes;

    var iter = std.mem.splitScalar(u8, bytes, '\n');
    while (iter.next()) |line| {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);

        // Skip all comment lines.
        if (std.mem.startsWith(u8, trimmed, "#")) continue;

        // Remove end of line comment.
        const true_line = if (std.mem.findScalar(u8, trimmed, '#')) |pos|
            std.mem.trimEnd(u8, trimmed[0..pos], &std.ascii.whitespace)
        else
            trimmed;

        if (true_line.len == 0) continue;

        const colon_idx = std.mem.findScalar(u8, true_line, ':') orelse {
            log.debug(.browser, "robots line missing colon", .{ .line = line });
            continue;
        };
        const key_str = try std.ascii.allocLowerString(allocator, true_line[0..colon_idx]);
        defer allocator.free(key_str);

        const key = std.meta.stringToEnum(Key, key_str) orelse continue;
        const value = std.mem.trim(u8, true_line[colon_idx + 1 ..], &std.ascii.whitespace);

        switch (key) {
            .@"user-agent" => {
                if (state.has_rules) {
                    state = .{ .entry = .not_in_entry, .has_rules = false };
                }

                switch (state.entry) {
                    .in_other_entry => {
                        if (std.ascii.eqlIgnoreCase(product_token, productToken(value))) {
                            state.entry = .in_our_entry;
                        } else if (std.mem.eql(u8, "*", value)) {
                            state.entry = .in_wildcard_entry;
                        }
                    },
                    .in_our_entry => {},
                    .in_wildcard_entry => {
                        if (std.ascii.eqlIgnoreCase(product_token, productToken(value))) {
                            state.entry = .in_our_entry;
                        }
                    },
                    .not_in_entry => {
                        if (std.ascii.eqlIgnoreCase(product_token, productToken(value))) {
                            state.entry = .in_our_entry;
                        } else if (std.mem.eql(u8, "*", value)) {
                            state.entry = .in_wildcard_entry;
                        } else {
                            state.entry = .in_other_entry;
                        }
                    },
                }

                if (state.entry == .in_our_entry) {
                    saw_our_agent = true;
                }
            },
            .allow => {
                defer state.has_rules = true;

                switch (state.entry) {
                    .in_our_entry => {
                        const duped_value = try allocator.dupe(u8, value);
                        errdefer allocator.free(duped_value);
                        try rules.append(allocator, Rule.allowRule(duped_value));
                    },
                    .in_other_entry => {},
                    .in_wildcard_entry => {
                        const duped_value = try allocator.dupe(u8, value);
                        errdefer allocator.free(duped_value);
                        try wildcard_rules.append(allocator, Rule.allowRule(duped_value));
                    },
                    .not_in_entry => {
                        log.debug(.browser, "robots unexpected rule", .{ .rule = "allow" });
                        continue;
                    },
                }
            },
            .disallow => {
                defer state.has_rules = true;

                switch (state.entry) {
                    .in_our_entry => {
                        if (value.len == 0) continue;

                        const duped_value = try allocator.dupe(u8, value);
                        errdefer allocator.free(duped_value);
                        try rules.append(allocator, Rule.disallowRule(duped_value));
                    },
                    .in_other_entry => {},
                    .in_wildcard_entry => {
                        if (value.len == 0) continue;

                        const duped_value = try allocator.dupe(u8, value);
                        errdefer allocator.free(duped_value);
                        try wildcard_rules.append(allocator, Rule.disallowRule(duped_value));
                    },
                    .not_in_entry => {
                        log.debug(.browser, "robots unexpected rule", .{ .rule = "disallow" });
                        continue;
                    },
                }
            },
            .@"content-signal" => {
                // A group member like allow/disallow, so it sets has_rules
                // (a following `User-agent:` opens a new group), but it is
                // captured into a separate list and never reaches isAllowed.
                defer state.has_rules = true;

                switch (state.entry) {
                    .in_our_entry => try appendContentSignals(allocator, &content_signals, value),
                    .in_wildcard_entry => try appendContentSignals(allocator, &wildcard_content_signals, value),
                    .in_other_entry, .not_in_entry => {},
                }
            },
        }
    }

    // If any group named our specific User-Agent, it wins, even if it's empty.
    // Wildcard fallback only applies if there's no match.
    const out_rules = if (saw_our_agent) blk: {
        freeRulesInList(allocator, wildcard_rules.items);
        break :blk try rules.toOwnedSlice(allocator);
    } else blk: {
        freeRulesInList(allocator, rules.items);
        break :blk try wildcard_rules.toOwnedSlice(allocator);
    };
    errdefer {
        freeRulesInList(allocator, out_rules);
        allocator.free(out_rules);
    }

    // Content signals follow the same specific-else-wildcard precedence,
    // chosen independently of the rule selection above.
    const out_signals = if (content_signals.items.len > 0) blk: {
        freeContentSignals(allocator, wildcard_content_signals.items);
        break :blk try content_signals.toOwnedSlice(allocator);
    } else blk: {
        freeContentSignals(allocator, content_signals.items);
        break :blk try wildcard_content_signals.toOwnedSlice(allocator);
    };

    return .{ .rules = out_rules, .content_signals = out_signals };
}

fn fromBytes(allocator: std.mem.Allocator, user_agent: []const u8, bytes: []const u8) !Robots {
    const parsed = try parseRulesWithUserAgent(allocator, user_agent, bytes);
    const rules = parsed.rules;

    // sort by order once.
    std.mem.sort(Rule, rules, {}, struct {
        fn lessThan(_: void, a: Rule, b: Rule) bool {
            const a_len = switch (a) {
                .allow => |p| p.pattern.len,
                .disallow => |p| p.pattern.len,
            };

            const b_len = switch (b) {
                .allow => |p| p.pattern.len,
                .disallow => |p| p.pattern.len,
            };

            // Sort by length first.
            if (a_len != b_len) {
                return a_len > b_len;
            }

            // Otherwise, allow should beat disallow.
            const a_is_allow = switch (a) {
                .allow => true,
                .disallow => false,
            };
            const b_is_allow = switch (b) {
                .allow => true,
                .disallow => false,
            };

            return a_is_allow and !b_is_allow;
        }
    }.lessThan);

    return .{ .rules = rules, .content_signals = parsed.content_signals };
}

pub fn deinit(self: *Robots, allocator: std.mem.Allocator) void {
    freeRulesInList(allocator, self.rules);
    allocator.free(self.rules);
    freeContentSignals(allocator, self.content_signals);
    allocator.free(self.content_signals);
}

/// There are rules for how the pattern in robots.txt should be matched.
///
/// * should match 0 or more of any character.
/// $ should signify the end of a path, making it exact.
/// otherwise, it is a prefix path.
fn matchPattern(compiled: CompiledPattern, path: []const u8) bool {
    switch (compiled.ty) {
        .prefix => return std.mem.startsWith(u8, path, compiled.pattern),
        .exact => {
            const pattern = compiled.pattern;
            return std.mem.eql(u8, path, pattern[0 .. pattern.len - 1]);
        },
        .wildcard => {
            const pattern = compiled.pattern;
            const exact_match = pattern[pattern.len - 1] == '$';
            const inner_pattern = if (exact_match) pattern[0 .. pattern.len - 1] else pattern;
            return matchInnerPattern(inner_pattern, path, exact_match);
        },
    }
}

fn matchInnerPattern(pattern: []const u8, path: []const u8, exact_match: bool) bool {
    var pattern_idx: usize = 0;
    var path_idx: usize = 0;

    var star_pattern_idx: ?usize = null;
    var star_path_idx: ?usize = null;

    while (pattern_idx < pattern.len or path_idx < path.len) {
        // 1: If pattern is consumed and we are doing prefix match, we matched.
        if (pattern_idx >= pattern.len and !exact_match) {
            return true;
        }

        // 2: Current character is a wildcard
        if (pattern_idx < pattern.len and pattern[pattern_idx] == '*') {
            star_pattern_idx = pattern_idx;
            star_path_idx = path_idx;
            pattern_idx += 1;
            continue;
        }

        // 3: Characters match, advance both heads.
        if (pattern_idx < pattern.len and path_idx < path.len and pattern[pattern_idx] == path[path_idx]) {
            pattern_idx += 1;
            path_idx += 1;
            continue;
        }

        // 4: we have a previous wildcard, backtrack and try matching more.
        if (star_pattern_idx) |star_p_idx| {
            // if we have exhausted the path,
            // we know we haven't matched.
            if (star_path_idx.? > path.len) {
                return false;
            }

            pattern_idx = star_p_idx + 1;
            path_idx = star_path_idx.?;
            star_path_idx.? += 1;
            continue;
        }

        // Fallthrough: No match and no backtracking.
        return false;
    }

    // Handle trailing widlcards that can match 0 characters.
    while (pattern_idx < pattern.len and pattern[pattern_idx] == '*') {
        pattern_idx += 1;
    }

    if (exact_match) {
        // Both must be fully consumed.
        return pattern_idx == pattern.len and path_idx == path.len;
    }

    // For prefix match, pattern must be completed.
    return pattern_idx == pattern.len;
}

pub fn isAllowed(self: *const Robots, path: []const u8) bool {
    for (self.rules) |rule| {
        switch (rule) {
            .allow => |compiled| if (matchPattern(compiled, path)) return true,
            .disallow => |compiled| if (matchPattern(compiled, path)) return false,
        }
    }

    return true;
}

/// RFC 9309-ish product token. So if our UA is Lightpanda/1.0, we'll match
/// "Lightpanda". Also allos digits, since those are also common used
fn productToken(user_agent: []const u8) []const u8 {
    for (user_agent, 0..) |c, i| {
        if (std.ascii.isAlphanumeric(c) == false and c != '-' and c != '_') {
            return user_agent[0..i];
        }
    }
    return user_agent;
}

test "Robots: simple robots.txt" {
    const allocator = std.testing.allocator;

    const file =
        \\User-agent: *
        \\Disallow: /private/
        \\Allow: /public/
        \\
        \\User-agent: Googlebot
        \\Disallow: /admin/
        \\
    ;

    const parsed = try parseRulesWithUserAgent(allocator, "GoogleBot", file);
    const rules = parsed.rules;
    defer {
        freeRulesInList(allocator, rules);
        allocator.free(rules);
        freeContentSignals(allocator, parsed.content_signals);
        allocator.free(parsed.content_signals);
    }

    try std.testing.expectEqual(1, rules.len);
    try std.testing.expectEqualStrings("/admin/", rules[0].disallow.pattern);
}

test "Robots: matchPattern - simple prefix" {
    try std.testing.expect(testMatch("/admin", "/admin/page"));
    try std.testing.expect(testMatch("/admin", "/admin"));
    try std.testing.expect(!testMatch("/admin", "/other"));
    try std.testing.expect(!testMatch("/admin/page", "/admin"));
}

test "Robots: matchPattern - single wildcard" {
    try std.testing.expect(testMatch("/admin/*", "/admin/"));
    try std.testing.expect(testMatch("/admin/*", "/admin/page"));
    try std.testing.expect(testMatch("/admin/*", "/admin/page/subpage"));
    try std.testing.expect(!testMatch("/admin/*", "/other/page"));
}

test "Robots: matchPattern - wildcard in middle" {
    try std.testing.expect(testMatch("/abc/*/xyz", "/abc/def/xyz"));
    try std.testing.expect(testMatch("/abc/*/xyz", "/abc/def/ghi/xyz"));
    try std.testing.expect(!testMatch("/abc/*/xyz", "/abc/def"));
    try std.testing.expect(!testMatch("/abc/*/xyz", "/other/def/xyz"));
}

test "Robots: matchPattern - complex wildcard case" {
    try std.testing.expect(testMatch("/abc/*/def/xyz", "/abc/def/def/xyz"));
    try std.testing.expect(testMatch("/abc/*/def/xyz", "/abc/ANYTHING/def/xyz"));
}

test "Robots: matchPattern - multiple wildcards" {
    try std.testing.expect(testMatch("/a/*/b/*/c", "/a/x/b/y/c"));
    try std.testing.expect(testMatch("/a/*/b/*/c", "/a/x/y/b/z/w/c"));
    try std.testing.expect(testMatch("/*.php", "/index.php"));
    try std.testing.expect(testMatch("/*.php", "/admin/index.php"));
}

test "Robots: matchPattern - end anchor" {
    try std.testing.expect(testMatch("/*.php$", "/index.php"));
    try std.testing.expect(!testMatch("/*.php$", "/index.php?param=value"));
    try std.testing.expect(testMatch("/admin$", "/admin"));
    try std.testing.expect(!testMatch("/admin$", "/admin/"));
    try std.testing.expect(testMatch("/fish$", "/fish"));
    try std.testing.expect(!testMatch("/fish$", "/fishheads"));
}

test "Robots: matchPattern - wildcard with extension" {
    try std.testing.expect(testMatch("/fish*.php", "/fish.php"));
    try std.testing.expect(testMatch("/fish*.php", "/fishheads.php"));
    try std.testing.expect(testMatch("/fish*.php", "/fish/salmon.php"));
    try std.testing.expect(!testMatch("/fish*.php", "/fish.asp"));
}

test "Robots: matchPattern - empty and edge cases" {
    try std.testing.expect(testMatch("", "/anything"));
    try std.testing.expect(testMatch("/", "/"));
    try std.testing.expect(testMatch("*", "/anything"));
    try std.testing.expect(testMatch("/*", "/anything"));
    try std.testing.expect(testMatch("$", ""));
}

test "Robots: matchPattern - real world examples" {
    try std.testing.expect(testMatch("/", "/anything"));

    try std.testing.expect(testMatch("/admin/", "/admin/page"));
    try std.testing.expect(!testMatch("/admin/", "/public/page"));

    try std.testing.expect(testMatch("/*.pdf$", "/document.pdf"));
    try std.testing.expect(!testMatch("/*.pdf$", "/document.pdf.bak"));

    try std.testing.expect(testMatch("/*?", "/page?param=value"));
    try std.testing.expect(!testMatch("/*?", "/page"));
}

test "Robots: isAllowed - basic allow/disallow" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "MyBot",
        \\User-agent: MyBot
        \\Disallow: /admin/
        \\Allow: /public/
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expect(robots.isAllowed("/") == true);
    try std.testing.expect(robots.isAllowed("/public/page") == true);
    try std.testing.expect(robots.isAllowed("/admin/secret") == false);
    try std.testing.expect(robots.isAllowed("/other/page") == true);
}

test "Robots: isAllowed - longest match wins" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "TestBot",
        \\User-agent: TestBot
        \\Disallow: /admin/
        \\Allow: /admin/public/
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expect(robots.isAllowed("/admin/secret") == false);
    try std.testing.expect(robots.isAllowed("/admin/public/page") == true);
    try std.testing.expect(robots.isAllowed("/admin/public/") == true);
}

test "Robots: isAllowed - specific user-agent vs wildcard" {
    const allocator = std.testing.allocator;

    var robots1 = try Robots.fromBytes(allocator, "Googlebot",
        \\User-agent: Googlebot
        \\Disallow: /private/
        \\
        \\User-agent: *
        \\Disallow: /admin/
        \\
    );
    defer robots1.deinit(allocator);

    try std.testing.expect(robots1.isAllowed("/private/page") == false);
    try std.testing.expect(robots1.isAllowed("/admin/page") == true);

    // Test with other bot (should use wildcard)
    var robots2 = try Robots.fromBytes(allocator, "OtherBot",
        \\User-agent: Googlebot
        \\Disallow: /private/
        \\
        \\User-agent: *
        \\Disallow: /admin/
        \\
    );
    defer robots2.deinit(allocator);

    try std.testing.expect(robots2.isAllowed("/private/page") == true);
    try std.testing.expect(robots2.isAllowed("/admin/page") == false);
}

test "Robots: isAllowed - case insensitive user-agent" {
    const allocator = std.testing.allocator;

    var robots1 = try Robots.fromBytes(allocator, "googlebot",
        \\User-agent: GoogleBot
        \\Disallow: /private/
        \\
    );
    defer robots1.deinit(allocator);
    try std.testing.expect(robots1.isAllowed("/private/") == false);

    var robots2 = try Robots.fromBytes(allocator, "GOOGLEBOT",
        \\User-agent: GoogleBot
        \\Disallow: /private/
        \\
    );
    defer robots2.deinit(allocator);
    try std.testing.expect(robots2.isAllowed("/private/") == false);

    var robots3 = try Robots.fromBytes(allocator, "GoOgLeBoT",
        \\User-agent: GoogleBot
        \\Disallow: /private/
        \\
    );
    defer robots3.deinit(allocator);
    try std.testing.expect(robots3.isAllowed("/private/") == false);
}

test "Robots: isAllowed - merged rules for same agent" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "Googlebot",
        \\User-agent: Googlebot
        \\Disallow: /admin/
        \\
        \\User-agent: Googlebot
        \\Disallow: /private/
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expect(robots.isAllowed("/admin/page") == false);
    try std.testing.expect(robots.isAllowed("/private/page") == false);
    try std.testing.expect(robots.isAllowed("/public/page") == true);
}

test "Robots: isAllowed - wildcards in patterns" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "Bot",
        \\User-agent: Bot
        \\Disallow: /*.php$
        \\Allow: /index.php$
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expect(robots.isAllowed("/frame.php") == false);
    try std.testing.expect(robots.isAllowed("/index.php") == true);
    try std.testing.expect(robots.isAllowed("/frame.php?param=1") == true);
    try std.testing.expect(robots.isAllowed("/frame.html") == true);
}

test "Robots: isAllowed - empty disallow allows everything" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "Bot",
        \\User-agent: Bot
        \\Disallow:
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expect(robots.isAllowed("/anything") == true);
    try std.testing.expect(robots.isAllowed("/") == true);
}

test "Robots: isAllowed - no rules" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "Bot", "");
    defer robots.deinit(allocator);

    try std.testing.expect(robots.isAllowed("/anything") == true);
}

test "Robots: isAllowed - disallow all" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "Bot",
        \\User-agent: Bot
        \\Disallow: /
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expect(robots.isAllowed("/") == false);
    try std.testing.expect(robots.isAllowed("/anything") == false);
    try std.testing.expect(robots.isAllowed("/admin/page") == false);
}

test "Robots: isAllowed - multiple user-agents in same entry" {
    const allocator = std.testing.allocator;

    var robots1 = try Robots.fromBytes(allocator, "Googlebot",
        \\User-agent: Googlebot
        \\User-agent: Bingbot
        \\Disallow: /private/
        \\
    );
    defer robots1.deinit(allocator);
    try std.testing.expect(robots1.isAllowed("/private/") == false);

    var robots2 = try Robots.fromBytes(allocator, "Bingbot",
        \\User-agent: Googlebot
        \\User-agent: Bingbot
        \\Disallow: /private/
        \\
    );
    defer robots2.deinit(allocator);
    try std.testing.expect(robots2.isAllowed("/private/") == false);

    var robots3 = try Robots.fromBytes(allocator, "OtherBot",
        \\User-agent: Googlebot
        \\User-agent: Bingbot
        \\Disallow: /private/
        \\
    );
    defer robots3.deinit(allocator);
    try std.testing.expect(robots3.isAllowed("/private/") == true);
}

test "Robots: isAllowed - wildcard fallback" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "UnknownBot",
        \\User-agent: *
        \\Disallow: /admin/
        \\Allow: /admin/public/
        \\
        \\User-agent: Googlebot
        \\Disallow: /private/
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expect(robots.isAllowed("/admin/secret") == false);
    try std.testing.expect(robots.isAllowed("/admin/public/page") == true);
    try std.testing.expect(robots.isAllowed("/private/") == true);
}

test "Robots: isAllowed - complex real-world example" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "MyBot",
        \\User-agent: *
        \\Disallow: /cgi-bin/
        \\Disallow: /tmp/
        \\Disallow: /private/
        \\
        \\User-agent: MyBot
        \\Disallow: /admin/
        \\Disallow: /*.pdf$
        \\Allow: /public/*.pdf$
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expect(robots.isAllowed("/") == true);
    try std.testing.expect(robots.isAllowed("/admin/dashboard") == false);
    try std.testing.expect(robots.isAllowed("/docs/guide.pdf") == false);
    try std.testing.expect(robots.isAllowed("/public/manual.pdf") == true);
    try std.testing.expect(robots.isAllowed("/frame.html") == true);
    try std.testing.expect(robots.isAllowed("/cgi-bin/script.sh") == true);
}

test "Robots: isAllowed - order doesn't matter + allow wins" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "Bot",
        \\User-agent: Bot
        \\ # WOW!!
        \\Allow: /page
        \\Disallow: /page
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expect(robots.isAllowed("/page") == true);
}

test "Robots: isAllowed - empty file uses wildcard defaults" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "MyBot",
        \\User-agent: * # ABCDEF!!!
        \\Disallow: /admin/
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expect(robots.isAllowed("/admin/") == false);
    try std.testing.expect(robots.isAllowed("/public/") == true);
}
test "Robots: isAllowed - wildcard entry with multiple user-agents including specific" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "Googlebot",
        \\User-agent: *
        \\User-agent: Googlebot
        \\Disallow: /shared/
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expect(robots.isAllowed("/shared/") == false);
    try std.testing.expect(robots.isAllowed("/other/") == true);

    var robots2 = try Robots.fromBytes(allocator, "Bingbot",
        \\User-agent: *
        \\User-agent: Googlebot
        \\Disallow: /shared/
        \\
    );
    defer robots2.deinit(allocator);

    try std.testing.expect(robots2.isAllowed("/shared/") == false);
}

test "Robots: isAllowed - specific agent appears after wildcard in entry" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "MyBot",
        \\User-agent: *
        \\User-agent: MyBot
        \\User-agent: Bingbot
        \\Disallow: /admin/
        \\Allow: /admin/public/
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expect(robots.isAllowed("/admin/secret") == false);
    try std.testing.expect(robots.isAllowed("/admin/public/page") == true);
}

test "Robots: isAllowed - wildcard should not override specific entry" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "Googlebot",
        \\User-agent: Googlebot
        \\Disallow: /private/
        \\
        \\User-agent: *
        \\User-agent: Googlebot
        \\Disallow: /admin/
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expect(robots.isAllowed("/private/") == false);
    try std.testing.expect(robots.isAllowed("/admin/") == false);
}

test "Robots: isAllowed - Google's real robots.txt" {
    const allocator = std.testing.allocator;

    // Simplified version of google.com/robots.txt
    const google_robots =
        \\User-agent: *
        \\User-agent: Yandex
        \\Disallow: /search
        \\Allow: /search/about
        \\Allow: /search/howsearchworks
        \\Disallow: /imgres
        \\Disallow: /m?
        \\Disallow: /m/
        \\Allow:    /m/finance
        \\Disallow: /maps/
        \\Allow: /maps/$
        \\Allow: /maps/@
        \\Allow: /maps/dir/
        \\Disallow: /shopping?
        \\Allow: /shopping?udm=28$
        \\
        \\User-agent: AdsBot-Google
        \\Disallow: /maps/api/js/
        \\Allow: /maps/api/js
        \\Disallow: /maps/api/staticmap
        \\
        \\User-agent: Yandex
        \\Disallow: /about/careers/applications/jobs/results
        \\
        \\User-agent: facebookexternalhit
        \\User-agent: Twitterbot
        \\Allow: /imgres
        \\Allow: /search
        \\Disallow: /groups
        \\Disallow: /m/
        \\
    ;

    var regular_bot = try Robots.fromBytes(allocator, "Googlebot", google_robots);
    defer regular_bot.deinit(allocator);

    try std.testing.expect(regular_bot.isAllowed("/") == true);
    try std.testing.expect(regular_bot.isAllowed("/search") == false);
    try std.testing.expect(regular_bot.isAllowed("/search/about") == true);
    try std.testing.expect(regular_bot.isAllowed("/search/howsearchworks") == true);
    try std.testing.expect(regular_bot.isAllowed("/imgres") == false);
    try std.testing.expect(regular_bot.isAllowed("/m/finance") == true);
    try std.testing.expect(regular_bot.isAllowed("/m/other") == false);
    try std.testing.expect(regular_bot.isAllowed("/maps/") == true);
    try std.testing.expect(regular_bot.isAllowed("/maps/@") == true);
    try std.testing.expect(regular_bot.isAllowed("/shopping?udm=28") == true);
    try std.testing.expect(regular_bot.isAllowed("/shopping?udm=28&extra") == false);

    var adsbot = try Robots.fromBytes(allocator, "AdsBot-Google", google_robots);
    defer adsbot.deinit(allocator);

    try std.testing.expect(adsbot.isAllowed("/maps/api/js") == true);
    try std.testing.expect(adsbot.isAllowed("/maps/api/js/") == false);
    try std.testing.expect(adsbot.isAllowed("/maps/api/staticmap") == false);

    var twitterbot = try Robots.fromBytes(allocator, "Twitterbot", google_robots);
    defer twitterbot.deinit(allocator);

    try std.testing.expect(twitterbot.isAllowed("/imgres") == true);
    try std.testing.expect(twitterbot.isAllowed("/search") == true);
    try std.testing.expect(twitterbot.isAllowed("/groups") == false);
    try std.testing.expect(twitterbot.isAllowed("/m/") == false);
}

test "Robots: user-agent after rules starts new entry" {
    const allocator = std.testing.allocator;

    const file =
        \\User-agent: Bot1
        \\User-agent: Bot2
        \\Disallow: /admin/
        \\Allow: /public/
        \\User-agent: Bot3
        \\Disallow: /private/
        \\
    ;

    var robots1 = try Robots.fromBytes(allocator, "Bot1", file);
    defer robots1.deinit(allocator);
    try std.testing.expect(robots1.isAllowed("/admin/") == false);
    try std.testing.expect(robots1.isAllowed("/public/") == true);
    try std.testing.expect(robots1.isAllowed("/private/") == true);

    var robots2 = try Robots.fromBytes(allocator, "Bot2", file);
    defer robots2.deinit(allocator);
    try std.testing.expect(robots2.isAllowed("/admin/") == false);
    try std.testing.expect(robots2.isAllowed("/public/") == true);
    try std.testing.expect(robots2.isAllowed("/private/") == true);

    var robots3 = try Robots.fromBytes(allocator, "Bot3", file);
    defer robots3.deinit(allocator);
    try std.testing.expect(robots3.isAllowed("/admin/") == true);
    try std.testing.expect(robots3.isAllowed("/public/") == true);
    try std.testing.expect(robots3.isAllowed("/private/") == false);
}

test "Robots: wildcard after another agent in the same entry" {
    const allocator = std.testing.allocator;

    const file =
        \\User-agent: OtherBot
        \\User-agent: *
        \\Disallow: /w/
        \\
    ;

    var robots = try Robots.fromBytes(allocator, "MyBot", file);
    defer robots.deinit(allocator);
    try std.testing.expect(robots.isAllowed("/w/index.php") == false);
    try std.testing.expect(robots.isAllowed("/wiki/page") == true);

    var other = try Robots.fromBytes(allocator, "OtherBot", file);
    defer other.deinit(allocator);
    try std.testing.expect(other.isAllowed("/w/index.php") == false);
}

test "Robots: unknown directive doesn't end an entry" {
    const allocator = std.testing.allocator;

    // Shape of wikipedia.org/robots.txt: an agent with only a Crawl-delay,
    // then the wildcard group. Like Google's parser, the two agents form one
    // entry, so the wildcard rules still apply.
    var robots = try Robots.fromBytes(allocator, "MyBot",
        \\User-agent: WebReaper
        \\Disallow: /
        \\User-agent: SemrushBot
        \\Crawl-delay: 5
        \\
        \\User-agent: *
        \\Allow: /w/load.php?
        \\Disallow: /w/
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expect(robots.isAllowed("/w/index.php?title=X") == false);
    try std.testing.expect(robots.isAllowed("/w/load.php?modules=site") == true);
    try std.testing.expect(robots.isAllowed("/w/load.php") == false);
    try std.testing.expect(robots.isAllowed("/wiki/Main_Page") == true);
}

test "Robots: blank lines don't end entries" {
    const allocator = std.testing.allocator;

    const file =
        \\User-agent: MyBot
        \\Disallow: /admin/
        \\
        \\
        \\Allow: /public/
        \\
    ;

    var robots = try Robots.fromBytes(allocator, "MyBot", file);
    defer robots.deinit(allocator);

    try std.testing.expect(robots.isAllowed("/admin/") == false);
    try std.testing.expect(robots.isAllowed("/public/") == true);
}

test "Robots: content-signal captured and gating unaffected" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "MyBot",
        \\User-agent: *
        \\Content-Signal: ai-train=no, search=yes, ai-input=yes
        \\Disallow: /private/
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expectEqual(3, robots.content_signals.len);
    try std.testing.expectEqualStrings("ai-train", robots.content_signals[0].name);
    try std.testing.expectEqualStrings("no", robots.content_signals[0].value);
    try std.testing.expectEqualStrings("search", robots.content_signals[1].name);
    try std.testing.expectEqualStrings("yes", robots.content_signals[1].value);
    try std.testing.expectEqualStrings("ai-input", robots.content_signals[2].name);

    // The whole point: Content-Signal is advisory metadata, it must not move
    // the crawl gate. Disallow/Allow still decide isAllowed.
    try std.testing.expect(robots.isAllowed("/private/page") == false);
    try std.testing.expect(robots.isAllowed("/public/page") == true);
}

test "Robots: content-signal mixed casing is normalized" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "MyBot",
        \\User-agent: *
        \\Content-Signal: AI-Train=NO
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expectEqual(1, robots.content_signals.len);
    try std.testing.expectEqualStrings("ai-train", robots.content_signals[0].name);
    try std.testing.expectEqualStrings("no", robots.content_signals[0].value);
}

test "Robots: content-signal absent yields empty list" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "MyBot",
        \\User-agent: *
        \\Disallow: /admin/
        \\
    );
    defer robots.deinit(allocator);

    try std.testing.expectEqual(0, robots.content_signals.len);
    try std.testing.expect(robots.isAllowed("/admin/") == false);
}

test "Robots: empty directive" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "LightPanda",
        \\User-agent: LightPanda
        \\Disallow:
        \\
        \\User-agent: *
        \\Disallow: /
    );
    defer robots.deinit(allocator);
    try std.testing.expectEqual(true, robots.isAllowed("/"));
    try std.testing.expectEqual(true, robots.isAllowed("/admin/"));
}

test "Robots: user-agent prefix" {
    const allocator = std.testing.allocator;

    var robots = try Robots.fromBytes(allocator, "LightPanda/1.0",
        \\User-agent: LightPanda
        \\Disallow: /
    );
    defer robots.deinit(allocator);
    try std.testing.expectEqual(false, robots.isAllowed("/"));
    try std.testing.expectEqual(false, robots.isAllowed("/admin/"));
}

test "Robots: content-signal prefers specific user-agent over wildcard" {
    const allocator = std.testing.allocator;

    const file =
        \\User-agent: *
        \\Content-Signal: ai-train=yes
        \\
        \\User-agent: MyBot
        \\Content-Signal: ai-train=no
        \\
    ;

    var mine = try Robots.fromBytes(allocator, "MyBot", file);
    defer mine.deinit(allocator);
    try std.testing.expectEqual(1, mine.content_signals.len);
    try std.testing.expectEqualStrings("no", mine.content_signals[0].value);

    var other = try Robots.fromBytes(allocator, "OtherBot", file);
    defer other.deinit(allocator);
    try std.testing.expectEqual(1, other.content_signals.len);
    try std.testing.expectEqualStrings("yes", other.content_signals[0].value);
}

test "Robots: RobotStore.getContentSignals round-trips" {
    const allocator = std.testing.allocator;

    var store = RobotStore.init(allocator, 1000);
    defer store.deinit();

    const robots = try store.robotsFromBytes("MyBot",
        \\User-agent: *
        \\Content-Signal: ai-train=no
        \\
    );
    try store.put("https://example.com/robots.txt", robots);

    const signals = (try store.getContentSignals(allocator, "https://example.com/robots.txt")).?;
    defer {
        for (signals) |signal| {
            allocator.free(signal.name);
            allocator.free(signal.value);
        }
        allocator.free(signals);
    }
    try std.testing.expectEqual(1, signals.len);
    try std.testing.expectEqualStrings("ai-train", signals[0].name);
    try std.testing.expectEqualStrings("no", signals[0].value);

    // Unknown host has no stored robots.
    try std.testing.expectEqual(null, try store.getContentSignals(allocator, "https://other.com/robots.txt"));
}

test "Robots: RobotStore drops expired entries" {
    const allocator = std.testing.allocator;

    var store = RobotStore.init(allocator, 1000);
    defer store.deinit();

    const url = "https://example.com/robots.txt";
    const robots = try store.robotsFromBytes("MyBot",
        \\User-agent: *
        \\Disallow: /private
        \\
    );
    try store.put(url, robots);
    try std.testing.expectEqual(.blocked, store.checkPath(url, "/private").?);

    store.map.get(url).?.expires_at = lp.datetime.timestamp(.real) - 1;
    try std.testing.expectEqual(null, store.checkPath(url, "/private"));

    // The refetch's result replaces it.
    try store.putAllowed(url);
    try std.testing.expectEqual(.allowed, store.checkPath(url, "/private").?);
}

fn testMatch(pattern: []const u8, path: []const u8) bool {
    comptime if (!lp.IS_TEST) unreachable;

    return matchPattern(CompiledPattern.compile(pattern), path);
}
