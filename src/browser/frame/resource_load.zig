// Copyright (C) 2023 - 2026 Lightpanda (Selecy SAS)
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

// Sub-resources fetched only for their outcome, gated on `--load-resources`:
// nothing in the document consumes the body, we fetch so that the element's
// load/error event reflects the real HTTP status.

const std = @import("std");
const lp = @import("lightpanda");

const CorsGate = @import("../../network/CorsGate.zig");
const HttpClient = @import("../../network/HttpClient.zig");

const URL = @import("../URL.zig");
const Frame = @import("../Frame.zig");
const Element = @import("../webapi/Element.zig");
const media_duration = @import("../media_duration.zig");
const image_dimensions = @import("../image_dimensions.zig");

const log = lp.log;

// Asynchronous, unlike `Frame.loadExternalStylesheet`: nothing in the document
// depends on the result, so there's no reason to block the parser on it. The
// request does take a `_pending_loads` slot, so the window load event waits
// for it the way the HTML spec says it should.
pub fn image(frame: *Frame, img: *Element.Html.Image, src: []const u8, delays_load: bool) !void {
    const session = frame._session;

    // Fragment-parsed images (innerHTML, DOMParser, ...) may never be attached,
    // and may belong to another Document. Same call `loadExternalStylesheet`
    // makes. They still get the synthetic load the no-fetch path would have
    // given them, so the two modes agree.
    if (frame._parse_mode == .fragment) {
        return frame.queueImageEvent(img, .load);
    }

    const arena = try session.getArena("resource_load.image");
    defer arena.release();

    const load = try frame._factory.create(ImageLoad{
        .frame = frame,
        .image = img,
        .generation = img._generation,
        .delays_load = delays_load,
    });
    errdefer frame._factory.destroy(load);

    img._complete = false;
    if (delays_load) {
        frame._pending_loads += 1;
    }
    errdefer {
        if (delays_load) {
            frame._pending_loads -= 1;
        }
        img._complete = true;
    }

    const resolved = URL.resolve(arena.allocator(), frame.base(), src, .{ .encoding = frame.charset }) catch |err| {
        // An unresolvable src fails the same way a 404 does, but without a
        // request to carry the outcome. Settle on a task rather than inline:
        // we're on a DOM mutation path and must not dispatch events from
        // inside it.
        log.info(.http, "image resolve", .{ .err = err, .src = src });
        try frame.js.scheduler.add(load, ImageLoad.failed, 0, .{
            .name = "resource_load.image.failed",
            .finalizer = ImageLoad.finalizer,
        });
        return;
    };

    const transfer = try session.browser.http_client.newRequest(.{
        .ctx = load,
        .url = resolved,
        .method = .GET,
        .origin = frame.origin,
        .request_mode = .no_cors,
        .credentials_mode = .include,
        .resource_type = .image,
        .partial = 16 * 1024,
        .header_callback = ImageLoad.headerCallback,
        .done_callback = ImageLoad.doneCallback,
        .error_callback = ImageLoad.errorCallback,
        .shutdown_callback = ImageLoad.shutdownCallback,
    }, &frame._http_owner);
    {
        // `deinit` fires no callbacks, so the errdefers above are still the
        // ones responsible for undoing our state on this path.
        errdefer transfer.deinit();
        // Part of mimicking the real request: origins that content-negotiate
        // (or that turn away clients which don't look like browsers) key off
        // exactly this header.
        try transfer.setHeader("Accept", "image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8", .{});
        try frame.headersForRequest(transfer, .{});
    }

    // From here the transfer owns `load`. `submit` either succeeds or has
    // already routed the failure through error_callback, which settles the
    // ImageLoad and gives the pending-load slot back.
    transfer.submit() catch |err| {
        log.debug(.http, "image fetch", .{ .err = err, .url = resolved });
    };
}

