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

const js = @import("../js/js.zig");
const Factory = @import("../Factory.zig");
const Mime = @import("../Mime.zig");

const Event = @import("Event.zig");
const EventTarget = @import("EventTarget.zig");
const EventCounts = @import("EventCounts.zig");
const PerformanceObserver = @import("PerformanceObserver.zig");

const Execution = js.Execution;
const Allocator = std.mem.Allocator;

// https://w3c.github.io/resource-timing/#dfn-resource-timing-buffer-size-limit
const DEFAULT_RESOURCE_BUFFER_SIZE = 250;

const BUFFER_FULL = "resourcetimingbufferfull";

pub fn registerTypes() []const type {
    return &.{ Performance, Entry, Mark, Measure, ResourceTiming, NavigationTiming, PaintTiming, PerformanceTiming, PerformanceNavigation };
}

const Performance = @This();

pub const Proto = EventTarget;

_proto: *EventTarget,
_time_origin: u64,
// Wall-clock (Unix epoch) microseconds at the same moment, exposed as timeOrigin.
_time_origin_unix: u64,
_arena: Allocator,
_factory: *Factory,
// Marks and measures. Kept in startTime order (see insertOrdered), as the
// getters must return them.
_entries: std.ArrayList(*Entry) = .empty,
// resources has its own cap, so it's split from entries (it's also potentially
// polled more)
_resources: std.ArrayList(*Entry) = .empty,
// Entries that arrive while the buffer is full. Get copied into _resources
// if a handler makes room.
_secondary_resources: std.ArrayList(*Entry) = .empty,
_timing: PerformanceTiming = .{},
_navigation: PerformanceNavigation = .{},
// This document's PerformanceNavigationTiming, also in _entries. Null until
// the document's response arrives, and for about:blank, srcdoc and blob:.
_navigation_timing: ?*NavigationTiming = null,
// Set by the Frame before it fetches the document.
_navigation_type: NavigationTiming.Type = .navigate,
_paint_reported: bool = false,
_event_counts: EventCounts = .{},
_resource_buffer_size: u32 = DEFAULT_RESOURCE_BUFFER_SIZE,
_buffer_full_pending: bool = false,

/// The owner's main world, where tasks are scheduled and events fire.
_exec: js.ExecutionHandle = undefined,

// PerformanceObserver infrastructure. Lives here (rather than on the owning
// Frame/WorkerGlobalScope) so that both contexts get observers for free.
_observers: std.ArrayList(*PerformanceObserver) = .empty,
_delivery_scheduled: bool = false,
_delivering: bool = false,

/// Get high-resolution timestamp in microseconds, rounded to 5μs increments
/// to match browser behavior (prevents fingerprinting)
pub fn highResTimestamp() u64 {
    return roundMicros(lp.datetime.microTimestamp(.boot));
}

// Round to nearest 5 microseconds (like Firefox default)
fn roundMicros(micros: u64) u64 {
    return @divTrunc(micros + 2, 5) * 5;
}

pub fn init(factory: *Factory, arena: Allocator) !*Performance {
    return factory.eventTarget(Performance{
        ._proto = undefined,
        ._arena = arena,
        ._factory = factory,
        ._time_origin = highResTimestamp(),
        ._time_origin_unix = roundMicros(lp.datetime.microTimestamp(.real)),
    });
}

pub fn attach(self: *Performance, ctx: *js.Context) void {
    self._exec = ctx.execution.handle();
}

pub fn asEventTarget(self: *Performance) *EventTarget {
    return self._proto;
}

pub fn getTiming(self: *Performance) *PerformanceTiming {
    return &self._timing;
}

pub fn now(self: *const Performance) f64 {
    const current = highResTimestamp();
    const elapsed = current - self._time_origin;
    // Return as milliseconds with microsecond precision
    return @as(f64, @floatFromInt(elapsed)) / 1000.0;
}

fn getTimeOrigin(self: *const Performance) f64 {
    // Return as milliseconds
    return @as(f64, @floatFromInt(self._time_origin_unix)) / 1000.0;
}

fn getNavigation(self: *Performance) *PerformanceNavigation {
    return &self._navigation;
}

fn getEventCounts(self: *Performance) *EventCounts {
    return &self._event_counts;
}

pub fn mark(
    self: *Performance,
    name: []const u8,
    options: ?Mark.Options,
    exec: *const Execution,
) !*Mark {
    const m = try Mark.init(name, options, exec);
    try self.insertOrdered(&self._entries, m._proto);
    try self.notifyObservers(m._proto);
    return m;
}

const MeasureOptionsOrStartMark = union(enum) {
    measure_options: Measure.Options,
    start_mark: []const u8,
};

pub fn measure(
    self: *Performance,
    name: []const u8,
    start_or_options: ?MeasureOptionsOrStartMark,
    end_mark: ?[]const u8,
    exec: *const Execution,
) !*Measure {
    const options: ?Measure.Options, const start_mark: ?[]const u8 = if (start_or_options) |v| switch (v) {
        .measure_options => |o| .{ o, null },
        .start_mark => |m| .{ null, m },
    } else .{ null, null };

    if (options) |o| {
        if (o.start != null or o.end != null or o.duration != null or o.detail != null) {
            if (end_mark != null) {
                return error.TypeError;
            }
            if (o.start == null and o.end == null) {
                return error.TypeError;
            }
            if (o.start != null and o.end != null and o.duration != null) {
                return error.TypeError;
            }
        }
    }

    const end_time = blk: {
        if (end_mark) |m| {
            break :blk try self.convertMark(.{ .mark = m }, exec);
        }
        if (options) |o| {
            if (o.end) |e| {
                break :blk try self.convertMark(e, exec);
            }
            if (o.start) |st| if (o.duration) |d| {
                break :blk try self.convertMark(st, exec) + d;
            };
        }
        break :blk self.now();
    };

    const start_time = blk: {
        if (options) |o| {
            if (o.start) |st| {
                break :blk try self.convertMark(st, exec);
            }
            if (o.duration) |d| if (o.end) |e| {
                break :blk try self.convertMark(e, exec) - d;
            };
        }
        if (start_mark) |m| {
            break :blk try self.convertMark(.{ .mark = m }, exec);
        }
        break :blk 0.0;
    };

    const detail = if (options) |o| o.detail else null;
    const m = try Measure.init(name, detail, start_time, end_time, exec);
    try self.insertOrdered(&self._entries, m._proto);
    try self.notifyObservers(m._proto);
    return m;
}

