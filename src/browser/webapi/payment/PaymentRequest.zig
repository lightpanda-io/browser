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

const js = @import("../../js/js.zig");
const URL = @import("../../URL.zig");
const Page = @import("../../Page.zig");

const EventTarget = @import("../EventTarget.zig");
const PaymentResponse = @import("PaymentResponse.zig");

const Execution = js.Execution;

// https://w3c.github.io/payment-request/#paymentrequest-interface
//
// Without a Session.payment_hook, behaves like Chrome with no payment app
// installed, which sends checkout pages to their card-form fallback.
const PaymentRequest = @This();

pub const Proto = EventTarget;

_rc: lp.RC = .{},
_arena: *lp.Arena,
_proto: *EventTarget,
_id: []const u8,
_origin: []const u8,
_method_names_json: []const u8,
_method_data_json: []const u8,
_total_json: []const u8,
_closed: bool = false,
_shipping_option: ?[]const u8 = null,
_shipping_type: ?ShippingType = null,

const ShippingType = enum {
    shipping,
    delivery,
    pickup,
    pub const js_enum_from_string = true;
};

const PaymentCurrencyAmount = struct {
    currency: []const u8,
    value: []const u8,
};

const PaymentItem = struct {
    amount: PaymentCurrencyAmount,
    label: []const u8,
};

const PaymentShippingOption = struct {
    amount: PaymentCurrencyAmount,
    id: []const u8,
    label: []const u8,
    selected: bool = false,
};

const PaymentMethodData = struct {
    data: ?js.Value = null,
    supportedMethods: []const u8,
};

const PaymentDetailsModifier = struct {
    additionalDisplayItems: ?[]const PaymentItem = null,
    supportedMethods: []const u8,
    total: ?PaymentItem = null,
};

const PaymentDetailsInit = struct {
    displayItems: ?[]const PaymentItem = null,
    id: ?[]const u8 = null,
    modifiers: ?[]const PaymentDetailsModifier = null,
    shippingOptions: ?[]const PaymentShippingOption = null,
    total: PaymentItem,
};

const PaymentOptions = struct {
    requestShipping: bool = false,
    shippingType: ShippingType = .shipping,
};

pub fn init(
    method_data: []const PaymentMethodData,
    details: PaymentDetailsInit,
    options_: ?PaymentOptions,
    exec: *const Execution,
) !*PaymentRequest {
    // Chrome's order decides which error a multiply-invalid request throws.
    if (details.id) |id| {
        try validateLength(id, exec);
    }

    if (method_data.len == 0) {
        return exec.js.typeError("At least one payment method is required");
    }
    try validateListLength(method_data.len, exec);
    for (method_data, 0..) |md, i| {
        try validateMethod(md.supportedMethods, exec);
        for (method_data[0..i]) |prev| {
            if (std.mem.eql(u8, prev.supportedMethods, md.supportedMethods)) {
                return error.RangeError;
            }
        }
    }

    try validateTotal(details.total, exec);
    try validateItems(details.displayItems orelse &.{}, exec);

    const options = options_ orelse PaymentOptions{};
    var selected_shipping: ?[]const u8 = null;
    if (options.requestShipping) {
        const shipping_options = details.shippingOptions orelse &.{};
        try validateListLength(shipping_options.len, exec);
        for (shipping_options, 0..) |opt, i| {
            try validateItem(opt.label, opt.amount, exec);
            try validateLength(opt.id, exec);
            for (shipping_options[0..i]) |prev| {
                if (std.mem.eql(u8, prev.id, opt.id)) {
                    return exec.js.typeError("Cannot have duplicate shipping option identifiers");
                }
            }
            if (opt.selected) {
                selected_shipping = opt.id;
            }
        }
    }

    const modifiers = details.modifiers orelse &.{};
    try validateListLength(modifiers.len, exec);
    for (modifiers) |modifier| {
        if (modifier.total) |total| {
            try validateTotal(total, exec);
        }
        try validateItems(modifier.additionalDisplayItems orelse &.{}, exec);
        try validateMethod(modifier.supportedMethods, exec);
    }

    const arena = try exec.getArena(.tiny, "PaymentRequest");
    errdefer arena.release();

    const id = if (details.id) |id| try arena.dupe(u8, id) else blk: {
        const uuid = try arena.alloc(u8, 36);
        @import("../../../id.zig").uuidv4(@ptrCast(uuid));
        break :blk uuid;
    };

    const alloc = arena.allocator();
    const origin = try arena.dupe(u8, exec.origin() orelse "");
    const method_names_json = try serializeMethodNames(alloc, method_data);
    const method_data_json = try serializeMethodData(alloc, method_data, exec.call_arena);
    const total_json = try std.json.Stringify.valueAlloc(alloc, .{
        .currency = details.total.amount.currency,
        .value = details.total.amount.value,
    }, .{});

    return exec._factory.eventTargetWithAllocator(alloc, PaymentRequest{
        ._arena = arena,
        ._proto = undefined,
        ._id = id,
        ._origin = origin,
        ._method_names_json = method_names_json,
        ._method_data_json = method_data_json,
        ._total_json = total_json,
        ._shipping_option = if (selected_shipping) |s| try arena.dupe(u8, s) else null,
        ._shipping_type = if (options.requestShipping) options.shippingType else null,
    });
}

