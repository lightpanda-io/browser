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

const Event = @import("../Event.zig");
const PaymentRequest = @import("PaymentRequest.zig");

const String = lp.String;

// https://w3c.github.io/payment-request/#paymentrequestupdateevent-interface
const PaymentRequestUpdateEvent = @This();

pub const Proto = Event;

_type: Type,
_proto: *Event,
/// What the page passed to updateWith() during a trusted dispatch, as a
/// promise. The dispatcher takes it once the dispatch is over.
_update: ?js.Promise.Global = null,

pub const Type = union(enum) {
    generic,
    payment_method_change_event: *@import("PaymentMethodChangeEvent.zig"),
};

pub const Options = Event.inheritOptions(PaymentRequestUpdateEvent, struct {});

pub fn init(typ: []const u8, opts_: ?Options, page: *Page) !*PaymentRequestUpdateEvent {
    const arena = try page.getArena(.tiny, "PaymentRequestUpdateEvent");
    errdefer arena.release();
    const type_string = try String.init(arena.allocator(), typ, .{});

    const event = try page.factory.event(
        arena,
        type_string,
        PaymentRequestUpdateEvent{
            ._type = .generic,
            ._proto = undefined,
        },
    );

    Event.populatePrototypes(event, opts_ orelse Options{}, false);
    return event;
}

pub fn is(self: *PaymentRequestUpdateEvent, comptime T: type) ?*T {
    switch (self._type) {
        .generic => return if (T == PaymentRequestUpdateEvent) self else null,
        .payment_method_change_event => |e| return if (T == @import("PaymentMethodChangeEvent.zig")) e else null,
    }
}

pub fn asEvent(self: *PaymentRequestUpdateEvent) *Event {
    return self._proto;
}

// https://w3c.github.io/payment-request/#updatewith-method
// Only while the browser dispatches it, and once.
fn updateWith(self: *PaymentRequestUpdateEvent, details: js.Value, exec: *const js.Execution) !void {
    const event = self._proto;
    if (!event._is_trusted or event._event_phase == .none or self._update != null) {
        return error.InvalidStateError;
    }
    if (event._target) |target| {
        if (target.is(PaymentRequest)) |request| {
            if (!request.isInteractive()) return error.InvalidStateError;
        }
    }
    event._stop_propagation = true;
    event._stop_immediate_propagation = true;
    // Resolving with a promise adopts it, so a plain update and a promise of
    // one are handled alike.
    const promise = try exec.js.local.?.resolvePromise(details);
    // Its handlers are attached once the dispatch is over, after a microtask
    // checkpoint would report a rejection as unhandled.
    promise.markAsHandled();
    self._update = try promise.persist();
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(PaymentRequestUpdateEvent);

    pub const Meta = struct {
        pub const name = "PaymentRequestUpdateEvent";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(PaymentRequestUpdateEvent.init, .{});
    pub const updateWith = bridge.function(PaymentRequestUpdateEvent.updateWith, .{});
};
