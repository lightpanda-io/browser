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
const lp = @import("lightpanda");

const js = @import("../../js/js.zig");

const ReadableStreamDefaultReader = @import("ReadableStreamDefaultReader.zig");
const ReadableStreamDefaultController = @import("ReadableStreamDefaultController.zig");
const WritableStream = @import("WritableStream.zig");

const log = lp.log;
const Execution = js.Execution;

pub fn registerTypes() []const type {
    return &.{
        ReadableStream,
        AsyncIterator,
    };
}

const ReadableStream = @This();

pub const State = enum {
    readable,
    closed,
    errored,
};

_state: State,
_execution: js.ExecutionHandle,
_reader: ?*ReadableStreamDefaultReader,
_controller: *ReadableStreamDefaultController,
/// What the stream errored with, e.g. the `e` of controller.error(e).
_stored_error: ?js.Value.Global,
_pull_fn: ?js.Function.Global = null,
_pulling: bool = false,
_pull_again: bool = false,
/// Set until what the source's start() returned settles. No pull before that.
_starting: bool = false,
_cancel_fn: ?js.Function.Global = null,
_collected: bool = false,
_disturbed: bool = false, // once cancelled, cannot be consumed again

const UnderlyingSource = struct {
    cancel: ?js.Function.Global = null,
    pull: ?js.Function.Global = null,
    start: ?js.Function = null,
    type: ?[]const u8 = null,
};

const QueueingStrategy = struct {
    highWaterMark: f64 = 1,
    size: ?js.Function = null,
};

pub fn init(src_: ?UnderlyingSource, strategy_: ?QueueingStrategy, exec: *const Execution) !*ReadableStream {
    const strategy: QueueingStrategy = strategy_ orelse .{};
    if (std.math.isNan(strategy.highWaterMark) or strategy.highWaterMark < 0) {
        return error.RangeError;
    }

    const self = try exec._factory.create(ReadableStream{
        ._execution = exec.handle(),
        ._state = .readable,
        ._reader = null,
        ._controller = undefined,
        ._stored_error = null,
    });

    self._controller = try ReadableStreamDefaultController.init(self, strategy.highWaterMark, exec);

    if (src_) |src| {
        self._cancel_fn = src.cancel;
        self._pull_fn = src.pull;
        try self.start(src.start, exec);
    }

    return self;
}

/// As in the spec, the first pull waits for what start() returned to settle,
/// and a rejection errors the stream. When start() is missing or returns
/// nothing, the spec still waits a microtask, but this pulls right away:
/// Request and clone() read a stream body synchronously, so a pull-only body
/// has to be filled by then.
fn start(self: *ReadableStream, start_fn: ?js.Function, exec: *const Execution) !void {
    // no pull while start() runs, even if it enqueues
    self._starting = true;
    const result = if (start_fn) |f| try f.callRethrow(js.Value, .{self._controller}) else null;
    const value = result orelse return self.onStartFulfilled();
    if (value.isUndefined()) {
        return self.onStartFulfilled();
    }

    const local = exec.js.local.?;
    const started = if (value.isPromise()) value.toPromise() else try local.resolvePromise(value);
    const then_fn = local.newCallback(onStartFulfilled, self);
    const catch_fn = local.newCallback(onStartRejected, self);
    _ = try started.thenAndCatch(then_fn, catch_fn);
}

fn onStartFulfilled(self: *ReadableStream) void {
    self._starting = false;
    self.callPullIfNeeded() catch |err| {
        log.warn(.js, "stream start", .{ .err = err });
    };
}

fn onStartRejected(self: *ReadableStream, reason: js.Value) void {
    self._controller.fail(reason.local, reason) catch |err| {
        log.warn(.js, "stream start rejected", .{ .err = err });
    };
}

pub fn initWithData(data: []const u8, exec: *const Execution) !*ReadableStream {
    const stream = try init(null, null, exec);

    // For Phase 1: immediately enqueue all data and close
    try stream._controller.enqueue(.{ .uint8array = .{ .values = data } });
    try stream._controller.close();

    return stream;
}

pub fn initWithText(text: []const u8, exec: *const Execution) !*ReadableStream {
    const stream = try init(null, null, exec);

    if (text.len > 0) {
        try stream._controller.enqueue(.{ .string = text });
    }
    try stream._controller.close();

    return stream;
}