// An <audio> or <video> source, for its status and, from the container's
// headers, its duration when possible.
pub fn media(frame: *Frame, element: *Element.Html.Media, url: [:0]const u8, offset: u64) !void {
    const session = frame._session;

    const load = try frame._factory.create(MediaLoad{
        .frame = frame,
        .media = element,
        .offset = offset,
        .generation = element._generation,
        .url_hash = std.hash.Wyhash.hash(0, url),
    });
    errdefer frame._factory.destroy(load);

    const cross_origin = element.asElement().getAttributeInterned("crossorigin");
    const transfer = try session.browser.http_client.newRequest(.{
        .ctx = load,
        .url = url,
        .method = .GET,
        .origin = frame.origin,
        .request_mode = if (cross_origin == null) .no_cors else .cors,
        .credentials_mode = if (cross_origin) |value| (if (std.ascii.eqlIgnoreCase(value, "use-credentials")) .include else .same_origin) else .include,
        .resource_type = if (element._type == .audio) .audio else .video,
        .partial = media_duration.prefix_size,
        .header_callback = MediaLoad.headerCallback,
        .done_callback = MediaLoad.doneCallback,
        .error_callback = MediaLoad.errorCallback,
        .shutdown_callback = MediaLoad.shutdownCallback,
    }, &frame._http_owner);
    {
        errdefer transfer.deinit();
        var buf: [64]u8 = undefined;
        const last = try std.math.add(u64, offset, media_duration.prefix_size - 1);
        const range = try std.fmt.bufPrint(&buf, "bytes={d}-{d}", .{ offset, last });
        try transfer.setHeader("Range", range, .{});
        try transfer.setHeader("Accept", "*/*", .{});
        try transfer.setHeader("Accept-Encoding", "identity;q=1, *;q=0", .{});
        try frame.headersForRequest(transfer, .{});
    }

    // From here the transfer owns `load`, and settles it on failure too.
    transfer.submit() catch |err| {
        log.debug(.http, "media fetch", .{ .err = err, .url = url });
    };
}

// A navigator.sendBeacon request: a POST whose response nobody reads. Its body
// counts against the sending document's keepalive quota, `in_flight`, until it
// settles.
// https://w3c.github.io/beacon/#sec-processing-model
//
// A keepalive request outlives the document that made it: a beacon sent by an
// iframe that's then removed still goes out. So the request is owned by the
// page's main frame, not `frame`, which supplies its origin, referrer and site
// for cookies, and `in_flight` must outlive `frame` too (it's in the page
// arena). The owner still attributes it to the main frame in CDP events.
pub fn beacon(frame: *Frame, in_flight: *usize, url: [:0]const u8, body: []const u8, content_type: ?[]const u8) !void {
    const root = &frame.page.frame;

    // A body with a Content-Type that isn't CORS-safelisted makes it a CORS
    // request; anything else (no body, a Blob without a type, ...) is no-cors.
    const cors = if (content_type) |ct| !CorsGate.isSafelistedHeader("content-type", ct) else false;

    const load = try root._factory.create(BeaconLoad{
        .root = root,
        .size = body.len,
        .in_flight = in_flight,
    });
    errdefer root._factory.destroy(load);

    const transfer = try frame._session.browser.http_client.newRequest(.{
        .ctx = load,
        .url = url,
        .method = .POST,
        .body = body,
        .origin = frame.origin,
        .cookie_origin = frame._http_owner.siteForCookies(),
        .request_mode = if (cors) .cors else .no_cors,
        .credentials_mode = .include,
        .resource_type = .beacon,
        .done_callback = BeaconLoad.doneCallback,
        .error_callback = BeaconLoad.errorCallback,
        .shutdown_callback = BeaconLoad.shutdownCallback,
    }, &root._http_owner);
    {
        errdefer transfer.deinit();
        if (content_type) |ct| {
            try transfer.setHeader("Content-Type", ct, .{ .source = .author });
        }
        try frame.headersForRequest(transfer, .{});
    }

    in_flight.* += body.len;
    // From here the transfer owns `load`, which gives the quota back.
    transfer.submit() catch |err| {
        log.debug(.http, "beacon", .{ .err = err, .url = url });
    };
}