fn serializeMethodNames(allocator: std.mem.Allocator, method_data: []const PaymentMethodData) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    try jws.beginArray();
    for (method_data) |md| {
        try jws.write(md.supportedMethods);
    }
    try jws.endArray();
    return out.toOwnedSlice();
}

fn serializeMethodData(allocator: std.mem.Allocator, method_data: []const PaymentMethodData, scratch: std.mem.Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    try jws.beginObject();
    for (method_data) |md| {
        try jws.objectField(md.supportedMethods);
        if (md.data) |v| {
            if (try v.toJson(scratch)) |raw| {
                try jws.beginWriteRaw();
                try jws.writer.writeAll(raw);
                jws.endWriteRaw();
                continue;
            }
        }
        try jws.beginWriteRaw();
        try jws.writer.writeAll("{}");
        jws.endWriteRaw();
    }
    try jws.endObject();
    return out.toOwnedSlice();
}

pub fn deinit(self: *PaymentRequest, page: *Page) void {
    page.removeTarget(self._proto);
    self._arena.release();
}

pub fn releaseRef(self: *PaymentRequest, page: *Page) void {
    self._rc.release(self, page);
}

pub fn acquireRef(self: *PaymentRequest) void {
    self._rc.acquire();
}

pub fn asEventTarget(self: *PaymentRequest) *EventTarget {
    return self._proto;
}

// Chrome's caps.
const max_string_length = 1024;
const max_list_length = 1024;

fn validateLength(s: []const u8, exec: *const Execution) !void {
    if (s.len > max_string_length) {
        return exec.js.typeError(std.fmt.comptimePrint("Value cannot be longer than {d} characters", .{max_string_length}));
    }
}

fn validateListLength(len: usize, exec: *const Execution) !void {
    if (len > max_list_length) {
        return exec.js.typeError(std.fmt.comptimePrint("At most {d} entries allowed", .{max_list_length}));
    }
}

// Chrome's IsValidMethodFormat, laxer than the spec: plain http is allowed on
// a loopback host.
fn validateMethod(pmi: []const u8, exec: *const Execution) !void {
    if (isStandardizedMethod(pmi)) {
        return;
    }
    const href = URL.resolve(exec.call_arena, "", pmi, .{}) catch return error.RangeError;
    if (URL.getUsername(href).len > 0 or URL.getPassword(href).len > 0) {
        return error.RangeError;
    }
    if (std.mem.startsWith(u8, href, "https:")) {
        return;
    }
    if (std.mem.startsWith(u8, href, "http:") and URL.isLoopbackHost(URL.getHostname(href))) {
        return;
    }
    return error.RangeError;
}

// [a-z]+[0-9a-z]*(-[a-z]+[0-9a-z]*)*
fn isStandardizedMethod(pmi: []const u8) bool {
    var it = std.mem.splitScalar(u8, pmi, '-');
    while (it.next()) |part| {
        if (part.len == 0 or !std.ascii.isLower(part[0])) {
            return false;
        }
        for (part) |c| {
            if (!std.ascii.isLower(c) and !std.ascii.isDigit(c)) {
                return false;
            }
        }
    }
    return true;
}

fn validateTotal(total: PaymentItem, exec: *const Execution) !void {
    try validateItem(total.label, total.amount, exec);
    if (total.amount.value[0] == '-') {
        return exec.js.typeError("Total amount value should be non-negative");
    }
}

fn validateItems(items: []const PaymentItem, exec: *const Execution) !void {
    try validateListLength(items.len, exec);
    for (items) |item| {
        try validateItem(item.label, item.amount, exec);
    }
}

// https://w3c.github.io/payment-request/#validity-checkers
fn validateItem(label: []const u8, amount: PaymentCurrencyAmount, exec: *const Execution) !void {
    try validateLength(label, exec);
    try validateLength(amount.currency, exec);
    try validateLength(amount.value, exec);

    if (amount.currency.len != 3) {
        return error.RangeError;
    }
    for (amount.currency) |c| {
        if (!std.ascii.isAlphabetic(c)) {
            return error.RangeError;
        }
    }
    if (!isValidDecimalMonetaryValue(amount.value)) {
        return exec.js.typeError("Invalid amount value");
    }
}

