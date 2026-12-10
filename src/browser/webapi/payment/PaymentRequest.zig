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
const PageGroup = @import("../../PageGroup.zig");
const Frame = @import("../../Frame.zig");

const EventTarget = @import("../EventTarget.zig");
const IFrame = @import("../element/html/IFrame.zig");
const DOMException = @import("../DOMException.zig");
const PaymentResponse = @import("PaymentResponse.zig");
const PaymentMethodChangeEvent = @import("PaymentMethodChangeEvent.zig");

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
_request: Hook.Request,
_closed: bool = false,
_pending: Pending = .{},
_shipping_option: ?[]const u8 = null,
_shipping_type: ?ShippingType = null,

const ShippingType = enum {
    shipping,
    delivery,
    pickup,
    pub const js_enum_from_string = true;
};

/// Host handler for show() and canMakePayment(), e.g. Google Pay on Android.
/// Installed as `Session.payment_hook`.
/// Every callback runs on the browser thread and must return without waiting
/// on the user.
pub const Hook = struct {
    context: *anyopaque,
    can_make_payment: *const fn (ctx: *anyopaque, request: *const Request) bool,
    /// Opens the payment UI. The host reports its outcome later with
    /// `pending.settle`; `request` stays valid until then. Returns false when
    /// it opens none: `show()` then rejects with NotSupportedError.
    show: *const fn (ctx: *anyopaque, request: *const Request, pending: *Pending) bool,
    /// Closes the UI of a shown request: the page aborted it, went away, or
    /// failed the update a `pending.changeMethod` asked for.
    /// `pending` must not be settled afterwards.
    abort: *const fn (ctx: *anyopaque, pending: *Pending) void,
    /// The page called `PaymentResponse.complete()`, or `.fail` when a settled
    /// payment could not be handed to the page.
    complete: *const fn (ctx: *anyopaque, request: *const Request, result: Completion) void,
    /// The page's answer to a `pending.changeMethod`: the PaymentDetailsUpdate
    /// it passed to updateWith(), as JSON, or null when it updated nothing.
    /// Called once per change the host made, on the browser thread; the JSON
    /// lives for the call.
    details_update: ?*const fn (ctx: *anyopaque, pending: *Pending, details_json: ?[]const u8) void = null,

    pub const Request = struct {
        /// Origin of the realm that constructed the request.
        origin: []const u8,
        id: []const u8,
        methods: []const Method,
        total: PaymentItem,
    };

    pub const Method = struct {
        name: []const u8,
        /// The method's `data` as JSON, `{}` when absent.
        data_json: []const u8,
    };

    pub const ShowResult = union(enum) {
        ok: struct {
            method_name: []const u8,
            details_json: []const u8,
        },
        abort,
        not_supported,
    };

    pub const Completion = enum {
        fail,
        success,
        unknown,
        pub const js_enum_from_string = true;
    };
};

