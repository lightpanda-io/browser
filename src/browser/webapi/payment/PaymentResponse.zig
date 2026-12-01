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
const Page = @import("../../Page.zig");
const EventTarget = @import("../EventTarget.zig");

const Execution = js.Execution;

// https://w3c.github.io/payment-request/#paymentresponse-interface
const PaymentResponse = @This();

pub const Proto = EventTarget;

_rc: lp.RC = .{},
_arena: *lp.Arena,
_proto: *EventTarget,
_request_id: []const u8,
_method_name: []const u8,
_details_json: []const u8,
_details: ?*js.GlobalSlot = null,
_shipping_option: ?[]const u8 = null,
_complete: bool = false,

pub fn create(
    exec: *const Execution,
    request_id: []const u8,
    method_name: []const u8,
    details_json: []const u8,
    shipping_option: ?[]const u8,
) !*PaymentResponse {
    const arena = try exec.getArena(.tiny, "PaymentResponse");
    errdefer arena.release();

    return exec._factory.eventTargetWithAllocator(arena.allocator(), PaymentResponse{
        ._arena = arena,
        ._proto = undefined,
        ._request_id = try arena.dupe(u8, request_id),
        ._method_name = try arena.dupe(u8, method_name),
        ._details_json = try arena.dupe(u8, details_json),
        ._shipping_option = if (shipping_option) |s| try arena.dupe(u8, s) else null,
    });
}

pub fn deinit(self: *PaymentResponse, page: *Page) void {
    if (self._details) |slot| {
        slot.reset();
    }
    page.removeTarget(self._proto);
    self._arena.release();
}

pub fn releaseRef(self: *PaymentResponse, page: *Page) void {
    self._rc.release(self, page);
}

pub fn acquireRef(self: *PaymentResponse) void {
    self._rc.acquire();
}

pub fn asEventTarget(self: *PaymentResponse) *EventTarget {
    return self._proto;
}

fn getRequestId(self: *const PaymentResponse) []const u8 {
    return self._request_id;
}

fn getMethodName(self: *const PaymentResponse) []const u8 {
    return self._method_name;
}

fn getDetails(self: *PaymentResponse, exec: *const Execution) !js.Value {
    const local = exec.js.local.?;
    if (self._details) |slot| {
        return slot.local(local);
    }
    const raw = if (self._details_json.len == 0) "{}" else self._details_json;
    const value = local.parseJSON(raw) catch return error.JsException;
    self._details = try value.persistBare(self._arena.allocator());
    return value;
}

fn getShippingAddress(_: *const PaymentResponse) ?js.Object {
    return null;
}

fn getShippingOption(self: *const PaymentResponse) ?[]const u8 {
    return self._shipping_option;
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

fn complete(self: *PaymentResponse, _: ?[]const u8, exec: *const Execution) !js.Promise {
    if (self._complete) {
        return error.InvalidStateError;
    }
    self._complete = true;
    return exec.js.local.?.resolvePromise({});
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
};
