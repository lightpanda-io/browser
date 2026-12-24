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

const Notification = @import("../Notification.zig");
const HttpClient = @import("../network/HttpClient.zig");

const Blob = @import("webapi/Blob.zig");
const Event = @import("webapi/Event.zig");
const Console = @import("webapi/Console.zig");
const Cookie = @import("webapi/storage/Cookie.zig");
const EventTarget = @import("webapi/EventTarget.zig");
const Performance = @import("webapi/Performance.zig");
const WorkerGlobalScope = @import("webapi/WorkerGlobalScope.zig");

const JS = @import("js/js.zig");
const Frame = @import("Frame.zig");
const Session = @import("Session.zig");
const PageStatus = @import("PageStatus.zig");
const referrer = @import("referrer.zig");
const EventManagerBase = @import("EventManagerBase.zig");

pub const GlobalScope = union(enum) {
    frame: *Frame,
    worker: *WorkerGlobalScope,

    // Returns the current base URL of the global scope.
    pub fn base(self: GlobalScope) [:0]const u8 {
        return switch (self) {
            inline else => |g| g.base(),
        };
    }

    // The context currently entered for this global. Caller swaps it for the
    // duration of a call, so this is the running realm, not the main world.
    pub fn getJs(self: GlobalScope) *lp.js.Context {
        return switch (self) {
            inline else => |g| g.js,
        };
    }

    fn isTopLevel(self: GlobalScope) bool {
        return switch (self) {
            .frame => |f| f.parent == null,
            .worker => false,
        };
    }

    pub fn setJs(self: GlobalScope, ctx: *lp.js.Context) void {
        switch (self) {
            inline else => |g| g.js = ctx,
        }
    }

    pub fn session(self: GlobalScope) *Session {
        return switch (self) {
            inline else => |g| g._session,
        };
    }

    pub fn url(self: GlobalScope) [:0]const u8 {
        return switch (self) {
            inline else => |g| g.url,
        };
    }

    // The global's serialized origin (e.g. "https://example.com"), or null for
    // an opaque origin.
    pub fn origin(self: GlobalScope) ?[]const u8 {
        return switch (self) {
            inline else => |g| g.origin,
        };
    }

    pub fn isSecureContext(self: GlobalScope) bool {
        return switch (self) {
            .frame => |f| f.isSecureContext(),
            .worker => |w| w._secure_context,
        };
    }

    pub fn isClosed(self: GlobalScope) bool {
        return switch (self) {
            .frame => false,
            .worker => |w| w.isClosed(),
        };
    }

    pub fn frameId(self: GlobalScope) u32 {
        return switch (self) {
            inline else => |g| g._frame_id,
        };
    }

    pub fn headersForRequest(self: GlobalScope, transfer: *HttpClient.Transfer, opts: JS.Execution.HeadersForRequestOptions) !void {
        return switch (self) {
            inline else => |g| g.headersForRequest(transfer, opts),
        };
    }

    // HTML "report an exception": fires the global's "error" event (and its
    // onerror handler) for an exception no script caught. Without a throw
    // site, the location comes from the value (see Window.reportError).
    pub fn reportError(self: GlobalScope, err: JS.Value) !void {
        return switch (self) {
            .frame => |frame| frame.window.reportError(err),
            .worker => |worker| worker.reportError(err),
        };
    }

    // Like reportError, with the message captured where the exception was
    // thrown (see JS.TryCatch.thrown).
    pub fn reportException(self: GlobalScope, thrown: JS.Thrown) !void {
        return switch (self) {
            .frame => |frame| frame.window.reportException(thrown),
            .worker => |worker| worker.reportException(thrown),
        };
    }

    pub fn referrerSource(self: GlobalScope) [:0]const u8 {
        return switch (self) {
            .frame => |frame| frame.referrerSource(),
            .worker => |worker| worker.url,
        };
    }

    pub fn referrerPolicy(self: GlobalScope) referrer.Policy {
        return switch (self) {
            .frame => |frame| frame.referrer_policy,
            .worker => |worker| if (worker._frame.get()) |frame| frame.referrer_policy else .default,
        };
    }

    pub fn isSameOrigin(self: GlobalScope, target: [:0]const u8) bool {
        return switch (self) {
            inline else => |g| g.isSameOrigin(target),
        };
    }

    pub fn makeRequest(self: GlobalScope, req: HttpClient.Request) !void {
        return switch (self) {
            inline else => |g| g.makeRequest(req),
        };
    }

    // Two-phase variant; see HttpClient.newRequest for the ownership contract.
    pub fn newRequest(self: GlobalScope, req: HttpClient.Request) !*HttpClient.Transfer {
        return switch (self) {
            inline else => |g| g.newRequest(req),
        };
    }

    pub const TaskScope = JS.Attribution.Scope;

    // A new Attribution task for a request this global is making.
    pub fn beginRequestTask(self: GlobalScope, request_url: []const u8, resource_type: HttpClient.Request.ResourceType) JS.Attribution.Tag {
        const attribution = self.getJs().attribution;
        return attribution.begin(.request, .{
            .label = request_url,
            .detail = resource_type.string(),
            // Only a top-level navigation starts new work. An iframe's
            // document belongs to the work that inserted or navigated it.
            .root = resource_type == .document and self.isTopLevel(),
        });
    }

    pub fn settle(self: GlobalScope) *JS.Attribution.Settle {
        return switch (self) {
            inline else => |g| &g.page.settle,
        };
    }

    pub fn enterTask(self: GlobalScope, task: ?JS.Attribution.Tag) TaskScope {
        return self.getJs().attribution.enter(task);
    }

    pub fn getBroadcastChannels(self: GlobalScope) *std.DoublyLinkedList {
        return switch (self) {
            inline else => |g| &g._broadcast_channels,
        };
    }

    // The owning global's (Frame or WGS) list of live MessagePorts, walked at
    // that global's teardown to sever cross-context entanglement.
    pub fn messagePorts(self: GlobalScope) *std.DoublyLinkedList {
        return switch (self) {
            inline else => |g| &g._message_ports,
        };
    }

    pub fn siteForCookies(self: GlobalScope) Cookie.SiteForCookies {
        return self.httpOwner().siteForCookies();
    }

    pub fn cookieJar(self: GlobalScope) *Cookie.Jar {
        return &self.session().cookie_jar;
    }

    pub fn notification(self: GlobalScope) *Notification {
        return self.session().notification;
    }

    // The Page-level blob: URL store, shared by every global on the page.
    pub fn blobUrls(self: GlobalScope) *const Blob.UrlMap {
        return switch (self) {
            inline else => |g| &g.page.group.blob_urls,
        };
    }

    pub fn pageStatus(self: GlobalScope) *PageStatus {
        return switch (self) {
            inline else => |g| &g.page.status,
        };
    }

    // HttpClient.Owner of the current global (Frame or WGS). Used by code
    // that needs to register an in-flight network operation against the
    // owning scope without caring whether it's a Frame or a Worker — e.g.
    // WebSocket.init appending to `.websockets`.
    pub fn httpOwner(self: GlobalScope) *HttpClient.Owner {
        return switch (self) {
            inline else => |g| &g._http_owner,
        };
    }

    // Create an HttpClient.Owner from the GlobalScope
    pub fn initHttpOwner(self: GlobalScope) HttpClient.Owner {
        return switch (self) {
            .frame => |frame| .{
                .scope = self,
                .url = &frame.url,
                .parent = if (frame.parent) |p| &p._http_owner else null,
                .frame_id = frame._frame_id,
                .document_frame_id = frame._frame_id,
                .root_frame_id = frame.page.frame._frame_id,
                .loader_id = frame._loader_id,
                .log_page = &frame.page.log_context,
            },
            .worker => |worker| blk: {
                // For WorkerGlobalScope.init, which the creating frame calls.
                const creator = worker._frame.get().?;
                break :blk .{
                    .scope = self,
                    .url = null,
                    .parent = &creator._http_owner,
                    .frame_id = worker._frame_id,
                    .document_frame_id = worker._document_frame_id,
                    .root_frame_id = worker.page.frame._frame_id,
                    .loader_id = worker._loader_id,
                    .log_page = &worker.page.log_context,
                    .block_all = creator._http_owner.block_all,
                };
            },
        };
    }

    pub fn registerListener(
        self: GlobalScope,
        target: *EventTarget,
        typ: []const u8,
        callback: EventManagerBase.Callback,
        opts: EventManagerBase.RegisterOptions,
    ) !void {
        switch (self) {
            inline else => |g| _ = try g._event_manager.register(target, typ, callback, opts),
        }
    }

    pub fn removeListener(
        self: GlobalScope,
        target: *EventTarget,
        typ: []const u8,
        callback: EventManagerBase.Callback,
        use_capture: bool,
    ) void {
        switch (self) {
            inline else => |g| g._event_manager.remove(target, typ, callback, use_capture),
        }
    }

    pub fn dispatch(
        self: GlobalScope,
        target: *EventTarget,
        event: *Event,
        comptime opts: EventManagerBase.DispatchDirectOptions,
    ) !void {
        return switch (self) {
            inline else => |g| g.dispatch(target, event, opts),
        };
    }

    pub fn hasDirectListeners(self: GlobalScope, target: *EventTarget, typ: []const u8) bool {
        return switch (self) {
            inline else => |g| g.hasDirectListeners(target, typ),
        };
    }

    pub fn setHandler(self: GlobalScope, target: *EventTarget, typ: []const u8, handler: ?JS.Function.Global) !void {
        switch (self) {
            inline else => |g| _ = try g._event_manager.setHandler(target, typ, handler),
        }
    }

    pub fn getHandler(self: GlobalScope, target: *EventTarget, typ: []const u8) ?JS.Function.Global {
        return switch (self) {
            .frame => |frame| frame._event_manager.getHandler(target, typ),
            .worker => |worker| worker._event_manager.getHandler(worker.js, target, typ),
        };
    }

    pub fn performance(self: GlobalScope) *Performance {
        return switch (self) {
            inline else => |g| g.performance(),
        };
    }

    pub fn console(self: GlobalScope) *Console {
        return switch (self) {
            .frame => |frame| frame.window.getConsole(),
            .worker => |worker| worker.getConsole(),
        };
    }
};