// -?[0-9]+(\.[0-9]+)?
fn isValidDecimalMonetaryValue(value: []const u8) bool {
    const unsigned = if (value.len > 0 and value[0] == '-') value[1..] else value;
    const dot = std.mem.indexOfScalar(u8, unsigned, '.');
    const integer = unsigned[0 .. dot orelse unsigned.len];
    const fraction: []const u8 = if (dot) |d| unsigned[d + 1 ..] else "0";
    return isDigits(integer) and isDigits(fraction);
}

fn isDigits(s: []const u8) bool {
    if (s.len == 0) {
        return false;
    }
    for (s) |c| {
        if (!std.ascii.isDigit(c)) {
            return false;
        }
    }
    return true;
}

pub fn show(self: *PaymentRequest, _: ?js.Value, exec: *const Execution) !js.Promise {
    if (self._closed) {
        return error.InvalidStateError;
    }
    self._closed = true;
    const hook = exec.page.session.payment_hook orelse return error.NotSupported;
    const heartbeat = &exec.page.session.browser.http_client.heartbeat;
    heartbeat.enterWait();
    defer heartbeat.exitWait();
    const res = hook.show(
        hook.context,
        exec.call_arena,
        self._origin,
        self._id,
        self._method_names_json,
        self._method_data_json,
        self._total_json,
    );
    return switch (res.status) {
        .ok => blk: {
            const response = try PaymentResponse.create(
                exec,
                self._id,
                res.method_name,
                res.details_json,
                self._shipping_option,
            );
            break :blk exec.js.local.?.resolvePromise(response);
        },
        .abort => error.AbortError,
        .not_supported => error.NotSupported,
    };
}

// Only an interactive request can be aborted, and none ever is.
pub fn abort(_: *PaymentRequest) !js.Promise {
    return error.InvalidStateError;
}

fn canMakePayment(self: *PaymentRequest, exec: *const Execution) !js.Promise {
    if (self._closed) {
        return error.InvalidStateError;
    }
    const ready = if (exec.page.session.payment_hook) |hook|
        hook.can_make_payment(
            hook.context,
            self._origin,
            self._method_names_json,
            self._method_data_json,
        )
    else
        false;
    return exec.js.local.?.resolvePromise(ready);
}

// Dropped from the spec; Chrome still ships it.
fn hasEnrolledInstrument(self: *PaymentRequest, exec: *const Execution) !js.Promise {
    return self.canMakePayment(exec);
}

fn getId(self: *const PaymentRequest) []const u8 {
    return self._id;
}

fn getShippingAddress(_: *const PaymentRequest) ?js.Object {
    return null;
}

fn getShippingOption(self: *const PaymentRequest) ?[]const u8 {
    return self._shipping_option;
}