/// A shown request, until the host settles it, or it is aborted or its frame
/// goes away. Holds a reference to the request meanwhile.
pub const Pending = struct {
    _resolver: ?js.PromiseResolver.Global = null,
    _exec: js.ExecutionHandle = undefined,
    _hook: Hook = undefined,
    // A change whose answer the host is waiting for; holds a request reference.
    _changing: bool = false,

    /// Fires `paymentmethodchange` at the request with `details_json` as its
    /// methodDetails; the page's answer reaches `Hook.details_update`. On the
    /// browser thread, outside any hook callback; false when there is no shown
    /// request, a change is already waiting, or the hook has no details_update.
    pub fn changeMethod(self: *Pending, method_name: []const u8, details_json: []const u8) bool {
        if (self._resolver == null or self._changing or self._hook.details_update == null) {
            return false;
        }
        const exec = self._exec.get() orelse return false;
        const frame = switch (exec.js.global) {
            .frame => |f| f,
            .worker => return false,
        };
        const request = self.owner();

        var ls: js.Local.Scope = undefined;
        exec.js.localScope(&ls);
        defer ls.deinit();
        const local = &ls.local;

        const details: ?js.Object.Global = blk: {
            var try_catch: js.TryCatch = undefined;
            try_catch.init(local);
            defer try_catch.deinit();
            const value = local.parseJSON(details_json) catch break :blk null;
            if (!value.isObject()) break :blk null;
            break :blk value.toObject().persist() catch null;
        };
        const event = PaymentMethodChangeEvent.initTrusted(method_name, details, exec.page) catch {
            if (details) |d| d.release();
            return false;
        };
        const update_event = event._proto;
        const base = event.asEvent();
        // dispatchDirect drops its reference before returning.
        base.acquireRef();
        defer base.releaseRef(exec.page.group);
        request.acquireRef();
        self._changing = true;
        frame._event_manager.dispatchDirect(request.asEventTarget(), base, .{ .context = "payment.methodchange" }) catch {};
        const update = update_event._update orelse {
            self.finishUpdate(null);
            return true;
        };
        update_event._update = null;
        defer update.release();

        // The callbacks live in the request's realm: once its frame is gone
        // they never run, and onFrameDestroyed drops the reference.
        const on_fulfilled = local.newCallback(Pending.onUpdate, self);
        const on_rejected = local.newCallback(Pending.onUpdateRejected, self);
        _ = update.local(local).thenAndCatch(on_fulfilled, on_rejected) catch self.finishUpdate(null);
        return true;
    }

    fn onUpdate(self: *Pending, value: ?js.Value) void {
        if (self._resolver == null) return self.finishUpdate(null);
        const update = value orelse return self.finishUpdate(null);
        const exec = self._exec.get() orelse return self.finishUpdate(null);

        var ls: js.Local.Scope = undefined;
        exec.js.localScope(&ls);
        defer ls.deinit();
        var try_catch: js.TryCatch = undefined;
        try_catch.init(&ls.local);
        defer try_catch.deinit();

        const json = validatedUpdateJson(update, self.owner(), exec) catch |err| {
            if (try_catch.exceptionValue()) |exception| {
                return self.failUpdate(&ls.local, .{ .value = exception });
            }
            const message = exec.js.env.error_message orelse "";
            exec.js.env.error_message = null;
            return self.failUpdate(&ls.local, .{ .err = switch (err) {
                error.TypeError => .{ .type_error = message },
                error.RangeError => .{ .range_error = "" },
                else => .{ .type_error = "Invalid PaymentDetailsUpdate" },
            } });
        };
        self.finishUpdate(json);
    }

    fn onUpdateRejected(self: *Pending, _: ?js.Value) void {
        const exec = self._exec.get() orelse return self.finishUpdate(null);
        var ls: js.Local.Scope = undefined;
        exec.js.localScope(&ls);
        defer ls.deinit();
        self.failUpdate(&ls.local, .{ .err = .{ .dom_exception = .{ .err = error.AbortError } } });
    }

    // Answers the change and drops the reference changeMethod took.
    fn finishUpdate(self: *Pending, details_json: ?[]const u8) void {
        defer self.owner().releaseRef(self._exec.pageGroup());
        self.answerChange(details_json);
    }

    const Failure = union(enum) {
        err: js.PromiseResolver.RejectError,
        value: js.Value,
    };

    /// Like Chrome, a rejected or invalid update ends the payment.
    fn failUpdate(self: *Pending, local: *const js.Local, failure: Failure) void {
        const request = self.owner();
        defer request.releaseRef(self._exec.pageGroup());
        std.debug.assert(self._changing);
        self._changing = false;
        const resolver = self.dismiss() orelse return self.unwatchWhenIdle();
        defer request.releaseRef(self._exec.pageGroup());
        defer resolver.release();
        const promise = resolver.local(local);
        switch (failure) {
            .err => |err| promise.rejectError("PaymentRequest.updateWith", err),
            .value => |value| promise.rejectValue(value) catch {},
        }
    }

    // A pending update whose frame goes away never settles.
    fn unwatchWhenIdle(self: *Pending) void {
        if (self._resolver != null or self._changing) return;
        self._exec.pageGroup().session.notification.unregister(.frame_destroyed, self.owner());
    }

    fn answerChange(self: *Pending, details_json: ?[]const u8) void {
        std.debug.assert(self._changing);
        self._changing = false;
        defer self.unwatchWhenIdle();
        // Nothing to answer once the request was settled or dropped.
        if (self._resolver == null) return;
        const update = self._hook.details_update orelse return;
        update(self._hook.context, self, details_json);
    }

    /// Settles the promise `show()` returned. Called once, on the browser
    /// thread, outside any hook callback; the result is copied.
    pub fn settle(self: *Pending, result: Hook.ShowResult) void {
        const resolver = self.end() orelse return;
        const request = self.owner();
        defer request.releaseRef(self._exec.pageGroup());
        defer resolver.release();
        const exec = self._exec.get() orelse return;

        var ls: js.Local.Scope = undefined;
        exec.js.localScope(&ls);
        defer ls.deinit();
        const local = &ls.local;
        const promise = resolver.local(local);
        const err = switch (result) {
            .ok => |ok| blk: {
                var try_catch: js.TryCatch = undefined;
                try_catch.init(local);
                defer try_catch.deinit();
                const response = PaymentResponse.create(exec, local, request, ok.method_name, ok.details_json) catch {
                    self._hook.complete(self._hook.context, &request._request, .fail);
                    break :blk error.OperationError;
                };
                return promise.resolve("PaymentRequest.show", response);
            },
            .abort => error.AbortError,
            .not_supported => error.NotSupported,
        };
        promise.rejectError("PaymentRequest.show", .{ .dom_exception = .{ .err = err } });
    }

    fn owner(self: *Pending) *PaymentRequest {
        return @fieldParentPtr("_pending", self);
    }

    fn begin(self: *Pending, resolver: js.PromiseResolver, hook: Hook, exec: *const Execution) !void {
        const session = exec.page.session;
        try session.notification.register(.frame_destroyed, self.owner(), PaymentRequest.onFrameDestroyed);
        errdefer session.notification.unregister(.frame_destroyed, self.owner());
        self.* = .{
            ._resolver = try resolver.persist(),
            ._exec = exec.handle(),
            ._hook = hook,
        };
        session.payment_showing = true;
        self.owner().acquireRef();
    }

    /// Leaves the shown state; null once it was left. The caller releases the
    /// resolver, then the request.
    fn end(self: *Pending) ?js.PromiseResolver.Global {
        const resolver = self._resolver orelse return null;
        self._resolver = null;
        self._exec.pageGroup().session.payment_showing = false;
        self.unwatchWhenIdle();
        return resolver;
    }

    /// Ends it on the page's side and tells the host to close its UI.
    fn dismiss(self: *Pending) ?js.PromiseResolver.Global {
        const resolver = self.end() orelse return null;
        self._hook.abort(self._hook.context, self);
        return resolver;
    }
};

