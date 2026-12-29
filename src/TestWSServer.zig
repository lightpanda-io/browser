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

const sys_net = @import("sys/net.zig");
const posix = std.posix;

const TestWSServer = @This();

port: u16,
shutdown: std.atomic.Value(bool),
listener: ?posix.socket_t,

pub fn init(port: u16) TestWSServer {
    return .{
        .port = port,
        .shutdown = .init(true),
        .listener = null,
    };
}

pub fn stop(self: *TestWSServer) void {
    self.shutdown.store(true, .release);
    if (self.listener) |socket| {
        switch (@import("builtin").target.os.tag) {
            .linux => sys_net.shutdown(socket, .recv) catch {},
            else => _ = std.c.close(socket),
        }
    }
}

pub fn run(self: *TestWSServer, wg: *lp.WaitGroup) void {
    self.runImpl(wg) catch |err| {
        std.debug.print("WebSocket echo server error: {}\n", .{err});
    };
}

fn runImpl(self: *TestWSServer, wg: *lp.WaitGroup) !void {
    const socket = try sys_net.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    errdefer _ = std.c.close(socket);

    const addr: sys_net.IpAddress = .{ .ip4 = .loopback(self.port) };

    try posix.setsockopt(socket, posix.SOL.SOCKET, posix.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)));
    const sa = sys_net.sockaddrFromAddress(&addr);
    try sys_net.bind(socket, sa.ptr(), sa.len);
    try sys_net.listen(socket, 128);

    self.port = (try sys_net.boundAddress(socket)).getPort();

    self.listener = socket;
    self.shutdown.store(false, .release);
    wg.finish();

    while (!self.shutdown.load(.acquire)) {
        var client_addr: posix.sockaddr = undefined;
        var addr_len: posix.socklen_t = @sizeOf(posix.sockaddr);

        const client = sys_net.accept(socket, &client_addr, &addr_len, 0) catch |err| {
            if (self.shutdown.load(.acquire)) return;
            std.debug.print("[WS Server] Accept error: {}\n", .{err});
            continue;
        };

        const thread = std.Thread.spawn(.{}, handleClient, .{client}) catch |err| {
            std.debug.print("[WS Server] Thread spawn error: {}\n", .{err});
            _ = std.c.close(client);
            continue;
        };
        thread.detach();
    }
}

