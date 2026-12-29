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

// https://webaudio.github.io/web-audio-api/#AnalyserNode

const std = @import("std");

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const Factory = @import("../../Factory.zig");

const EventTarget = @import("../EventTarget.zig");

const Bus = @import("dsp/Bus.zig");
const Kernel = @import("dsp/Analyser.zig");
const render = @import("render.zig");
const AudioNode = @import("AudioNode.zig");
const BaseAudioContext = @import("BaseAudioContext.zig");

const AnalyserNode = @This();

pub const Proto = AudioNode;

_proto: *AudioNode,
_kernel: Kernel = .{},

const Options = struct {
    channelCount: ?u32 = null,
    channelCountMode: ?AudioNode.ChannelCountMode = null,
    channelInterpretation: ?AudioNode.ChannelInterpretation = null,
    fftSize: u32 = 2048,
    maxDecibels: f64 = -30,
    minDecibels: f64 = -100,
    smoothingTimeConstant: f64 = 0.8,
};

fn constructor(context: *BaseAudioContext, options_: ?Options) !*AnalyserNode {
    return create(context, options_ orelse .{});
}

pub fn create(context: *BaseAudioContext, options: Options) !*AnalyserNode {
    const self = try Factory.chainedWithAllocator(context._arena.allocator(), .{
        EventTarget{ ._type = .audio_node },
        AudioNode.init(context, .{ .type = .analyser, .inputs = 1, .outputs = 1 }),
        AnalyserNode{ ._proto = undefined },
    });
    try self.setFftSize(options.fftSize);
    // Together, since each one is checked against the other.
    try self.setDecibels(options.minDecibels, options.maxDecibels);
    try self.setSmoothingTimeConstant(options.smoothingTimeConstant);
    try self._proto.setup(.{
        .channelCount = options.channelCount,
        .channelCountMode = options.channelCountMode,
        .channelInterpretation = options.channelInterpretation,
    });
    return self;
}

fn getFftSize(self: *const AnalyserNode) u32 {
    return self._kernel.fft_size;
}

fn setFftSize(self: *AnalyserNode, size: u32) !void {
    return self._kernel.setFftSize(size);
}

fn getFrequencyBinCount(self: *const AnalyserNode) u32 {
    return self._kernel.binCount();
}

fn getMinDecibels(self: *const AnalyserNode) f64 {
    return self._kernel.min_decibels;
}

fn setMinDecibels(self: *AnalyserNode, value: f64) !void {
    return self.setDecibels(value, self._kernel.max_decibels);
}

fn getMaxDecibels(self: *const AnalyserNode) f64 {
    return self._kernel.max_decibels;
}

fn setMaxDecibels(self: *AnalyserNode, value: f64) !void {
    return self.setDecibels(self._kernel.min_decibels, value);
}

fn setDecibels(self: *AnalyserNode, min: f64, max: f64) !void {
    if (std.math.isFinite(min) == false or std.math.isFinite(max) == false) {
        return error.TypeError;
    }
    if (min >= max) {
        return error.IndexSizeError;
    }
    self._kernel.min_decibels = min;
    self._kernel.max_decibels = max;
}

fn getSmoothingTimeConstant(self: *const AnalyserNode) f64 {
    return self._kernel.smoothing;
}

fn setSmoothingTimeConstant(self: *AnalyserNode, value: f64) !void {
    if (std.math.isFinite(value) == false) {
        return error.TypeError;
    }
    if (value < 0 or value > 1) {
        return error.IndexSizeError;
    }
    self._kernel.smoothing = value;
}

fn getFloatFrequencyData(self: *AnalyserNode, array: js.Value, frame: *Frame) !void {
    const context = self._proto._context;
    try self._kernel.floatFrequency(context._arena.allocator(), context.currentTime(), try floats(array, frame));
}

fn getByteFrequencyData(self: *AnalyserNode, array: js.Value, frame: *Frame) !void {
    const context = self._proto._context;
    try self._kernel.byteFrequency(context._arena.allocator(), context.currentTime(), try bytes(array, frame));
}

fn getFloatTimeDomainData(self: *const AnalyserNode, array: js.Value, frame: *Frame) !void {
    self._kernel.floatTimeDomain(try floats(array, frame));
}

fn getByteTimeDomainData(self: *const AnalyserNode, array: js.Value, frame: *Frame) !void {
    self._kernel.byteTimeDomain(try bytes(array, frame));
}

fn floats(array: js.Value, frame: *Frame) ![]f32 {
    if (array.isFloat32Array() == false) {
        return error.TypeError;
    }
    return (js.ArrayBufferRef(.float32){ .local = frame.js.local.?, .handle = array.handle }).slice();
}

fn bytes(array: js.Value, frame: *Frame) ![]u8 {
    if (array.isUint8Array() == false) {
        return error.TypeError;
    }
    return (js.ArrayBufferRef(.uint8){ .local = frame.js.local.?, .handle = array.handle }).slice();
}

// Its input goes through unchanged.
pub fn process(self: *AnalyserNode, r: *render.Quantum, input: *const Bus, output: *Bus) !void {
    try self._kernel.write(r.allocator, input);
    try output.setChannels(r.allocator, input.channels);
    for (0..input.channels) |c| {
        output.channel(c).* = input.constChannel(c).*;
    }
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(AnalyserNode);

    pub const Meta = struct {
        pub const name = "AnalyserNode";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(AnalyserNode.constructor, .{});
    pub const fftSize = bridge.accessor(AnalyserNode.getFftSize, AnalyserNode.setFftSize, .{});
    pub const frequencyBinCount = bridge.accessor(AnalyserNode.getFrequencyBinCount, null, .{});
    pub const minDecibels = bridge.accessor(AnalyserNode.getMinDecibels, AnalyserNode.setMinDecibels, .{});
    pub const maxDecibels = bridge.accessor(AnalyserNode.getMaxDecibels, AnalyserNode.setMaxDecibels, .{});
    pub const smoothingTimeConstant = bridge.accessor(AnalyserNode.getSmoothingTimeConstant, AnalyserNode.setSmoothingTimeConstant, .{});
    pub const getByteFrequencyData = bridge.function(AnalyserNode.getByteFrequencyData, .{});
    pub const getByteTimeDomainData = bridge.function(AnalyserNode.getByteTimeDomainData, .{});
    pub const getFloatFrequencyData = bridge.function(AnalyserNode.getFloatFrequencyData, .{});
    pub const getFloatTimeDomainData = bridge.function(AnalyserNode.getFloatTimeDomainData, .{});
};
