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

// The routes the src/browser/tests fixtures load from: their files under
// /src/browser/tests/ plus the endpoints below. Served by the test suite and
// by `zig build test-server`.

const std = @import("std");
const lp = @import("lightpanda");

const repeat = @import("string.zig").repeat;
const Frame = @import("browser/Frame.zig");
const TestHTTPServer = @import("TestHTTPServer.zig");

// Server-side state for the /sse/* endpoints. sse_flag proves progressive
// delivery (see /sse/streaming); sse_reconnect_hits makes /sse/reconnect
// serve a different stream on the second connection.
var sse_flag = std.atomic.Value(bool).init(false);
var sse_reconnect_hits = std.atomic.Value(usize).init(0);

// /auth/proxy/*: a proxy retry carries nothing the origin can see, so this
// tells the challenge (first request) from the retry (second).
var auth_proxy_challenged = std.atomic.Value(bool).init(false);

/// A `/src/browser/tests/` load with `held=1` in its query waits while this is
/// set, so a test can keep a load in flight exactly as long as it needs.
pub var hold_loads = std.atomic.Value(bool).init(false);

// /serve-count/ counters; only ever touched from the test HTTP server thread.
var serve_counts = [_]struct { name: []const u8, count: u32 = 0 }{
    .{ .name = "defer" },
    .{ .name = "async" },
    .{ .name = "dynamic" },
    .{ .name = "prescan_blocking" },
    .{ .name = "prescan_defer" },
    .{ .name = "prescan_module" },
    .{ .name = "prescan_sheet" },
    .{ .name = "prescan_sheet_after_script" },
    .{ .name = "prescan_sheet_failed" },
};

// /cache/set-cookie responses sent; only ever touched from the test HTTP server thread.
var cache_set_cookie_count: u32 = 0;

// Written byte for byte by /raw/<name>, so the encodedDataLength tests know
// how many header and body bytes crossed the wire. A request carrying
// If-None-Match gets `not_modified`.
const RawResponse = struct { head: []const u8, body: []const u8 };

pub const raw_responses = struct {
    // 1000 'a's, gzipped.
    pub const gzip: RawResponse = .{
        .head = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Encoding: gzip\r\nContent-Length: 29\r\n\r\n",
        .body = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x4b\x4c\x1c\x05\xa3\x60\x14\x0c\x77\x00\x00\x03\xda\x38\x9a\xe8\x03\x00\x00",
    };
    pub const cacheable: RawResponse = .{
        .head = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nCache-Control: max-age=600\r\nContent-Length: 11\r\n\r\n",
        .body = "hello world",
    };
    pub const revalidated: RawResponse = .{
        .head = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nCache-Control: no-cache\r\nETag: \"v1\"\r\nContent-Length: 11\r\n\r\n",
        .body = "hello world",
    };
    pub const not_modified: RawResponse = .{
        .head = "HTTP/1.1 304 Not Modified\r\nCache-Control: no-cache\r\nETag: \"v1\"\r\n\r\n",
        .body = "",
    };
    // Far more than a partial fetch reads before it stops.
    pub const large: RawResponse = .{
        .head = "HTTP/1.1 200 OK\r\nContent-Length: 262144\r\n\r\n",
        .body = &@as([256 * 1024]u8, @splat('a')),
    };
    // A chunk size that isn't hex.
    pub const bad_chunk: RawResponse = .{
        .head = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n",
        .body = "ZZ\r\nhello\r\n0\r\n\r\n",
    };
    // A three-digit status outside 100..599, like LinkedIn's 999.
    pub const status_999: RawResponse = .{
        .head = "HTTP/1.1 999 Request denied\r\nContent-Type: text/plain\r\nContent-Length: 6\r\n\r\n",
        .body = "denied",
    };
};

fn serveRaw(req: *std.http.Server.Request, name: []const u8) !void {
    // Before writing: the server's read and write buffers are the same memory.
    const conditional = std.mem.indexOf(u8, req.head_buffer, "If-None-Match:") != null;
    const r: RawResponse = if (conditional)
        raw_responses.not_modified
    else if (std.mem.eql(u8, name, "gzip"))
        raw_responses.gzip
    else if (std.mem.eql(u8, name, "cacheable"))
        raw_responses.cacheable
    else if (std.mem.eql(u8, name, "revalidated"))
        raw_responses.revalidated
    else if (std.mem.eql(u8, name, "large"))
        raw_responses.large
    else if (std.mem.eql(u8, name, "status_999"))
        raw_responses.status_999
    else if (std.mem.eql(u8, name, "bad_chunk"))
        raw_responses.bad_chunk
    else
        return req.respond("unknown raw response", .{ .status = .not_found });
    try req.server.out.writeAll(r.head);
    try req.server.out.writeAll(r.body);
    return req.server.out.flush();
}

// /beacon/store/<id> records the request it gets, /beacon/read/<id> answers
// "METHOD|content-type|body" for it, or "(missing)". /beacon/store_origin/<id>
// records its Origin header instead. The test HTTP server runs a thread per
// connection, so access goes through beacon_mutex.
const BeaconRecord = struct {
    id: [32]u8 = undefined,
    id_len: usize = 0,
    record: [256]u8 = undefined,
    record_len: usize = 0,
};
var beacon_mutex: std.Io.Mutex = .init;
var beacon_records: [32]BeaconRecord = @splat(.{});
var beacon_record_count: usize = 0;

fn beaconRecord(id: []const u8) ?*BeaconRecord {
    for (beacon_records[0..beacon_record_count]) |*r| {
        if (std.mem.eql(u8, r.id[0..r.id_len], id)) return r;
    }
    return null;
}

fn origin(req: *std.http.Server.Request) ?[]const u8 {
    var it = req.iterateHeaders();
    while (it.next()) |h| {
        if (std.mem.eql(u8, "origin", h.name)) {
            return h.value;
        }
    }

    return null;
}

