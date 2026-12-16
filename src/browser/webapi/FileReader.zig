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

const PageGroup = @import("../PageGroup.zig");
const Mime = @import("../Mime.zig");
const html5ever = @import("../parser/html5ever.zig");

const Blob = @import("Blob.zig");
const EventTarget = @import("EventTarget.zig");
const ProgressEvent = @import("event/ProgressEvent.zig");

const Execution = js.Execution;
const Allocator = std.mem.Allocator;

/// https://w3c.github.io/FileAPI/#dfn-filereader
/// https://developer.mozilla.org/en-US/docs/Web/API/FileReader
const FileReader = @This();

pub const Proto = EventTarget;

_rc: lp.RC = .{},
_exec: js.ExecutionHandle,
_proto: *EventTarget,
_arena: *lp.Arena,

_generation: u32 = 0,
_ready_state: ReadyState = .empty,
_result: ?Result = null,
_error: ?[]const u8 = null,

const ReadyState = enum(u8) {
    empty = 0,
    loading = 1,
    done = 2,
};

const Result = union(enum) {
    string: []const u8,
    binary_string: js.String.OneByte,
    arraybuffer: js.ArrayBuffer,
};

pub fn init(exec: *Execution) !*FileReader {
    const arena = try exec.getArena(.tiny, "FileReader");
    errdefer arena.release();

    return exec._factory.eventTargetWithAllocator(arena.allocator(), FileReader{
        ._exec = exec.handle(),
        ._arena = arena,
        ._proto = undefined,
    });
}

pub fn deinit(self: *FileReader, group: *PageGroup) void {
    group.removeTarget(self.asEventTarget());
    self._arena.release();
}

pub fn releaseRef(self: *FileReader, group: *PageGroup) void {
    self._rc.release(self, group);
}

pub fn acquireRef(self: *FileReader) void {
    self._rc.acquire();
}

pub fn asEventTarget(self: *FileReader) *EventTarget {
    return self._proto;
}

fn getReadyState(self: *const FileReader) u8 {
    return @backingInt(self._ready_state);
}

fn getResult(self: *const FileReader) ?Result {
    return self._result;
}

fn getError(self: *const FileReader) ?[]const u8 {
    return self._error;
}

fn readAsArrayBuffer(self: *FileReader, blob: *Blob, exec: *const Execution) !void {
    try self.readInternal(blob, .arraybuffer, null, exec);
}

fn readAsBinaryString(self: *FileReader, blob: *Blob, exec: *const Execution) !void {
    try self.readInternal(blob, .binary_string, null, exec);
}

fn readAsText(self: *FileReader, blob: *Blob, encoding_: ?[]const u8, exec: *const Execution) !void {
    try self.readInternal(blob, .text, encoding_, exec);
}

fn readAsDataURL(self: *FileReader, blob: *Blob, exec: *const Execution) !void {
    try self.readInternal(blob, .data_url, null, exec);
}

const ReadType = enum {
    arraybuffer,
    binary_string,
    text,
    data_url,
};

fn readInternal(self: *FileReader, blob: *Blob, read_type: ReadType, encoding_: ?[]const u8, exec_: *const Execution) !void {
    // The read is a chain of tasks on the reader's own scheduler, which goes
    // with its realm.
    //
    // As in Chrome, a detached reader throws an AbortError.
    const exec = self._exec.get() orelse return error.AbortError;
    if (self._ready_state == .loading) {
        return error.InvalidStateError;
    }

    const js_obj = try exec_.js.local.?.zigValueToJs(self, .{});
    const strong_ref = try js.newTrackedSlot(exec_.js, js_obj.handle);
    errdefer strong_ref.release();

    self._error = null;
    self._result = null;
    self._generation +%= 1;
    self._ready_state = .loading;

    // The task holds the blob rather than a copy of its bytes: the events are
    // dispatched from later tasks, by which point JS may have dropped its last
    // reference. Only `encoding` is copied, because it comes off the call arena.
    const task = try exec._factory.create(ReadTask{
        .blob = blob,
        .reader = self,
        .strong_ref = strong_ref,
        .step = .load_start,
        .read_type = read_type,
        .generation = self._generation,
        .encoding = if (encoding_) |e| try self._arena.dupe(u8, e) else null,
    });
    errdefer exec._factory.destroy(task);

    blob.acquireRef();
    errdefer blob.releaseRef(exec.page.group);

    self.acquireRef();
    errdefer self.releaseRef(exec.page.group);

    try exec._scheduler.add(task, ReadTask.run, 0, .{
        .name = "FileReader.read",
        .finalizer = ReadTask.cancelled,
    });
}