fn handleClient(client: posix.socket_t) void {
    defer _ = std.c.close(client);

    if (@hasDecl(posix.TCP, "NODELAY")) {
        posix.setsockopt(client, posix.IPPROTO.TCP, posix.TCP.NODELAY, &std.mem.toBytes(@as(c_int, 1))) catch {};
    }

    var buf: [4096]u8 = undefined;
    const n = sys_net.read(client, &buf) catch return;

    const request = buf[0..n];

    // Find Sec-WebSocket-Key
    const key_header = "Sec-WebSocket-Key: ";
    const key_start = std.mem.find(u8, request, key_header) orelse return;
    const key_line_start = key_start + key_header.len;
    const key_end = std.mem.findScalarPos(u8, request, key_line_start, '\r') orelse return;
    const key = request[key_line_start..key_end];

    // Capture the request's Cookie header value (if any) so the test
    // fixture can ask for it back via the `get-cookie` command. Copy out
    // of `request` because the WS frame loop below reuses `buf` for
    // incoming frames, invalidating the slice. Buffer is sized to match
    // `buf` since any cookie that fit in the request fits here.
    var cookie_buf: [4096]u8 = undefined;
    var cookie_len: usize = 0;
    const cookie_header = "Cookie: ";
    if (std.mem.find(u8, request, cookie_header)) |cookie_start| {
        const value_start = cookie_start + cookie_header.len;
        const value_end = std.mem.findScalarPos(u8, request, value_start, '\r') orelse value_start;
        const value = request[value_start..value_end];
        cookie_len = @min(value.len, cookie_buf.len);
        @memcpy(cookie_buf[0..cookie_len], value[0..cookie_len]);
    }

    // Same for the Origin header, exposed via the `get-origin` command.
    // Match on "\r\nOrigin: " so the obsolete Sec-WebSocket-Origin header
    // can never alias it.
    var origin_buf: [1024]u8 = undefined;
    var origin_len: usize = 0;
    const origin_header = "\r\nOrigin: ";
    if (std.mem.find(u8, request, origin_header)) |origin_start| {
        const value_start = origin_start + origin_header.len;
        const value_end = std.mem.findScalarPos(u8, request, value_start, '\r') orelse value_start;
        const value = request[value_start..value_end];
        origin_len = @min(value.len, origin_buf.len);
        @memcpy(origin_buf[0..origin_len], value[0..origin_len]);
    }

    // Compute accept key
    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update(key);
    hasher.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var hash: [20]u8 = undefined;
    hasher.final(&hash);

    var accept_key: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&accept_key, &hash);

    // Send upgrade response. A test can pin the subprotocol the server
    // selects with `?protocol=<name>`, or force a second, duplicate
    // Sec-WebSocket-Protocol header with `?multiple-protocols`.
    var resp_buf: [512]u8 = undefined;
    var resp: []const u8 = undefined;
    if (std.mem.find(u8, request, "?multiple-protocols") != null) {
        resp = std.mem.print(&resp_buf, "HTTP/1.1 101 Switching Protocols\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Accept: {s}\r\n" ++
            "Sec-WebSocket-Protocol: proto1\r\n" ++
            "Sec-WebSocket-Protocol: proto2\r\n\r\n", .{accept_key}) catch return;
    } else if (std.mem.find(u8, request, "?protocol=")) |query_start| {
        const remaining = request[query_start + "?protocol=".len ..];
        const val_end = std.mem.findAny(u8, remaining, " \r\n&") orelse remaining.len;
        resp = std.mem.print(&resp_buf, "HTTP/1.1 101 Switching Protocols\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Accept: {s}\r\n" ++
            "Sec-WebSocket-Protocol: {s}\r\n\r\n", .{ accept_key, remaining[0..val_end] }) catch return;
    } else {
        resp = std.mem.print(&resp_buf, "HTTP/1.1 101 Switching Protocols\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Accept: {s}\r\n\r\n", .{accept_key}) catch return;
    }
    _ = sys_net.write(client, resp) catch return;

    // Message loop with larger buffer for big messages
    var msg_buf: [128 * 1024]u8 = undefined;
    var recv_buf = RecvBuffer{ .buf = &msg_buf };

    // Set once we've sent a close frame (the close:CODE:REASON command); the
    // client's close frame then completes that handshake.
    var close_sent = false;
    // Set by the ignore-close command: we never answer the client's close frame.
    var ignore_close = false;
    while (true) {
        const frame = recv_buf.readFrame(client) orelse break;

        // Close frame - echo it back before closing, unless it answers ours
        if (frame.opcode == 8) {
            if (ignore_close) {
                continue;
            }
            if (!close_sent) {
                sendFrame(client, 8, "", frame.payload) catch {};
            }
            break;
        }

        // Handle commands or echo
        if (frame.opcode == 1) { // Text
            handleTextMessage(client, frame.payload, cookie_buf[0..cookie_len], origin_buf[0..origin_len]) catch |err| switch (err) {
                error.CloseSent => close_sent = true,
                error.IgnoreClose => ignore_close = true,
                error.CloseSentIgnoreClose => {
                    close_sent = true;
                    ignore_close = true;
                },
                else => break,
            };
        } else if (frame.opcode == 2) { // Binary
            handleBinaryMessage(client, frame.payload) catch break;
        }
    }
}

const Frame = struct {
    opcode: u8,
    payload: []u8,
};