fn convertMark(self: *const Performance, mark_or_timestamp: Measure.Options.TimestampOrMark, exec: *const Execution) !f64 {
    const name = switch (mark_or_timestamp) {
        .timestamp => |t| return nonNegative(t),
        .mark => |n| n,
    };

    // The most recent mark of that name. Marks come first, like Chrome: only
    // a worker can have one named after a timing attribute.
    var i = self._entries.items.len;
    while (i > 0) {
        i -= 1;
        const entry = self._entries.items[i];
        if (entry._type == .mark and std.mem.eql(u8, entry._name, name)) {
            return entry._start_time;
        }
    }

    const attribute = std.meta.stringToEnum(PerformanceTiming.Attribute, name) orelse {
        return error.SyntaxError;
    };
    if (exec.js.global != .frame) {
        return error.TypeError;
    }
    if (attribute == .navigationStart) {
        return 0;
    }
    const end_time = self._timing.value(attribute);
    if (end_time == 0) {
        return error.InvalidAccessError;
    }
    return end_time - self._timing.value(.navigationStart);
}

fn nonNegative(timestamp: f64) !f64 {
    if (timestamp < 0.0) {
        return error.TypeError;
    }
    return timestamp;
}

// A detail is structured-cloned into the entry; null stays null.
fn cloneDetail(maybe_detail: ?js.Value) !?js.Value.Global {
    const detail = maybe_detail orelse return null;
    if (detail.isNullOrUndefined()) {
        return null;
    }
    const clone = try detail.structuredClone();
    return try clone.persist();
}

fn clearMarks(self: *Performance, mark_name: ?[]const u8) void {
    var i: usize = 0;
    while (i < self._entries.items.len) {
        const entry = self._entries.items[i];
        if (entry._type == .mark and (mark_name == null or std.mem.eql(u8, entry._name, mark_name.?))) {
            _ = self._entries.orderedRemove(i);
        } else {
            i += 1;
        }
    }
}

fn clearMeasures(self: *Performance, measure_name: ?[]const u8) void {
    var i: usize = 0;
    while (i < self._entries.items.len) {
        const entry = self._entries.items[i];
        if (entry._type == .measure and (measure_name == null or std.mem.eql(u8, entry._name, measure_name.?))) {
            _ = self._entries.orderedRemove(i);
        } else {
            i += 1;
        }
    }
}

fn setResourceTimingBufferSize(self: *Performance, max_size: u32) void {
    self._resource_buffer_size = max_size;
}

fn clearResourceTimings(self: *Performance) void {
    self._resources.clearRetainingCapacity();
}

// All times are microseconds
pub const ResourceInfo = struct {
    name: []const u8,
    initiator: []const u8, // static string
    protocol: []const u8, // static string
    start: u64,
    redirect_start: u64, // 0 when the fetch wasn't redirected.
    redirect_end: u64,
    fetch_start: u64,
    dns_start: u64,
    dns_end: u64,
    connect_start: u64,
    connect_end: u64,
    secure_start: u64, // 0 unless the final hop was https.
    request_start: u64,
    response_start: u64,
    response_end: u64,
    transfer_size: u64,
    encoded_body_size: u64,
    decoded_body_size: u64,
    status: u16,
    content_type: []const u8, // unsafe to reference past the function call
    content_encoding: []const u8, // unsafe to reference past the function call
    from_cache: bool,
    redirect_count: u16 = 0,
    // Every response in the chain was same-origin or carried a matching
    // Timing-Allow-Origin.
    timing_allow: bool,
};

pub fn addResource(self: *Performance, info: ResourceInfo) !void {
    var buffer: ?*std.ArrayList(*Entry) = &self._resources;
    if (self._buffer_full_pending or self.canAddResource() == false) {
        try self.scheduleBufferFull();
        buffer = if (self._buffer_full_pending) &self._secondary_resources else null;
        if (buffer == null and self.hasObserverFor(.resource) == false) {
            // There's no listener, so nothing can copy from our secondary, so
            // we just drop it
            return;
        }
    }

    const entry, const resource = try self.resourceTimingValues(info);
    const rt = try self._factory.chained(.{ entry, resource });
    rt._proto._type = .{ .resource = rt };
    // Observers see every entry; only the buffer has a cap.
    try self.notifyObservers(rt._proto);
    if (buffer) |b| {
        try self.insertOrdered(b, rt._proto);
    }
}

// The document's own fetch. Its startTime is the time origin, and it only
// gets a duration once the load event ends (see markNavigation).
pub fn addNavigation(self: *Performance, info: ResourceInfo) !void {
    if (self._navigation_timing != null) {
        return;
    }
    var entry, var resource = try self.resourceTimingValues(info);
    entry._start_time = 0;
    entry._duration = 0;
    resource._initiator_type = "navigation";
    // The final hop's start, even when the redirects are hidden.
    resource._fetch_start = self.relative(info.fetch_start);
    const nt = try self._factory.chained(.{
        entry,
        resource,
        NavigationTiming{
            ._proto = undefined,
            ._type = self._navigation_type,
            ._redirect_count = info.redirect_count,
        },
    });
    const rt = nt._proto;
    rt._type = .{ .navigation = nt };
    rt._proto._type = .{ .navigation = rt };
    self._navigation_timing = nt;
    try self.insertOrdered(&self._entries, rt._proto);
    try self.notifyObservers(rt._proto);
}

pub const NavigationPhase = enum {
    dom_interactive,
    dom_content_loaded_event_start,
    dom_content_loaded_event_end,
    dom_complete,
    load_event_start,
    load_event_end,
};

// Stamps a document lifecycle step on the navigation entry. Only the first
// time counts: document.open() can run these steps again.
pub fn markNavigation(self: *Performance, comptime phase: NavigationPhase) void {
    const nt = self._navigation_timing orelse return;
    const field = &@field(nt, "_" ++ @tagName(phase));
    if (field.* != 0) {
        return;
    }
    field.* = self.now();
    if (phase == .load_event_end) {
        nt._proto._proto._duration = field.*;
    }
}

// Nothing is painted, so the Frame picks the moment. Scripts read these entries
// to know whether the page is on screen, and some hide it when there are none.
// Only the first time counts: document.open() can run the load steps again.
pub fn addPaint(self: *Performance) !void {
    if (self._paint_reported) {
        return;
    }
    self._paint_reported = true;

    const time = self.now();
    for ([_][]const u8{ "first-paint", "first-contentful-paint" }) |name| {
        const pt = try self._factory.chained(.{
            Entry{
                ._start_time = time,
                ._name = name,
                ._type = undefined,
            },
            PaintTiming{ ._proto = undefined },
        });
        pt._proto._type = .{ .paint = pt };
        try self.insertOrdered(&self._entries, pt._proto);
        try self.notifyObservers(pt._proto);
    }
}

