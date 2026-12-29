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

// The AnalyserNode kernel, ported from Chromium's
// modules/webaudio/realtime_analyser.cc (Copyright (C) 2010 Google Inc., BSD
// license). Its FFT is another one, so the last bits can differ.

const std = @import("std");
const math = @import("math.zig");
const Bus = @import("Bus.zig");
const PeriodicWave = @import("PeriodicWave.zig");

const Complex = PeriodicWave.Complex;
const Allocator = std.mem.Allocator;

const Analyser = @This();

pub const min_fft_size = 32;
pub const max_fft_size = 32768;

// A multiple of the quantum, so that a quantum never wraps.
const input_size = max_fft_size * 2;

fft_size: u32 = 2048,
min_decibels: f64 = -100,
max_decibels: f64 = -30,
smoothing: f64 = 0.8,

// The last samples, mixed down to mono. Null until something renders: all
// silence.
input: ?*[input_size]f32 = null,
write_index: usize = 0,
// The smoothed spectrum, kept from one analysis to the next.
magnitudes: []f32 = &.{},
last_analysis: f64 = -1,

pub fn write(self: *Analyser, allocator: Allocator, source: *const Bus) !void {
    const input = self.input orelse blk: {
        const input = try allocator.create([input_size]f32);
        @memset(input, 0);
        self.input = input;
        break :blk input;
    };
    var mono_data: [1]Bus.Channel = .{@splat(0)};
    var mono: Bus = .{ .data = &mono_data, .channels = 1 };
    mono.sumFrom(source, .speakers);
    @memcpy(input[self.write_index..][0..Bus.quantum], &mono_data[0]);
    self.write_index = (self.write_index + Bus.quantum) % input_size;
}

pub fn setFftSize(self: *Analyser, size: u32) error{IndexSizeError}!void {
    if (size < min_fft_size or size > max_fft_size or std.math.isPowerOfTwo(size) == false) {
        return error.IndexSizeError;
    }
    if (size != self.fft_size) {
        self.fft_size = size;
        @memset(self.magnitudes, 0);
    }
}

pub fn binCount(self: *const Analyser) u32 {
    return self.fft_size / 2;
}

fn sample(self: *const Analyser, i: usize) f32 {
    const input = self.input orelse return 0;
    return input[(self.write_index + input_size - self.fft_size + i) % input_size];
}

pub fn floatTimeDomain(self: *const Analyser, out: []f32) void {
    for (out[0..@min(out.len, self.fft_size)], 0..) |*o, i| {
        o.* = self.sample(i);
    }
}

pub fn byteTimeDomain(self: *const Analyser, out: []u8) void {
    for (out[0..@min(out.len, self.fft_size)], 0..) |*o, i| {
        // In f32, as Chrome: a tiny negative sample rounds to 128.
        o.* = toByte(128 * (self.sample(i) + 1));
    }
}

/// `now` is the context's time: the spectrum is computed once per time.
pub fn floatFrequency(self: *Analyser, allocator: Allocator, now: f64, out: []f32) !void {
    try self.analyse(allocator, now);
    for (out[0..@min(out.len, self.binCount())], 0..) |*o, i| {
        o.* = math.linearToDecibels(self.magnitude(i));
    }
}

pub fn byteFrequency(self: *Analyser, allocator: Allocator, now: f64, out: []u8) !void {
    try self.analyse(allocator, now);
    const scale = 1 / (self.max_decibels - self.min_decibels);
    for (out[0..@min(out.len, self.binCount())], 0..) |*o, i| {
        const linear = self.magnitude(i);
        const decibels: f64 = if (linear == 0) self.min_decibels else math.linearToDecibels(linear);
        o.* = toByte(255 * (decibels - self.min_decibels) * scale);
    }
}

fn magnitude(self: *const Analyser, bin: usize) f32 {
    return if (self.magnitudes.len == 0) 0 else self.magnitudes[bin];
}

fn toByte(value: f64) u8 {
    return @intFromFloat(std.math.clamp(value, 0, 255));
}

fn analyse(self: *Analyser, allocator: Allocator, now: f64) !void {
    if (now <= self.last_analysis or self.input == null) {
        return;
    }
    if (self.magnitudes.len == 0) {
        self.magnitudes = try allocator.alloc(f32, max_fft_size / 2);
        @memset(self.magnitudes, 0);
    }
    self.last_analysis = now;

    const size = self.fft_size;
    const work = try allocator.alloc(Complex, size);
    defer allocator.free(work);
    const twiddles = try allocator.alloc(Complex, size / 2);
    defer allocator.free(twiddles);
    PeriodicWave.initTwiddles(twiddles);

    // Blackman window
    const alpha = 0.16;
    const a0 = 0.5 * (1.0 - alpha);
    const a1 = 0.5;
    const a2 = 0.5 * alpha;
    for (work, 0..) |*w, i| {
        const x = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(size));
        const window = a0 - a1 * @cos(2 * std.math.pi * x) + a2 * @cos(4 * std.math.pi * x);
        w.* = .{ .re = @as(f32, @floatCast(self.sample(i) * window)), .im = 0 };
    }
    // For real samples, the inverse transform gives the conjugate of the
    // forward one: the magnitudes are the same.
    PeriodicWave.inverseFft(work, twiddles);

    const scale = 1.0 / @as(f64, @floatFromInt(size));
    const k = std.math.clamp(self.smoothing, 0, 1);
    for (self.magnitudes[0..self.binCount()], work[0..self.binCount()]) |*m, w| {
        const next = k * m.* + (1 - k) * @sqrt(w.re * w.re + w.im * w.im) * scale;
        m.* = if (std.math.isFinite(next)) @floatCast(next) else 0;
    }
}

const testing = std.testing;
test "Analyser: a sine is one peak" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var analyser: Analyser = .{ .smoothing = 0 };
    try analyser.setFftSize(256);

    var bins: [128]f32 = undefined;
    try analyser.floatFrequency(allocator, 0, &bins);
    try testing.expectEqual(-std.math.inf(f32), bins[0]);

    // 16 periods in 256 samples: bin 16
    var data: [1]Bus.Channel = undefined;
    for (0..2) |_| {
        for (&data[0], 0..) |*s, i| {
            s.* = @floatCast(@sin(2 * std.math.pi * @as(f64, @floatFromInt(i)) / 16));
        }
        try analyser.write(allocator, &.{ .data = &data, .channels = 1 });
    }
    try analyser.floatFrequency(allocator, 1, &bins);
    // half of the amplitude, times the window's mean: 0.5 * 0.42
    try testing.expectApproxEqAbs(-13.555, bins[16], 0.01);
    try testing.expect(bins[40] < -100);

    // same time, same spectrum
    const peak = bins[16];
    try analyser.write(allocator, &.{ .data = &data, .channels = 1 });
    try analyser.floatFrequency(allocator, 1, &bins);
    try testing.expectEqual(peak, bins[16]);

    try testing.expectError(error.IndexSizeError, analyser.setFftSize(16));
    try testing.expectError(error.IndexSizeError, analyser.setFftSize(100));
    try testing.expectError(error.IndexSizeError, analyser.setFftSize(65536));
}