const RecvBuffer = struct {
    buf: []u8,
    start: usize = 0,
    end: usize = 0,

    fn available(self: *RecvBuffer) []u8 {
        return self.buf[self.start..self.end];
    }

    fn consume(self: *RecvBuffer, n: usize) void {
        self.start += n;
        if (self.start >= self.end) {
            self.start = 0;
            self.end = 0;
        }
    }

    fn ensureBytes(self: *RecvBuffer, client: posix.socket_t, needed: usize) bool {
        while (self.end - self.start < needed) {
            // Compact buffer if needed
            if (self.end >= self.buf.len - 1024) {
                const avail = self.end - self.start;
                std.mem.copyForwards(u8, self.buf[0..avail], self.buf[self.start..self.end]);
                self.start = 0;
                self.end = avail;
            }

            const n = sys_net.read(client, self.buf[self.end..]) catch return false;
            if (n == 0) return false;
            self.end += n;
        }
        return true;
    }

    fn readFrame(self: *RecvBuffer, client: posix.socket_t) ?Frame {
        // Need at least 2 bytes for basic header
        if (!self.ensureBytes(client, 2)) return null;

        const data = self.available();
        const opcode = data[0] & 0x0F;
        const masked = (data[1] & 0x80) != 0;
        var payload_len: usize = data[1] & 0x7F;
        var header_size: usize = 2;

        // Extended payload length
        if (payload_len == 126) {
            if (!self.ensureBytes(client, 4)) return null;
            const d = self.available();
            payload_len = @as(usize, d[2]) << 8 | d[3];
            header_size = 4;
        } else if (payload_len == 127) {
            if (!self.ensureBytes(client, 10)) return null;
            const d = self.available();
            payload_len = @as(usize, d[2]) << 56 |
                @as(usize, d[3]) << 48 |
                @as(usize, d[4]) << 40 |
                @as(usize, d[5]) << 32 |
                @as(usize, d[6]) << 24 |
                @as(usize, d[7]) << 16 |
                @as(usize, d[8]) << 8 |
                d[9];
            header_size = 10;
        }

        const mask_size: usize = if (masked) 4 else 0;
        const total_frame_size = header_size + mask_size + payload_len;

        if (!self.ensureBytes(client, total_frame_size)) return null;

        const frame_data = self.available();

        // Get mask key if present
        var mask_key: [4]u8 = undefined;
        if (masked) {
            @memcpy(&mask_key, frame_data[header_size..][0..4]);
        }

        // Get payload and unmask
        const payload_start = header_size + mask_size;
        const payload = frame_data[payload_start..][0..payload_len];

        if (masked) {
            for (payload, 0..) |*b, i| {
                b.* ^= mask_key[i % 4];
            }
        }

        self.consume(total_frame_size);

        return .{ .opcode = opcode, .payload = payload };
    }
};

fn handleTextMessage(client: posix.socket_t, payload: []const u8, cookie_header: []const u8, origin_header: []const u8) !void {
    // Command: force-close - close socket immediately without close frame
    if (std.mem.eql(u8, payload, "force-close")) {
        return error.ForceClose;
    }

    // Command: ignore-close - never answer a close frame, nor hang up
    if (std.mem.eql(u8, payload, "ignore-close")) {
        return error.IgnoreClose;
    }

    // Command: close-no-hangup - send a close frame, then keep the TCP
    // connection open even once the client has answered it
    if (std.mem.eql(u8, payload, "close-no-hangup")) {
        try sendCloseFrame(client, 3001, "done");
        return error.CloseSentIgnoreClose;
    }

    // Command: get-cookie - send the Cookie header value the upgrade
    // request carried (empty string if none). Used by the cookie-on-
    // upgrade regression test.
    if (std.mem.eql(u8, payload, "get-cookie")) {
        try sendFrame(client, 1, "cookie:", cookie_header);
        return;
    }

    // Command: get-origin - send the Origin header value the upgrade
    // request carried (empty string if none). Used by the origin-on-
    // upgrade regression test.
    if (std.mem.eql(u8, payload, "get-origin")) {
        try sendFrame(client, 1, "origin:", origin_header);
        return;
    }

    // Command: send-large:N - send a message of N bytes
    if (std.mem.startsWith(u8, payload, "send-large:")) {
        const size_str = payload["send-large:".len..];
        const size = std.fmt.parseInt(usize, size_str, 10) catch return error.InvalidCommand;
        try sendLargeMessage(client, size);
        return;
    }

    // Command: send-fragmented - send messages split across continuation
    // frames, one write per frame, with a ping between two fragments
    if (std.mem.eql(u8, payload, "send-fragmented")) {
        try sendRawFrame(client, 0x02, &.{ 1, 2 });
        try sendRawFrame(client, 0x80, &.{3});
        try sendRawFrame(client, 0x01, "ab");
        try sendRawFrame(client, 0x89, "p");
        try sendRawFrame(client, 0x00, "c");
        try sendRawFrame(client, 0x80, "d");
        try sendRawFrame(client, 0x81, "end");
        return;
    }

    // Command: close:CODE:REASON - send close frame with specific code/reason
    if (std.mem.startsWith(u8, payload, "close:")) {
        const rest = payload["close:".len..];
        if (std.mem.find(u8, rest, ":")) |sep| {
            const code = std.fmt.parseInt(u16, rest[0..sep], 10) catch 1000;
            const reason = rest[sep + 1 ..];
            try sendCloseFrame(client, code, reason);
            return error.CloseSent;
        }
        return;
    }

    // Default: echo with "echo-" prefix
    const prefix = "echo-";
    try sendFrame(client, 1, prefix, payload);
}