fn resourceTimingValues(self: *const Performance, info: ResourceInfo) !struct { Entry, ResourceTiming } {
    const allow = info.timing_allow;
    const redirected = allow and info.redirect_start != 0; // redirects only show with a TAO

    const start_time = self.relative(info.start);
    const response_end = self.relative(info.response_end);

    return .{
        Entry{
            ._start_time = start_time,
            ._duration = @max(response_end - start_time, 0),
            ._name = try self._arena.dupe(u8, info.name),
            ._type = undefined,
        },
        ResourceTiming{
            ._proto = undefined,
            ._initiator_type = info.initiator,
            ._next_hop_protocol = if (allow) info.protocol else "",
            ._delivery_type = if (allow and info.from_cache) "cache" else "",
            ._redirect_start = if (redirected) start_time else 0,
            ._redirect_end = if (redirected) self.relative(info.redirect_end) else 0,
            ._fetch_start = if (redirected) self.relative(info.fetch_start) else start_time,
            ._domain_lookup_start = self.gated(allow, info.dns_start),
            ._domain_lookup_end = self.gated(allow, info.dns_end),
            ._connect_start = self.gated(allow, info.connect_start),
            ._connect_end = self.gated(allow, info.connect_end),
            ._secure_connection_start = self.gated(allow, info.secure_start),
            ._request_start = self.gated(allow, info.request_start),
            ._response_start = self.gated(allow, info.response_start),
            ._response_end = response_end,
            ._transfer_size = if (allow) info.transfer_size else 0,
            ._encoded_body_size = if (allow) info.encoded_body_size else 0,
            ._decoded_body_size = if (allow) info.decoded_body_size else 0,
            ._response_status = if (allow) info.status else 0,
            ._content_type = if (allow) minimizeMimeType(info.content_type) else "",
            ._content_encoding = if (allow) contentEncoding(info.content_encoding) else "",
        },
    };
}

fn canAddResource(self: *const Performance) bool {
    return self._resources.items.len < self._resource_buffer_size;
}

fn gated(self: *const Performance, allow: bool, micros: u64) f64 {
    return if (allow) self.relative(micros) else 0;
}

// https://mimesniff.spec.whatwg.org/#minimize-a-supported-mime-type
fn minimizeMimeType(header: []const u8) []const u8 {
    var buf: [255]u8 = undefined;
    const raw = std.mem.trim(u8, header[0 .. std.mem.findScalar(u8, header, ';') orelse header.len], " \t");
    if (raw.len > buf.len) {
        return "";
    }
    const essence = std.ascii.lowerString(&buf, raw);
    if (Mime.isJavaScriptEssence(essence)) {
        return "text/javascript";
    }
    if (std.mem.eql(u8, essence, "application/json") or std.mem.eql(u8, essence, "text/json") or std.mem.endsWith(u8, essence, "+json")) {
        return "application/json";
    }
    if (std.mem.eql(u8, essence, "image/svg+xml")) {
        return "image/svg+xml";
    }
    if (std.mem.eql(u8, essence, "application/xml") or std.mem.eql(u8, essence, "text/xml") or std.mem.endsWith(u8, essence, "+xml")) {
        return "application/xml";
    }
    if (supported_mime_types.getIndex(essence)) |i| {
        return supported_mime_types.keys()[i];
    }
    return "";
}

// What a browser renders or decodes, beyond the JS/JSON/XML families
// handled above.
const supported_mime_types = std.StaticStringMap(void).initComptime(.{
    .{ "text/html", {} },
    .{ "text/plain", {} },
    .{ "text/css", {} },
    .{ "text/csv", {} },
    .{ "text/vtt", {} },
    .{ "application/pdf", {} },
    .{ "application/octet-stream", {} },
    .{ "image/png", {} },
    .{ "image/apng", {} },
    .{ "image/jpeg", {} },
    .{ "image/jpg", {} },
    .{ "image/pjpeg", {} },
    .{ "image/gif", {} },
    .{ "image/webp", {} },
    .{ "image/avif", {} },
    .{ "image/bmp", {} },
    .{ "image/x-icon", {} },
    .{ "image/vnd.microsoft.icon", {} },
    .{ "font/woff", {} },
    .{ "font/woff2", {} },
    .{ "font/ttf", {} },
    .{ "font/otf", {} },
    .{ "audio/mpeg", {} },
    .{ "audio/mp4", {} },
    .{ "audio/ogg", {} },
    .{ "audio/wav", {} },
    .{ "audio/webm", {} },
    .{ "video/mp4", {} },
    .{ "video/webm", {} },
    .{ "video/ogg", {} },
});

// https://w3c.github.io/resource-timing/#dom-performanceresourcetiming-contentencoding
// A single registered coding is named; anything else is "@unknown", more
// than one is "multiple", none is "".
fn contentEncoding(header: []const u8) []const u8 {
    if (header.len == 0) {
        return "";
    }
    if (std.mem.findScalar(u8, header, ',') != null) {
        return "multiple";
    }
    var buf: [8]u8 = undefined;
    const value = std.mem.trim(u8, header, " \t");
    if (value.len > buf.len) {
        return "@unknown";
    }
    return content_encodings.get(std.ascii.lowerString(&buf, value)) orelse "@unknown";
}

const content_encodings = std.StaticStringMap([]const u8).initComptime(.{
    .{ "br", "br" },
    .{ "dcb", "dcb" },
    .{ "dcz", "dcz" },
    .{ "deflate", "deflate" },
    .{ "gzip", "gzip" },
    .{ "zstd", "zstd" },
});

pub fn getEntries(self: *const Performance, exec: *const Execution) ![]const *Entry {
    return mergeOrdered(exec.local_arena, self._entries.items, self._resources.items);
}

pub fn getEntriesByType(self: *const Performance, entry_type: []const u8, exec: *const Execution) ![]const *Entry {
    const kind = Entry.Type.Enum.parse(entry_type) orelse return &.{};
    if (kind == .resource) {
        return self._resources.items;
    }
    return filterEntriesByType(exec.local_arena, self._entries.items, kind);
}

pub fn getEntriesByName(self: *const Performance, name: []const u8, entry_type: ?[]const u8, exec: *const Execution) ![]const *Entry {
    const arena = exec.local_arena;
    if (entry_type) |t| {
        const kind = Entry.Type.Enum.parse(t) orelse return &.{};
        const list = if (kind == .resource) self._resources.items else self._entries.items;
        return filterEntriesByName(arena, list, name, kind);
    }
    return mergeOrdered(
        arena,
        try filterEntriesByName(arena, self._entries.items, name, null),
        try filterEntriesByName(arena, self._resources.items, name, null),
    );
}

// Also used by PerformanceObserver
pub fn filterEntriesByType(arena: Allocator, list: []const *Entry, kind: Entry.Type.Enum) ![]const *Entry {
    var result: std.ArrayList(*Entry) = .empty;
    for (list) |entry| {
        if (entry._type == kind) {
            try result.append(arena, entry);
        }
    }
    return result.items;
}