pub fn getReader(self: *ReadableStream, exec: *const Execution) !*ReadableStreamDefaultReader {
    if (self.getLocked()) {
        return exec.js.typeError("ReadableStream is locked");
    }

    const reader = try ReadableStreamDefaultReader.init(self, exec);
    self._reader = reader;
    return reader;
}

pub fn releaseReader(self: *ReadableStream) void {
    self._reader = null;
}

fn getAsyncIterator(self: *ReadableStream, exec: *const Execution) !*AsyncIterator {
    return AsyncIterator.init(self, exec);
}

pub fn getLocked(self: *const ReadableStream) bool {
    return self._reader != null;
}

/// Which chunks collectBodyBytes accepts.
pub const BodyChunks = enum {
    uint8array,
    lenient,
};

/// Drain a closed stream's internal queue into bytes for outbound HTTP
/// request bodies. A stream that is locked, already used as a body, still
/// readable, or errored - or that holds a chunk `chunks` rejects - is
/// `error.TypeError`. The queue is only consumed once every chunk has
/// converted, so a rejected body leaves the stream as it was.
pub fn collectBodyBytes(self: *ReadableStream, arena: std.mem.Allocator, comptime chunks: BodyChunks) ![]const u8 {
    // The chunks are read in the stream's realm.
    const context = self._execution.js() orelse return error.TypeError;
    if (self._collected or self.getLocked()) {
        return error.TypeError;
    }
    switch (self._state) {
        .errored, .readable => return error.TypeError,
        .closed => {},
    }

    var ls: js.Local.Scope = undefined;
    context.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    var buf = std.Io.Writer.Allocating.init(arena);
    var queue = self._controller._queue.iterator();
    while (queue.next()) |chunk| {
        const value = local.toLocal(chunk);
        switch (chunks) {
            .uint8array => {
                if (value.isUint8Array() == false) {
                    return error.TypeError;
                }
                try buf.writer.writeAll((try local.jsValueToZig(js.AllowSharedBufferSource, value)).bytes());
            },
            .lenient => {
                // toStringSmart falls back to toString(), which would turn a
                // stray number or object into "42" / "[object Object]" bytes.
                if (value.isString() == null and !value.isTypedArray() and
                    !value.isArrayBufferView() and !value.isArrayBuffer())
                {
                    return error.TypeError;
                }
                try buf.writer.writeAll(try value.toStringSmart());
            },
        }
    }

    self._collected = true;
    self._controller.clearQueue();
    return buf.written();
}

pub fn callPullIfNeeded(self: *ReadableStream) !void {
    if (!self.shouldCallPull()) {
        return;
    }

    if (self._pulling) {
        self._pull_again = true;
        return;
    }

    // pull() runs in the stream's realm.
    const exec = self._execution.get() orelse return;

    if (comptime lp.IS_DEBUG) {
        if (exec.js.local == null) {
            log.fatal(.bug, "null context scope", .{ .src = "ReadableStream.callPullIfNeeded", .url = exec.url.* });
            std.debug.assert(exec.js.local != null);
        }
    }

    const func = self._pull_fn orelse return;
    self._pulling = true;
    errdefer self._pulling = false;

    var ls: js.Local.Scope = undefined;
    exec.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    var try_catch: js.TryCatch = undefined;
    try_catch.init(local);
    defer try_catch.deinit();

    const result = local.toLocal(func).callRethrow(js.Value, .{self._controller}) catch |err| {
        if (err != error.TryCatchRethrow) return err;
        const exc = try_catch.exceptionValue() orelse return err;
        return self._controller.fail(local, exc);
    };

    // As in the spec, `_pulling` stays set until what pull() returned settles,
    // so an async pull never overlaps itself. A pull asked for meanwhile runs
    // once it settles.
    const settled = try local.resolvePromise(result);
    const then_fn = local.newCallback(onPullFulfilled, self);
    const catch_fn = local.newCallback(onPullRejected, self);
    _ = try settled.thenAndCatch(then_fn, catch_fn);
}

fn onPullFulfilled(self: *ReadableStream) void {
    self._pulling = false;
    if (self._pull_again) {
        self._pull_again = false;
        self.callPullIfNeeded() catch |err| {
            log.warn(.js, "stream pull", .{ .err = err });
        };
    }
}