fn getShippingType(self: *const PaymentRequest) ?[]const u8 {
    const shipping_type = self._shipping_type orelse return null;
    return @tagName(shipping_type);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(PaymentRequest);

    pub const Meta = struct {
        pub const name = "PaymentRequest";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(PaymentRequest.init, .{});

    pub const show = bridge.function(PaymentRequest.show, .{});
    pub const abort = bridge.function(PaymentRequest.abort, .{});
    pub const canMakePayment = bridge.function(PaymentRequest.canMakePayment, .{});
    pub const hasEnrolledInstrument = bridge.function(PaymentRequest.hasEnrolledInstrument, .{});

    pub const id = bridge.accessor(getId, null, .{});
    pub const shippingAddress = bridge.accessor(getShippingAddress, null, .{});
    pub const shippingOption = bridge.accessor(getShippingOption, null, .{});
    pub const shippingType = bridge.accessor(getShippingType, null, .{});

    pub const onshippingaddresschange = EventTarget.handlerAccessor(PaymentRequest, "shippingaddresschange");
    pub const onshippingoptionchange = EventTarget.handlerAccessor(PaymentRequest, "shippingoptionchange");
    pub const onpaymentmethodchange = EventTarget.handlerAccessor(PaymentRequest, "paymentmethodchange");
};

const testing = @import("../../../testing.zig");
const Session = @import("../../Session.zig");

test "WebApi: PaymentRequest" {
    try testing.htmlRunner("payment_request.html", .{});
}

test "WebApi: PaymentRequest with Session.payment_hook" {
    const page = try testing.pageTest("hi.html", .{});
    defer page.close();

    const MockState = struct {
        mode: Session.PaymentShowResult.Status = .ok,
        can_make_calls: usize = 0,
        show_calls: usize = 0,
        saw_google_pay: bool = false,
        saw_total: bool = false,
        saw_data: bool = false,

        fn canMakePayment(
            ctx: *anyopaque,
            _: []const u8,
            method_names_json: []const u8,
            method_data_json: []const u8,
        ) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.can_make_calls += 1;
            self.saw_google_pay = std.mem.indexOf(u8, method_names_json, "https://google.com/pay") != null;
            self.saw_data = std.mem.indexOf(u8, method_data_json, "exampleGatewayMerchantId") != null;
            return self.saw_google_pay;
        }

        fn show(
            ctx: *anyopaque,
            allocator: std.mem.Allocator,
            _: []const u8,
            _: []const u8,
            _: []const u8,
            _: []const u8,
            total_json: []const u8,
        ) Session.PaymentShowResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.show_calls += 1;
            self.saw_total = std.mem.indexOf(u8, total_json, "12.50") != null and
                std.mem.indexOf(u8, total_json, "USD") != null;
            return switch (self.mode) {
                .ok => .{
                    .status = .ok,
                    .method_name = allocator.dupe(u8, "https://google.com/pay") catch "",
                    .details_json = allocator.dupe(u8, "{\"token\":\"tok_123\",\"card\":\"1111\"}") catch "{}",
                },
                .abort => .{ .status = .abort },
                .not_supported => .{ .status = .not_supported },
            };
        }
    };

    var mock: MockState = .{};
    page.session.payment_hook = .{
        .context = @ptrCast(&mock),
        .can_make_payment = MockState.canMakePayment,
        .show = MockState.show,
    };
    defer page.session.payment_hook = null;

    const frame = page.frame().?;
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec(
            \\window.__out = {};
            \\(async () => {
            \\  const req = new PaymentRequest(
            \\    [{
            \\      supportedMethods: 'https://google.com/pay',
            \\      data: { gatewayMerchantId: 'exampleGatewayMerchantId' },
            \\    }],
            \\    { id: 'order-42', total: { label: 'Total', amount: { currency: 'USD', value: '12.50' } } },
            \\  );
            \\  window.__out.canMake = await req.canMakePayment();
            \\  const resp = await req.show();
            \\  window.__out.isResp = resp instanceof PaymentResponse;
            \\  window.__out.requestId = resp.requestId;
            \\  window.__out.methodName = resp.methodName;
            \\  window.__out.token = resp.details.token;
            \\  window.__out.card = resp.details.card;
            \\  window.__out.sameDetails = resp.details === resp.details;
            \\  await resp.complete('success');
            \\  try {
            \\    await resp.complete('success');
            \\    window.__out.secondComplete = 'ok';
            \\  } catch (e) {
            \\    window.__out.secondComplete = e.name;
            \\  }
            \\})();
        , null);
        ls.local.runMicrotasks();
    }

    try testing.expectEqual(1, mock.can_make_calls);
    try testing.expectEqual(1, mock.show_calls);
    try testing.expect(mock.saw_google_pay);
    try testing.expect(mock.saw_data);
    try testing.expect(mock.saw_total);

    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        const ok = try ls.local.exec(
            \\window.__out.canMake === true &&
            \\window.__out.isResp === true &&
            \\window.__out.requestId === 'order-42' &&
            \\window.__out.methodName === 'https://google.com/pay' &&
            \\window.__out.token === 'tok_123' &&
            \\window.__out.card === '1111' &&
            \\window.__out.sameDetails === true &&
            \\window.__out.secondComplete === 'InvalidStateError'
        , null);
        try testing.expect(ok.toBool());
    }

    // Abort and NotSupported paths.
    mock.mode = .abort;
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec(
            \\window.__abortErr = '';
            \\new PaymentRequest(
            \\  [{ supportedMethods: 'https://google.com/pay' }],
            \\  { total: { label: 'T', amount: { currency: 'USD', value: '1.00' } } },
            \\).show().catch(e => { window.__abortErr = e.name; });
        , null);
        ls.local.runMicrotasks();
    }

    mock.mode = .not_supported;
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec(
            \\window.__notSupErr = '';
            \\new PaymentRequest(
            \\  [{ supportedMethods: 'https://google.com/pay' }],
            \\  { total: { label: 'T', amount: { currency: 'USD', value: '1.00' } } },
            \\).show().catch(e => { window.__notSupErr = e.name; });
        , null);
        ls.local.runMicrotasks();
    }

    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        const ok = try ls.local.exec("window.__abortErr === 'AbortError' && window.__notSupErr === 'NotSupportedError'", null);
        try testing.expect(ok.toBool());
    }
}