pub fn handle(req: *std.http.Server.Request) !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const req_allocator = arena.allocator();

    const path = req.head.target;

    if (req.head.method == .CONNECT) {
        var it = req.iterateHeaders();
        while (it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "proxy-authorization") and std.mem.eql(u8, header.value, "Basic dTpw")) {
                return req.respond("", .{ .status = .forbidden, .keep_alive = false });
            }
        }
        return req.respond("", .{
            .status = .proxy_auth_required,
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "Proxy-Authenticate", .value = "Basic realm=\"test\"" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/reset")) {
        // A test process gets its own server, so this state starts fresh for
        // it. A long-lived `zig build test-server` is reset per fixture instead.
        for (&serve_counts) |*sc| sc.count = 0;
        cache_set_cookie_count = 0;
        sse_flag.store(false, .release);
        sse_reconnect_hits.store(0, .release);
        auth_proxy_challenged.store(false, .release);
        {
            beacon_mutex.lockUncancelable(lp.io);
            defer beacon_mutex.unlock(lp.io);
            beacon_record_count = 0;
        }
        return req.respond("", .{});
    }

    if (std.mem.eql(u8, path, "/cache/set-cookie")) {
        // Heuristically cacheable (Last-Modified). The body and the cookie
        // carry the count, so a fixture can tell a cache hit from the network.
        cache_set_cookie_count += 1;
        var body_buf: [32]u8 = undefined;
        const body = try std.mem.print(&body_buf, "served {d}", .{cache_set_cookie_count});
        var cookie_buf: [64]u8 = undefined;
        const cookie = try std.mem.print(&cookie_buf, "lp_cache_test={d}; Path=/", .{cache_set_cookie_count});
        return req.respond(body, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain" },
                .{ .name = "Last-Modified", .value = "Mon, 01 Jan 2024 00:00:00 GMT" },
                .{ .name = "Set-Cookie", .value = cookie },
            },
        });
    }

    if (std.mem.eql(u8, path, "/")) {
        return req.respond("<html><head></head><body></body></html>", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr")) {
        return req.respond(repeat("1234567890", 10), .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr/slow")) {
        // Long enough for a timer scheduled by the requester to fire first.
        lp.io.sleep(.fromMilliseconds(100), .awake) catch {};
        return req.respond("slow", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr/hang")) {
        // For asserting a request didn't wait for its response
        lp.io.sleep(.fromMilliseconds(2000), .awake) catch {};
        return req.respond("hang", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr_empty")) {
        return req.respond("", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
            },
        });
    }

    const xhr_xml_body = "<?xml version=\"1.0\"?><catalog><item id=\"a\"/><item id=\"b\"/><pubDate>2026</pubDate></catalog>";

    if (std.mem.eql(u8, path, "/xhr/xml")) {
        return req.respond(xhr_xml_body, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "application/xml" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr/xml_as_text")) {
        return req.respond(xhr_xml_body, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr/json")) {
        return req.respond("{\"over\":\"9000!!!\",\"updated_at\":1765867200000}", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "application/json" },
            },
        });
    }

    // Gemini's Decisions API takes the same questions and returns answers in
    // a shape the TypeSafe ones parse as, so one mock serves both.
    if (std.mem.eql(u8, path, "/v1/systemone") or std.mem.eql(u8, path, "/v1beta/decisions")) {
        return systemOne(req, req_allocator);
    }

    if (std.mem.eql(u8, path, "/xhr/invalid_content_type")) {
        return req.respond("{\"over\":\"9000!!!\"}", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "application/json, charset=utf-8" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr/redirect")) {
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = "http://127.0.0.1:9582/xhr" },
            },
        });
    }

    // Scripts, so a cross-origin (localhost) load doesn't depend on CORS.
    if (std.mem.eql(u8, path, "/resource-timing/tao")) {
        return req.respond("window.__rt_tao = true;", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/javascript" },
                .{ .name = "Timing-Allow-Origin", .value = "https://example.com, *" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/resource-timing/plain")) {
        return req.respond("window.__rt_plain = true;", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/javascript" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/resource-timing/redirect")) {
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = "/resource-timing/plain" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/redirect-no-fragment")) {
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = "/redirect-target" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/307-echo-body")) {
        // A 307 keeps the method and the body: /echo_body shows the body
        // that was sent again.
        var body_buf: [4096]u8 = undefined;
        if (req.head.method.requestHasBody()) {
            _ = try req.readerExpectNone(&body_buf).allocRemaining(req_allocator, .limited(body_buf.len));
        }
        return req.respond("", .{
            .status = .temporary_redirect,
            .extra_headers = &.{
                .{ .name = "Location", .value = "/echo_body" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/redirect-bad-port")) {
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = "http://127.0.0.1:22/" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/redirect-cross-origin-x-hop")) {
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = "http://localhost:9582/echo-x-hop" },
            },
        });
    }

    // Bounces to the same path on the other loopback host, e.g. for an iframe
    // whose origin must change between its request and its response.
    if (std.mem.startsWith(u8, path, "/redirect-cross-origin/")) {
        var location_buf: [1024]u8 = undefined;
        const location = try std.mem.print(&location_buf, "http://localhost:9582/{s}", .{path["/redirect-cross-origin/".len..]});
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = location },
            },
        });
    }

    // The way back from /redirect-cross-origin/: to the same path on 127.0.0.1.
    if (std.mem.startsWith(u8, path, "/redirect-127/")) {
        var location_buf: [1024]u8 = undefined;
        const location = try std.mem.print(&location_buf, "http://127.0.0.1:9582/{s}", .{path["/redirect-127/".len..]});
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = location },
            },
        });
    }

    // Same as /redirect-127/, with a 307: a POST stays a POST.
    if (std.mem.startsWith(u8, path, "/redirect-127-keep-method/")) {
        // Reading the body invalidates the head's strings.
        const location = try req_allocator.print("http://127.0.0.1:9582/{s}", .{path["/redirect-127-keep-method/".len..]});
        var body_buf: [4096]u8 = undefined;
        if (req.head.method.requestHasBody()) {
            _ = try req.readerExpectNone(&body_buf).allocRemaining(req_allocator, .limited(body_buf.len));
        }
        return req.respond("", .{
            .status = .temporary_redirect,
            .extra_headers = &.{
                .{ .name = "Location", .value = location },
            },
        });
    }

    if (std.mem.eql(u8, path, "/set-cookie-lax")) {
        return req.respond("<p>lax", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html" },
                .{ .name = "Set-Cookie", .value = "xsite_redirect_lax=1; SameSite=Lax" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/echo-x-hop")) {
        var it = req.iterateHeaders();
        var value: []const u8 = "NONE";
        while (it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "x-hop")) {
                value = header.value;
                break;
            }
        }
        return req.respond(value, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain; charset=utf-8" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/markdown-negotiated")) {
        var it = req.iterateHeaders();
        while (it.next()) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, "accept")) continue;
            if (std.mem.indexOf(u8, header.value, "text/markdown") == null) break;
            return req.respond("# Negotiated\n\nSent as *markdown*.\n", .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/markdown; charset=utf-8" },
                    .{ .name = "Vary", .value = "Accept" },
                },
            });
        }
        return req.respond("<!DOCTYPE html><h1>Negotiated</h1><p>Sent as HTML.</p>", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
                .{ .name = "Vary", .value = "Accept" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/redirect-target")) {
        return req.respond("<!DOCTYPE html><title>landed</title>", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/303-no-location")) {
        // 3xx WITHOUT a Location header: not a redirect, a final response
        // whose body must be delivered (RFC 9110 §15.4).
        return req.respond("<!DOCTYPE html><title>landed</title><p>see other body</p>", .{
            .status = .see_other,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/300-with-location")) {
        // A non-redirect 3xx (fetch's redirect statuses are only 301, 302,
        // 303, 307 and 308) carrying a Location header: the header is a
        // preference hint, not a redirect — the body must be delivered.
        return req.respond("<!DOCTYPE html><title>choices</title><p>multiple choices body</p>", .{
            .status = .multiple_choice,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
                .{ .name = "Location", .value = "http://127.0.0.1:9582/hi.html" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/redirect-with-fragment")) {
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = "/redirect-target#target_fragment" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr/404")) {
        return req.respond("Not Found", .{
            .status = .not_found,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain" },
            },
        });
    }

    // Plain text documents in a legacy encoding and in UTF-16 (BOM only).
    if (std.mem.eql(u8, path, "/src/browser/tests/latin1.txt")) {
        return req.respond("caf\xe9 & <b>", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain; charset=iso-8859-1" },
            },
        });
    }

    // A document in a type Mime doesn't enumerate: /typed/<name>.
    if (std.mem.startsWith(u8, path, "/src/browser/tests/typed/")) {
        const name = path["/src/browser/tests/typed/".len..];
        const types = [_][2][]const u8{
            .{ "api", "application/vnd.api+json" },
            .{ "problem", "application/problem+json; charset=utf-8" },
            .{ "yaml", "text/yaml" },
            .{ "python", "text/x-python; charset=iso-8859-1" },
            .{ "csv", "text/csv" },
            .{ "pdf", "application/pdf" },
        };
        for (types) |t| {
            if (std.mem.eql(u8, name, t[0])) {
                return req.respond("{\"a\":\"caf\xe9 & <b>\"}", .{
                    .extra_headers = &.{.{ .name = "Content-Type", .value = t[1] }},
                });
            }
        }
    }

    if (std.mem.eql(u8, path, "/src/browser/tests/utf16le.txt")) {
        return req.respond("\xff\xfec\x00a\x00f\x00\xe9\x00<\x00", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/src/browser/tests/401")) {
        return req.respond("No", .{
            .status = .unauthorized,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/404.js")) {
        // Valid JS body served with a 404 status. Used to assert that
        // ScriptManager does NOT execute the body of a failed script
        // fetch — if it did, window.__404_body_executed would be set.
        return req.respond("window.__404_body_executed = true;", .{
            .status = .not_found,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "application/javascript" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/defer-marker.js")) {
        // A deferred script body. Used by the regression test for a
        // <script defer> whose completion is deferred by a later
        // <link rel=stylesheet>'s synchronous fetch — it must still execute.
        return req.respond("window.__deferRan = true;", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "application/javascript" },
            },
        });
    }

    if (std.mem.startsWith(u8, path, "/serve-count/") and std.mem.endsWith(u8, path, ".css")) {
        // The stylesheet counterpart of the .js route below: the N-th serve
        // of <name>.css sets `--serve-count-<name>: N` on the root.
        const name = path["/serve-count/".len .. path.len - ".css".len];
        const slot: *u32 = blk: {
            for (&serve_counts) |*sc| {
                if (std.mem.eql(u8, sc.name, name)) break :blk &sc.count;
            }
            return req.respond("unknown counter", .{ .status = .not_found });
        };
        slot.* += 1;
        if (std.mem.eql(u8, name, "prescan_sheet_failed")) {
            // A body that fails to decode: a transfer error, not a status.
            return req.respond("not actually gzip", .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/css" },
                    .{ .name = "Content-Encoding", .value = "gzip" },
                    .{ .name = "Cache-Control", .value = "no-store" },
                },
            });
        }
        var buf: [96]u8 = undefined;
        const body = try std.mem.print(&buf, ":root {{ --serve-count-{s}: {d}; }}", .{ name, slot.* });
        return req.respond(body, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/css" },
                .{ .name = "Cache-Control", .value = "no-store" },
            },
        });
    }

    if (std.mem.startsWith(u8, path, "/serve-count/") and std.mem.endsWith(u8, path, ".js")) {
        // Serves `window.__serve_count_<name> = N;` where N counts how many
        // times this URL has been served. Lets a fixture assert a preloaded
        // script was fetched exactly once: the body the consumer executes
        // carries N == 1, while a duplicate fetch would execute N == 2.
        // no-store so the second fetch can't be satisfied by the HTTP cache.
        const name = path["/serve-count/".len .. path.len - ".js".len];
        const slot: *u32 = blk: {
            for (&serve_counts) |*sc| {
                if (std.mem.eql(u8, sc.name, name)) break :blk &sc.count;
            }
            return req.respond("unknown counter", .{ .status = .not_found });
        };
        slot.* += 1;
        var buf: [64]u8 = undefined;
        const body = try std.mem.print(&buf, "window.__serve_count_{s} = {d};", .{ name, slot.* });
        return req.respond(body, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "application/javascript" },
                .{ .name = "Cache-Control", .value = "no-store" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/challenge/vercel")) {
        return req.respond("<title>Vercel Security Checkpoint</title>", .{
            .status = .too_many_requests,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
                .{ .name = "x-vercel-mitigated", .value = "challenge" },
            },
        });
    }

    if (std.mem.startsWith(u8, path, "/status/")) {
        const code = try std.fmt.parseInt(u16, path["/status/".len..], 10);
        return req.respond("", .{ .status = @fromBackingInt(@intCast(code)) });
    }

    if (std.mem.eql(u8, path, "/xhr/reason")) {
        return req.respond("", .{
            .status = .service_unavailable,
            .reason = "HOUSTON WE HAVE A",
        });
    }

    if (std.mem.eql(u8, path, "/xhr/duplicate_headers")) {
        return req.respond("", .{
            .extra_headers = &.{
                .{ .name = "X-B", .value = "1" },
                .{ .name = "X-A", .value = "a" },
                .{ .name = "X-B", .value = "2, 3" },
                .{ .name = "X_C", .value = "c" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr/401")) {
        return req.respond("No", .{
            .status = .unauthorized,
            .extra_headers = &.{
                .{ .name = "WWW-Authenticate", .value = "Basic realm=\"test\"" },
            },
        });
    }

    // /auth/{server,proxy}/{same,cross}: challenges the first request (401
    // or 407), then redirects the retry to /echo-authorization on this host
    // (same) or the other loopback host (cross).
    if (std.mem.startsWith(u8, path, "/auth/")) {
        const rest = path["/auth/".len..];
        const proxy = std.mem.startsWith(u8, rest, "proxy/");
        const challenge = if (proxy) !auth_proxy_challenged.swap(true, .acq_rel) else blk: {
            var it = req.iterateHeaders();
            while (it.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "authorization")) break :blk false;
            }
            break :blk true;
        };
        if (challenge) {
            return req.respond("No", .{
                .status = if (proxy) .proxy_auth_required else .unauthorized,
                .extra_headers = &.{
                    .{ .name = if (proxy) "Proxy-Authenticate" else "WWW-Authenticate", .value = "Basic realm=\"test\"" },
                },
            });
        }
        if (proxy) auth_proxy_challenged.store(false, .release);
        const host = if (std.mem.endsWith(u8, rest, "/cross")) "localhost" else "127.0.0.1";
        var location_buf: [64]u8 = undefined;
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = try std.mem.print(&location_buf, "http://{s}:9582/echo-authorization", .{host}) },
            },
        });
    }

    if (std.mem.eql(u8, path, "/echo-authorization")) {
        var it = req.iterateHeaders();
        var value: []const u8 = "NONE";
        while (it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
                value = header.value;
                break;
            }
        }
        return req.respond(value, .{});
    }

    if (std.mem.eql(u8, path, "/xhr/500")) {
        return req.respond("Internal Server Error", .{
            .status = .internal_server_error,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr/bad_gzip")) {
        return req.respond("not actually gzip", .{
            .extra_headers = &.{
                .{ .name = "Content-Encoding", .value = "gzip" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr/no_content_type")) {
        return req.respond("untyped", .{});
    }

    if (std.mem.eql(u8, path, "/xhr/latin1")) {
        return req.respond("caf\xe9", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain; charset=iso-8859-1" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr/shift_jis")) {
        return req.respond("\x82\xa0\x93\xfa", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain; charset=Shift_JIS" },
            },
        });
    }

    // Latin-1 documents for responseXML and responseType "document".
    if (std.mem.eql(u8, path, "/xhr/latin1.html")) {
        return req.respond("<p>caf\xe9</p>", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=windows-1252" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr/latin1_meta.html")) {
        return req.respond("<meta charset=windows-1252><p>caf\xe9</p>", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr/latin1.xml")) {
        return req.respond("<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><r>caf\xe9</r>", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/xml" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr/latin1_header.xml")) {
        return req.respond("<r>caf\xe9</r>", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "application/xml; charset=iso-8859-1" },
            },
        });
    }

    // A UTF-8 BOM that contradicts the Content-Type charset.
    if (std.mem.eql(u8, path, "/xhr/utf8_bom.html")) {
        return req.respond("\xEF\xBB\xBF<p>caf\xC3\xA9</p>", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=windows-1252" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr/utf16le_bom")) {
        return req.respond("\xFF\xFEh\x00i\x00", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/xhr/binary")) {
        return req.respond(&.{ 0, 0, 1, 2, 0, 0, 9 }, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "application/octet-stream" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/sse/simple")) {
        // A complete stream: default + custom event types, multi-line data,
        // an id, and a comment. The connection closes right after; the test
        // close()s before the (1s) reconnect fires.
        return req.respond("retry: 1000\ndata: first\n\n: comment\nid: 42\nevent: custom\ndata: a\ndata: b\n\n", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/event-stream" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/stop_loading/streaming.html")) {
        var send_buffer: [1024]u8 = undefined;
        var res = try req.respondStreaming(&send_buffer, .{
            .respond_options = .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
                },
            },
        });
        try res.writer.writeAll("<html><body><p id=first>first</p>");
        try res.writer.flush();
        try res.flush();
        lp.io.sleep(.fromMilliseconds(1500), .awake) catch {};
        try res.writer.writeAll("<p id=second>second</p></body></html>");
        try res.writer.flush();
        return res.end();
    }

    if (std.mem.eql(u8, path, "/sse/streaming")) {
        sse_flag.store(false, .release);
        var send_buffer: [1024]u8 = undefined;
        var res = try req.respondStreaming(&send_buffer, .{
            .respond_options = .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/event-stream" },
                },
            },
        });
        try res.writer.writeAll("data: first\n\n");
        try res.writer.flush();
        try res.flush();

        // Proof of progressive delivery: "second" is only sent once the
        // client has reacted to "first" (by fetching /sse/flag), which it
        // can only do if "first" was delivered while this response was
        // still streaming.
        var waited: usize = 0;
        while (!sse_flag.load(.acquire) and waited < 5000) : (waited += 10) {
            lp.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        if (sse_flag.load(.acquire)) {
            // split mid-line to exercise buffering across chunks
            try res.writer.writeAll("data: sec");
            try res.writer.flush();
            try res.flush();
            lp.io.sleep(.fromMilliseconds(20), .awake) catch {};
            try res.writer.writeAll("ond\n\n");
            try res.writer.flush();
            try res.flush();
        }
        return res.end();
    }

    if (std.mem.eql(u8, path, "/sse/flag")) {
        sse_flag.store(true, .release);
        return req.respond("", .{});
    }

    if (std.mem.eql(u8, path, "/sse/reconnect")) {
        if (sse_reconnect_hits.fetchAdd(1, .monotonic) == 0) {
            return req.respond("retry: 10\ndata: one\n\n", .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/event-stream" },
                },
            });
        }
        return req.respond("data: two\n\n", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/event-stream" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/sse/long_retry")) {
        return req.respond("retry: 60000\ndata: x\n\n", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/event-stream" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/sse/404")) {
        return req.respond("data: x\n\n", .{
            .status = .not_found,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/event-stream" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/sse/badmime")) {
        return req.respond("data: x\n\n", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/styles/important-cascade.css")) {
        return req.respond(".no-js-flex { display: none !important; }", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/css" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/styles/images.css") or std.mem.eql(u8, path, "/styles/copy/images.css")) {
        // css/computed_cascade.html: a relative url() is the sheet's. The
        // copy: css/shadow_sheet_url.html, the same rules at another url
        return req.respond(".ext-bg { background-image: url(rel.png); } .ext-bg-short { background: url('../up.png') no-repeat; }", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/css" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/styles/visibility.css")) {
        // Used by css/external_stylesheet.html — drives the visibility
        // cascade through StyleManager via Frame.loadExternalStylesheet
        // so a `.ext-hide` element is observable to checkVisibility().
        return req.respond(".ext-hide { display: none; }", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/css" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/styles/visibility2.css")) {
        // Second visibility sheet used by the href-change regression test:
        // mutating link.href must replace the cached sheet's rules in place,
        // not append a new entry to document.styleSheets.
        return req.respond(".ext-hide-2 { display: none; }", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/css" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/styles/color-scheme.css")) {
        // css/stylesheet_media.html links it with a `prefers-color-scheme`
        // media query.
        return req.respond(".scheme-hide { display: none; }", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/css" },
            },
        });
    }

    // Latin-1 bytes in the reason phrase, a header name and a header value.
    if (std.mem.eql(u8, path, "/latin1_response")) {
        return req.respond("latin1", .{
            .reason = "Caf\xE9",
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain" },
                .{ .name = "X-Latin1", .value = "La\xA0Paz" },
                .{ .name = "X-Caf\xE9", .value = "1" },
            },
        });
    }

    // Latin-1 sheets for css/stylesheet_charset.html: undecoded, the 0xE9
    // swallows the bytes after it and the rule that follows is lost.
    if (std.mem.eql(u8, path, "/styles/latin1-header.css")) {
        return req.respond("/* caf\xE9 */ .by-header { display: none; --name: \"caf\xE9\"; }", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/css; charset=iso-8859-1" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/styles/latin1-at-charset.css")) {
        return req.respond("@charset \"windows-1252\"; /* caf\xE9 */ .by-at-charset { display: none; }", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/css" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/styles/truncated-utf8.css")) {
        return req.respond(".before-truncated { display: none; } \xE2", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/css" },
            },
        });
    }

    // Latin-1 scripts for page/script_charset.html. /scripts/latin1/<name>.js
    // and /scripts/latin1-header/<name>.js set window[<name>], the latter
    // declaring its charset.
    if (std.mem.eql(u8, path, "/scripts/bom-over-header.js")) {
        return req.respond("\xEF\xBB\xBFwindow.byBom = 'caf\xC3\xA9';", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/javascript; charset=iso-8859-1" },
            },
        });
    }

    const declares_charset = std.mem.startsWith(u8, path, "/scripts/latin1-header/");
    if (declares_charset or std.mem.startsWith(u8, path, "/scripts/latin1/")) {
        const body = try std.fmt.allocPrint(req_allocator, "window['{s}'] = 'caf\xE9';", .{std.fs.path.stem(path)});
        const content_type = if (declares_charset) "text/javascript; charset=iso-8859-1" else "text/javascript";
        return req.respond(body, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = content_type },
            },
        });
    }

    if (std.mem.eql(u8, path, "/styles/404.css")) {
        return req.respond("/* unused */", .{
            .status = .not_found,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/css" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/styles/large.css")) {
        // Over 2 MiB, with the rule under test last. The bulk is a comment:
        // ~100k real rules took most of the test's time budget in debug CI.
        const tail = "*/ .large-hide { display: none; }";
        const body = try req_allocator.alloc(u8, 5 * 1024 * 1024 / 2 + tail.len);
        body[0..2].* = "/*".*;
        @memset(body[2 .. body.len - tail.len], ' ');
        @memcpy(body[body.len - tail.len ..], tail);
        return req.respond(body, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/css" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/styles/oversize.css")) {
        // Body that exceeds Frame.MAX_STYLESHEET_BYTES — written as a
        // long sequence of valid declarations so the response itself parses
        // fine and the error path is exercised by the size cap, not by a
        // CSS parse failure.
        const chunk = ".pad { color: #abcdef; } "; // 25 bytes
        const repeats = (Frame.MAX_STYLESHEET_BYTES / chunk.len) + 1024;
        var body = try std.ArrayList(u8).initCapacity(req_allocator, chunk.len * repeats);
        for (0..repeats) |_| body.appendSliceAssumeCapacity(chunk);
        return req.respond(body.items, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/css" },
            },
        });
    }

    // startsWith: a query string gives a distinct URL.
    if (std.mem.startsWith(u8, path, "/media/30s.mp4")) {
        return respondRange(req, @embedFile("browser/tests/fixtures/media/30s_faststart.mp4"), "video/mp4", true);
    }
    if (std.mem.startsWith(u8, path, "/media/30s.webm")) {
        return respondRange(req, @embedFile("browser/tests/fixtures/media/30s.webm"), "video/webm", true);
    }
    // Its moov is after more media data than one request reads.
    if (std.mem.startsWith(u8, path, "/media/moov_last.mp4")) {
        return respondRange(req, @embedFile("browser/tests/fixtures/media/30s_moov_last.mp4"), "video/mp4", true);
    }
    if (std.mem.startsWith(u8, path, "/media/redirect.mp4")) {
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = "/media/moov_last.mp4?redirected" },
            },
        });
    }
    if (std.mem.startsWith(u8, path, "/media/no_range.mp4")) {
        return respondRange(req, @embedFile("browser/tests/fixtures/media/30s_moov_last.mp4"), "video/mp4", false);
    }
    if (std.mem.startsWith(u8, path, "/media/page.mp4")) {
        return req.respond("<!DOCTYPE html><p>not a video", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html" },
            },
        });
    }
    if (std.mem.startsWith(u8, path, "/media/error.mp4")) {
        return req.respond("{\"error\":\"stream unavailable\"}", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "application/json" },
            },
        });
    }
    if (std.mem.startsWith(u8, path, "/media/live.m3u8")) {
        return req.respond("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXTINF:2.0,\nsegment0.ts\n", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain" },
            },
        });
    }
    if (std.mem.startsWith(u8, path, "/media/404")) {
        return req.respond("not here", .{
            .status = .not_found,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain" },
            },
        });
    }

    if (std.mem.startsWith(u8, path, "/images/ok.png")) {
        // Padded past HttpClient.Request.PARTIAL_DRAIN_MAX. Decoders ignore
        // what follows the PNG's IEND chunk.
        const png = @embedFile("browser/tests/fixtures/images/1000x750.png");
        const body = try req_allocator.alloc(u8, 16 * 1024 + 1);
        @memset(body, 'x');
        @memcpy(body[0..png.len], png);
        return req.respond(body, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "image/png" },
            },
        });
    }

    // startsWith, not eql: a caller can append a query string to get distinct
    // URLs (and so distinct transfers) off this one route.
    if (std.mem.startsWith(u8, path, "/images/small.png")) {
        return req.respond(@embedFile("browser/tests/fixtures/images/320x240.png"), .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "image/png" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/images/photo.jpg")) {
        return req.respond(@embedFile("browser/tests/fixtures/images/1000x750.jpg"), .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "image/jpeg" },
            },
        });
    }

    // No Content-Length: whether the body is small enough to drain can only
    // be decided as it arrives.
    if (std.mem.eql(u8, path, "/images/chunked.png")) {
        var send_buffer: [1024]u8 = undefined;
        var res = try req.respondStreaming(&send_buffer, .{
            .respond_options = .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "image/svg+xml" },
                },
            },
        });
        try res.writer.writeAll("<svg xmlns=\"http://www.w3.org/2000/svg\"/>");
        try res.writer.flush();
        return res.end();
    }

    if (std.mem.startsWith(u8, path, "/images/404.png")) {
        return req.respond("not here", .{
            .status = .not_found,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/images/500.png")) {
        return req.respond("boom", .{
            .status = .internal_server_error,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/images/redirect.png")) {
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = "/images/ok.png" },
            },
        });
    }

    if (std.mem.startsWith(u8, path, "/report_navigation?")) {
        // Tells the opener what the navigation sent: its Referer, and whether
        // the location_initiator (SameSite=Strict) cookie was there.
        var it = req.iterateHeaders();
        var referer: []const u8 = "NONE";
        var strict_cookie = false;
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "Referer")) {
                referer = h.value;
            } else if (std.ascii.eqlIgnoreCase(h.name, "Cookie")) {
                strict_cookie = std.mem.find(u8, h.value, "location_initiator=1") != null;
            }
        }
        var html_buf: [1024]u8 = undefined;
        const html = try std.mem.print(
            &html_buf,
            "<script>opener.postMessage({{navigation: '{s}', referer: '{s}', strict_cookie: {}}}, '*')</script>",
            .{ path["/report_navigation?".len..], referer, strict_cookie },
        );
        return req.respond(html, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/echo_referer")) {
        // Echo the request's Referer header back as HTML so tests can assert
        // what Referer the navigation sent. Used by the cross-page Referer test.
        var it = req.iterateHeaders();
        var referer: []const u8 = "NONE";
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "Referer")) {
                referer = h.value;
                break;
            }
        }
        var html_buf: [512]u8 = undefined;
        const html = try std.mem.print(&html_buf, "<html><body>referer={s}</body></html>", .{referer});
        return req.respond(html, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
                .{ .name = "Access-Control-Allow-Origin", .value = origin(req) orelse "*" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/referer_link.html")) {
        // Page with an anchor link to /echo_referer. The test clicks the link
        // via JS and asserts the resulting page reports Referer = this page.
        return req.respond(
            "<html><body><a id=\"link\" href=\"/echo_referer\">go</a></body></html>",
            .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
                },
            },
        );
    }

    if (std.mem.eql(u8, path, "/echo_method")) {
        // Echo the request method back as HTML so tests can assert on what
        // method the navigation used. Used by the Page.reload-replays-POST test.
        const method_name = @tagName(req.head.method);
        var html_buf: [128]u8 = undefined;
        const html = try std.mem.print(&html_buf, "<html><body>method={s}</body></html>", .{method_name});
        return req.respond(html, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
            },
        });
    }

    const store_origin = std.mem.startsWith(u8, path, "/beacon/store_origin/");
    if (store_origin or std.mem.startsWith(u8, path, "/beacon/store/")) {
        const prefix = if (store_origin) "/beacon/store_origin/" else "/beacon/store/";
        // Copied: reading the body invalidates the head's strings.
        const id = try req_allocator.dupe(u8, path[prefix.len..]);
        var content_type: []const u8 = "(missing)";
        var origin_header: []const u8 = "none";
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "content-type")) content_type = try req_allocator.dupe(u8, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "origin")) origin_header = try req_allocator.dupe(u8, h.value);
        }
        var body_buf: [4096]u8 = undefined;
        const body = if (req.head.method.requestHasBody())
            try (try req.readerExpectContinue(&body_buf)).allocRemaining(req_allocator, .limited(128 * 1024))
        else
            "";

        if (id.len <= 32) {
            beacon_mutex.lockUncancelable(lp.io);
            defer beacon_mutex.unlock(lp.io);
            if (beacon_record_count < beacon_records.len) {
                const r = &beacon_records[beacon_record_count];
                beacon_record_count += 1;
                @memcpy(r.id[0..id.len], id);
                r.id_len = id.len;
                const shown = body[0..@min(body.len, 64)];
                const line = if (store_origin)
                    std.mem.print(&r.record, "{s}", .{origin_header}) catch ""
                else
                    std.mem.print(&r.record, "{s}|{s}|{d}|{s}", .{ @tagName(req.head.method), content_type, body.len, shown }) catch "";
                r.record_len = line.len;
            }
        }
        return req.respond("", .{});
    }

    if (std.mem.startsWith(u8, path, "/beacon/read/")) {
        var buf: [256]u8 = undefined;
        const record = blk: {
            beacon_mutex.lockUncancelable(lp.io);
            defer beacon_mutex.unlock(lp.io);
            const r = beaconRecord(path["/beacon/read/".len..]) orelse break :blk "(missing)";
            const len = r.record_len;
            @memcpy(buf[0..len], r.record[0..len]);
            break :blk buf[0..len];
        };
        return req.respond(record, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain; charset=utf-8" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/echo_body") or std.mem.startsWith(u8, path, "/echo_body?charset=") or std.mem.startsWith(u8, path, "/echo_body?type=")) {
        // Echo the request body back verbatim, so tests can assert on the bytes
        // a request actually sent rather than just on its status. `?charset=`
        // sets the charset the response declares, `?type=` its whole Content-Type.
        // Built before reading the body, which reuses the buffer path is in.
        const content_type = if (std.mem.startsWith(u8, path, "/echo_body?type="))
            try req_allocator.dupe(u8, path["/echo_body?type=".len..])
        else
            try std.fmt.allocPrint(req_allocator, "text/plain; charset={s}", .{if (std.mem.findScalar(u8, path, '=')) |i| path[i + 1 ..] else "utf-8"});
        var body_buf: [4096]u8 = undefined;
        const body = if (req.head.method.requestHasBody())
            try req.readerExpectNone(&body_buf).allocRemaining(req_allocator, .limited(body_buf.len))
        else
            "";
        return req.respond(body, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = content_type },
            },
        });
    }

    if (std.mem.eql(u8, path, "/echo_brotli")) {
        // Echo the request body back as `Content-Encoding: br`, so the HTTP
        // client decodes it; checks CompressionStream('brotli') output with a
        // decoder that isn't ours.
        var body_buf: [4096]u8 = undefined;
        const body = try req.readerExpectNone(&body_buf).allocRemaining(req_allocator, .limited(4 * 1024 * 1024));
        return req.respond(body, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "application/octet-stream" },
                .{ .name = "Content-Encoding", .value = "br" },
            },
        });
    }

    // The /download_tool copy sits under that fixture's cookie scope.
    if (std.mem.eql(u8, path, "/echo_headers") or std.mem.eql(u8, path, "/download_tool/echo_headers")) {
        if (req.head.method == .OPTIONS) {
            return req.respond("", .{
                .extra_headers = &.{
                    .{ .name = "Access-Control-Allow-Origin", .value = origin(req) orelse "*" },
                    .{ .name = "Access-Control-Allow-Methods", .value = "GET" },
                    .{ .name = "Access-Control-Allow-Headers", .value = "x-hop" },
                },
            });
        }

        // Echo every request header back as "name: value" lines, so tests
        // can assert on the headers a request actually sent.
        var buf: [8192]u8 = undefined;
        var pos: usize = 0;
        var it = req.iterateHeaders();
        while (it.next()) |header| {
            const line = try std.mem.print(buf[pos..], "{s}: {s}\n", .{ header.name, header.value });
            pos += line.len;
        }
        return req.respond(buf[0..pos], .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain; charset=utf-8" },
                .{ .name = "Access-Control-Allow-Origin", .value = origin(req) orelse "*" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/cors_expose_headers_listed")) {
        // Cross-origin response listing X-Secret in Access-Control-Expose-Headers
        // (it must stay visible), alongside X-Hidden, which isn't listed
        // (it must stay hidden even though the response is otherwise allowed).
        return req.respond("", .{
            .extra_headers = &.{
                .{ .name = "Access-Control-Allow-Origin", .value = origin(req) orelse "*" },
                .{ .name = "Access-Control-Expose-Headers", .value = "X-Secret" },
                .{ .name = "X-Secret", .value = "s3cr3t" },
                .{ .name = "X-Hidden", .value = "shh" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/cors_expose_headers_unlisted")) {
        // Same custom header, but not listed in Access-Control-Expose-Headers:
        // it must be hidden from a cross-origin caller, even though the
        // response allows the origin.
        return req.respond("", .{
            .extra_headers = &.{
                .{ .name = "Access-Control-Allow-Origin", .value = origin(req) orelse "*" },
                .{ .name = "X-Secret", .value = "s3cr3t" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/cors_vary") or std.mem.eql(u8, path, "/cors_vary_star")) {
        // Cross-origin response with a Vary that CORS filtering hides from
        // JS. The Cache API must still honor it.
        return req.respond("vary", .{
            .extra_headers = &.{
                .{ .name = "Access-Control-Allow-Origin", .value = origin(req) orelse "*" },
                .{ .name = "Vary", .value = if (std.mem.endsWith(u8, path, "_star")) "*" else "Accept" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/set_cookie")) {
        return req.respond("", .{
            .extra_headers = &.{
                .{ .name = "Set-Cookie", .value = "lp_hidden=1; Path=/set_cookie_scope" },
                .{ .name = "X-Visible", .value = "yes" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/redirect_same_echo_headers")) {
        // Same-origin 302 to /echo_headers: Authorization must survive the hop.
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = "/echo_headers" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/redirect_cross_echo_headers")) {
        // 302 to /echo_headers on the localhost alias — a cross-origin hop, so
        // Authorization must be stripped before the request is re-sent.
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = "http://localhost:9582/echo_headers" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/redirect_a_b_a")) {
        // 302 to the localhost alias, which itself 302s back to 127.0.0.1 —
        // an A -> B -> A chain. Even though the final URL is back on the
        // requesting origin, the hop through B must leave the response
        // permanently CORS-tainted (response.type === 'cors' in fetch,
        // cross-origin header stripping in XHR), not reset to "basic".
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = "http://localhost:9582/redirect_b_a" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/redirect_b_a")) {
        // Second hop of the A -> B -> A chain: back to the original origin,
        // landing on an endpoint that exposes one header and withholds
        // another. If the chain were wrongly reset to "basic" on return to
        // A, the hidden header would wrongly become visible. Once
        // cross-origin-tainted, every response in the chain — including this
        // redirect itself — must pass the CORS check, so it needs ACAO.
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Access-Control-Allow-Origin", .value = origin(req) orelse "*" },
                .{ .name = "Location", .value = "http://127.0.0.1:9582/cors_expose_headers_listed" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/redirect_same_echo_referer")) {
        // Same-origin 302 to /echo_referer: the full Referer must survive the hop.
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = "/echo_referer" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/redirect_cross_echo_referer")) {
        // 302 to /echo_referer on the localhost alias — a cross-origin hop, so
        // the Referer must be recomputed at the redirect (stripped to origin
        // under the default policy) rather than re-sent in full.
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = "http://localhost:9582/echo_referer" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/redirect_to_echo")) {
        // 302 to /echo_method. Used by the Page.reload-after-redirect test to
        // confirm a POST→302→GET chain doesn't replay POST on reload.
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = "/echo_method" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/download/report.csv")) {
        // A file download: Content-Disposition: attachment drives the
        // Browser.setDownloadBehavior path (issue #2701).
        return req.respond("col1,col2\nhello,world\n42,1337\n", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/csv" },
                .{ .name = "Content-Disposition", .value = "attachment; filename=\"report.csv\"" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/download/missing.csv")) {
        // A download the server fails: its body must not be written.
        return req.respond("not found", .{
            .status = .not_found,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain" },
                .{ .name = "Content-Disposition", .value = "attachment; filename=\"missing.csv\"" },
            },
        });
    }

    // goto-timeout fixtures: a page whose parser-blocking <script src> answers
    // after `delay_ms`, so a navigation wait must give up while a subresource
    // fetch is still in flight.
    if (std.mem.startsWith(u8, path, "/goto_timeout/page")) {
        const body = try std.fmt.allocPrint(req_allocator, "<!doctype html><html><head><title>goto timeout</title></head><body><p id=\"status\">pending</p><script src=\"/goto_timeout/script.js?delay_ms={d}\"></script></body></html>", .{delayMs(path)});
        return req.respond(body, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
            },
        });
    }

    if (std.mem.startsWith(u8, path, "/goto_timeout/script.js")) {
        lp.io.sleep(.fromMilliseconds(@intCast(delayMs(path))), .awake) catch {};
        return req.respond("document.getElementById('status').textContent = 'script ran';", .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "application/javascript" },
            },
        });
    }

    // Fixture for the browser `download` tool tests. Its cookie is scoped to
    // this path prefix, so it can't reach the handlers other tests on the
    // shared session rely on.
    if (std.mem.eql(u8, path, "/download_tool/no_content")) {
        return req.respond("", .{ .status = .no_content });
    }

    if (std.mem.eql(u8, path, "/status/205")) {
        return req.respond("", .{ .status = .reset_content });
    }

    if (std.mem.eql(u8, path, "/download_tool/redirect")) {
        return req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Set-Cookie", .value = "lp_redirect=1; Path=/download_tool" },
                .{ .name = "Location", .value = "/download_tool/echo_headers" },
            },
        });
    }

    if (std.mem.startsWith(u8, path, "/src/browser/tests/")) {
        if (std.mem.find(u8, path, "held=1") != null) {
            // Capped, so a test that fails before releasing can't hang the suite.
            var waited: usize = 0;
            while (hold_loads.load(.acquire) and waited < 10_000) : (waited += 5) {
                lp.io.sleep(.fromMilliseconds(5), .awake) catch {};
            }
        }
        const delay_ms = delayMs(path);
        if (delay_ms > 0) {
            lp.io.sleep(.fromMilliseconds(@intCast(delay_ms)), .awake) catch {};
        }
        // strip off leading / so that it's relative to CWD
        return TestHTTPServer.sendFile(req, path[1..]);
    }

    if (std.mem.startsWith(u8, path, "/raw/")) {
        return serveRaw(req, path["/raw/".len..]);
    }

    if (std.mem.eql(u8, path, "/favicon.ico")) {
        return req.respond("", .{ .status = .not_found });
    }

    return req.respond("not found", .{ .status = .not_found });
}

/// A stand-in for TypeSafe System One. `classify` asserts exact answers for
/// names it knows, so those come from a fixed body that deliberately leaves
/// most presets unanswered. `acceptCookies` and `login` cannot: their choices
/// are keyed by registry node ids, which differ per run, so an answer has to
/// be built from the request that asked.
fn systemOne(req: *std.http.Server.Request, arena: std.mem.Allocator) !void {
    const classify_answers =
        \\{
        \\  "model": "jev-1.16.0",
        \\  "answers": {
        \\    "isBlocked": {"type": "noul", "noul": 0.95},
        \\    "isCaptcha": {"type": "noul", "noul": 0.05},
        \\    "is_blocked": {"type": "noul", "noul": 0.95},
        \\    "__category": {"type": "choice", "choice": "product", "probabilities": {"product": 0.95, "catalog": 0.05}, "confidence": 0.95},
        \\    "page_type": {"type": "choice", "choice": "product", "probabilities": {"product": 0.9, "catalog": 0.1}, "confidence": 0.9},
        \\    "completeness": {"type": "score", "score": 1.8, "legend": {"0": "empty", "1": "partial", "2": "full"}, "probabilities": {"0": 0.05, "1": 0.1, "2": 0.85}, "confidence": 0.85}
        \\  }
        \\}
    ;

    if (hasKey(req, blocked_key)) {
        return req.respond(
            \\{"prompt_feedback": {"block_reason": "safety", "block_reason_message": "blocked by the mock"}}
        , .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }} });
    }

    const no_verify = hasKey(req, no_verify_key);
    // Long enough that a caller blocking on the answer visibly stops its own
    // page, and short enough not to slow the suite down.
    if (hasKey(req, slow_key)) lp.io.sleep(.fromMilliseconds(400), .awake) catch {};

    var body_buf: [64 * 1024]u8 = undefined;
    const body = if (req.head.method.requestHasBody())
        try req.readerExpectNone(&body_buf).allocRemaining(arena, .limited(body_buf.len))
    else
        "";

    const answers = fixed: {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch
            break :fixed classify_answers;
        const questions = switch (parsed.object.get("questions") orelse .null) {
            .object => |o| o,
            else => break :fixed classify_answers,
        };
        break :fixed switch (requestKind(questions)) {
            .other => classify_answers,
            .deciding => try answerAsked(arena, questions, true, std.ascii.findIgnoreCase(body, banner_label) != null),
            .verifying => if (no_verify)
                return req.respond("the verification service is down", .{
                    .status = .internal_server_error,
                    .extra_headers = &.{.{ .name = "Content-Type", .value = "text/plain" }},
                })
            else
                try answerAsked(arena, questions, false, std.ascii.findIgnoreCase(body, banner_label) != null),
        };
    };
    return req.respond(answers, .{
        .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
    });
}

/// What a request is: the one that decides, which offers page elements to
/// choose between; the verification re-read that follows it, which asks the
/// wall questions alone; or neither, which is `classify` asking something else.
fn requestKind(asked: std.json.ObjectMap) enum { deciding, verifying, other } {
    var all_walls = asked.count() > 0;
    var it = asked.iterator();
    while (it.next()) |entry| {
        if (hintFor(entry.key_ptr.*) != null) return .deciding;
        if (!isWall(entry.key_ptr.*)) all_walls = false;
    }
    return if (all_walls) .verifying else .other;
}

/// An answer per question asked. `deciding` is the request that offers
/// elements; by the time the re-read asks, the fixture has taken the banner
/// away or signed in, so its wall questions answer no.
fn answerAsked(arena: std.mem.Allocator, asked: std.json.ObjectMap, deciding: bool, banner_in_state: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };

    try jw.beginObject();
    try jw.objectField("model");
    try jw.write("jev-1.16.0");
    try jw.objectField("answers");
    try jw.beginObject();

    // The mock sees the questions, not the page: one that offered no field
    // looking like a password is one that asks for it on a later step.
    const later_step = pickFor(arena, asked, lp.tools.login.password_key) == null;

    var it = asked.iterator();
    while (it.next()) |entry| {
        const question = switch (entry.value_ptr.*) {
            .object => |o| o,
            else => continue,
        };
        const kind = switch (question.get("type") orelse .null) {
            .string => |s| s,
            else => continue,
        };
        const key = entry.key_ptr.*;
        try jw.objectField(key);
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write(kind);
        if (std.mem.eql(u8, kind, "choice")) {
            const options: std.json.ObjectMap = switch (question.get("criteria") orelse .null) {
                .object => |o| o,
                else => .empty,
            };
            const pick = pickOption(arena, options, hintFor(key)) orelse lp.tools.choose.none_key;
            try jw.objectField("choice");
            try jw.write(pick);
            // Rejected unless the probabilities cover exactly the options
            // offered and sum to 1, with the choice as their argmax.
            const n = options.count();
            const chosen: f64 = if (n < 2) 1 else 0.7;
            const even: f64 = if (n < 2) 0 else (1 - chosen) / @as(f64, @floatFromInt(n - 1));
            // Where a candidate was chosen, `none` keeps a token share and the
            // others outrank it, as a model's answer would.
            const spread = n > 2 and !std.mem.eql(u8, pick, lp.tools.choose.none_key);
            const none_share: f64 = if (spread) 0.05 else even;
            const share: f64 = if (spread) (1 - chosen - none_share) / @as(f64, @floatFromInt(n - 2)) else even;
            try jw.objectField("probabilities");
            try jw.beginObject();
            var option = options.iterator();
            while (option.next()) |o| {
                const option_key = o.key_ptr.*;
                try jw.objectField(option_key);
                try jw.write(if (std.mem.eql(u8, option_key, pick))
                    chosen
                else if (std.mem.eql(u8, option_key, lp.tools.choose.none_key))
                    none_share
                else
                    share);
            }
            try jw.endObject();
            try jw.objectField("confidence");
            try jw.write(0.9);
        } else {
            const noul: f64 = if (yesTo(key, deciding, later_step, banner_in_state)) 0.95 else 0.05;
            try jw.objectField(kind);
            try jw.write(noul);
        }
        try jw.endObject();
    }

    try jw.endObject();
    try jw.endObject();
    return out.written();
}

/// The consent fixtures label their dialog with this, so the state a request
/// carries shows whether the banner is still on the page.
const banner_label = "Cookie notice";

/// The API key a test sets to fail the verification re-read, while the
/// decision before it is answered as usual.
pub const no_verify_key = "test-key-no-verify";

/// The API key a test sets to answer slowly.
pub const slow_key = "test-key-slow";

/// The API key a test sets for Gemini to refuse the input.
pub const blocked_key = "test-key-blocked";

/// TypeSafe sends the key as a bearer token, Gemini in `x-goog-api-key`.
fn hasKey(req: *std.http.Server.Request, key: []const u8) bool {
    var it = req.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization")) return std.mem.endsWith(u8, h.value, key);
        if (std.ascii.eqlIgnoreCase(h.name, "x-goog-api-key")) return std.mem.eql(u8, h.value, key);
    }
    return false;
}

fn yesTo(key: []const u8, deciding: bool, later_step: bool, banner_in_state: bool) bool {
    // The one question the mock answers from the page: whether the banner's
    // label is in the state it was sent.
    if (std.mem.eql(u8, key, lp.tools.consent.wall_key)) return banner_in_state;
    if (!deciding) return false;
    if (std.mem.eql(u8, key, lp.tools.login.multi_step_key)) return later_step;
    return isWall(key);
}

fn isWall(key: []const u8) bool {
    return std.mem.eql(u8, key, lp.tools.consent.wall_key) or std.mem.eql(u8, key, lp.tools.login.wall_key) or
        std.mem.eql(u8, key, lp.tools.login.error_key);
}

// The `delay_ms=<n>` query value, or 0 when absent or malformed.
fn delayMs(path: []const u8) u64 {
    const pos = std.mem.find(u8, path, "delay_ms=") orelse return 0;
    const digits_start = pos + "delay_ms=".len;
    var end = digits_start;
    while (end < path.len and std.ascii.isDigit(path[end])) : (end += 1) {}
    return std.fmt.parseInt(u64, path[digits_start..end], 10) catch 0;
}

/// What a question is looking for, as a word its option's description carries.
fn hintFor(key: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, key, lp.tools.consent.control_key)) return "accept";
    if (std.mem.eql(u8, key, lp.tools.login.user_key)) return "user";
    if (std.mem.eql(u8, key, lp.tools.login.password_key)) return "password";
    if (std.mem.eql(u8, key, lp.tools.login.submit_key)) return "sign";
    return null;
}

/// How the question under `key` would be answered, or null when nothing
/// offered fits it.
fn pickFor(arena: std.mem.Allocator, asked: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const question = switch (asked.get(key) orelse return null) {
        .object => |o| o,
        else => return null,
    };
    const options: std.json.ObjectMap = switch (question.get("criteria") orelse .null) {
        .object => |o| o,
        else => return null,
    };
    return pickOption(arena, options, hintFor(key));
}

/// The first option whose description mentions the hint — a stand-in for the
/// model's judgment, so the test exercises the question and answer plumbing
/// rather than a canned node id. When nothing matches, the answer is `none`:
/// a reworded fixture then fails the test that asked rather than quietly
/// picking something else.
fn pickOption(arena: std.mem.Allocator, options: std.json.ObjectMap, hint: ?[]const u8) ?[]const u8 {
    var it = options.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, lp.tools.choose.none_key) or std.mem.eql(u8, key, lp.tools.login.enter_key)) continue;
        const wanted = hint orelse return key;
        const described = std.json.Stringify.valueAlloc(arena, entry.value_ptr.*, .{}) catch continue;
        if (std.ascii.findIgnoreCase(described, wanted) != null) return key;
    }
    return null;
}

// A `Range: bytes=a-b` request gets a 206 with that slice, when `ranges`.
fn respondRange(req: *std.http.Server.Request, body: []const u8, content_type: []const u8, ranges: bool) !void {
    var range: ?[]const u8 = null;
    var it = req.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "range")) range = h.value;
    }
    const spec = range orelse "";
    if (ranges == false or std.mem.startsWith(u8, spec, "bytes=") == false) {
        return req.respond(body, .{
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = content_type },
            },
        });
    }
    const dash = std.mem.findScalar(u8, spec, '-') orelse return error.BadRange;
    const start = try std.fmt.parseInt(usize, spec["bytes=".len..dash], 10);
    const last = if (dash + 1 < spec.len) try std.fmt.parseInt(usize, spec[dash + 1 ..], 10) else body.len - 1;
    if (start >= body.len) {
        return req.respond("", .{ .status = .range_not_satisfiable });
    }
    const end = @min(last + 1, body.len);
    var buf: [64]u8 = undefined;
    const content_range = try std.mem.print(&buf, "bytes {d}-{d}/{d}", .{ start, end - 1, body.len });
    return req.respond(body[start..end], .{
        .status = .partial_content,
        .extra_headers = &.{
            .{ .name = "Content-Type", .value = content_type },
            .{ .name = "Content-Range", .value = content_range },
        },
    });
}