fn complete(self: *FileReader, task: *const ReadTask, exec: *Execution) !void {
    const arena = self._arena.allocator();
    const data = task.blob._slice;

    self._result = switch (task.read_type) {
        .arraybuffer => .{ .arraybuffer = .{ .values = try arena.dupe(u8, data) } },
        .binary_string => .{ .binary_string = .{ .bytes = try arena.dupe(u8, data) } },
        .text => .{ .string = try decodeText(arena, data, task.encoding, task.blob._mime) },
        .data_url => blk: {
            const mime = if (task.blob._mime.len > 0) task.blob._mime else "application/octet-stream";
            break :blk .{ .string = try encodeDataURL(arena, mime, data) };
        },
    };

    self._ready_state = .done;

    const size = data.len;
    try self.dispatch(.load, .{ .loaded = size, .total = size }, exec);
    try self.dispatch(.load_end, .{ .loaded = size, .total = size }, exec);
}

const ReadTask = struct {
    step: Step,
    blob: *Blob,
    generation: u32,
    reader: *FileReader,
    // Keeps the reader's JS object alive until the read is over. The identity
    // map only holds it weakly, and a new one wouldn't have the properties the
    // page had set on it.
    strong_ref: *js.GlobalSlot,
    read_type: ReadType,
    encoding: ?[]const u8,

    const Step = enum { load_start, progress, complete };

    fn deinit(self: *ReadTask) void {
        const reader = self.reader;
        const group = reader._exec.pageGroup();

        self.strong_ref.release();
        self.blob.releaseRef(group);
        reader.releaseRef(group);
        group.factory.destroy(self);
    }

    fn cancelled(ctx: *anyopaque) void {
        const self: *ReadTask = @ptrCast(@alignCast(ctx));
        self.deinit();
    }

    fn run(ctx: *anyopaque) !?u32 {
        const self: *ReadTask = @ptrCast(@alignCast(ctx));
        const reader = self.reader;

        if (self.generation != reader._generation) {
            self.deinit();
            return null;
        }
        const exec = reader._exec.get() orelse {
            self.deinit();
            return null;
        };
        errdefer self.deinit();

        const size = self.blob._slice.len;
        switch (self.step) {
            .load_start => {
                self.step = if (size == 0) .complete else .progress;
                try reader.dispatch(.load_start, .{ .loaded = 0, .total = size }, exec);
            },
            .progress => {
                self.step = .complete;
                try reader.dispatch(.progress, .{ .loaded = size, .total = size }, exec);
            },
            .complete => {
                try reader.complete(self, exec);
                self.deinit();
                return null;
            },
        }

        if (self.generation != reader._generation) {
            // a handler aborted or started another thread
            self.deinit();
            return null;
        }

        // enqueue for the next step
        try exec._scheduler.add(self, run, 0, .{
            .name = "FileReader.read",
            .finalizer = cancelled,
        });
        return null;
    }
};

fn encodingHandle(label: []const u8) ?*anyopaque {
    if (label.len == 0) {
        return null;
    }
    const info = html5ever.encoding_for_label(label.ptr, label.len);
    if (info.isValid() == false or std.mem.eql(u8, info.name(), "replacement")) {
        return null;
    }
    return info.handle;
}

pub fn decodeText(arena: Allocator, input: []const u8, label_: ?[]const u8, mime_type: []const u8) ![]const u8 {
    var data = input;
    var handle: ?*anyopaque = null;

    // BOM wins over an explicit encoding
    if (std.mem.startsWith(u8, data, "\xEF\xBB\xBF")) {
        data = data[3..];
        handle = encodingHandle("utf-8");
    } else if (std.mem.startsWith(u8, data, "\xFE\xFF")) {
        data = data[2..];
        handle = encodingHandle("utf-16be");
    } else if (std.mem.startsWith(u8, data, "\xFF\xFE")) {
        data = data[2..];
        handle = encodingHandle("utf-16le");
    } else if (label_) |label| {
        handle = encodingHandle(label);
    }

    if (handle == null and mime_type.len > 0) {
        if (Mime.parse(mime_type)) |mime| {
            if (mime.explicitCharset()) |charset| {
                handle = encodingHandle(charset);
            }
        } else |_| {}
    }

    const encoding = handle orelse encodingHandle("utf-8") orelse return arena.dupe(u8, data);
    return html5ever.decodeToUtf8(arena, encoding, data);
}

pub fn abort(self: *FileReader) !void {
    if (self._ready_state != .loading) {
        self._result = null;
        return;
    }

    self._ready_state = .done;
    self._result = null;
    // Retires the queued read chain.
    self._generation +%= 1;

    // No events once the reader's realm is gone, and its listeners with it.
    const exec = self._exec.get() orelse return;
    try self.dispatch(.abort, null, exec);
    try self.dispatch(.load_end, null, exec);
}

fn dispatch(self: *FileReader, comptime event_type: DispatchType, progress_: ?Progress, exec: *Execution) !void {
    const typ = comptime switch (event_type) {
        .abort => "abort",
        .err => "error",
        .load => "load",
        .load_end => "loadend",
        .load_start => "loadstart",
        .progress => "progress",
    };

    const progress = progress_ orelse Progress{};
    const event = (try ProgressEvent.initTrusted(
        comptime .wrap(typ),
        .{ .total = progress.total, .loaded = progress.loaded },
        exec.page,
    )).asEvent();

    return exec.dispatch(
        self.asEventTarget(),
        event,
        .{ .context = "FileReader " ++ typ },
    );
}