// One in-flight beacon. Exactly one of done/error/shutdown runs.
const BeaconLoad = struct {
    root: *Frame,
    size: usize,
    in_flight: *usize,

    fn doneCallback(transfer: *HttpClient.Transfer) !void {
        settle(transfer.req.ctx);
    }

    fn errorCallback(ctx: *anyopaque, err: anyerror) void {
        log.info(.http, "beacon", .{ .err = err });
        settle(ctx);
    }

    fn shutdownCallback(ctx: *anyopaque) void {
        settle(ctx);
    }

    fn settle(ctx: *anyopaque) void {
        const self: *BeaconLoad = @ptrCast(@alignCast(ctx));
        self.in_flight.* -|= self.size;
        self.root._factory.destroy(self);
    }
};

// One in-flight image fetch. Exactly one of done/error/shutdown runs, and each
// releases the `_pending_loads` slot taken above.
const ImageLoad = struct {
    frame: *Frame,
    image: *Element.Html.Image,
    generation: u32,
    delays_load: bool = true,
    status: u16 = 0,
    dimensions: ?image_dimensions.Dimensions = null,

    fn headerCallback(transfer: *HttpClient.Transfer) !HttpClient.Transfer.HeaderResult {
        const self: *ImageLoad = @ptrCast(@alignCast(transfer.req.ctx));
        self.status = transfer.responseStatus() orelse 0;
        return .proceed;
    }

    fn doneCallback(transfer: *HttpClient.Transfer) !void {
        const self: *ImageLoad = @ptrCast(@alignCast(transfer.req.ctx));
        // The body is only the partial prefix the request asked for.
        const prefix = transfer.responseBody();
        if (prefix.len > 0) {
            self.dimensions = image_dimensions.parse(prefix);
        }
        const ok = self.status >= 200 and self.status < 300;
        self.settle(if (ok) .load else .@"error");
    }

    fn errorCallback(ctx: *anyopaque, err: anyerror) void {
        const self: *ImageLoad = @ptrCast(@alignCast(ctx));
        log.info(.http, "image fetch", .{ .err = err, .status = self.status });
        self.settle(.@"error");
    }

    fn shutdownCallback(ctx: *anyopaque) void {
        const self: *ImageLoad = @ptrCast(@alignCast(ctx));
        const frame = self.frame;
        const delays_load = self.delays_load;
        self.image._complete = true;
        frame._factory.destroy(self);

        // Teardown or a superseding navigation. Release the slot directly:
        // `pendingLoadCompleted` could reach `documentIsComplete`, and running
        // the load event on a frame that's being dismantled is exactly what
        // we're being told to stop doing.
        if (delays_load) {
            frame._pending_loads -|= 1;
        }
    }

    // Scheduler task for a failure we knew about before making a request.
    fn failed(ctx: *anyopaque) !?u32 {
        const self: *ImageLoad = @ptrCast(@alignCast(ctx));
        self.settle(.@"error");
        return null;
    }

    // Runs instead of `failed` when the task is dropped (page teardown).
    fn finalizer(ctx: *anyopaque) void {
        shutdownCallback(ctx);
    }

    fn settle(self: *ImageLoad, kind: Frame.QueuedEvent.Kind) void {
        const frame = self.frame;
        const img = self.image;

        // A later src assignment owns the element's events now; this response
        // is only still here to give its pending-load slot back.
        const current = self.generation == img._generation;
        if (current) {
            // The previous image's dimensions held until now.
            img._complete = true;
            img._broken = kind == .@"error";
            const dimensions = if (kind == .load) self.dimensions else null;
            img.setNaturalSize(if (dimensions) |d| d.width else 0, if (dimensions) |d| d.height else 0, frame);
        }

        const delays_load = self.delays_load;
        // Released before anything below, because everything below can run JS
        // and none of it reads `self` again.
        frame._factory.destroy(self);

        if (frame.isGoingAway()) {
            if (delays_load) {
                frame._pending_loads -|= 1;
            }
            return;
        }

        if (current) {
            // Queued, not dispatched: `submit` can fail synchronously, which
            // puts us inside html5ever parsing, and an event handler is free
            // to navigate. Queueing also puts these events ahead of window
            // load, which is where the spec wants them.
            frame.queueImageEvent(img, kind) catch |err| {
                log.warn(.frame, "image queue event", .{ .err = err, .kind = kind });
            };
        }

        if (delays_load) {
            frame.pendingLoadCompleted();
        }
    }
};