pub const PaymentCurrencyAmount = struct {
    currency: []const u8,
    value: []const u8,
};

pub const PaymentItem = struct {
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

const PaymentDetailsUpdate = struct {
    displayItems: ?[]const PaymentItem = null,
    @"error": ?[]const u8 = null,
    modifiers: ?[]const PaymentDetailsModifier = null,
    shippingOptions: ?[]const PaymentShippingOption = null,
    total: ?PaymentItem = null,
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
    for (method_data) |md| {
        const data = md.data orelse continue;
        if (!data.isUndefined() and !data.isObject()) {
            return exec.js.typeError("PaymentMethodData.data is not an object");
        }
    }

    const allowed = switch (exec.js.global) {
        .frame => |frame| try allowedToUsePayment(frame, exec.call_arena),
        .worker => false,
    };
    if (!allowed) {
        return error.SecurityError;
    }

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
    const options = options_ orelse PaymentOptions{};
    const selected_shipping = try validateDetailsBase(details.displayItems, details.shippingOptions, details.modifiers, options.requestShipping, exec);

    const arena = try exec.getArena(.small, "PaymentRequest");
    errdefer arena.release();

    const id = if (details.id) |id| try arena.dupe(u8, id) else blk: {
        const uuid = try arena.alloc(u8, 36);
        @import("../../../id.zig").uuidv4(@ptrCast(uuid));
        break :blk uuid;
    };

    const methods = try arena.alloc(Hook.Method, method_data.len);
    for (methods, method_data) |*m, md| {
        const data_json = (if (md.data) |v| try v.toJson(exec.call_arena) else null) orelse "{}";
        m.* = .{
            .name = try arena.dupe(u8, md.supportedMethods),
            .data_json = try arena.dupe(u8, data_json),
        };
    }

    return exec._factory.eventTargetWithAllocator(arena.allocator(), PaymentRequest{
        ._arena = arena,
        ._proto = undefined,
        ._request = .{
            .origin = try arena.dupe(u8, exec.origin() orelse ""),
            .id = id,
            .methods = methods,
            .total = .{
                .label = try arena.dupe(u8, details.total.label),
                .amount = .{
                    .currency = try arena.dupe(u8, details.total.amount.currency),
                    .value = try arena.dupe(u8, details.total.amount.value),
                },
            },
        },
        ._shipping_option = if (selected_shipping) |s| try arena.dupe(u8, s) else null,
        ._shipping_type = if (options.requestShipping) options.shippingType else null,
    });
}

pub fn isInteractive(self: *const PaymentRequest) bool {
    return self._pending._resolver != null;
}

pub fn deinit(self: *PaymentRequest, group: *PageGroup) void {
    group.session.notification.unregister(.frame_destroyed, self);
    group.removeTarget(self._proto);
    self._arena.release();
}

pub fn releaseRef(self: *PaymentRequest, group: *PageGroup) void {
    self._rc.release(self, group);
}

pub fn acquireRef(self: *PaymentRequest) void {
    self._rc.acquire();
}

pub fn asEventTarget(self: *PaymentRequest) *EventTarget {
    return self._proto;
}

/// Whether `frame`'s document may use the "payment" permissions-policy feature,
/// whose default allowlist is 'self'. Reads each `allow` attribute as it is
/// now, where Chrome takes it when the frame navigates.
fn allowedToUsePayment(frame: *Frame, arena: std.mem.Allocator) !bool {
    const parent = frame.parent orelse return true;
    if (!try allowedToUsePayment(parent, arena)) {
        return false;
    }
    const origin = frame.origin orelse return false;
    const iframe = frame.iframe orelse return sameOrigin(origin, parent.origin);
    const allow = iframe.asElement().getAttributeSafe(comptime .wrap("allow")) orelse "";
    const allowlist = paymentAllowlist(allow) orelse return sameOrigin(origin, parent.origin);

    var tokens = std.mem.tokenizeAny(u8, allowlist, policy_whitespace);
    if (tokens.peek() == null) {
        return sameOrigin(origin, try srcOrigin(iframe, parent, arena));
    }
    while (tokens.next()) |token| {
        const listed: ?[]const u8 = if (std.mem.eql(u8, token, "*"))
            return true
        else if (std.mem.eql(u8, token, "'self'"))
            parent.origin
        else if (std.mem.eql(u8, token, "'src'"))
            try srcOrigin(iframe, parent, arena)
        else if (std.mem.eql(u8, token, "'none'"))
            null
        else
            try URL.getOrigin(arena, try arena.dupeSentinel(u8, token, 0));
        if (sameOrigin(origin, listed)) {
            return true;
        }
    }
    return false;
}

const policy_whitespace = " \t\n\r\x0c";

/// The allowlist of the first "payment" directive in an `allow` attribute.
fn paymentAllowlist(allow: []const u8) ?[]const u8 {
    var directives = std.mem.splitScalar(u8, allow, ';');
    while (directives.next()) |raw| {
        const directive = std.mem.trim(u8, raw, policy_whitespace);
        const name_end = std.mem.findAny(u8, directive, policy_whitespace) orelse directive.len;
        if (std.mem.eql(u8, directive[0..name_end], "payment")) {
            return directive[name_end..];
        }
    }
    return null;
}

/// The origin 'src' stands for: the iframe's URL's, or its parent's when the
/// document inherits it (no URL, about:blank, srcdoc).
fn srcOrigin(iframe: *IFrame, parent: *Frame, arena: std.mem.Allocator) !?[]const u8 {
    if (iframe.hasSrcdoc()) {
        return parent.origin;
    }
    // An empty src is about:blank, though it reflects as the parent's URL
    if (iframe.srcAttribute().len == 0) {
        return parent.origin;
    }
    const src = try iframe.getSrc(parent);
    if (std.mem.startsWith(u8, src, "about:")) {
        return parent.origin;
    }
    return URL.getOrigin(arena, try arena.dupeSentinel(u8, src, 0));
}

fn sameOrigin(origin: []const u8, other: ?[]const u8) bool {
    return std.mem.eql(u8, origin, other orelse return false);
}

// Chrome's caps.
const max_string_length = 1024;
const max_list_length = 1024;

/// Chrome's ValidateAndConvertPaymentDetailsBase.
fn validateDetailsBase(
    display_items: ?[]const PaymentItem,
    shipping_options_: ?[]const PaymentShippingOption,
    modifiers_: ?[]const PaymentDetailsModifier,
    request_shipping: bool,
    exec: *const Execution,
) !?[]const u8 {
    try validateItems(display_items orelse &.{}, exec);

    var selected_shipping: ?[]const u8 = null;
    if (request_shipping) {
        const shipping_options = shipping_options_ orelse &.{};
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

    const modifiers = modifiers_ orelse &.{};
    try validateListLength(modifiers.len, exec);
    for (modifiers) |modifier| {
        if (modifier.total) |total| {
            try validateTotal(total, exec);
        }
        try validateItems(modifier.additionalDisplayItems orelse &.{}, exec);
        try validateMethod(modifier.supportedMethods, exec);
    }

    return selected_shipping;
}

/// Chrome's ValidateAndConvertPaymentDetailsUpdate.
fn validatedUpdateJson(value: js.Value, request: *const PaymentRequest, exec: *const Execution) !?[]const u8 {
    const update = try value.toZig(PaymentDetailsUpdate);
    _ = try validateDetailsBase(update.displayItems, update.shippingOptions, update.modifiers, request._shipping_type != null, exec);
    if (update.total) |total| {
        try validateTotal(total, exec);
    }
    if (update.@"error") |message| {
        try validateLength(message, exec);
    }
    return value.toJson(exec.call_arena);
}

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
    const session = exec.page.session;
    const hook = session.payment_hook orelse return error.NotSupported;
    if (session.payment_showing) {
        return error.AbortError;
    }
    const resolver = exec.js.local.?.createPromiseResolver();
    try self._pending.begin(resolver, hook, exec);
    if (!hook.show(hook.context, &self._request, &self._pending)) {
        // Unless the host already settled it, against the contract.
        if (self._pending.end()) |unsettled| {
            unsettled.release();
            self.releaseRef(exec.page.group);
        }
        return error.NotSupported;
    }
    return resolver.promise();
}

pub fn abort(self: *PaymentRequest, exec: *const Execution) !js.Promise {
    const resolver = self._pending.dismiss() orelse return error.InvalidStateError;
    defer self.releaseRef(exec.page.group);
    defer resolver.release();
    const local = exec.js.local.?;
    // Settled without a microtask checkpoint: the caller is still running.
    try resolver.local(local).rejectValue(try local.zigValueToJs(DOMException.fromError(error.AbortError).?, .{}));
    return local.resolvePromise({});
}

// Like Chrome, a frame that goes away drops its shown request unsettled.
fn onFrameDestroyed(ctx: *anyopaque, frame: *const Frame) !void {
    const self: *PaymentRequest = @ptrCast(@alignCast(ctx));
    const pending = &self._pending;
    const global = pending._exec.global() orelse return;
    if (global != .frame or global.frame != frame) {
        return;
    }
    const changing = pending._changing;
    pending._changing = false;
    defer if (changing) self.releaseRef(frame.page_group);
    if (pending.dismiss()) |resolver| {
        resolver.release();
        self.releaseRef(frame.page_group);
    } else {
        pending.unwatchWhenIdle();
    }
}

fn canMakePayment(self: *PaymentRequest, exec: *const Execution) !js.Promise {
    if (self._closed) {
        return error.InvalidStateError;
    }
    const ready = if (exec.page.session.payment_hook) |hook|
        hook.can_make_payment(hook.context, &self._request)
    else
        false;
    return exec.js.local.?.resolvePromise(ready);
}

// Dropped from the spec; Chrome still ships it.
fn hasEnrolledInstrument(self: *PaymentRequest, exec: *const Execution) !js.Promise {
    return self.canMakePayment(exec);
}

fn getId(self: *const PaymentRequest) []const u8 {
    return self._request.id;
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

test "WebApi: PaymentRequest" {
    try testing.htmlRunner("payment_request.html", .{});
}

test "WebApi: PaymentRequest permissions policy" {
    try testing.htmlRunner("payment_request_allow.html", .{});
}

test "WebApi: PaymentRequest with Session.payment_hook" {
    const Mock = struct {
        const MockSelf = @This();
        can_make_calls: usize = 0,
        show_calls: usize = 0,
        abort_calls: usize = 0,
        saw_google_pay: bool = false,
        saw_data: bool = false,
        saw_total: bool = false,
        completions: [4]Hook.Completion = undefined,
        completion_count: usize = 0,
        settles: [8]Settle = undefined,
        settle_count: usize = 0,
        // The 'change' request: a change, a second one while the first
        // waits, a third after its answer, then the payment.
        change_pending: *Pending = undefined,
        change_json: []const u8 = "{\"callbackTrigger\":\"INITIALIZE\"}",
        changed: [3]bool = undefined,
        change_count: usize = 0,
        updates: [2]?[]const u8 = undefined,
        update_count: usize = 0,
        // The other 'change-' requests get one change each, in this order:
        // hang, abort, reject, invalid, unserializable, navigate, remove.
        once: [7]Once = undefined,
        once_count: usize = 0,

        const Once = struct {
            pending: *Pending,
            changed: bool = false,
            // Still registered for frame_destroyed once the change returned.
            watched: bool = false,

            fn run(ctx: *anyopaque) anyerror!?u32 {
                const self: *Once = @ptrCast(@alignCast(ctx));
                self.changed = self.pending.changeMethod("https://google.com/pay", "{}");
                self.watched = testing.test_session.notification.listeners.contains(@intFromPtr(self.pending.owner()));
                return null;
            }
        };

        fn change(ctx: *anyopaque) anyerror!?u32 {
            const self: *MockSelf = @ptrCast(@alignCast(ctx));
            const tries: usize = if (self.change_count == 0) 2 else 1;
            for (0..tries) |_| {
                self.changed[self.change_count] = self.change_pending.changeMethod("https://google.com/pay", self.change_json);
                self.change_count += 1;
            }
            return null;
        }

        fn detailsUpdate(ctx: *anyopaque, pending: *Pending, details_json: ?[]const u8) void {
            const self: *MockSelf = @ptrCast(@alignCast(ctx));
            self.updates[self.update_count] = if (details_json) |j| testing.arena_allocator.dupe(u8, j) catch unreachable else null;
            self.update_count += 1;
            if (self.update_count == 1) {
                self.change_json = "{\"callbackTrigger\":\"SHIPPING_ADDRESS\"}";
                pending._exec.page().?.frame.js.scheduler.add(self, change, 0, .{ .name = "payment change" }) catch unreachable;
                return;
            }
            self.scheduleSettle(pending, .{ .ok = .{ .method_name = "https://google.com/pay", .details_json = "{}" } }, 0);
        }

        fn scheduleSettle(self: *MockSelf, pending: *Pending, result: Hook.ShowResult, delay: u32) void {
            const s = &self.settles[self.settle_count];
            self.settle_count += 1;
            s.* = .{ .pending = pending, .result = result };
            pending._exec.page().?.frame.js.scheduler.add(s, Settle.run, delay, .{ .name = "payment settle" }) catch unreachable;
        }

        const Settle = struct {
            pending: *Pending,
            result: Hook.ShowResult,
            aborted: bool = false,

            fn run(ctx: *anyopaque) anyerror!?u32 {
                const self: *Settle = @ptrCast(@alignCast(ctx));
                if (!self.aborted) {
                    self.pending.settle(self.result);
                }
                return null;
            }
        };

        fn canMakePayment(ctx: *anyopaque, request: *const Hook.Request) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.can_make_calls += 1;
            const method = request.methods[0];
            self.saw_google_pay = request.methods.len == 1 and std.mem.eql(u8, method.name, "https://google.com/pay");
            self.saw_data = std.mem.indexOf(u8, method.data_json, "exampleGatewayMerchantId") != null;
            return self.saw_google_pay;
        }

        // The request id picks the outcome; "decline" opens no UI, "wait" is
        // never settled, and "late" would settle after its frame navigated.
        fn show(ctx: *anyopaque, request: *const Hook.Request, pending: *Pending) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.show_calls += 1;
            const id = request.id;
            if (std.mem.eql(u8, id, "decline")) return false;
            if (std.mem.eql(u8, id, "wait")) return true;
            if (std.mem.eql(u8, id, "change")) {
                self.change_pending = pending;
                pending._exec.page().?.frame.js.scheduler.add(self, change, 0, .{ .name = "payment change" }) catch unreachable;
                return true;
            }
            if (std.mem.startsWith(u8, id, "change-")) {
                const once = &self.once[self.once_count];
                self.once_count += 1;
                once.* = .{ .pending = pending };
                pending._exec.page().?.frame.js.scheduler.add(once, Once.run, 0, .{ .name = "payment change" }) catch unreachable;
                return true;
            }
            const result: Hook.ShowResult = if (std.mem.eql(u8, id, "abort"))
                .abort
            else if (std.mem.eql(u8, id, "not-supported"))
                .not_supported
            else
                .{ .ok = .{
                    .method_name = "https://google.com/pay",
                    .details_json = if (std.mem.eql(u8, id, "bad-details")) "tok_123" else "{\"token\":\"tok_123\",\"card\":\"1111\"}",
                } };
            if (std.mem.eql(u8, id, "order-42")) {
                self.saw_total = std.mem.eql(u8, request.total.label, "Total") and
                    std.mem.eql(u8, request.total.amount.currency, "USD") and
                    std.mem.eql(u8, request.total.amount.value, "12.50");
            }
            self.scheduleSettle(pending, result, if (std.mem.eql(u8, id, "late")) 50 else 0);
            return true;
        }

        fn abort(ctx: *anyopaque, pending: *Pending) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.abort_calls += 1;
            for (self.settles[0..self.settle_count]) |*s| {
                if (s.pending == pending) s.aborted = true;
            }
        }

        fn complete(ctx: *anyopaque, _: *const Hook.Request, result: Hook.Completion) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.completions[self.completion_count] = result;
            self.completion_count += 1;
        }
    };

    var mock: Mock = .{};
    testing.test_session.payment_hook = .{
        .context = &mock,
        .can_make_payment = Mock.canMakePayment,
        .show = Mock.show,
        .abort = Mock.abort,
        .complete = Mock.complete,
        .details_update = Mock.detailsUpdate,
    };
    defer testing.test_session.payment_hook = null;
    // A request still shown (its iframe was removed) goes with the page, and
    // tells the mock.
    defer testing.test_session.closeAllPages();

    try testing.htmlRunner("payment_request_hook.html", .{});

    try testing.expectEqual(1, mock.can_make_calls);
    try testing.expectEqual(16, mock.show_calls);
    try testing.expectEqual(7, mock.once_count);
    for (mock.once) |once| try testing.expect(once.changed);
    for (mock.once, [7]bool{ true, false, true, true, true, true, true }) |once, watched| try testing.expectEqual(watched, once.watched);
    try testing.expectEqual(3, mock.change_count);
    try testing.expectEqual([3]bool{ true, false, true }, mock.changed);
    try testing.expectEqual(2, mock.update_count);
    try testing.expectString(
        \\{"total":{"label":"Total","amount":{"currency":"EUR","value":"35.57"}},"modifiers":[{"supportedMethods":"https://google.com/pay","data":{"trigger":"INITIALIZE"}}]}
    , mock.updates[0].?);
    try testing.expect(mock.updates[1] == null);
    try testing.expect(mock.saw_google_pay);
    try testing.expect(mock.saw_data);
    try testing.expect(mock.saw_total);
    try testing.expectEqual(8, mock.abort_calls);
    try testing.expectEqualSlices(Hook.Completion, &.{ .success, .fail }, mock.completions[0..mock.completion_count]);
}