fn onPullRejected(self: *ReadableStream, reason: js.Value) void {
    self._controller.fail(reason.local, reason) catch |err| {
        log.warn(.js, "stream pull rejected", .{ .err = err });
    };
}

fn shouldCallPull(self: *const ReadableStream) bool {
    if (self._state != .readable) {
        return false;
    }

    if (self._pull_fn == null or self._starting) {
        return false;
    }

    // a waiting read wants a chunk, even with a highWaterMark of 0
    if (self._controller._pending_reads.items.len > 0) {
        return true;
    }

    const desired_size = self._controller.getDesiredSize() orelse return false;
    return desired_size > 0;
}

pub fn cancel(self: *ReadableStream, reason: ?js.Value, exec: *const Execution) !js.Promise {
    const local = exec.js.local.?;
    self._disturbed = true;

    switch (self._state) {
        .readable => {},
        // Chunks still queued: the spec still sees it as readable, so cancel
        // drops them and settles the reader's `closed`.
        .closed => if (self._controller._queue.len == 0) {
            return local.resolvePromise({});
        },
        .errored => {
            const resolver = local.createPromiseResolver();
            resolver.reject("ReadableStream.cancel", self._stored_error.?);
            return resolver.promise();
        },
    }

    const resolver = local.createPromiseResolver();

    // closed before the source's cancel runs
    self._state = .closed;
    self._controller.clearQueue();
    if (self._reader) |reader| reader.streamClosed();

    const pending_reads = self._controller._pending_reads;
    self._controller._pending_reads = .empty;
    for (pending_reads.items) |request| {
        request.close(local, "stream cancelled");
    }

    const cb = self._cancel_fn orelse {
        resolver.resolve("ReadableStream.cancel", {});
        return resolver.promise();
    };

    var try_catch: js.TryCatch = undefined;
    try_catch.init(local);
    defer try_catch.deinit();

    const callback = local.toLocal(cb);
    const call_result = if (reason) |r| callback.callRethrow(js.Value, .{r}) else callback.callRethrow(js.Value, .{});
    const source_result = call_result catch |err| {
        if (err == error.ExecutionTerminated) {
            return err;
        }
        if (try_catch.exceptionValue()) |exception| {
            resolver.reject("ReadableStream.cancel", exception);
        } else {
            resolver.rejectError("ReadableStream.cancel", .{ .generic_error = @errorName(err) });
        }
        return resolver.promise();
    };

    if (source_result.isPromise() == false) {
        resolver.resolve("ReadableStream.cancel", {});
        return resolver.promise();
    }

    // The source's cancel returned a promise, wait for it (and then resolve
    // with undefined)
    const wait = try exec.page_arena.create(CancelWait);
    wait.* = .{ .execution = exec.handle(), .resolver = try resolver.persist() };
    const on_fulfilled = local.newCallback(CancelWait.onFulfilled, wait);
    const on_rejected = local.newCallback(CancelWait.onRejected, wait);
    _ = try source_result.toPromise().thenAndCatch(on_fulfilled, on_rejected);
    return resolver.promise();
}

const CancelWait = struct {
    execution: js.ExecutionHandle,
    resolver: js.PromiseResolver.Global,

    fn onFulfilled(self: *CancelWait) void {
        defer self.resolver.deinit();
        const context = self.execution.js() orelse return;
        const local = context.local.?;
        local.toLocal(self.resolver).resolve("ReadableStream.cancel", {});
    }

    fn onRejected(self: *CancelWait, reason: ?js.Value) void {
        defer self.resolver.deinit();
        const context = self.execution.js() orelse return;
        const local = context.local.?;
        const resolver = local.toLocal(self.resolver);
        if (reason) |r| {
            resolver.reject("ReadableStream.cancel", r);
        } else {
            resolver.reject("ReadableStream.cancel", {});
        }
    }
};

/// pipeThrough(transform) — pipes this readable stream through a transform stream,
/// returning the readable side. `transform` is a JS object with `readable` and `writable` properties.
pub const PipeTransform = struct {
    readable: *ReadableStream,
    writable: *WritableStream,
};

pub fn pipeThrough(self: *ReadableStream, transform: PipeTransform, exec: *const Execution) !*ReadableStream {
    if (self.getLocked()) {
        return exec.js.typeError("ReadableStream is locked");
    }

    // Start async piping from this stream to the writable side
    try PipeState.startPipe(self, transform.writable, null, exec);
    return transform.readable;
}