// Also used by PerformanceObserver
pub fn filterEntriesByName(arena: Allocator, list: []const *Entry, name: []const u8, kind: ?Entry.Type.Enum) ![]const *Entry {
    var result: std.ArrayList(*Entry) = .empty;
    for (list) |entry| {
        if (!std.mem.eql(u8, entry._name, name)) {
            continue;
        }
        if (kind == null or entry._type == kind.?) {
            try result.append(arena, entry);
        }
    }
    return result.items;
}

pub fn registerObserver(self: *Performance, observer: *PerformanceObserver) !void {
    for (self._observers.items) |o| {
        if (o == observer) {
            return;
        }
    }
    return self._observers.append(self._arena, observer);
}

pub fn unregisterObserver(self: *Performance, observer: *PerformanceObserver) void {
    if (self._delivering) {
        return;
    }
    for (self._observers.items, 0..) |o, i| {
        if (o == observer) {
            _ = self._observers.swapRemove(i);
            return;
        }
    }
}

/// Append the entry to every interested observer's queue and schedule async
/// delivery. Does NOT fire the callbacks synchronously — that happens later
/// via the scheduled task.
fn notifyObservers(self: *Performance, entry: *Entry) !void {
    if (self._observers.items.len == 0) {
        return;
    }
    for (self._observers.items) |observer| {
        if (observer.interested(entry)) {
            observer._entries.append(observer._arena, entry) catch |err| {
                lp.log.debug(.frame, "Performance.notifyObservers", .{ .err = err });
            };
        }
    }

    try self.scheduleDelivery();
}

fn hasObserverFor(self: *const Performance, kind: Entry.Type.Enum) bool {
    for (self._observers.items) |observer| {
        if (observer.interestedIn(kind)) {
            return true;
        }
    }
    return false;
}

// The event is queued rather than fired inline: addResource runs from the
// HTTP layer, with no JS on the stack.
fn scheduleBufferFull(self: *Performance) !void {
    const exec = self._exec.get() orelse return;
    if (self._buffer_full_pending) {
        return;
    }
    if (exec.hasDirectListeners(self.asEventTarget(), BUFFER_FULL) == false) {
        return;
    }
    self._buffer_full_pending = true;

    return exec._scheduler.add(
        self,
        struct {
            fn run(_self: *anyopaque) anyerror!?u32 {
                const perf: *Performance = @ptrCast(@alignCast(_self));
                // only reset _after_ the handler runs, so that entries that get
                // added go to the secondary buffer
                defer perf._buffer_full_pending = false;
                try perf.fireBufferFull();
                return null;
            }
        }.run,
        0,
        .{ .name = "Performance.bufferFull" },
    );
}

// https://w3c.github.io/resource-timing/#dfn-fire-a-buffer-full-event
fn fireBufferFull(self: *Performance) !void {
    const secondary = &self._secondary_resources;
    while (secondary.items.len > 0) {
        const excess_before = secondary.items.len;
        if (self.canAddResource() == false) {
            const exec = self._exec.get() orelse return;
            const event = try Event.initTrusted(.wrap(BUFFER_FULL), .{}, exec.page);
            try exec.dispatch(self.asEventTarget(), event, .{
                .context = "Performance.bufferfull",
            });
        }
        {
            // copy the secondary buffers
            var copied: usize = 0;
            while (copied < secondary.items.len and self.canAddResource()) : (copied += 1) {
                try self.insertOrdered(&self._resources, secondary.items[copied]);
            }
            secondary.replaceRangeAssumeCapacity(0, copied, &.{});
        }

        if (secondary.items.len >= excess_before) {
            // The handler didn't make room for any of them, give up
            secondary.clearRetainingCapacity();
            return;
        }
    }
}

pub fn scheduleDelivery(self: *Performance) !void {
    // The observers are notified from a task of the owner, which another frame
    // can outlive while it keeps this object: nothing to notify then.
    const exec = self._exec.get() orelse return;
    if (self._delivery_scheduled) {
        return;
    }
    self._delivery_scheduled = true;

    return exec._scheduler.add(
        self,
        struct {
            fn run(_self: *anyopaque) anyerror!?u32 {
                const perf: *Performance = @ptrCast(@alignCast(_self));
                perf._delivery_scheduled = false;
                perf._delivering = true;

                defer {
                    perf._delivering = false;
                    var observers = &perf._observers;
                    var i: usize = 0;
                    while (i < observers.items.len) {
                        if (observers.items[i]._interests == 0) {
                            // it was disconencted while we ran, dangerous to
                            // remove while running, remove it now.
                            _ = observers.swapRemove(i);
                        } else {
                            i += 1;
                        }
                    }
                }

                var i: usize = 0;
                while (i < perf._observers.items.len) : (i += 1) {
                    const observer = perf._observers.items[i];
                    if (observer.hasRecords()) {
                        observer.dispatch() catch |err| {
                            if (err == error.ExecutionTerminated) {
                                return err;
                            }
                        };
                    }
                }
                return null;
            }
        }.run,
        0,
        .{ .name = "Performance.deliverObservers" },
    );
}

// Entries nearly always arrive in startTime order, so the slot is at (or near)
// the end.
fn insertOrdered(self: *Performance, list: *std.ArrayList(*Entry), entry: *Entry) !void {
    var i = list.items.len;
    while (i > 0 and list.items[i - 1]._start_time > entry._start_time) : (i -= 1) {}
    try list.insert(self._arena, i, entry);
}

// Merge two startTime-ordered lists into one.
fn mergeOrdered(arena: Allocator, a: []const *Entry, b: []const *Entry) ![]const *Entry {
    if (a.len == 0) {
        return b;
    }
    if (b.len == 0) {
        return a;
    }

    var i: usize = 0;
    var j: usize = 0;
    var k: usize = 0;
    const out = try arena.alloc(*Entry, a.len + b.len);
    while (i < a.len and j < b.len) : (k += 1) {
        if (b[j]._start_time < a[i]._start_time) {
            out[k] = b[j];
            j += 1;
        } else {
            out[k] = a[i];
            i += 1;
        }
    }
    @memcpy(out[k .. k + a.len - i], a[i..]);
    k += a.len - i;
    @memcpy(out[k..], b[j..]);
    return out;
}