const MediaLoad = struct {
    frame: *Frame,
    media: *Element.Html.Media,
    generation: u32,
    offset: u64,
    url_hash: u64,
    status: u16 = 0,

    fn headerCallback(transfer: *HttpClient.Transfer) !HttpClient.Transfer.HeaderResult {
        const self: *MediaLoad = @ptrCast(@alignCast(transfer.req.ctx));
        self.status = transfer.responseStatus() orelse 0;
        return .proceed;
    }

    fn doneCallback(transfer: *HttpClient.Transfer) !void {
        const self: *MediaLoad = @ptrCast(@alignCast(transfer.req.ctx));
        const status = self.status;
        if (status < 200 or status >= 300) {
            return self.settle(.failed);
        }
        const body = transfer.responseBody();
        if (self.offset > 0 and status != 206) {
            // The range was ignored: this is the start of the file again.
            return self.settle(.{ .metadata = .{} });
        }
        // The body is only the partial prefix the request asked for.
        const result = media_duration.parse(body, self.offset, totalSize(transfer, status));
        self.settle(switch (result) {
            .duration => |seconds| .{ .metadata = .{ .seconds = seconds, .size = media_duration.videoSize(body, self.offset) } },
            // A server that ignored the first range would ignore this one.
            .seek => |offset| if (status == 206) .{ .seek = .{
                .offset = offset,
                .url = self.url_hash,
            } } else .{ .metadata = .{} },
            .unknown => if (isDocument(transfer.contentType(), body)) .undecodable else .{ .metadata = .{} },
        });
    }

    fn errorCallback(ctx: *anyopaque, err: anyerror) void {
        const self: *MediaLoad = @ptrCast(@alignCast(ctx));
        log.info(.http, "media fetch", .{ .err = err, .status = self.status });
        self.settle(.failed);
    }

    fn shutdownCallback(ctx: *anyopaque) void {
        const self: *MediaLoad = @ptrCast(@alignCast(ctx));
        const frame = self.frame;
        frame._factory.destroy(self);
        // As for an image: no load event for a frame that's being dismantled.
        frame._pending_loads -|= 1;
    }

    fn settle(self: *MediaLoad, result: Element.Html.Media.Fetched) void {
        const frame = self.frame;
        const element = self.media;
        const generation = self.generation;
        frame._factory.destroy(self);

        if (frame.isGoingAway()) {
            frame._pending_loads -|= 1;
            return;
        }
        // Events are for a task: `submit` can fail synchronously.
        element.fetched(frame, generation, result);
    }

    // A format we don't read plays for the fallback time, but an error page
    // or an API answer is one Chrome can't open either. An HLS playlist is
    // often text/plain.
    fn isDocument(content_type: ?[]const u8, body: []const u8) bool {
        const value = content_type orelse return false;
        const essence = std.mem.trim(u8, value[0 .. std.mem.findScalar(u8, value, ';') orelse value.len], " \t");
        const document = std.ascii.startsWithIgnoreCase(essence, "text/") or std.ascii.eqlIgnoreCase(essence, "application/json");
        return document and std.mem.startsWith(u8, body, "#EXTM3U") == false;
    }

    // The file's size: a 206's Content-Range says it, a 200's Content-Length.
    fn totalSize(transfer: *const HttpClient.Transfer, status: u16) ?u64 {
        if (status == 206) {
            const range = for (transfer.responseHeaders()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "content-range")) break h.value;
            } else return null;
            const slash = std.mem.findScalarLast(u8, range, '/') orelse return null;
            return std.fmt.parseInt(u64, std.mem.trim(u8, range[slash + 1 ..], " "), 10) catch null;
        }
        return transfer.getContentLength();
    }
};