/// pipeTo(writable) — pipes this readable stream to a writable stream.
/// Returns a promise that resolves when piping is complete.
pub fn pipeTo(self: *ReadableStream, destination: *WritableStream, exec: *const Execution) !js.Promise {
    if (self.getLocked()) {
        return exec.js.typeError("ReadableStream is locked");
    }

    const local = exec.js.local.?;
    var pipe_resolver = local.createPromiseResolver();
    const promise = pipe_resolver.promise();
    const persisted_resolver = try pipe_resolver.persist();

    try PipeState.startPipe(self, destination, persisted_resolver, exec);
    return promise;
}

/// State for an async pipe operation.
const PipeState = struct {
    execution: js.ExecutionHandle,
    reader: *ReadableStreamDefaultReader,
    writable: *WritableStream,
    resolver: ?js.PromiseResolver.Global,
    steps: ReadableStreamDefaultReader.ReadSteps = .{
        .chunk = onChunk,
        .close = onClose,
        .@"error" = onError,
    },
    // the chunk read, written a microtask later; null once the stream is done
    chunk: ?js.Value.Global = null,

    fn startPipe(
        stream: *ReadableStream,
        writable: *WritableStream,
        resolver: ?js.PromiseResolver.Global,
        exec: *const Execution,
    ) !void {
        const reader = try stream.getReader(exec);
        const state = try exec.page_arena.create(PipeState);
        state.* = .{
            .execution = exec.handle(),
            .reader = reader,
            .writable = writable,
            .resolver = resolver,
        };
        try state.pumpRead(exec);
    }

    fn pumpRead(state: *PipeState, exec: *const Execution) !void {
        try state.reader.readSteps(&state.steps, exec.js.local.?);
    }

    // The steps can run before readSteps returns. The write still waits for a
    // microtask, as it did behind a read() promise.
    fn onChunk(steps: *ReadableStreamDefaultReader.ReadSteps, chunk: js.Value) void {
        const self: *PipeState = @fieldParentPtr("steps", steps);
        self.chunk = chunk.persist() catch return self.finish(chunk.local);
        self.queueWrite(chunk.local);
    }

    fn onClose(steps: *ReadableStreamDefaultReader.ReadSteps) void {
        const self: *PipeState = @fieldParentPtr("steps", steps);
        const context = self.execution.js() orelse return;
        self.queueWrite(context.local.?);
    }

    fn onError(steps: *ReadableStreamDefaultReader.ReadSteps, reason: js.Value) void {
        const self: *PipeState = @fieldParentPtr("steps", steps);
        self.finish(reason.local);
    }

    fn queueWrite(self: *PipeState, local: *const js.Local) void {
        const context = self.execution.js() orelse return;
        context.queueMicrotaskFunc(local.newCallback(write, self));
    }

    fn write(self: *PipeState) void {
        const exec = self.execution.get() orelse return;
        const local = exec.js.local.?;
        const chunk = self.chunk orelse {
            // Stream is finished, close the writable side
            self.writable.closeStream(exec) catch {};
            self.reader.releaseLock();
            if (self.resolver) |r| {
                local.toLocal(r).resolve("pipeTo complete", {});
            }
            return;
        };
        self.chunk = null;
        defer chunk.release();

        self.writable.writeChunk(local.toLocal(chunk), exec) catch {
            return self.finish(local);
        };

        // Continue reading the next chunk
        self.pumpRead(exec) catch {
            self.finish(local);
        };
    }

    fn finish(self: *PipeState, local: *const js.Local) void {
        self.reader.releaseLock();
        if (self.resolver) |r| {
            local.toLocal(r).resolve("pipe finished", {});
        }
    }
};