// Milliseconds since the time origin, rounded like highResTimestamp
fn relative(self: *const Performance, micros: u64) f64 {
    if (micros == 0) {
        return 0;
    }
    const elapsed = micros -| self._time_origin;
    const rounded = @divTrunc(elapsed + 2, 5) * 5;
    return @as(f64, @floatFromInt(rounded)) / 1000.0;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Performance);

    pub const Meta = struct {
        pub const name = "Performance";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const now = bridge.function(Performance.now, .{});
    pub const mark = bridge.function(Performance.mark, .{});
    pub const measure = bridge.function(Performance.measure, .{});
    pub const clearMarks = bridge.function(Performance.clearMarks, .{});
    pub const clearMeasures = bridge.function(Performance.clearMeasures, .{});
    pub const setResourceTimingBufferSize = bridge.function(Performance.setResourceTimingBufferSize, .{});
    pub const clearResourceTimings = bridge.function(Performance.clearResourceTimings, .{});
    pub const getEntries = bridge.function(Performance.getEntries, .{});
    pub const getEntriesByType = bridge.function(Performance.getEntriesByType, .{});
    pub const getEntriesByName = bridge.function(Performance.getEntriesByName, .{});
    pub const timeOrigin = bridge.accessor(Performance.getTimeOrigin, null, .{});
    pub const timing = bridge.accessor(Performance.getTiming, null, .{ .exposed = .window });
    pub const navigation = bridge.accessor(Performance.getNavigation, null, .{ .exposed = .window });
    pub const eventCounts = bridge.accessor(Performance.getEventCounts, null, .{ .exposed = .window });
    pub const onresourcetimingbufferfull = EventTarget.handlerAccessor(Performance, "resourcetimingbufferfull");
};

pub const Entry = struct {
    _duration: f64 = 0.0,
    _type: Type,
    _name: []const u8,
    _start_time: f64 = 0.0,

    pub const Type = union(Enum) {
        element,
        event,
        first_input,
        @"largest-contentful-paint",
        @"layout-shift",
        @"long-animation-frame",
        longtask,
        measure: *Measure,
        navigation: *ResourceTiming,
        paint: *PaintTiming,
        resource: *ResourceTiming,
        taskattribution,
        @"visibility-state",
        mark: *Mark,

        pub const Enum = enum(u8) {
            element = 1, // Changing this affect PerformanceObserver's behavior.
            event = 2,
            first_input = 3,
            @"largest-contentful-paint" = 4,
            @"layout-shift" = 5,
            @"long-animation-frame" = 6,
            longtask = 7,
            measure = 8,
            navigation = 9,
            paint = 10,
            resource = 11,
            taskattribution = 12,
            @"visibility-state" = 13,
            mark = 14,
            // If we ever have types more than 16, we have to update entry
            // table of PerformanceObserver too.

            // The JS entryType string, e.g. "resource"; null for a type we
            // don't know (the getters then return nothing).
            pub fn parse(entry_type: []const u8) ?Enum {
                return std.meta.stringToEnum(Enum, entry_type);
            }
        };
    };

    fn getEntryType(self: *const Entry) []const u8 {
        return switch (self._type) {
            else => |t| @tagName(t),
        };
    }

    pub fn getName(self: *const Entry) []const u8 {
        return self._name;
    }

    pub fn toJSON(self: *const Entry) struct {
        name: []const u8,
        entryType: []const u8,
        startTime: f64,
        duration: f64,
    } {
        return .{
            .name = self._name,
            .entryType = self.getEntryType(),
            .startTime = self._start_time,
            .duration = self._duration,
        };
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Entry);

        pub const Meta = struct {
            pub const name = "PerformanceEntry";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const name = bridge.accessor(Entry.getName, null, .{});
        pub const duration = bridge.fastAccessor("_duration", null);
        pub const entryType = bridge.accessor(Entry.getEntryType, null, .{});
        pub const startTime = bridge.fastAccessor("_start_time", null);
        pub const toJSON = bridge.function(Entry.toJSON, .{});
    };
};

const Mark = struct {
    pub const Proto = Entry;

    _proto: *Entry,
    _detail: ?js.Value.Global,

    const Options = struct {
        detail: ?js.Value = null,
        startTime: ?f64 = null,
    };

    // https://w3c.github.io/user-timing/#the-performancemark-constructor
    // Not in the timeline: performance.mark() adds it.
    pub fn init(name: []const u8, maybe_options: ?Options, exec: *const Execution) !*Mark {
        if (exec.js.global == .frame and std.meta.stringToEnum(PerformanceTiming.Attribute, name) != null) {
            return error.SyntaxError;
        }
        const options = maybe_options orelse Options{};
        const start_time = if (options.startTime) |t| try nonNegative(t) else exec.performance().now();
        const detail = try cloneDetail(options.detail);
        const m = try exec._factory.chained(.{
            Entry{
                ._start_time = start_time,
                ._name = try exec.dupeString(name),
                ._type = undefined,
            },
            Mark{
                ._proto = undefined,
                ._detail = detail,
            },
        });
        m._proto._type = .{ .mark = m };
        return m;
    }

    fn getDetail(self: *const Mark) ?js.Value.Global {
        return self._detail;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Mark);

        pub const Meta = struct {
            pub const name = "PerformanceMark";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const constructor = bridge.constructor(Mark.init, .{});
        pub const detail = bridge.accessor(Mark.getDetail, null, .{});
    };
};

const Measure = struct {
    pub const Proto = Entry;

    _proto: *Entry,
    _detail: ?js.Value.Global,

    const Options = struct {
        detail: ?js.Value = null,
        duration: ?f64 = null,
        end: ?TimestampOrMark,
        start: ?TimestampOrMark,

        const TimestampOrMark = union(enum) {
            timestamp: f64,
            mark: []const u8,
        };
    };

    fn init(
        name: []const u8,
        maybe_detail: ?js.Value,
        start_time: f64,
        end_time: f64,
        exec: *const Execution,
    ) !*Measure {
        const detail = try cloneDetail(maybe_detail);
        const m = try exec._factory.chained(.{
            Entry{
                ._start_time = start_time,
                // Negative when the end is before the start.
                ._duration = end_time - start_time,
                ._name = try exec.dupeString(name),
                ._type = undefined,
            },
            Measure{
                ._proto = undefined,
                ._detail = detail,
            },
        });
        m._proto._type = .{ .measure = m };
        return m;
    }

    fn getDetail(self: *const Measure) ?js.Value.Global {
        return self._detail;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Measure);

        pub const Meta = struct {
            pub const name = "PerformanceMeasure";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const detail = bridge.accessor(Measure.getDetail, null, .{});
    };
};

