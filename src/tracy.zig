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

// Thin wrapper over Tracy's C ABI (TracyC.h), matching the pattern the Zig
// compiler itself uses for its own tracy.zig. build.zig always compiles
// TracyClient.cpp; whether these calls do anything depends on `enable`,
// which mirrors -Dtracy. When disabled, Tracy's own headers (and this
// wrapper's fallback Ctx below) make every call a no-op, so call sites
// don't need their own `if (enable)` guards.
const build_config = @import("build_config");

pub const enable = build_config.enable_tracy;

const ___tracy_source_location_data = extern struct {
    name: ?[*:0]const u8,
    function: [*:0]const u8,
    file: [*:0]const u8,
    line: u32,
    color: u32,
};

const ___tracy_c_zone_context = extern struct {
    id: u32,
    active: c_int,

    pub inline fn end(self: @This()) void {
        ___tracy_emit_zone_end(self);
    }

    pub inline fn setValue(self: @This(), value: u64) void {
        ___tracy_emit_zone_value(self, value);
    }

    pub inline fn addText(self: @This(), text: []const u8) void {
        ___tracy_emit_zone_text(self, text.ptr, text.len);
    }
};

extern fn ___tracy_emit_zone_begin(srcloc: *const ___tracy_source_location_data, active: c_int) ___tracy_c_zone_context;
extern fn ___tracy_emit_zone_end(ctx: ___tracy_c_zone_context) void;
extern fn ___tracy_emit_zone_text(ctx: ___tracy_c_zone_context, txt: [*]const u8, size: usize) void;
extern fn ___tracy_emit_zone_value(ctx: ___tracy_c_zone_context, value: u64) void;

pub const Ctx = if (enable) ___tracy_c_zone_context else struct {
    pub inline fn end(_: @This()) void {}
    pub inline fn setValue(_: @This(), _: u64) void {}
    pub inline fn addText(_: @This(), _: []const u8) void {}
};

const std = @import("std");

// Starts a zone named after the call site's function. `defer zone.end();`
// at the top of whatever scope you want on the timeline.
pub inline fn trace(comptime src: std.builtin.SourceLocation) Ctx {
    if (!enable) return .{};

    return ___tracy_emit_zone_begin(&.{
        .name = null,
        .function = src.fn_name.ptr,
        .file = src.file.ptr,
        .line = src.line,
        .color = 0,
    }, 1);
}

// Same as `trace`, but labeled with `name` instead of the function name —
// for a zone that recurs under one call site but means different things
// each time (e.g. per-cache-kind or per-query-name).
pub inline fn traceNamed(comptime src: std.builtin.SourceLocation, comptime name: [:0]const u8) Ctx {
    if (!enable) return .{};

    return ___tracy_emit_zone_begin(&.{
        .name = name.ptr,
        .function = src.fn_name.ptr,
        .file = src.file.ptr,
        .line = src.line,
        .color = 0,
    }, 1);
}

extern fn ___tracy_set_thread_name(name: [*:0]const u8) void;

// Names the calling thread's row in Tracy (and the OS thread, truncated to 15
// bytes). Tracy copies `name`, so it only has to outlive the call.
pub inline fn setThreadName(name: [:0]const u8) void {
    if (!enable) return;

    ___tracy_set_thread_name(name.ptr);
}

extern fn ___tracy_emit_message(txt: [*]const u8, size: usize, callstack: c_int) void;

// A timestamped point marker, not a zone: no begin/end pairing.
pub inline fn message(text: []const u8) void {
    if (!enable) return;

    ___tracy_emit_message(text.ptr, text.len, 0);
}

test "tracy: a zone begins and ends without crashing" {
    const zone = trace(@src());
    zone.setValue(1);
    zone.addText("test");
    zone.end();
}

test "tracy: a message doesn't crash" {
    message("test message");
}
