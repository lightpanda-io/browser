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

const lp = @import("lightpanda");
const js = @import("../../js/js.zig");
const PageGroup = @import("../../PageGroup.zig");
const EventTarget = @import("../EventTarget.zig");
const PaymentRequest = @import("PaymentRequest.zig");

const Execution = js.Execution;

// https://w3c.github.io/payment-request/#paymentresponse-interface
const PaymentResponse = @This();

pub const Proto = EventTarget;

_rc: lp.RC = .{},
_arena: *lp.Arena,
_proto: *EventTarget,
_request: *PaymentRequest,
_method_name: []const u8,
_details: *js.GlobalSlot,
_complete: bool = false,

pub fn create(
    exec: *const Execution,
    local: *const js.Local,
    request: *PaymentRequest,
    method_name: []const u8,
    details_json: []const u8,
) !*PaymentResponse {
    // Details carry the payment token, often past 1KB.
    const arena = try exec.getArena(.small, "PaymentResponse");
    errdefer arena.release();

    const details = try local.parseJSON(details_json);
    const slot = try details.persistBare(arena.allocator());
    errdefer slot.reset();

    const response = try exec._factory.eventTargetWithAllocator(arena.allocator(), PaymentResponse{
        ._arena = arena,
        ._proto = undefined,
        ._request = request,
        ._method_name = try arena.dupe(u8, method_name),
        ._details = slot,
    });
    request.acquireRef();
    return response;
}

pub fn deinit(self: *PaymentResponse, group: *PageGroup) void {
    self._details.reset();
    self._request.releaseRef(group);
    group.removeTarget(self._proto);
    self._arena.release();
}

pub fn releaseRef(self: *PaymentResponse, group: *PageGroup) void {
    self._rc.release(self, group);
}

pub fn acquireRef(self: *PaymentResponse) void {
    self._rc.acquire();
}

pub fn asEventTarget(self: *PaymentResponse) *EventTarget {
    return self._proto;
}

fn getRequestId(self: *const PaymentResponse) []const u8 {
    return self._request._request.id;
}

fn getMethodName(self: *const PaymentResponse) []const u8 {
    return self._method_name;
}

fn getDetails(self: *const PaymentResponse, exec: *const Execution) js.Value {
    return self._details.local(exec.js.local.?);
}

fn getShippingAddress(_: *const PaymentResponse) ?js.Object {
    return null;
}

fn getShippingOption(self: *const PaymentResponse) ?[]const u8 {
    return self._request._shipping_option;
}

fn getPayerName(_: *const PaymentResponse) ?[]const u8 {
    return null;
}

fn getPayerEmail(_: *const PaymentResponse) ?[]const u8 {
    return null;
}

fn getPayerPhone(_: *const PaymentResponse) ?[]const u8 {
    return null;
}

fn complete(self: *PaymentResponse, result: ?PaymentRequest.Hook.Completion, exec: *const Execution) !js.Promise {
    if (self._complete) {
        return error.InvalidStateError;
    }
    self._complete = true;
    const request = self._request;
    const hook = request._pending._hook;
    hook.complete(hook.context, &request._request, result orelse .unknown);
    return exec.js.local.?.resolvePromise({});
}

fn toJSON(self: *const PaymentResponse, exec: *const Execution) struct {
    requestId: []const u8,
    methodName: []const u8,
    details: js.Value,
    shippingAddress: ?js.Object = null,
    shippingOption: ?[]const u8,
    payerName: ?[]const u8 = null,
    payerEmail: ?[]const u8 = null,
    payerPhone: ?[]const u8 = null,
} {
    return .{
        .requestId = self.getRequestId(),
        .methodName = self._method_name,
        .details = self.getDetails(exec),
        .shippingOption = self.getShippingOption(),
    };
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(PaymentResponse);

    pub const Meta = struct {
        pub const name = "PaymentResponse";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const requestId = bridge.accessor(getRequestId, null, .{});
    pub const methodName = bridge.accessor(getMethodName, null, .{});
    pub const details = bridge.accessor(getDetails, null, .{});
    pub const shippingAddress = bridge.accessor(getShippingAddress, null, .{});
    pub const shippingOption = bridge.accessor(getShippingOption, null, .{});
    pub const payerName = bridge.accessor(getPayerName, null, .{});
    pub const payerEmail = bridge.accessor(getPayerEmail, null, .{});
    pub const payerPhone = bridge.accessor(getPayerPhone, null, .{});

    pub const complete = bridge.function(PaymentResponse.complete, .{});
    pub const toJSON = bridge.function(PaymentResponse.toJSON, .{});
};