/// PerformanceResourceTiming — one per fetch the HTTP client completed for
/// this document (or worker).
const ResourceTiming = struct {
    pub const Proto = Entry;

    _proto: *Entry,
    _type: Type = .generic,
    _initiator_type: []const u8,
    _next_hop_protocol: []const u8,
    _delivery_type: []const u8,
    _redirect_start: f64,
    _redirect_end: f64,
    _fetch_start: f64,
    _domain_lookup_start: f64,
    _domain_lookup_end: f64,
    _connect_start: f64,
    _connect_end: f64,
    _secure_connection_start: f64,
    _request_start: f64,
    _response_start: f64,
    _response_end: f64,
    _transfer_size: u64,
    _encoded_body_size: u64,
    _decoded_body_size: u64,
    _response_status: u16,
    _content_type: []const u8,
    _content_encoding: []const u8,

    const Type = union(enum) {
        generic,
        navigation: *NavigationTiming,
    };

    fn getInitiatorType(self: *const ResourceTiming) []const u8 {
        return self._initiator_type;
    }

    fn getNextHopProtocol(self: *const ResourceTiming) []const u8 {
        return self._next_hop_protocol;
    }

    fn getDeliveryType(self: *const ResourceTiming) []const u8 {
        return self._delivery_type;
    }

    fn getWorkerStart(_: *const ResourceTiming) f64 {
        // @ServiceWorker
        return 0;
    }

    fn getFirstInterimResponseStart(_: *const ResourceTiming) f64 {
        // 1xx are consumed by libcurl
        return 0;
    }

    fn getResponseStatus(self: *const ResourceTiming) u16 {
        return self._response_status;
    }

    fn getContentType(self: *const ResourceTiming) []const u8 {
        return self._content_type;
    }

    fn getContentEncoding(self: *const ResourceTiming) []const u8 {
        return self._content_encoding;
    }

    pub fn toJSON(self: *const ResourceTiming) struct {
        name: []const u8,
        entryType: []const u8,
        startTime: f64,
        duration: f64,
        initiatorType: []const u8,
        nextHopProtocol: []const u8,
        deliveryType: []const u8,
        workerStart: f64,
        redirectStart: f64,
        redirectEnd: f64,
        fetchStart: f64,
        domainLookupStart: f64,
        domainLookupEnd: f64,
        connectStart: f64,
        connectEnd: f64,
        secureConnectionStart: f64,
        requestStart: f64,
        responseStart: f64,
        firstInterimResponseStart: f64,
        finalResponseHeadersStart: f64,
        responseEnd: f64,
        transferSize: u64,
        encodedBodySize: u64,
        decodedBodySize: u64,
        responseStatus: u16,
        contentType: []const u8,
        contentEncoding: []const u8,
    } {
        const entry = self._proto;
        return .{
            .name = entry._name,
            .entryType = entry.getEntryType(),
            .startTime = entry._start_time,
            .duration = entry._duration,
            .initiatorType = self._initiator_type,
            .nextHopProtocol = self._next_hop_protocol,
            .deliveryType = self._delivery_type,
            .workerStart = 0,
            .redirectStart = self._redirect_start,
            .redirectEnd = self._redirect_end,
            .fetchStart = self._fetch_start,
            .domainLookupStart = self._domain_lookup_start,
            .domainLookupEnd = self._domain_lookup_end,
            .connectStart = self._connect_start,
            .connectEnd = self._connect_end,
            .secureConnectionStart = self._secure_connection_start,
            .requestStart = self._request_start,
            .responseStart = self._response_start,
            .firstInterimResponseStart = 0,
            .finalResponseHeadersStart = self._response_start,
            .responseEnd = self._response_end,
            .transferSize = self._transfer_size,
            .encodedBodySize = self._encoded_body_size,
            .decodedBodySize = self._decoded_body_size,
            .responseStatus = self._response_status,
            .contentType = self._content_type,
            .contentEncoding = self._content_encoding,
        };
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(ResourceTiming);

        pub const Meta = struct {
            pub const name = "PerformanceResourceTiming";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const initiatorType = bridge.accessor(ResourceTiming.getInitiatorType, null, .{});
        pub const nextHopProtocol = bridge.accessor(ResourceTiming.getNextHopProtocol, null, .{});
        pub const deliveryType = bridge.accessor(ResourceTiming.getDeliveryType, null, .{});
        pub const workerStart = bridge.accessor(ResourceTiming.getWorkerStart, null, .{});
        pub const redirectStart = bridge.fastAccessor("_redirect_start", null);
        pub const redirectEnd = bridge.fastAccessor("_redirect_end", null);
        pub const fetchStart = bridge.fastAccessor("_fetch_start", null);
        pub const domainLookupStart = bridge.fastAccessor("_domain_lookup_start", null);
        pub const domainLookupEnd = bridge.fastAccessor("_domain_lookup_end", null);
        pub const connectStart = bridge.fastAccessor("_connect_start", null);
        pub const connectEnd = bridge.fastAccessor("_connect_end", null);
        pub const secureConnectionStart = bridge.fastAccessor("_secure_connection_start", null);
        pub const requestStart = bridge.fastAccessor("_request_start", null);
        pub const responseStart = bridge.fastAccessor("_response_start", null);
        pub const firstInterimResponseStart = bridge.accessor(ResourceTiming.getFirstInterimResponseStart, null, .{});
        pub const finalResponseHeadersStart = bridge.fastAccessor("_response_start", null);
        pub const responseEnd = bridge.fastAccessor("_response_end", null);
        pub const transferSize = bridge.fastAccessor("_transfer_size", null);
        pub const encodedBodySize = bridge.fastAccessor("_encoded_body_size", null);
        pub const decodedBodySize = bridge.fastAccessor("_decoded_body_size", null);
        pub const responseStatus = bridge.accessor(ResourceTiming.getResponseStatus, null, .{});
        pub const contentType = bridge.accessor(ResourceTiming.getContentType, null, .{});
        pub const contentEncoding = bridge.accessor(ResourceTiming.getContentEncoding, null, .{});
        pub const toJSON = bridge.function(ResourceTiming.toJSON, .{});
    };
};

/// PerformanceNavigationTiming — the document's own fetch and load steps.
/// https://w3c.github.io/navigation-timing/#sec-PerformanceNavigationTiming
const NavigationTiming = struct {
    pub const Proto = ResourceTiming;

    _proto: *ResourceTiming,
    _type: Type,
    _redirect_count: u16,
    // Milliseconds since the time origin; 0 until the step happens.
    _dom_interactive: f64 = 0,
    _dom_content_loaded_event_start: f64 = 0,
    _dom_content_loaded_event_end: f64 = 0,
    _dom_complete: f64 = 0,
    _load_event_start: f64 = 0,
    _load_event_end: f64 = 0,

    pub const Type = enum {
        navigate,
        reload,
        back_forward,
    };

    fn getUnloadEventStart(_: *const NavigationTiming) f64 {
        // The previous document's unload isn't timed.
        return 0;
    }

    fn getUnloadEventEnd(_: *const NavigationTiming) f64 {
        return 0;
    }

    fn getType(self: *const NavigationTiming) []const u8 {
        return @tagName(self._type);
    }

    fn getRedirectCount(self: *const NavigationTiming) u16 {
        return self._redirect_count;
    }

    pub fn toJSON(self: *const NavigationTiming) struct {
        name: []const u8,
        entryType: []const u8,
        startTime: f64,
        duration: f64,
        initiatorType: []const u8,
        nextHopProtocol: []const u8,
        deliveryType: []const u8,
        workerStart: f64,
        redirectStart: f64,
        redirectEnd: f64,
        fetchStart: f64,
        domainLookupStart: f64,
        domainLookupEnd: f64,
        connectStart: f64,
        connectEnd: f64,
        secureConnectionStart: f64,
        requestStart: f64,
        responseStart: f64,
        firstInterimResponseStart: f64,
        finalResponseHeadersStart: f64,
        responseEnd: f64,
        transferSize: u64,
        encodedBodySize: u64,
        decodedBodySize: u64,
        responseStatus: u16,
        contentType: []const u8,
        contentEncoding: []const u8,
        unloadEventStart: f64,
        unloadEventEnd: f64,
        domInteractive: f64,
        domContentLoadedEventStart: f64,
        domContentLoadedEventEnd: f64,
        domComplete: f64,
        loadEventStart: f64,
        loadEventEnd: f64,
        type: []const u8,
        redirectCount: u16,
    } {
        const r = self._proto.toJSON();
        return .{
            .name = r.name,
            .entryType = r.entryType,
            .startTime = r.startTime,
            .duration = r.duration,
            .initiatorType = r.initiatorType,
            .nextHopProtocol = r.nextHopProtocol,
            .deliveryType = r.deliveryType,
            .workerStart = r.workerStart,
            .redirectStart = r.redirectStart,
            .redirectEnd = r.redirectEnd,
            .fetchStart = r.fetchStart,
            .domainLookupStart = r.domainLookupStart,
            .domainLookupEnd = r.domainLookupEnd,
            .connectStart = r.connectStart,
            .connectEnd = r.connectEnd,
            .secureConnectionStart = r.secureConnectionStart,
            .requestStart = r.requestStart,
            .responseStart = r.responseStart,
            .firstInterimResponseStart = r.firstInterimResponseStart,
            .finalResponseHeadersStart = r.finalResponseHeadersStart,
            .responseEnd = r.responseEnd,
            .transferSize = r.transferSize,
            .encodedBodySize = r.encodedBodySize,
            .decodedBodySize = r.decodedBodySize,
            .responseStatus = r.responseStatus,
            .contentType = r.contentType,
            .contentEncoding = r.contentEncoding,
            .unloadEventStart = 0,
            .unloadEventEnd = 0,
            .domInteractive = self._dom_interactive,
            .domContentLoadedEventStart = self._dom_content_loaded_event_start,
            .domContentLoadedEventEnd = self._dom_content_loaded_event_end,
            .domComplete = self._dom_complete,
            .loadEventStart = self._load_event_start,
            .loadEventEnd = self._load_event_end,
            .type = @tagName(self._type),
            .redirectCount = self._redirect_count,
        };
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(NavigationTiming);

        pub const Meta = struct {
            pub const name = "PerformanceNavigationTiming";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const unloadEventStart = bridge.accessor(NavigationTiming.getUnloadEventStart, null, .{});
        pub const unloadEventEnd = bridge.accessor(NavigationTiming.getUnloadEventEnd, null, .{});
        pub const domInteractive = bridge.fastAccessor("_dom_interactive", null);
        pub const domContentLoadedEventStart = bridge.fastAccessor("_dom_content_loaded_event_start", null);
        pub const domContentLoadedEventEnd = bridge.fastAccessor("_dom_content_loaded_event_end", null);
        pub const domComplete = bridge.fastAccessor("_dom_complete", null);
        pub const loadEventStart = bridge.fastAccessor("_load_event_start", null);
        pub const loadEventEnd = bridge.fastAccessor("_load_event_end", null);
        pub const @"type" = bridge.accessor(NavigationTiming.getType, null, .{});
        pub const redirectCount = bridge.accessor(NavigationTiming.getRedirectCount, null, .{});
        pub const toJSON = bridge.function(NavigationTiming.toJSON, .{});
    };
};

/// PerformancePaintTiming, see addPaint.
/// https://w3c.github.io/paint-timing/#sec-PerformancePaintTiming
const PaintTiming = struct {
    pub const Proto = Entry;

    _proto: *Entry,

    fn getPaintTime(self: *const PaintTiming) f64 {
        return self._proto._start_time;
    }

    fn getPresentationTime(_: *const PaintTiming) ?f64 {
        // Nothing is presented on a screen.
        return null;
    }

    pub fn toJSON(self: *const PaintTiming) struct {
        name: []const u8,
        entryType: []const u8,
        startTime: f64,
        duration: f64,
        paintTime: f64,
        presentationTime: ?f64,
    } {
        const entry = self._proto.toJSON();
        return .{
            .name = entry.name,
            .entryType = entry.entryType,
            .startTime = entry.startTime,
            .duration = entry.duration,
            .paintTime = self.getPaintTime(),
            .presentationTime = self.getPresentationTime(),
        };
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(PaintTiming);

        pub const Meta = struct {
            pub const name = "PerformancePaintTiming";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const paintTime = bridge.accessor(PaintTiming.getPaintTime, null, .{});
        pub const presentationTime = bridge.accessor(PaintTiming.getPresentationTime, null, .{});
        pub const toJSON = bridge.function(PaintTiming.toJSON, .{});
    };
};

// Navigation Timing Level 1: the document's NavigationTiming in Unix epoch
// milliseconds, 0 for a step that hasn't happened (or isn't exposed).
// https://w3c.github.io/navigation-timing/#performancetiming
pub const PerformanceTiming = struct {
    // Padding to avoid zero-size struct, which causes identity_map pointer collisions.
    _pad: bool = false,

    const Attribute = enum {
        navigationStart,
        unloadEventStart,
        unloadEventEnd,
        redirectStart,
        redirectEnd,
        fetchStart,
        domainLookupStart,
        domainLookupEnd,
        connectStart,
        connectEnd,
        secureConnectionStart,
        requestStart,
        responseStart,
        responseEnd,
        domLoading,
        domInteractive,
        domContentLoadedEventStart,
        domContentLoadedEventEnd,
        domComplete,
        loadEventStart,
        loadEventEnd,
    };

    fn value(self: *const PerformanceTiming, attribute: Attribute) f64 {
        const performance: *const Performance = @alignCast(@fieldParentPtr("_timing", self));
        const origin = @floor(performance.getTimeOrigin());
        if (attribute == .navigationStart) {
            return origin;
        }
        const nt = performance._navigation_timing orelse return 0;
        const rt = nt._proto;
        // The fetch steps all happened once there's a NavigationTiming, even
        // one that reads 0 for landing on the time origin. A 0 elsewhere is a
        // step that hasn't happened, or isn't exposed.
        const since_origin = switch (attribute) {
            .navigationStart => unreachable,
            .fetchStart => return @floor(origin + rt._fetch_start),
            .domainLookupStart => return @floor(origin + rt._domain_lookup_start),
            .domainLookupEnd => return @floor(origin + rt._domain_lookup_end),
            .connectStart => return @floor(origin + rt._connect_start),
            .connectEnd => return @floor(origin + rt._connect_end),
            .requestStart => return @floor(origin + rt._request_start),
            .responseStart => return @floor(origin + rt._response_start),
            .responseEnd => return @floor(origin + rt._response_end),
            // Parsing starts with the response.
            .domLoading => return @floor(origin + rt._response_start),
            // The previous document's unload isn't timed.
            .unloadEventStart, .unloadEventEnd => 0,
            .redirectStart => rt._redirect_start,
            .redirectEnd => rt._redirect_end,
            .secureConnectionStart => rt._secure_connection_start,
            .domInteractive => nt._dom_interactive,
            .domContentLoadedEventStart => nt._dom_content_loaded_event_start,
            .domContentLoadedEventEnd => nt._dom_content_loaded_event_end,
            .domComplete => nt._dom_complete,
            .loadEventStart => nt._load_event_start,
            .loadEventEnd => nt._load_event_end,
        };
        if (since_origin == 0) {
            return 0;
        }
        return @floor(origin + since_origin);
    }

    fn getter(comptime attribute: Attribute) fn (*const PerformanceTiming) f64 {
        return struct {
            fn get(self: *const PerformanceTiming) f64 {
                return self.value(attribute);
            }
        }.get;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(PerformanceTiming);

        pub const Meta = struct {
            pub const name = "PerformanceTiming";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const navigationStart = bridge.accessor(getter(.navigationStart), null, .{});
        pub const unloadEventStart = bridge.accessor(getter(.unloadEventStart), null, .{});
        pub const unloadEventEnd = bridge.accessor(getter(.unloadEventEnd), null, .{});
        pub const redirectStart = bridge.accessor(getter(.redirectStart), null, .{});
        pub const redirectEnd = bridge.accessor(getter(.redirectEnd), null, .{});
        pub const fetchStart = bridge.accessor(getter(.fetchStart), null, .{});
        pub const domainLookupStart = bridge.accessor(getter(.domainLookupStart), null, .{});
        pub const domainLookupEnd = bridge.accessor(getter(.domainLookupEnd), null, .{});
        pub const connectStart = bridge.accessor(getter(.connectStart), null, .{});
        pub const connectEnd = bridge.accessor(getter(.connectEnd), null, .{});
        pub const secureConnectionStart = bridge.accessor(getter(.secureConnectionStart), null, .{});
        pub const requestStart = bridge.accessor(getter(.requestStart), null, .{});
        pub const responseStart = bridge.accessor(getter(.responseStart), null, .{});
        pub const responseEnd = bridge.accessor(getter(.responseEnd), null, .{});
        pub const domLoading = bridge.accessor(getter(.domLoading), null, .{});
        pub const domInteractive = bridge.accessor(getter(.domInteractive), null, .{});
        pub const domContentLoadedEventStart = bridge.accessor(getter(.domContentLoadedEventStart), null, .{});
        pub const domContentLoadedEventEnd = bridge.accessor(getter(.domContentLoadedEventEnd), null, .{});
        pub const domComplete = bridge.accessor(getter(.domComplete), null, .{});
        pub const loadEventStart = bridge.accessor(getter(.loadEventStart), null, .{});
        pub const loadEventEnd = bridge.accessor(getter(.loadEventEnd), null, .{});
    };
};

// PerformanceNavigation implements the Navigation Timing Level 1 API.
// https://www.w3.org/TR/navigation-timing/#sec-navigation-navigation-timing-interface
// Stub implementation — returns 0 for type (TYPE_NAVIGATE) and 0 for redirectCount.
pub const PerformanceNavigation = struct {
    // Padding to avoid zero-size struct, which causes identity_map pointer collisions.
    _pad: bool = false,

    pub const JsApi = struct {
        pub const bridge = js.Bridge(PerformanceNavigation);

        pub const Meta = struct {
            pub const name = "PerformanceNavigation";
            pub var class_id: bridge.ClassId = undefined;
            pub const empty_with_no_proto = true;
        };

        pub const @"type" = bridge.property(0.0, .{ .template = false, .readonly = true });
        pub const redirectCount = bridge.property(0.0, .{ .template = false, .readonly = true });
    };
};

const testing = @import("../../testing.zig");
test "WebApi: Performance" {
    try testing.htmlRunner("performance.html", .{});
}

test "WebApi: Performance.resource_timing" {
    try testing.htmlRunner("performance_resource_timing.html", .{});
    try testing.htmlRunner("performance_resource_timing_buffer.html", .{});
    try testing.htmlRunner("performance_resource_timing_buffer_full.html", .{});
}

test "WebApi: Performance.navigation_timing" {
    try testing.htmlRunner("performance_navigation_timing.html", .{});
}

test "WebApi: Performance.paint_timing" {
    try testing.htmlRunner("performance_paint.html", .{});
    try testing.htmlRunner("performance_paint_navigation.html", .{});
}

test "Performance: minimizeMimeType" {
    // The WPT table: /mimesniff/mime-types/resources/mime-types-minimized.json
    const cases = [_][2][]const u8{
        .{ "application/ecmascript", "text/javascript" },
        .{ "text/javascript1.5", "text/javascript" },
        .{ "text/jscript", "text/javascript" },
        .{ "text/json", "application/json" },
        .{ "application/ld+json", "application/json" },
        .{ "image/svg+xml", "image/svg+xml" },
        .{ " Text/HTML; charset=utf-8", "text/html" },
        .{ "APPLICATION/X-JAVASCRIPT;x=1", "text/javascript" },
        .{ "text/xml", "application/xml" },
        .{ "application/xhtml+xml", "application/xml" },
        .{ "image/png", "image/png" },
        .{ "text/html", "text/html" },
        .{ "font/woff2", "font/woff2" },
        .{ "image/jpe", "" },
        .{ "application/png", "" },
        .{ "random/png", "" },
        .{ "", "" },
    };
    for (cases) |case| {
        try testing.expectEqual(case[1], minimizeMimeType(case[0]));
    }
}

test "Performance: contentEncoding" {
    try testing.expectEqual("", contentEncoding(""));
    try testing.expectEqual("gzip", contentEncoding("gzip"));
    try testing.expectEqual("br", contentEncoding(" BR "));
    try testing.expectEqual("zstd", contentEncoding("zstd"));
    try testing.expectEqual("@unknown", contentEncoding("identity"));
    try testing.expectEqual("@unknown", contentEncoding("unrecognizedname"));
    try testing.expectEqual("multiple", contentEncoding("gzip, deflate,Apple"));
}