/// tee() — https://streams.spec.whatwg.org/#readable-stream-default-tee
/// Locks this stream and returns two branches which each receive every chunk.
/// Like the spec, only a locked stream is rejected: teeing a closed or errored
/// stream gives two closed or errored branches.
pub fn tee(self: *ReadableStream, exec: *const Execution) ![2]*ReadableStream {
    if (self.getLocked()) {
        return exec.js.typeError("ReadableStream is locked");
    }

    const reader = try self.getReader(exec);
    const state = try exec.page_arena.create(TeeState);
    state.* = .{
        .execution = exec.handle(),
        .source = self,
        .reader = reader,
        .branches = .{
            .{ .stream = try ReadableStream.init(null, null, exec) },
            .{ .stream = try ReadableStream.init(null, null, exec) },
        },
    };

    const local = exec.js.local.?;
    const pull = try local.newCallback(TeeState.pull, state).persist();
    inline for (&state.branches, 0..) |*branch, index| {
        branch.stream._pull_fn = pull;
        const on_cancel = try local.newCallback(TeeState.cancelBranch(index), state).persist();
        branch.stream._cancel_fn = on_cancel;
    }

    // The spec's start algorithm resolves right away and then pulls each
    // branch: the first pull reads the source, the second sets read_again.
    for (state.branches) |branch| {
        try branch.stream.callPullIfNeeded();
    }

    return .{ state.branches[0].stream, state.branches[1].stream };
}

/// ReadableStreamDefaultTee state. Each branch pulls through `pull`, which
/// reads one chunk from the source and hands it to both branches. A branch
/// that's cancelled stops receiving chunks; the source is only cancelled once
/// both branches are, with the two reasons as the cancel reason.
const TeeState = struct {
    execution: js.ExecutionHandle,
    source: *ReadableStream,
    reader: *ReadableStreamDefaultReader,
    branches: [2]Branch,
    reading: bool = false,
    read_again: bool = false,
    steps: ReadableStreamDefaultReader.ReadSteps = .{
        .chunk = onChunk,
        .close = onCloseSteps,
        .@"error" = onErrorSteps,
    },
    // the chunk read, handed to the branches a microtask later
    chunk: ?js.Value.Global = null,
    /// each branch returns the same promise, which is settled only once both
    // branches are cancelled (or the source closes / errors).
    cancel_resolver: ?js.PromiseResolver.Global = null,

    const Branch = struct {
        stream: *ReadableStream,
        cancelled: bool = false,
        reason: ?js.Value.Global = null,
    };

    fn pull(self: *TeeState) void {
        if (self.reading) {
            self.read_again = true;
            return;
        }
        self.reading = true;

        const context = self.execution.js() orelse return;
        self.reader.readSteps(&self.steps, context.local.?) catch |err| {
            log.warn(.js, "tee read", .{ .err = err });
            self.reading = false;
        };
    }

    // As in the spec, the branches get the chunk a microtask later.
    fn onChunk(steps: *ReadableStreamDefaultReader.ReadSteps, chunk: js.Value) void {
        const self: *TeeState = @fieldParentPtr("steps", steps);
        const context = self.execution.js() orelse return;
        self.chunk = chunk.persist() catch |err| {
            log.warn(.js, "tee read", .{ .err = err });
            self.reading = false;
            return;
        };
        context.queueMicrotaskFunc(chunk.local.newCallback(enqueueChunk, self));
    }

    fn enqueueChunk(self: *TeeState) void {
        const chunk = self.chunk orelse return;
        self.chunk = null;
        defer chunk.release();
        const context = self.execution.js() orelse return;
        const value = context.local.?.toLocal(chunk);

        // Chunk steps: both branches get the same value (the default tee doesn't
        // clone). An enqueue can run page JS that cancels a branch, so check each as we go.
        self.read_again = false;
        for (&self.branches) |*branch| {
            if (branch.cancelled) continue;
            branch.stream._controller.enqueueValue(value) catch {};
        }
        self.reading = false;

        if (self.read_again) {
            self.pull();
        }
    }

    fn onCloseSteps(steps: *ReadableStreamDefaultReader.ReadSteps) void {
        const self: *TeeState = @fieldParentPtr("steps", steps);
        self.onClose();
    }

    fn onErrorSteps(steps: *ReadableStreamDefaultReader.ReadSteps, reason: js.Value) void {
        const self: *TeeState = @fieldParentPtr("steps", steps);
        self.reading = false;
        for (&self.branches) |*branch| {
            branch.stream._controller.doError(reason) catch {};
        }
        self.settleCancel();
    }

    fn onClose(self: *TeeState) void {
        self.reading = false;
        for (&self.branches) |*branch| {
            if (branch.cancelled) continue;
            branch.stream._controller.close() catch {};
        }
        self.settleCancel();
    }

    /// The source closed or errored: a branch cancel still waiting on the
    /// other branch resolves.
    fn settleCancel(self: *TeeState) void {
        if (self.branches[0].cancelled and self.branches[1].cancelled) {
            return;
        }
        const resolver = self.cancel_resolver orelse return;
        const context = self.execution.js() orelse return;
        context.local.?.toLocal(resolver).resolve("tee cancel", {});
    }

    fn cancelPromise(self: *TeeState) !js.PromiseResolver {
        const context = self.execution.js() orelse return error.InvalidStateError;
        const local = context.local.?;
        if (self.cancel_resolver) |r| {
            return local.toLocal(r);
        }
        const resolver = local.createPromiseResolver();
        self.cancel_resolver = try resolver.persist();
        return resolver;
    }

    /// The cancel callback of branch `index`. Each branch needs its own
    /// function, since all a callback gets back is the TeeState.
    fn cancelBranch(comptime index: usize) fn (*TeeState, ?js.Value) anyerror!js.Promise {
        return struct {
            fn cancel(self: *TeeState, reason: ?js.Value) !js.Promise {
                const branch = &self.branches[index];
                branch.cancelled = true;
                if (reason) |r| {
                    branch.reason = try r.persist();
                }
                const resolver = try self.cancelPromise();
                if (self.branches[1 - index].cancelled) {
                    self.cancelSource(resolver);
                }
                return resolver.promise();
            }
        }.cancel;
    }

    fn cancelSource(self: *TeeState, resolver: js.PromiseResolver) void {
        const exec = self.execution.get() orelse return;
        const local = exec.js.local.?;

        const no_reason: js.Value = .{ .local = local, .handle = local.isolate.initUndefined() };
        const composite = local.newArray(2);
        for (&self.branches, 0..) |*branch, index| {
            const reason = if (branch.reason) |r| local.toLocal(r) else no_reason;
            _ = composite.set(@intCast(index), reason, .{}) catch {};
            if (branch.reason) |r| r.release();
            branch.reason = null;
        }
        const source_cancel = self.source.cancel(composite.toValue(), exec) catch |err| {
            log.warn(.js, "tee cancel source", .{ .err = err });
            return resolver.rejectError("tee cancel", .{ .generic_error = @errorName(err) });
        };
        resolver.resolve("tee cancel", source_cancel);
    }
};

