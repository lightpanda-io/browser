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
const js = @import("js.zig");
const v8 = js.v8;

const Platform = @This();
handle: *v8.Platform,

pub const Options = struct {
    v8_flags: ?[]const u8 = null,
    gc_auto_min_mb: ?u16 = null,
    maglev_invocation_count: ?u16 = null,
    // BCP 47 tag; becomes ICU's default locale (Intl, toLocaleString).
    locale: ?[:0]const u8 = null,
    // IANA id; becomes ICU's default time zone. Null keeps the host zone.
    timezone: ?[:0]const u8 = null,
};

/// ICU reads TZ lazily on first use, so it must be set here, before
/// InitializeICU and before the platform starts its thread pool (setenv is not
/// safe once other threads may call getenv). The locale goes to ICU directly:
/// a BCP 47 tag in LC_ALL is not a POSIX locale, so it broke setlocale for the
/// rest of the process and for every child. ICU canonicalizes the tag itself,
/// script subtag included.
pub fn init(opts: Options) !Platform {
    if (opts.gc_auto_min_mb) |mb| {
        // Only the flag makes this a floor for the limit V8 recomputes after
        // each full GC; ResourceConstraints sets the initial limit only.
        var buf: [48]u8 = undefined;
        const flag = std.fmt.bufPrint(&buf, "--initial-old-space-size={d}", .{mb}) catch unreachable;
        v8.v8__V8__SetFlagsFromString(flag.ptr, flag.len);
    }

    if (opts.maglev_invocation_count) |count| {
        var buf: [48]u8 = undefined;
        const flag = std.fmt.bufPrint(&buf, "--invocation-count-for-maglev={d}", .{count}) catch unreachable;
        v8.v8__V8__SetFlagsFromString(flag.ptr, flag.len);
    }

    // After our own flags, so they can be overridden.
    if (opts.v8_flags) |flags| {
        v8.v8__V8__SetFlagsFromString(flags.ptr, flags.len);
    }

    if (opts.timezone) |id| {
        _ = setenv("TZ", id, 1);
    }

    if (v8.v8__V8__InitializeICU() == false) {
        return error.FailedToInitializeICU;
    }
    if (opts.locale) |tag| {
        if (!v8.v8__V8__SetDefaultLocale(tag)) return error.InvalidLocale;
    }
    // 0 - threadpool size, 0 == let v8 decide
    // 1 - idle_task_support, 1 == enabled
    const handle = v8.v8__Platform__NewDefaultPlatform(0, 1).?;
    v8.v8__V8__InitializePlatform(handle);
    v8.v8__V8__Initialize();
    return .{ .handle = handle };
}

/// Date's clock only; V8's monotonic clock stays real.
pub fn setClockOffsetMillis(self: Platform, offset_ms: f64) void {
    v8.v8__Platform__SetClockOffsetMillis(self.handle, offset_ms);
}

pub fn deinit(self: Platform) void {
    _ = v8.v8__V8__Dispose();
    v8.v8__V8__DisposePlatform();
    v8.v8__Platform__DELETE(self.handle);
}

pub fn setDefaultTimeZone(id: [:0]const u8) error{UnknownTimeZone}!void {
    if (!v8.v8__V8__SetDefaultTimeZone(id)) {
        return error.UnknownTimeZone;
    }
}

extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, override: c_int) c_int;