const DispatchType = enum {
    abort,
    err,
    load,
    load_end,
    load_start,
    progress,
};

const Progress = struct {
    loaded: usize = 0,
    total: usize = 0,
};

/// Encodes binary data as a data URL with base64 encoding.
/// Format: data:[<mediatype>][;base64],<data>
pub fn encodeDataURL(arena: Allocator, mime: []const u8, data: []const u8) ![]const u8 {
    const base64 = std.base64.standard.Encoder;

    // Calculate size needed for base64 encoding
    const encoded_size = base64.calcSize(data.len);

    // Allocate buffer for the full data URL
    // Format: "data:" + mime + ";base64," + encoded_data
    const prefix = "data:";
    const suffix = ";base64,";
    const total_size = prefix.len + mime.len + suffix.len + encoded_size;

    var pos: usize = 0;
    const buf = try arena.alloc(u8, total_size);

    @memcpy(buf[pos..][0..prefix.len], prefix);
    pos += prefix.len;

    @memcpy(buf[pos..][0..mime.len], mime);
    pos += mime.len;

    @memcpy(buf[pos..][0..suffix.len], suffix);
    pos += suffix.len;

    _ = base64.encode(buf[pos..], data);

    return buf;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(FileReader);

    pub const Meta = struct {
        pub const name = "FileReader";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(FileReader.init, .{});

    // State constants
    pub const EMPTY = bridge.property(@backingInt(FileReader.ReadyState.empty), .{ .template = true });
    pub const LOADING = bridge.property(@backingInt(FileReader.ReadyState.loading), .{ .template = true });
    pub const DONE = bridge.property(@backingInt(FileReader.ReadyState.done), .{ .template = true });

    // Properties
    pub const readyState = bridge.accessor(FileReader.getReadyState, null, .{});
    pub const result = bridge.accessor(FileReader.getResult, null, .{});
    pub const @"error" = bridge.accessor(FileReader.getError, null, .{});

    // Event handlers
    pub const onabort = EventTarget.handlerAccessor(FileReader, "abort");
    pub const onerror = EventTarget.handlerAccessor(FileReader, "error");
    pub const onload = EventTarget.handlerAccessor(FileReader, "load");
    pub const onloadend = EventTarget.handlerAccessor(FileReader, "loadend");
    pub const onloadstart = EventTarget.handlerAccessor(FileReader, "loadstart");
    pub const onprogress = EventTarget.handlerAccessor(FileReader, "progress");

    // Methods
    pub const readAsArrayBuffer = bridge.function(FileReader.readAsArrayBuffer, .{});
    pub const readAsBinaryString = bridge.function(FileReader.readAsBinaryString, .{});
    pub const readAsText = bridge.function(FileReader.readAsText, .{});
    pub const readAsDataURL = bridge.function(FileReader.readAsDataURL, .{});
    pub const abort = bridge.function(FileReader.abort, .{});
};

const testing = @import("../../testing.zig");
test "WebApi: FileReader" {
    try testing.htmlRunner("file_reader.html", .{});
}

test "WebApi: a reading FileReader keeps its JS object, a finished one doesn't" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    try frame.navigate("http://localhost:9582/", .{});
    try testing.waitForFrame();

    const isolate = testing.test_session.browser.env.isolate;
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec(
            \\globalThis.seen = [];
            \\for (const how of ['load', 'abort', 'reread']) {
            \\  const reader = new FileReader();
            \\  reader.mine = how;
            \\  reader.onloadend = function() { seen.push(this.mine); };
            \\  reader.readAsText(new Blob(['x']));
            \\  if (how !== 'load') reader.abort();
            \\  if (how === 'reread') reader.readAsText(new Blob(['y']));
            \\}
        , null);
    }

    // Not env.memoryPressureNotification: it skips small heaps.
    for (0..3) |_| {
        isolate.memoryPressureNotification(.critical);
    }
    try testing.waitForFrame();

    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        const seen = try ls.local.exec("seen.sort().join(',')", null);
        try testing.expectEqual("abort,load,reread,reread", try seen.toStringSlice());
    }

    // A WeakRef keeps its target for the rest of the job, hence not above.
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec(
            \\globalThis.refs = [];
            \\globalThis.done = 0;
            \\for (let i = 0; i < 5; i++) {
            \\  const reader = new FileReader();
            \\  refs.push(new WeakRef(reader));
            \\  reader.onloadend = () => done++;
            \\  reader.readAsText(new Blob(['x']));
            \\}
        , null);
    }
    try testing.waitForFrame();

    for (0..3) |_| {
        isolate.memoryPressureNotification(.critical);
    }

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const result = try ls.local.exec("done + ' done, ' + refs.filter((ref) => ref.deref()).length + ' alive'", null);
    try testing.expectEqual("5 done, 0 alive", try result.toStringSlice());
}