pub const JsApi = struct {
    pub const bridge = js.Bridge(ReadableStream);

    pub const Meta = struct {
        pub const name = "ReadableStream";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(ReadableStream.init, .{});
    pub const cancel = bridge.function(ReadableStream.cancel, .{});
    pub const getReader = bridge.function(ReadableStream.getReader, .{});
    pub const pipeThrough = bridge.function(ReadableStream.pipeThrough, .{});
    pub const pipeTo = bridge.function(ReadableStream.pipeTo, .{});
    pub const tee = bridge.function(ReadableStream.tee, .{});
    pub const values = bridge.function(ReadableStream.getAsyncIterator, .{});
    pub const locked = bridge.accessor(ReadableStream.getLocked, null, .{});
    pub const symbol_async_iterator = bridge.iterator(ReadableStream.getAsyncIterator, .{ .async = true });
};

const AsyncIterator = struct {
    _stream: *ReadableStream,
    _reader: *ReadableStreamDefaultReader,

    pub fn init(stream: *ReadableStream, exec: *const Execution) !*AsyncIterator {
        const reader = try stream.getReader(exec);
        return exec._factory.create(AsyncIterator{
            ._reader = reader,
            ._stream = stream,
        });
    }

    pub fn next(self: *AsyncIterator, exec: *const Execution) !js.Promise {
        return self._reader.read(exec);
    }

    pub fn @"return"(self: *AsyncIterator, exec: *const Execution) !js.Promise {
        self._reader.releaseLock();
        return exec.js.local.?.resolvePromise(.{ .done = true, .value = null });
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(ReadableStream.AsyncIterator);

        pub const Meta = struct {
            pub const name = "ReadableStreamAsyncIterator";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const next = bridge.function(ReadableStream.AsyncIterator.next, .{});
        pub const @"return" = bridge.function(ReadableStream.AsyncIterator.@"return", .{});
        // so `for await (const chunk of stream.values())` works
        pub const symbol_async_iterator = bridge.iterator(ReadableStream.AsyncIterator, .{ .async = true });
    };
};

const testing = @import("../../../testing.zig");
test "WebApi: ReadableStream" {
    try testing.htmlRunner("streams/readable_stream.html", .{});
}