fn handleBinaryMessage(client: posix.socket_t, payload: []const u8) !void {
    // Echo binary data back with byte 0xEE prepended as marker
    const marker = [_]u8{0xEE};
    try sendFrame(client, 2, &marker, payload);
}

fn sendFrame(client: posix.socket_t, opcode: u8, prefix: []const u8, payload: []const u8) !void {
    const total_len = prefix.len + payload.len;

    // Build header
    var header: [10]u8 = undefined;
    var header_len: usize = 2;

    header[0] = 0x80 | opcode; // FIN + opcode

    if (total_len <= 125) {
        header[1] = @intCast(total_len);
    } else if (total_len <= 65535) {
        header[1] = 126;
        header[2] = @intCast((total_len >> 8) & 0xFF);
        header[3] = @intCast(total_len & 0xFF);
        header_len = 4;
    } else {
        header[1] = 127;
        header[2] = @intCast((total_len >> 56) & 0xFF);
        header[3] = @intCast((total_len >> 48) & 0xFF);
        header[4] = @intCast((total_len >> 40) & 0xFF);
        header[5] = @intCast((total_len >> 32) & 0xFF);
        header[6] = @intCast((total_len >> 24) & 0xFF);
        header[7] = @intCast((total_len >> 16) & 0xFF);
        header[8] = @intCast((total_len >> 8) & 0xFF);
        header[9] = @intCast(total_len & 0xFF);
        header_len = 10;
    }

    _ = try sys_net.write(client, header[0..header_len]);
    if (prefix.len > 0) {
        _ = try sys_net.write(client, prefix);
    }
    if (payload.len > 0) {
        _ = try sys_net.write(client, payload);
    }
}

/// Sends a frame whose first byte (FIN bit + opcode) is given as-is.
fn sendRawFrame(client: posix.socket_t, first_byte: u8, payload: []const u8) !void {
    std.debug.assert(payload.len <= 125);
    _ = try sys_net.write(client, &.{ first_byte, @intCast(payload.len) });
    _ = try sys_net.write(client, payload);
}

fn sendLargeMessage(client: posix.socket_t, size: usize) !void {
    // Build header
    var header: [10]u8 = undefined;
    var header_len: usize = 2;

    header[0] = 0x81; // FIN + text

    if (size <= 125) {
        header[1] = @intCast(size);
    } else if (size <= 65535) {
        header[1] = 126;
        header[2] = @intCast((size >> 8) & 0xFF);
        header[3] = @intCast(size & 0xFF);
        header_len = 4;
    } else {
        header[1] = 127;
        header[2] = @intCast((size >> 56) & 0xFF);
        header[3] = @intCast((size >> 48) & 0xFF);
        header[4] = @intCast((size >> 40) & 0xFF);
        header[5] = @intCast((size >> 32) & 0xFF);
        header[6] = @intCast((size >> 24) & 0xFF);
        header[7] = @intCast((size >> 16) & 0xFF);
        header[8] = @intCast((size >> 8) & 0xFF);
        header[9] = @intCast(size & 0xFF);
        header_len = 10;
    }

    _ = try sys_net.write(client, header[0..header_len]);

    // Send payload in chunks - pattern of 'A'-'Z' repeating
    var sent: usize = 0;
    var chunk: [4096]u8 = undefined;
    while (sent < size) {
        const to_send = @min(chunk.len, size - sent);
        for (chunk[0..to_send], 0..) |*b, i| {
            b.* = @intCast('A' + ((sent + i) % 26));
        }
        _ = try sys_net.write(client, chunk[0..to_send]);
        sent += to_send;
    }
}

fn sendCloseFrame(client: posix.socket_t, code: u16, reason: []const u8) !void {
    const reason_len = @min(reason.len, 123); // Max 123 bytes for reason
    const payload_len = 2 + reason_len;

    var frame: [129]u8 = undefined; // 2 header + 2 code + 123 reason + 2 padding
    frame[0] = 0x88; // FIN + close
    frame[1] = @intCast(payload_len);
    frame[2] = @intCast((code >> 8) & 0xFF);
    frame[3] = @intCast(code & 0xFF);
    if (reason_len > 0) {
        @memcpy(frame[4..][0..reason_len], reason[0..reason_len]);
    }

    _ = try sys_net.write(client, frame[0 .. 4 + reason_len]);
}
