// Copyright (C) 2023-2025  Lightpanda (Selecy SAS)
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

const JS = @import("js/js.zig");
const Mime = @import("Mime.zig");
const Page = @import("Page.zig");
const Viewport = @import("Viewport.zig");
const PageGroup = @import("PageGroup.zig");
const Factory = @import("Factory.zig");
const Session = @import("Session.zig");
const DocumentRegistry = @import("DocumentRegistry.zig");
const EventManager = @import("EventManager.zig");
const ScriptManager = @import("ScriptManager.zig");
const StyleManager = @import("StyleManager.zig");

const Parser = @import("parser/Parser.zig");
const h5e = @import("parser/html5ever.zig");

const CustomElementReactions = @import("CustomElementReactions.zig");

const URL = @import("URL.zig");
const IdMap = @import("IdMap.zig");
const css_charset = @import("css/charset.zig");
const referrer = @import("referrer.zig");
const Blob = @import("webapi/Blob.zig");
const FormData = @import("webapi/net/FormData.zig");
const MediaQueryList = @import("webapi/css/MediaQueryList.zig");
const Node = @import("webapi/Node.zig");
const Event = @import("webapi/Event.zig");
const EventTarget = @import("webapi/EventTarget.zig");
const Element = @import("webapi/Element.zig");
const HtmlElement = @import("webapi/element/Html.zig");
const Window = @import("webapi/Window.zig");
const Cookie = @import("webapi/storage/Cookie.zig");
const Location = @import("webapi/Location.zig");
const History = @import("webapi/History.zig");
const Document = @import("webapi/Document.zig");
const ShadowRoot = @import("webapi/ShadowRoot.zig");
const Performance = @import("webapi/Performance.zig");
const Screen = @import("webapi/Screen.zig");
const VisualViewport = @import("webapi/VisualViewport.zig");
const AbstractRange = @import("webapi/AbstractRange.zig");
const DOMNodeIterator = @import("webapi/DOMNodeIterator.zig");
const Worker = @import("webapi/Worker.zig");
const TreeWalker = @import("webapi/TreeWalker.zig");
const MessagePort = @import("webapi/MessagePort.zig");
const CSSStyleSheet = @import("webapi/css/CSSStyleSheet.zig");
const StyleSheetList = @import("webapi/css/StyleSheetList.zig");
const CustomElementDefinition = @import("webapi/CustomElementDefinition.zig");
const PageTransitionEvent = @import("webapi/event/PageTransitionEvent.zig");
const SubmitEvent = @import("webapi/event/SubmitEvent.zig");
const HashChangeEvent = @import("webapi/event/HashChangeEvent.zig");
const popover = @import("webapi/element/popover.zig");
const slotting = @import("webapi/element/slotting.zig");
const NavigationKind = @import("webapi/navigation/root.zig").NavigationKind;
const OngoingNavigation = @import("webapi/navigation/root.zig").OngoingNavigation;
const NavigateEventResult = @import("webapi/navigation/Navigation.zig").NavigateEventResult;

const HttpClient = @import("../network/HttpClient.zig");
const Download = @import("Download.zig");
const GlobalScope = @import("global_scope.zig").GlobalScope;

const framing = @import("frame/framing.zig");
pub const parse = @import("frame/parse.zig");
pub const change = @import("frame/change.zig");
pub const preload = @import("frame/preload.zig");
pub const resource_load = @import("frame/resource_load.zig");
pub const observers = @import("frame/observers.zig");
pub const user_input = @import("frame/user_input.zig");
pub const node_factory = @import("frame/node_factory.zig");
pub const css_animations = @import("frame/css_animations.zig");

const log = lp.log;
const String = lp.String;
const IFrame = Element.Html.IFrame;
const Allocator = std.mem.Allocator;

const Frame = @This();

// This is the "id" of the frame. It can be re-used from frame-to-frame, e.g.
// when navigating.
_frame_id: u32,

// This is the "id" of this specific instance of the frame. It changes on every
// navigate.
_loader_id: u32,

// The session-history document this frame shows: its own _loader_id, unless a
// traversal or reload recreated an earlier document, whose id it then takes
// over so that document's other history entries stay same-document with it.
_history_document_id: u32,

page: *Page,

// `page.group`, one load shorter: the layout memo checks read its versions on
// every style lookup.
page_group: *PageGroup,

_session: *Session,

// Node.getDocument is called a lot. Reference this here, from the Browser, to
// avoid the _session.browser.documents jumps.
documents: *DocumentRegistry,

_event_manager: EventManager,

_parse_mode: enum { document, fragment, document_write } = .document,

// While fragment-parsing (e.g. innerHTML), scripts are normally marked
// "already started" so they never run. The one exception is
// Range.createContextualFragment(), whose scripts DO run when the fragment is
// inserted into a document
_fragment_scripts_runnable: bool = false,

// List of Documents which called document.open() and potentially need to have
// the parser freed.
_script_created_parser_docs: std.ArrayList(*Document) = .empty,

// Every matchMedia() result of this document, so a viewport change can fire
// their `change`.
_media_query_lists: std.ArrayList(*MediaQueryList) = .empty,

/// Element `load`/`error` events queued to fire on the next scheduler tick,
/// and flushed before window's `load` event.
_queued_events: std.Deque(QueuedEvent) = .empty,
_queued_events_scheduled: bool = false,

_image_decodes: Element.Html.Image.Decodes = .{},

_focus_fixup_pending: bool = false,

_style_manager: StyleManager,
_script_manager: ScriptManager,

_http_owner: HttpClient.Owner,

// List of active live ranges (for mutation updates per DOM spec)
_live_ranges: std.DoublyLinkedList = .{},
// Live NodeIterators for the DOM pre-removing steps. An iterator unlinks
// itself when it is collected.
_live_node_iterators: std.DoublyLinkedList = .{},

// List of open BroadcastChannels, used to route postMessage between same-named
// channels in this frame's origin
_broadcast_channels: std.DoublyLinkedList = .{},

// List of MessagePorts living in this frame's context.
_message_ports: std.DoublyLinkedList = .{},

// See frame/observers.zig.
_resize: observers.Resize = .{},
_mutation: observers.Mutation = .{},
_intersection: observers.Intersection = .{},
_rendering: observers.Rendering = .{},

_css_animations: css_animations.State = .{},

// resolved url => preloaded stylesheet
_preloaded_stylesheets: std.StringHashMapUnmanaged(*preload.Stylesheet) = .empty,

// Slots that need slotchange events to be fired, in signal order. Delivered
// by deliverMutations because there is specific timing with for these events
// with respect to mutations
_slots_pending_slotchange: std.AutoArrayHashMapUnmanaged(*Element.Html.Slot, void) = .{},

// Lookup for customized built-in elements. Maps element pointer to definition.
_customized_builtin_definitions: std.AutoHashMapUnmanaged(*Element, *CustomElementDefinition) = .{},
_customized_builtin_connected_callback_invoked: std.AutoHashMapUnmanaged(*Element, void) = .{},
_customized_builtin_disconnected_callback_invoked: std.AutoHashMapUnmanaged(*Element, void) = .{},

// This is set when an element is being upgraded (constructor is called).
// The constructor can access this to get the element being upgraded.
_upgrading_element: ?*Node = null,

// _upgrading_element can be consumed once. A second HTMLElement construction
// during upgrade is a TypeError.
_upgrading_consumed: bool = false,

// How node_factory creates an element with a hyphenated HTML tag name.
_custom_element_creation: union(enum) {
    // Look the definition up in this frame's registry and run the
    // constructor synchronously.
    construct,
    // Fragment-parse context element. Not inserted into the tree, so its
    // constructor must not run (you end up in an endless loop if the constructor
    // does this.innerHTML = '...', which happens).
    bare_context,
    // During fragment parsing (e.g., innerHTML = '...'), the upgrade is queued
    // on the caller's CEReaction scope. (The constructor has to be run _after_
    // the fragment is inserted).
    upgrade: *Frame,
} = .construct,

// List of custom elements that were created before their definition was registered
_undefined_custom_elements: std.ArrayList(*Element.Html.Custom) = .empty,

// Keyed by the "is" value at creation: a later change to the attribute doesn't count.
_undefined_builtins: std.AutoArrayHashMapUnmanaged(*Element, []const u8) = .empty,

// Every form-associated custom element in this frame (usually none)
_form_associated: std.ArrayList(*Element.Html.Custom) = .empty,

// Pending custom-element reactions (connected/disconnected/adopted/attribute
// changed). Reactions are enqueued during DOM mutation and drained at the
// outer algorithm boundary — set up by the JS bridge for [CEReactions]
// methods and by the parser pump on each yield.
_ce_reactions: CustomElementReactions,

// for heap allocations and managing WebAPI objects
_factory: *Factory,

_load_state: LoadState = .waiting,

// The navigation response's MIME essence, recorded when the first chunk
// arrives and applied to the new document (document.contentType) once the
// navigation commits. null means the text/html default.
_pending_content_type: ?[]const u8 = null,
_parse_state: ParseState = .pre,

/// `frameErrorCallback` swallows the failure into a placeholder page;
/// callers that need to detect it read this.
_last_navigate_error: ?anyerror = null,

_notified_network_idle: IdleNotification = .init,
_notified_network_almost_idle: IdleNotification = .init,
_notified_settled: bool = false,

// A navigation event that happens from a script gets scheduled to run on the
// next tick.
_queued_navigation: ?*QueuedNavigation = null,

// Only on a root frame: see Navigation.fireNavigateEvent.
_ongoing_navigate: ?OngoingNavigation = null,

// Is there a <meta http-equiv=refresh> we need to fire on "load"?
// Exactly which we need to fire can change, so rather than keeping it in sync
// it's easier to scan for it on "load", but this is hint to avoid that scan
// for the very common case where we're sure there isn't any.
_maybe_meta_refresh: bool = false,

// See Window.print
_print_state: enum { idle, requested, printing } = .idle,

// The URL of the current frame
url: [:0]const u8 = "about:blank",

// Unlike `url`, redirects and the History API don't change it.
_requested_url: [:0]const u8 = "about:blank",

origin: ?[]const u8 = null,

// The base url specifies the base URL used to resolve the relative urls.
// It is set by a <base> tag.
// If null, inherited_base_url is used, then url.
base_url: ?[:0]const u8 = null,

// Set for about:blank and about:srcdoc documents: their creator's base URL.
inherited_base_url: ?[:0]const u8 = null,

// Document charset (canonical name from encoding_rs, static lifetime)
charset: []const u8 = "UTF-8",

// access to the JavaScript engine
js: *JS.Context,

// The main world's context. `js` is an isolated world's context while that
// world calls into Zig.
main_js: *JS.Context,

// The Page's arena (page.arena), NOT one tied to this Frame. An iframe or
// popup that re-navigates is torn down and re-initialized in place while the
// Page lives on, and much of what's allocated here must survive.
page_arena: Allocator,

// An arena with a lifetime for at least the scope of one Zig invocation from
// JS. Prefer local_arena where possible. Use call_arena when allocations may
// need to call back into JS (event dispatch, forEach callback, ....)
call_arena: Allocator,

// An arena with a lifetime guaranteed to be for exactly 1 invoking of a Zig
// function from JS. Best arena to use, when possible.
local_arena: Allocator,

parent: ?*Frame,
window: *Window,
document: *Document,
iframe: ?*IFrame = null,

child_frames_sorted: bool = true,
child_frames: std.ArrayList(*Frame) = .empty,

// Workers created by this frame. Cleaned up when frame is destroyed.
workers: std.ArrayList(*Worker) = .empty,

// This is maybe not great. It's a counter on the number of events that we're
// waiting on before triggering the "load" event. Essentially, we need all
// synchronous scripts and all iframes to be loaded. Scripts are handled by the
// ScriptManager, so all scripts just count as 1 pending load.
_pending_loads: u32,

_parent_notified: bool = false,

// whether our parent's load event is waiting for us to load. For a root page,
// this is meaningless. For an iframe, it's false when loading=lazy. We'll still
// load the iframe, but we won't delay the parent
_delays_parent_load: bool = true,

// Set while window.load is being dispatched. A load handler that open()s,
// write()s and close()s again gets readystatechange and DOMContentLoaded, but
// not a nested load (as in Chrome).
_load_event_in_progress: bool = false,

_type: enum { root, frame }, // only used for logs right now
_req_id: u32 = 0,
_navigated_options: ?NavigatedOpts = null,
_http_status: ?u16 = null,
_bot_challenge: ?HttpClient.BotChallenge = null,
_http_headers: std.ArrayList(HttpHeader) = .empty,

_referrer: ?[]const u8 = null,
referrer_policy: referrer.Policy = .default,

const HttpHeader = struct {
    name: []const u8,
    value: []const u8,
};

pub const InitOpts = struct {
    parent: ?*Frame = null,

    // When a frame/popup re-navigates, we should preserve the same window.
    // There are a couple reasons for this. First, iframe.contentWindow should
    // maintain the same identity. Secondly, a reference to the window can be
    // acquired prior to navigation, and then used after. So it should remain valid.
    reuse_window: ?*Window = null,
};

pub fn init(self: *Frame, frame_id: u32, page: *Page, opts: InitOpts) !void {
    if (comptime lp.IS_DEBUG) {
        log.debug(.frame, "frame.init", .{});
    }

    const parent = opts.parent;

    const session = page.session;
    const factory = page.factory;
    const document = (try factory.document(Node.Document.HTMLDocument{
        ._proto = undefined,
    })).asDocument();

    const page_arena = page.arena;
    const loader_id = session.nextLoaderId();

    self.* = .{
        .js = undefined,
        .main_js = undefined,
        .page = page,
        .page_group = page.group,
        .page_arena = page_arena,
        .parent = parent,
        .document = document,
        .window = undefined,
        .call_arena = session.browser.env.call_arena,
        .local_arena = session.browser.env.local_arena,
        ._frame_id = frame_id,
        ._session = session,
        .documents = &session.browser.documents,
        ._loader_id = loader_id,
        ._history_document_id = loader_id,
        ._factory = factory,
        ._pending_loads = 1, // always 1 for the ScriptManager
        ._type = if (parent == null) .root else .frame,
        ._style_manager = undefined,
        ._script_manager = undefined,
        ._ce_reactions = .{ .allocator = page_arena },
        ._event_manager = EventManager.init(&page.group.event_listeners, self),
        ._http_owner = undefined,
    };

    var screen: *Screen = undefined;
    var visual_viewport: *VisualViewport = undefined;
    if (parent) |p| {
        screen = p.window._screen;
        visual_viewport = p.window._visual_viewport;
    } else {
        screen = try factory.eventTarget(Screen{
            ._proto = undefined,
            ._orientation = null,
        });
        visual_viewport = try factory.eventTarget(VisualViewport{
            ._proto = undefined,
        });
    }

    const window_template = Window{
        ._frame = undefined,
        ._proto = undefined,
        ._document = self.document,
        ._location = undefined,
        ._history = .{ ._frame = undefined },
        ._navigation = try session.getOrCreateNavigation(frame_id),
        ._performance = try .init(factory, page_arena),
        ._screen = screen,
        ._visual_viewport = visual_viewport,
        ._cross_origin_wrapper = undefined,
    };

    if (opts.reuse_window) |w| {
        const proto = w._proto;
        w.* = window_template;
        w._proto = proto;
        self.window = w;
    } else {
        self.window = try factory.eventTarget(window_template);
    }
    self.window._cross_origin_wrapper = .init(self.window);

    self._http_owner = GlobalScope.initHttpOwner(.{ .frame = self });

    self._style_manager = try StyleManager.init(self);
    errdefer self._style_manager.deinit();

    const browser = session.browser;
    self._script_manager = ScriptManager.init(browser.allocator, &browser.http_client, self);
    errdefer self._script_manager.deinit();

    self.js = try browser.env.createContext(self, .{
        .identity = &page.group.identity,
        .identity_arena = page_arena,
    });
    errdefer browser.env.destroyContext(self.js);
    self.main_js = self.js;
    self.window._performance.attach(self.js);
    self.window._frame = self.handle();
    self.window._history._frame = self.window._frame;

    const location = try Location.init("about:blank", self);
    // We're holding a reference in Zig-side.
    location.acquireRef();
    self.window._location = location;

    lp.assert(document._page_group == page.group, "unexpected document page group", .{});
    document._frame = self;

    if (comptime lp.IS_TEST == false) {
        if (parent == null) {
            // HTML test runner manually calls these as necessary
            try self.js.scheduler.add(session.browser, struct {
                fn runIdleTasks(ctx: *anyopaque) !?u32 {
                    const b: *@import("Browser.zig") = @ptrCast(@alignCast(ctx));
                    b.runIdleTasks();
                    return 200;
                }
            }.runIdleTasks, 200, .{ .name = "frame.runIdleTasks", .blocks_done = false });
        }
    }
}

pub fn deinit(self: *Frame) void {
    // open/write become no-ops.
    self.document._navigated_away = true;
    for (self.child_frames.items) |frame| {
        // The <iframe> outlives its frame in our (now inactive) document:
        // removing it later must not discard the freed frame.
        if (frame.iframe) |iframe| {
            // the <iframe> outlives it frame. If the <iframe> is removed again,
            // don't try to free the frame again.
            iframe._window = null;
        }
        const child_id = frame._frame_id;
        frame.deinit();
        self._session.removeNavigation(child_id);
    }

    // The Page outlives an iframe or popup that re-navigates: don't leave its
    // pointer state on this document's elements.
    user_input.forgetFrame(self);
    const page = self.page;

    if (comptime lp.IS_DEBUG) {
        log.debug(.frame, "frame.deinit", .{ .url = self.url, .type = self._type });
    }

    self._parse_state.deinit(self);

    for (self._script_created_parser_docs.items) |doc| {
        const parser = &(doc._script_created_parser orelse continue);
        if (parser.parser.frame != self) {
            // The document was closed and re-opened on another frame
            continue;
        }
        parser.deinit();
        doc._script_created_parser = null;
    }

    // Unregister CookieStore from session notifications before the JS
    // context (and thus the scheduler) is destroyed, otherwise a late
    // mutation could schedule a callback that never runs.
    if (self.window._cookie_store) |cs| {
        cs.detach();
    }

    if (self.window._navigator._service_worker) |container| {
        container.detach();
    }

    // The parent's load isn't completed for it, as cancelling would: when we
    // still have a navigation queued here, the parent is being torn down too.
    _ = self.dropQueuedNavigation();

    while (self._message_ports.first) |node| {
        const port: *MessagePort = @alignCast(@fieldParentPtr("_node", node));
        port.close(); // removes from self._message_ports
    }

    {
        // Release all objects we're referencing
        page.revokeBlobUrlsFor(self._frame_id);

        observers.deinit(self, page.group);

        self.window.deinit(page.group);
        page.group.event_listeners.removeTarget(self.window.asEventTarget());
    }

    const browser = page.session.browser;

    browser.http_client.abortOwner(&self._http_owner);

    // fired the last moment the js context is still alive
    page.session.notification.dispatch(.frame_destroyed, self);
    browser.env.destroyContext(self.js);

    // Must be after context is destroyed. A finalizer can reach into the *Worker
    // (e.g. Worker.ReceiveMessageCallback) so the worker must still be valid.
    for (self.workers.items) |worker| {
        worker.deinit();
    }

    // The document outlives the frame (it's nodes stay reachable from any other
    // live frame)
    self.document._frame = null;

    self._script_manager.base.shutdown = true;

    self._script_manager.deinit();

    {
        var it = self._preloaded_stylesheets.valueIterator();
        while (it.next()) |sheet| {
            sheet.*.deinit();
        }
    }

    self._style_manager.deinit();
}

pub fn handle(self: *const Frame) JS.FrameHandle {
    return .{ .anchor = self.main_js.anchor };
}

// Its <iframe> left the document, or its popup was closed. The Frame and its
// realm are kept since JS can still reference the window.
pub fn isRemoved(self: *const Frame) bool {
    return self.window._closed and self._session.findFrameByFrameId(self._frame_id) != self;
}

// The frame of the window that opened `window`, while it has one.
fn openerFrame(window: *const Window) ?*Frame {
    const opener = window._opener orelse return null;
    return opener._frame.get();
}

// Frees what local_arena holds. For Zig code that runs outside a JS call
// (CDP, fetch), where no Caller resets it.
pub fn resetLocalArena(self: *Frame) void {
    self.main_js.env.resetLocalArena();
}

/// The viewport this frame's document lays out in: an iframe's is its
/// content box.
/// page.getViewport() is the top-level one, whatever the frame.
pub fn getViewport(self: *Frame) Viewport {
    return self._style_manager.getViewport();
}

pub fn viewportChanged(self: *Frame) void {
    self._style_manager.viewportChanged();
    observers.intersectionViewportMoved(self);
    // A box sized by the viewport resizes with it
    observers.scheduleResizeChecks(self);
    var i: usize = 0;
    while (i < self._media_query_lists.items.len) : (i += 1) {
        self._media_query_lists.items[i].viewportChanged();
    }
    i = 0;
    while (i < self.child_frames.items.len) : (i += 1) {
        self.child_frames.items[i].viewportChanged();
    }
}

pub fn trackWorker(self: *Frame, worker: *Worker) !void {
    try self.workers.append(self.page_arena, worker);
}

pub fn removeWorker(self: *Frame, worker: *Worker) void {
    for (self.workers.items, 0..) |w, i| {
        if (w == worker) {
            _ = self.workers.swapRemove(i);
            break;
        }
    }
}

pub fn base(self: *const Frame) [:0]const u8 {
    return self.base_url orelse self.inherited_base_url orelse self.url;
}

// The base a relative navigation URL resolves against: this frame's base,
// unless it's "about:blank", in which case we have to walk up the parents and
// find a real base.
pub fn navigationBase(self: *const Frame) [:0]const u8 {
    var maybe_not_blank_frame = self;
    while (true) {
        const maybe_base = maybe_not_blank_frame.base();
        if (URL.isAboutBlank(maybe_base) == false) {
            return maybe_base;
        }
        // The orelse here is probably an invalid case, but there isn't
        // anything we can do about it. It should never happen?
        maybe_not_blank_frame = maybe_not_blank_frame.parent orelse return "";
    }
}

pub fn referrerSource(self: *const Frame) [:0]const u8 {
    var frame = self;
    while (std.mem.startsWith(u8, frame.url, "about:")) {
        // about:blank and about:srcdoc documents aren't valid referrer sources,
        // use the parents.
        frame = frame.parent orelse return frame.url;
    }
    if (std.mem.startsWith(u8, frame.url, "http")) {
        // While the frame loads, its url is already its destination's. Its
        // document is still the initial about:blank, which has no referrer.
        const origin = frame.origin orelse return "about:blank";
        if (URL.isSameOrigin(frame.url, origin) == false) {
            return "about:blank";
        }
    }
    return frame.url;
}

// RFC 6265bis "site for cookies" for SameSite checks on requests this frame does.
pub fn siteForCookies(self: *const Frame) Cookie.SiteForCookies {
    return self._http_owner.siteForCookies();
}

// The site of the top-level navigations this frame starts, for SameSite checks.
// It comes from `js.origin`: about:blank inherits it, and it's still the
// document's own while the frame loads another one. An opaque origin has no site.
pub fn initiatorSite(self: *const Frame, arena: Allocator) !Cookie.SiteForCookies {
    // document.domain's marker, see Document.setDomain
    const origin = std.mem.trimStart(u8, self.js.origin.key, "!");
    if (std.mem.startsWith(u8, origin, "http") == false) {
        return .none;
    }
    return .{ .url = try arena.dupeSentinel(u8, origin, 0) };
}

pub fn getTitle(self: *Frame) !?[]const u8 {
    if (self.window._document.is(Document.HTMLDocument)) |html_doc| {
        return try html_doc.asDocument().getTitle(self);
    }
    return null;
}

pub const HttpMetadata = struct {
    url: [:0]const u8,
    status: ?u16,
    headers: []const HttpHeader,
};

pub fn httpMetadata(self: *const Frame) HttpMetadata {
    return .{
        .url = self.url,
        .status = self._http_status,
        .headers = self._http_headers.items,
    };
}

// Add common headers for a request:
// * referer
pub fn headersForRequest(self: *Frame, transfer: *HttpClient.Transfer, opts: JS.Execution.HeadersForRequestOptions) !void {
    if (!opts.referer) return;

    const arena = transfer.arena.allocator();
    if (try referrer.compute(arena, self.referrer_policy, self.referrerSource(), transfer.req.url)) |ref| {
        try transfer.setHeader("Referer", ref, .{});
    }
    // Even without a Referer: the policy also applies to the Origin.
    transfer.req.referrer_policy = self.referrer_policy;
}

pub fn getArena(self: *Frame, debug: []const u8) !*lp.Arena {
    return self._session.getArena(debug);
}

pub fn getPinnedArena(self: *Frame, debug: []const u8) !*lp.Arena {
    return self._session.getPinnedArena(debug);
}

// HTML's "completely loaded": the load event has been dispatched.
pub fn isCompletelyLoaded(self: *const Frame) bool {
    return self._load_state == .complete and self._load_event_in_progress == false;
}

// Not for access checks: those compare `js.origin`, which document.domain
// changes.
fn sameOrigin(a: *const Frame, b: *const Frame) bool {
    const a_origin = a.origin orelse return false;
    const b_origin = b.origin orelse return false;
    return std.mem.eql(u8, a_origin, b_origin);
}

pub fn isSameOrigin(self: *const Frame, url: [:0]const u8) bool {
    const current_origin = self.origin orelse return false;
    return URL.isSameOrigin(url, current_origin);
}

// Like Chrome, every ancestor must be potentially trustworthy, not just the
// top-level document the spec looks at: an https iframe inside an http page
// is not a secure context.
pub fn isSecureContext(self: *const Frame) bool {
    var frame: ?*const Frame = self;
    while (frame) |f| : (frame = f.parent) {
        if (f.isPotentiallyTrustworthy() == false) {
            return false;
        }
    }
    return true;
}

fn isPotentiallyTrustworthy(self: *const Frame) bool {
    if (self.origin) |origin| {
        return URL.isPotentiallyTrustworthy(origin);
    }
    // No origin: either an opaque one (data:, which is never trustworthy), a
    // file: document, or an about:blank/srcdoc with nothing to inherit from.
    const url = self.url;
    return URL.isAboutBlank(url) or std.mem.eql(u8, url, "about:srcdoc") or std.mem.startsWith(u8, url, "file:");
}

pub fn navigate(self: *Frame, request_url: [:0]const u8, opts: NavigateOpts) !void {
    lp.assert(self._load_state == .waiting, "frame.renavigate", .{});
    const session = self._session;
    self._load_state = .parsing;
    self._last_navigate_error = null;

    const page = self.page;
    const page_scope = page.logScope();
    defer page_scope.exit();

    self.document._ready_state = .loading;

    const is_root = self == &page.frame;
    const log_data = .{
        .url = request_url,
        .method = opts.method,
        .reason = opts.reason,
        .body = opts.body != null,
        .type = self._type,
    };
    if (is_root) {
        log.info(.frame, "navigation start", log_data);
    } else {
        log.info(.frame, "navigate", log_data);
    }

    const http_client = &session.browser.http_client;

    // Handle synthetic navigations: about:blank, about:srcdoc and blob: URLs
    const is_about_blank = URL.isAboutBlank(request_url);
    const is_srcdoc = !is_about_blank and std.mem.eql(u8, "about:srcdoc", request_url);
    const is_blob = !is_about_blank and !is_srcdoc and std.mem.startsWith(u8, request_url, "blob:");

    if (is_about_blank or is_srcdoc or is_blob) {
        if (is_blob) {
            if (!Blob.urlBelongsToOrigin(request_url, opts.initiator_origin)) {
                log.debug(.js, "invalid blob", .{ .url = request_url });
                return error.BlobNotFound;
            }
        }

        // about:blank keeps its query and fragment, but normalized:
        // ABOUT:blank?foo#a b becomes about:blank?foo#a%20b
        self.url = if (is_srcdoc)
            "about:srcdoc"
        else if (std.mem.eql(u8, request_url, "about:blank"))
            "about:blank"
        else
            try URL.resolve(self.page_arena, "", request_url, .{});
        self._requested_url = self.url;

        // The document's scripts run in the parse below. They can free
        // request_url (often on the call_arena) and change self.url (pushState).
        const url = self.url;

        // even though about:blank navigations may share the same _data_, we
        // have to do this to make sure window.location is at a unique _address_.
        // If we don't do this, multiple window._location will have the same
        // address and thus be mapped to the same v8::Object in the identity map.
        const location = try Location.init(self.url, self);
        location.acquireRef();
        // We're not holding a ref to old location anymore.
        self.window._location.releaseRef(self.page_group);
        self.window._location = location;

        if (is_blob) {
            // strip out blob:
            self.origin = try URL.getOrigin(self.page_arena, self.url[5.. :0]);
        } else if (self.parent) |parent| {
            self.origin = parent.origin;
            if (is_about_blank or is_srcdoc) {
                self.inherited_base_url = parent.base();
                // about:blank and about:srcdoc documents inherit their
                // creator's policy container, including the referrer policy
                self.referrer_policy = parent.referrer_policy;
            }
        } else if (openerFrame(self.window)) |opener| {
            self.origin = opener.origin;
            if (is_about_blank) {
                self.inherited_base_url = opener.base();
                self.referrer_policy = opener.referrer_policy;
            }
        } else {
            self.origin = null;
        }
        try self.js.setOrigin(self.origin);

        // Assume we parsed the document.
        // It's important to force a reset during the following navigation.
        self._parse_state = .complete;

        // Content injection
        if (is_blob) {
            const blob = blk: {
                if (self.page_group.blob_urls.get(request_url)) |entry| break :blk entry.blob;
                log.debug(.js, "invalid blob", .{ .url = request_url });
                return error.BlobNotFound;
            };
            const parse_arena = try self.getArena("Frame.parseBlob");
            defer parse_arena.release();
            // A script executed mid-parse can revoke the blob URL, letting GC
            // free the buffer under the parser; parse a copy.
            const html = try parse_arena.dupe(u8, blob._slice);
            var parser = Parser.init(parse_arena.allocator(), self.document.asNode(), self, .{ .allow_declarative_shadow = true });
            parser.parse(html);
        } else if (is_srcdoc) {
            // The "response body" is the iframe's srcdoc attribute. Only an
            // iframe can navigate here (e.g. location = 'about:srcdoc' on a
            // root frame ends up with an empty document, like Chrome).
            const content = blk: {
                const iframe = self.iframe orelse break :blk "";
                break :blk iframe.asElement().getAttributeSafe(comptime .wrap("srcdoc")) orelse "";
            };
            if (content.len == 0) {
                // the parser emits nothing for an empty input; commit the
                // same html/head/body scaffolding an empty srcdoc implies
                self.document.injectBlank(self) catch |err| {
                    log.debug(.browser, "inject blank", .{ .err = err });
                    return error.InjectBlankFailed;
                };
            } else {
                const parse_arena = try self.getArena("Frame.parseSrcdoc");
                defer parse_arena.release();
                // A script executed mid-parse can rewrite the srcdoc attribute,
                // freeing the value under the parser; parse a copy.
                const html = try parse_arena.dupe(u8, content);
                var parser = Parser.init(parse_arena.allocator(), self.document.asNode(), self, .{ .allow_declarative_shadow = true });
                parser.parse(html);
            }
        } else {
            self.document.injectBlank(self) catch |err| {
                log.debug(.browser, "inject blank", .{ .err = err });
                return error.InjectBlankFailed;
            };
        }

        // No real request is made, but CDP still correlates the navigation
        // events by request id, so consume one.
        const req_id = http_client.incrReqId();

        session.notification.dispatch(.frame_navigate, &.{
            .opts = opts,
            .req_id = req_id,
            .frame_id = self._frame_id,
            .loader_id = self._loader_id,
            .url = url,
            .timestamp_us = lp.datetime.microTimestamp(.boot),
        });

        self.recordNavigateTelemetry(false);

        session.notification.dispatch(.frame_navigated, &.{
            .req_id = req_id,
            .frame_id = self._frame_id,
            .loader_id = self._loader_id,
            .opts = .{
                .cdp_id = opts.cdp_id,
                .reason = opts.reason,
                .method = opts.method,
            },
            .url = url,
            .timestamp_us = lp.datetime.microTimestamp(.boot),
        });

        // An iframe's first about:blank is the entry it was created with, which
        // its first real navigation replaces.
        if (self.parent == null or opts.reason != .initialFrameNavigation or !URL.isAboutBlank(url)) {
            const navigation = session.navigationFor(self);
            navigation._current_navigation_kind = opts.kind;
            try navigation.commitNavigation(self);
        }

        self.documentIsComplete();
        return;
    }

    if (is_root) {
        // Status counts are per top-level navigation.
        page.status = .{};
    }
    self._http_status = null;
    self._bot_challenge = null;
    self._http_headers = .empty;

    self._referrer = null;
    self.referrer_policy = .default;

    self.url = blk: {
        if (URL.isCompleteHTTPUrl(request_url)) {
            break :blk try self.page_arena.dupeSentinel(u8, request_url, 0);
        }
        break :blk try std.mem.concatWithSentinel(self.page_arena, u8, &.{ "http://", request_url }, 0);
    };
    self._requested_url = self.url;
    // `origin` stays the current document's until the response commits.
    const target_origin = try URL.getOrigin(self.page_arena, self.url);

    self._navigated_options = .{
        .cdp_id = opts.cdp_id,
        .reason = opts.reason,
        .method = opts.method,
        .body = if (opts.body) |b| try self.page_arena.dupe(u8, b) else null,
        .header = if (opts.header) |h| try self.page_arena.dupeSentinel(u8, h, 0) else null,
        .initiator_origin = if (opts.initiator_origin) |o| try self.page_arena.dupe(u8, o) else null,
        .referrer_policy = opts.referrer_policy,
    };

    const transfer = try http_client.newRequest(.{
        .ctx = self,
        .url = self.url,
        .method = opts.method,
        .body = opts.body,
        // don't cache top-level pages, most cases won't revisit this, and, if they
        // do, they probably don't want the cached version.
        .skip_cache = self.parent == null,
        .throttle = self.parent == null,
        .origin = target_origin,
        .initiator_origin = opts.initiator_origin,
        // Our own url is already the destination, so our owner's site for
        // cookies would judge the request against itself.
        .cookie_origin = if (self.parent) |parent| parent._http_owner.siteForCookies() else opts.initiator_url,
        .resource_type = .document,
        .request_mode = .navigate,
        .credentials_mode = .include,
        .header_callback = frameHeaderDoneCallback,
        .done_callback = frameDoneCallback,
        .error_callback = frameErrorCallback,
        // The frame tracks its navigation by id (_req_id), never by pointer.
        .shutdown_callback = HttpClient.noopShutdown,
    }, &self._http_owner);
    self._req_id = transfer.id;

    {
        // Ours until submit; clean up if header setup fails.
        errdefer transfer.deinit();
        try transfer.setHeader("Accept", lp.Config.HttpHeaders.navigation_accept, .{});
        if (opts.header) |hdr| {
            // Arrives pre-joined ("Name: Value"), e.g. from the CLI.
            if (HttpClient.Header.parse(hdr)) |parsed| {
                try transfer.setHeader(parsed.name, parsed.value, .{});
            }
        }
        if (opts.referer) |ref| {
            try transfer.setHeader("Referer", ref, .{});
            self._referrer = try self.page_arena.dupe(u8, ref);
        }
        // Even without a Referer: the policy also applies to the Origin.
        transfer.req.referrer_policy = opts.referrer_policy;
    }

    // A root navigation issued against a pending Page (i.e. one allocated by
    // Session.initiateRootNavigation) flags both the notification and the
    // HTTP request itself: CDP skips its node-registry reset until commit,
    // and the in-flight transfer survives the OLD page's frame.deinit which
    // calls http_client.abortList() on the shared frame_id during
    // commitPendingPage.
    const is_pending_root = self.page.replaces != null;

    // We dispatch frame_navigate event before sending the request.
    // It ensures the event frame_navigated is not dispatched before this one.
    session.notification.dispatch(.frame_navigate, &.{
        .opts = opts,
        .url = self.url,
        .req_id = transfer.id,
        .frame_id = self._frame_id,
        .loader_id = self._loader_id,
        .timestamp_us = lp.datetime.microTimestamp(.boot),
        .is_pending_root = is_pending_root,
    });

    // Record telemetry for navigation
    self.recordNavigateTelemetry(std.ascii.startsWithIgnoreCase(self.url, "https://"));

    session.navigationFor(self)._current_navigation_kind = opts.kind;
    self.window._performance._navigation_type = switch (opts.kind) {
        .reload => .reload,
        .traverse => .back_forward,
        .push, .replace => .navigate,
    };

    transfer.submit() catch |err| {
        log.debug(.frame, "navigate request", .{ .url = self.url, .err = err, .type = self._type });
        return err;
    };
}

fn recordNavigateTelemetry(self: *Frame, tls: bool) void {
    const TE = @import("../telemetry/telemetry.zig").Event;
    const context: TE.Navigate.Context = if (self.parent != null)
        .iframe
    else if (self.window._opener != null)
        .popup
    else
        .page;
    lp.metrics.navigate.incr(context);
    self._session.browser.app.telemetry.record(.{ .navigate = .{
        .tls = tls,
        .context = context,
    } });
}

// Navigation can happen in many places, such as executing a <script> tag or
// a JavaScript callback, a CDP command, etc...It's rarely safe to do immediately
// as the caller almost certainly doesn't expect the frame to go away during the
// call. So, we schedule the navigation for the next tick.
pub fn scheduleNavigation(self: *Frame, request_url: []const u8, opts: NavigateOpts, nt: Navigation) !void {
    const arena = try self._session.getArena("scheduleNavigation");
    errdefer arena.release();
    return self.scheduleNavigationWithArena(arena, request_url, opts, nt);
}

// Don't name the first parameter "self", because the target of this navigation
// might change inside the function. So the code should be explicit about the
// frame that it's acting on.
fn scheduleNavigationWithArena(originator: *Frame, arena: *lp.Arena, request_url: []const u8, opts: NavigateOpts, nt: Navigation) !void {
    const resolved_url, const is_about_something = blk: {
        if (URL.isCompleteHTTPUrl(request_url)) {
            break :blk .{ try arena.dupeSentinel(u8, request_url, 0), false };
        }

        if (URL.isAboutBlank(request_url)) {
            // navigate will handle this special case
            break :blk .{ try URL.resolve(arena.allocator(), "", request_url, .{}), true };
        }

        if (std.mem.eql(u8, request_url, "about:srcdoc")) {
            // like about:blank, a synchronous navigation handled by navigate
            break :blk .{ "about:srcdoc", true };
        }

        // request_url isn't a "complete" URL, so it has to be resolved with the
        // originator's base.
        const u = try URL.resolve(
            arena.allocator(),
            originator.navigationBase(),
            request_url,
            .{ .encoding = originator.charset },
        );
        break :blk .{ u, false };
    };

    const target = switch (nt) {
        .form, .anchor => |p| p,
        .script => |p| p orelse originator,
        // Only a `Frame` with existing content can be navigated.
        .iframe => |iframe| blk: {
            if (iframe._window) |window| {
                if (window._frame.get()) |frame| {
                    break :blk frame;
                }
            }
            // don't defer this, the caller is responsible for freeing it on error
            arena.release();
            return;
        },
    };

    // The competing navigation, if any, is queued on the target, which isn't
    // the originator when a script navigates another frame.
    if (target.canScheduleNavigation(std.meta.activeTag(nt)) == false) {
        // don't defer this, the caller is responsible for freeing it on error
        arena.release();
        return;
    }

    // A javascript: URL is not fetched: its script runs in the target's
    // document, and only for an initiator of the same origin.
    // https://html.spec.whatwg.org/multipage/browsing-the-web.html#navigate
    if (std.mem.startsWith(u8, resolved_url, "javascript:")) {
        try user_input.runJavascriptUrl(originator, target, resolved_url["javascript:".len..]);
        // don't defer this, the caller is responsible for freeing it on error
        arena.release();
        return;
    }

    // A frame that got its about:blank window while iframe loading was off
    // loads nothing else while it stays off; fragment navigations still run.
    if (target.iframe) |iframe| {
        const document_url = resolved_url[0 .. std.mem.indexOfScalar(u8, resolved_url, '#') orelse resolved_url.len];
        if (iframe._blank_only and !target._session.load_resources.iframe and !URL.isAboutBlank(document_url)) {
            target.page.status.noteSkipped(.iframe);
            // don't defer this, the caller is responsible for freeing it on error
            arena.release();
            return;
        }
    }

    if (URL.isFetchable(resolved_url) == false) {
        log.info(.browser, "navigate unsupported scheme", .{ .url = resolved_url });
        // don't defer this, the caller is responsible for freeing it on error
        arena.release();
        return;
    }

    const session = target._session;

    // Per the HTML "navigate" steps, this is a fragment navigation only when
    // there's no document resource (no POST body), url equals the document's
    // URL excluding fragments and url's fragment is non-null. Anything else
    // is a real navigation: a form POST to the current URL, or dropping the
    // fragment (/x#a -> /x), must hit the network.
    // https://html.spec.whatwg.org/multipage/browsing-the-web.html#navigate
    const is_fragment_navigation = !opts.force and
        opts.kind != .reload and
        opts.method == .GET and
        opts.body == null and
        std.mem.findScalar(u8, resolved_url, '#') != null and
        URL.eqlDocument(target.url, resolved_url);

    if (is_fragment_navigation) {
        // Re-navigating to the exact current URL: since the fragment didn't
        // change, no hashchange and no new history entry either. It's still a
        // fragment navigation, which Chrome reports.
        if (std.mem.eql(u8, target.url, resolved_url)) {
            var same_url_opts = opts;
            same_url_opts.kind = .{ .replace = null };
            const result = try fireNavigateEvent(originator, target, resolved_url, true, same_url_opts);
            if (result == .canceled) {
                arena.release();
                return;
            }

            session.notification.dispatch(.frame_navigated_within_document, &.{
                .url = target.url,
                .frame_id = target._frame_id,
                .navigation_type = .fragment,
            });
            arena.release();

            if (result == .fired) {
                try session.navigationFor(target).commitSameDocument(result.fired.signal, target);
            }
            return;
        }

        const result = try fireNavigateEvent(originator, target, resolved_url, true, opts);
        if (result == .canceled) {
            arena.release();
            return;
        }

        const old_url = target.url;
        target.url = try target.page_arena.dupeSentinel(u8, resolved_url, 0);

        const location = try Location.init(target.url, target);
        location.acquireRef();
        target.window._location.releaseRef(target.page_group);
        target.window._location = location;

        session.notification.dispatch(.frame_navigated_within_document, &.{
            .url = target.url,
            .frame_id = target._frame_id,
            .navigation_type = .fragment,
        });

        try session.navigationFor(target).updateEntries(target.url, opts.kind, target, true);

        // `:target` matches off the fragment, which just changed.
        change.documentStateChanged(.target, target);

        // Updating the document for the new entry fires popstate right away
        // (the entry's state is null), then hashchange in a queued task.
        // https://html.spec.whatwg.org/multipage/browsing-the-web.html#navigate-fragid
        try History.firePopState(target, null);
        try target.queueHashChange(old_url, target.url);

        // don't defer this, the caller is responsible for freeing it on error
        arena.release();

        if (result == .fired) {
            try session.navigationFor(target).commitSameDocument(result.fired.signal, target);
        }
        return;
    }

    const nav_result = try fireNavigateEvent(originator, target, resolved_url, false, opts);
    if (nav_result == .canceled) {
        // don't defer this, the caller is responsible for freeing it on error
        arena.release();
        return;
    }

    // intercept() turns even a cross-document navigation into one that stays
    // in this document, driven by the handlers, like a same-document one.
    if (nav_result == .fired and nav_result.fired.intercepted) {
        target.url = try target.page_arena.dupeSentinel(u8, resolved_url, 0);

        const location = try Location.init(target.url, target);
        location.acquireRef();
        target.window._location.releaseRef(target.page_group);
        target.window._location = location;

        session.notification.dispatch(.frame_navigated_within_document, &.{
            .url = target.url,
            .frame_id = target._frame_id,
            .navigation_type = .other,
        });

        try session.navigationFor(target).updateEntries(target.url, opts.kind, target, true);

        // `:target` matches off the fragment, which might have just changed.
        change.documentStateChanged(.target, target);

        // don't defer this, the caller is responsible for freeing it on error
        arena.release();

        try session.navigationFor(target).commitSameDocument(nav_result.fired.signal, target);
        return;
    }

    log.info(.browser, "schedule navigation", .{
        .url = resolved_url,
        .reason = opts.reason,
        .type = target._type,
    });

    // Navigation: kill in-flight HTTP transfers, but leave WebSockets
    // alive — they're cross-document by spec.
    target.abortDocumentLoad();
    session.browser.http_client.abortRequests(&target._http_owner);

    // Capture the originating frame's URL as the Referer for this
    // navigation. The originator's frame may be torn down before navigate()
    // runs (processRootQueuedNavigation rebuilds the Page in-place), so
    // allocate from the QueuedNavigation arena which outlives that tear-down.
    var nav_opts = opts;
    nav_opts.source_element = null;
    nav_opts.form_data = null;
    const referrer_source = originator.referrerSource();
    if (std.mem.startsWith(u8, referrer_source, "http")) {
        if (nav_opts.referer == null) {
            nav_opts.referer = try referrer.compute(arena.allocator(), originator.referrer_policy, referrer_source, resolved_url);
        }
    }
    // Even without a Referer: the policy also applies to the Origin.
    if (nav_opts.referrer_policy == null) {
        nav_opts.referrer_policy = originator.referrer_policy;
    }
    // A subframe navigation's SameSite initiator is the frame's whole ancestor
    // chain, not the document that triggered the navigation; the request gets
    // that from its owner. Only a top-level navigation's initiator is another
    // document.
    if (nav_opts.initiator_url == null and target.parent == null) {
        const site = try originator.initiatorSite(arena.allocator());
        // Going back from an about:blank tab isn't a cross-site navigation.
        if (site != .none or opts.kind != .traverse) {
            nav_opts.initiator_url = site;
        }
    }
    if (nav_opts.initiator_origin == null) {
        if (originator.origin) |o| {
            nav_opts.initiator_origin = try arena.dupe(u8, o);
        }
    }

    const qn = try arena.create(QueuedNavigation);
    qn.* = .{
        .opts = nav_opts,
        .arena = arena,
        .url = resolved_url,
        .is_about_something = is_about_something,
        .navigation_type = std.meta.activeTag(nt),
        .task = originator.js.attribution.current(),
    };

    if (target._queued_navigation) |existing| {
        existing.release();
    }

    target._queued_navigation = qn;
    try session.scheduleNavigation(target);
    // Processed at the start of the next tick, after this tick's settled
    // check. A top-level navigation's request is a root of its own.
    if (target.parent != null) {
        qn.settle_hold = target.page.settle.hold(qn.task);
    }
    target.abortedDocumentIsComplete();
}

// The navigate event of a navigation started by the page: a script, a link or
// a form. The browser's own (CDP) don't fire it, and the Navigation API's
// methods fire theirs.
fn fireNavigateEvent(originator: *Frame, target: *Frame, url: [:0]const u8, same_document: bool, opts: NavigateOpts) !NavigateEventResult {
    switch (opts.reason) {
        .address_bar, .history, .initialFrameNavigation, .navigation => return .not_fired,
        .anchor, .form, .script => {},
    }
    // Not shown to a document of another origin.
    if (originator.js.origin != target.js.origin) {
        return .not_fired;
    }
    return target._session.navigationFor(target).fireNavigateEvent(.{
        .navigation_type = opts.kind.toNavigationType(),
        .url = url,
        .same_document = same_document,
        .source_element = opts.source_element,
        .form_data = opts.form_data,
        .user_initiated = opts.user_initiated,
    }, target);
}

// A script can have multiple competing navigation events, say it starts off
// by doing top.location = 'x' and then does a form submission.
// You might think that we just stop at the first one, but that doesn't seem
// to be what browsers do, and it isn't particularly well supported by v8 (i.e.
// halting execution mid-script).
// From what I can tell, there are 4 "levels" of priority, in order:
// 1 - form submission
// 2 - JavaScript apis (e.g. top.location)
// 3 - anchor clicks
// 4 - iframe.src =
// Within, each category, it's last-one-wins.
fn canScheduleNavigation(self: *Frame, new_target_type: NavigationType) bool {
    if (self.parent) |parent| {
        if (parent.isGoingAway()) {
            return false;
        }
    }

    const existing_target_type = (self._queued_navigation orelse return true).navigation_type;

    if (existing_target_type == new_target_type) {
        // same reason, than this latest one wins
        return true;
    }

    return switch (existing_target_type) {
        .iframe => true, // everything is higher priority than iframe.src = "x"
        .anchor => new_target_type != .iframe, // an anchor is only higher priority than an iframe
        .form => false, // nothing is higher priority than a form
        .script => new_target_type == .form, // a form is higher priority than a script
    };
}

pub fn makeRequest(self: *Frame, req: HttpClient.Request) !void {
    const transfer = try self._session.browser.http_client.newRequest(req, &self._http_owner);
    {
        errdefer transfer.deinit();
        try self.headersForRequest(transfer, .{});
    }
    transfer.submit() catch {};
}

// Two-phase variant; see HttpClient.newRequest for the ownership contract.
pub fn newRequest(self: *Frame, req: HttpClient.Request) !*HttpClient.Transfer {
    return self._session.browser.http_client.newRequest(req, &self._http_owner);
}

// The request for a <link rel=stylesheet>, not yet submitted.
pub fn stylesheetRequest(self: *Frame, url: [:0]const u8) !*HttpClient.Transfer {
    const transfer = try self._session.browser.http_client.newRequest(.{
        .url = url,
        .method = .GET,
        .origin = self.origin,
        .request_mode = .no_cors,
        .credentials_mode = .same_origin,
        .resource_type = .stylesheet,
        .shutdown_callback = HttpClient.noopShutdown,
    }, &self._http_owner);
    errdefer transfer.deinit();
    try transfer.setHeader("Accept", "text/css,*/*;q=0.1", .{});
    try self.headersForRequest(transfer, .{});
    return transfer;
}

// Synchronously abort every transfer and WebSocket owned by this frame
// and all of its descendants.
pub fn abortTransfers(self: *Frame) void {
    for (self.child_frames.items) |child| {
        child.abortTransfers();
    }
    const http_client = &self._session.browser.http_client;
    http_client.abortOwner(&self._http_owner);
}

// Frame was removed from the document. Since the window and frame can still be
// referenced (in Zig and in JS), it isn't a complete teardown, but we do need
// it to stop running.
pub fn discard(self: *Frame) !void {
    const page = self.page;
    try page.closed_frames.ensureUnusedCapacity(page.arena, 1);

    if (self.parent) |parent| {
        // this is an iframe
        if (self._parent_notified == false and self._delays_parent_load) {
            try parent.js.scheduler.add(parent, struct {
                fn run(ctx: *anyopaque) !?u32 {
                    // the parent no longer waits for us, don't run this
                    // synchronously, we're almost certainly in some JS call
                    const p: *Frame = @ptrCast(@alignCast(ctx));
                    p.pendingLoadCompleted();
                    return null;
                }
            }.run, 0, .{ .name = "frame.discardedChildLoaded" });
        }
        if (std.mem.findScalar(*Frame, parent.child_frames.items, self)) |idx| {
            // ordered, to keep child_frames_sorted valid
            _ = parent.child_frames.orderedRemove(idx);
        }
        self._session.notification.dispatch(.frame_child_frame_detached, &.{
            .parent_id = parent._frame_id,
            .frame_id = self._frame_id,
        });
    }
    self._parent_notified = true;

    page.group.forgetOpener(self.window);
    self.neuter();
    self.abortTransfers();
    page.closed_frames.appendAssumeCapacity(self);
}

// The root frame of a popup whose window.close() ran: it stops running, but
// its Window can still be used (see Session.closePopup).
pub fn close(self: *Frame) void {
    self.neuter();
    self.abortTransfers();
}

fn neuter(self: *Frame) void {
    for (self.child_frames.items) |child| {
        // we're not loading anymore, so nothing to notify
        child._parent_notified = true;
        child.neuter();
    }
    self.window._closed = true;
    self.abortDocumentLoad();
    self.cancelQueuedNavigation();
    user_input.forgetFrame(self);
    self._session.idb.detachContext(self.js);
    self.js.scheduler.reset();
    self.window._timers.reset();
}

pub fn stopLoading(self: *Frame) void {
    if (self._ongoing_navigate != null) {
        self._session.navigationFor(self).abortOngoing(self) catch |err| {
            log.debug(.frame, "stop abort navigation", .{ .err = err });
        };
    }

    var i: usize = 0;
    while (i < self.child_frames.items.len) : (i += 1) {
        // Each frame will cancel its requests, which can fire JS callbacks
        // which can destroy/change frames. Hence `while` instead of `for`.
        self.child_frames.items[i].stopLoading();
    }

    self.cancelQueuedNavigation();

    // HTML's "active parser was aborted" flag. Stopping is the only thing that
    // actually kills the parser: a merely *scheduled* navigation leaves it
    // running until the replacement commits, and Chrome keeps honouring
    // document.write until then.
    if (self.parserIsRunning()) {
        self.document._active_parser_aborted = true;
    } else if (self.document._script_created_parser) |parser| {
        if (parser.handle != null) self.document._active_parser_aborted = true;
    }

    const http_client = &self._session.browser.http_client;
    if (http_client.findTransfer(self._req_id)) |transfer| {
        // the main navigation is still transfering, force it to finish now,
        // with whatever it has
        _ = transfer.finishEarly();
    }
    http_client.cancelRequests(&self._http_owner);
}

// A cross-document navigation has been scheduled (or started) for this frame:
// its current document is superseded and must never fire DOMContentLoaded or
// load, even if the replacement is discarded or fails. Deliberately does NOT
// touch _load_state — the parser can still be on the stack, and open/write/
// maybeCheckpoint key off it.
pub fn abortDocumentLoad(self: *Frame) void {
    self.document._load_aborted = true;
}

// The navigation parser is on the stack, i.e. an inline script is running from
// inside parser.parse(). Narrower than `_load_state == .parsing`, which also
// covers waiting for the response body.
fn parserIsRunning(self: *const Frame) bool {
    return switch (self._parse_state) {
        .html => true,
        else => false,
    };
}

// Chrome moves a superseded document's readyState to "complete" but never
// fires DOMContentLoaded or load. `_load_aborted` suppresses the events; this
// is the readyState half, run as soon as the navigation is scheduled. The
// guard makes it idempotent: a handler that renavigates lands here again.
pub fn abortedDocumentIsComplete(self: *Frame) void {
    if (self.document._ready_state == .complete) {
        return;
    }
    self.document._ready_state = .complete;
    self.window._performance.markNavigation(.dom_complete);
    self.dispatchReadyStateChange() catch |err| switch (err) {
        error.JsException => {}, // already logged
        else => log.err(.frame, "aborted document is complete", .{ .err = err, .type = self._type, .url = self.url }),
    };
}

fn loadEventsAborted(self: *const Frame) bool {
    if (self.document._load_aborted or self.js.env.terminatePending()) return true;
    const parent = self.parent orelse return false;
    return parent.loadEventsAborted();
}

pub fn cancelQueuedNavigation(self: *Frame) void {
    if (self.dropQueuedNavigation() == false) {
        return;
    }

    // Our own load is aborted and the replacement that would have completed it
    // is now gone, so _documentIsComplete will never reach the parent. Release
    // the parent's load delay here or it waits forever.
    if (self.document._load_aborted) {
        self.releaseParentLoadDelay();
    }
}

// Releases the queued navigation, if there's one, and takes us out of the
// page's queue. The batch that the session is going through can still list us:
// it skips a frame that has no navigation.
fn dropQueuedNavigation(self: *Frame) bool {
    const qn = self._queued_navigation orelse return false;
    self._queued_navigation = null;
    const queued = self.page.queued_navigation;
    if (std.mem.findScalar(*Frame, queued.items, self)) |idx| {
        _ = queued.swapRemove(idx);
    }
    qn.release();
    return true;
}

// Stop delaying the parent's load event without dispatching the iframe
// element's load event: that event belongs to a document that actually
// finished loading, and this one never will.
fn releaseParentLoadDelay(self: *Frame) void {
    const parent = self.parent orelse return;
    if (self._parent_notified) {
        return;
    }
    self._parent_notified = true;
    if (self._delays_parent_load) {
        parent.pendingLoadCompleted();
    }
}

// The parser has finished. Readiness becomes interactive,
fn documentIsInteractive(self: *Frame) void {
    if (self._load_state == .parsing) {
        self._load_state = .interactive;
    }

    // Not only the first time: document.open() resets readiness to loading.
    if (self.document._ready_state != .loading or self.loadEventsAborted()) {
        return;
    }
    self.document._ready_state = .interactive;
    self.window._performance.markNavigation(.dom_interactive);
    self.dispatchReadyStateChange() catch |err| switch (err) {
        error.JsException => {}, // already logged
        // logged by whatever requested the terminate (watchdog, runaway loop)
        error.ExecutionTerminated => log.debug(.frame, "document is interactive", .{ .err = err, .type = self._type, .url = self.url }),
        else => log.err(.frame, "document is interactive", .{ .err = err, .type = self._type, .url = self.url }),
    };
}

pub fn documentIsLoaded(self: *Frame) void {
    switch (self._load_state) {
        .parsing, .interactive => {},
        // Ideally, documentIsLoaded would only be called once, but if a
        // script is dynamically added from an async script after
        // documentIsLoaded is already called, then ScriptManager will call
        // it again.
        .waiting, .load, .complete => return,
    }

    // A script open()ed the document: closing it finishes the load.
    if (self.document._script_created_parser != null) {
        return;
    }

    self.documentIsInteractive();

    // A readystatechange handler can open() the document, or open() and
    // close() it, which runs documentIsLoaded itself.
    if (self._load_state != .interactive or self.document._script_created_parser != null or self.loadEventsAborted()) {
        return;
    }

    self._load_state = .load;
    self._documentIsLoaded() catch |err| switch (err) {
        error.JsException => {}, // already logged
        // logged by whatever requested the terminate (watchdog, runaway loop)
        error.ExecutionTerminated => log.debug(.frame, "document is loaded", .{ .err = err, .type = self._type, .url = self.url }),
        else => log.err(.frame, "document is loaded", .{ .err = err, .type = self._type, .url = self.url }),
    };
}

fn _documentIsLoaded(self: *Frame) !void {
    const perf = self.window._performance;
    perf.markNavigation(.dom_content_loaded_event_start);
    const event = try Event.initTrusted(.wrap("DOMContentLoaded"), .{ .bubbles = true }, self.page);
    try self._event_manager.dispatch(
        self.document.asEventTarget(),
        event,
    );
    perf.markNavigation(.dom_content_loaded_event_end);

    // The parser and the deferred scripts are done: a browser would have the
    // content on screen by now.
    perf.addPaint() catch |err| {
        log.err(.frame, "add paint", .{ .err = err, .type = self._type, .url = self.url });
    };

    self._session.notification.dispatch(.frame_dom_content_loaded, &.{
        .req_id = self._req_id,
        .frame_id = self._frame_id,
        .loader_id = self._loader_id,
        .timestamp_us = lp.datetime.microTimestamp(.boot),
    });
}

// Fired at the document on every change to document.readyState: before
// DOMContentLoaded (readiness -> interactive) and before the load event
// (readiness -> complete). Does not bubble.
// https://html.spec.whatwg.org/multipage/dom.html#current-document-readiness
fn dispatchReadyStateChange(self: *Frame) !void {
    const event = try Event.initTrusted(.wrap("readystatechange"), .{}, self.page);
    try self._event_manager.dispatch(
        self.document.asEventTarget(),
        event,
    );
}

pub fn scriptsCompletedLoading(self: *Frame) void {
    self.pendingLoadCompleted();
}

fn iframeCompletedLoading(self: *Frame, iframe: *IFrame, delays_load: bool) void {
    // When parsing HTML, fire any load event for an iframe on the next tick.
    const parsing_html = switch (self._parse_state) {
        .html => true,
        else => false,
    };
    if (parsing_html and (iframe.srcAttribute().len > 0 or iframe.hasSrcdoc())) {
        self.queueElementEvent(iframe.asHtml(), .load) catch |err| {
            log.err(.frame, "iframe queue load", .{ .err = err, .url = iframe.srcAttribute() });
        };
        if (delays_load) {
            self.pendingLoadCompleted();
        }
        return;
    }

    var hs: JS.HandleScope = undefined;
    const entered = self.js.enter(&hs);
    defer entered.exit();

    self.fireIFrameLoad(iframe) catch |err| {
        log.debug(.js, "iframe onload", .{ .err = err, .url = iframe.srcAttribute() });
    };

    if (delays_load) {
        self.pendingLoadCompleted();
    }
}

pub fn pendingLoadCompleted(self: *Frame) void {
    const pending_loads = self._pending_loads;
    if (pending_loads == 1) {
        self._pending_loads = 0;
        self.documentIsComplete();
    } else {
        self._pending_loads = pending_loads - 1;
    }
}

// A document.open() has been closed. If it was opened after it loaded, it
// will re-trigger DOMContentLoaded and load.
pub fn scriptCreatedParserDone(self: *Frame) void {
    switch (self._load_state) {
        .parsing, .interactive, .load => {},
        .waiting => self._load_state = .parsing,
        .complete => {
            self._load_state = .parsing;
            self._parent_notified = false;
            // the parent was already released the first time, we don't
            // want documentIsComplete to re-trigger it.
            self._delays_parent_load = false;
        },
    }
    self.documentIsComplete();
}

fn documentIsComplete(self: *Frame) void {
    if (self._load_state == .complete) {
        // Ideally, documentIsComplete would only be called once, but with
        // dynamic scripts, it can be hard to keep track of that. An async
        // script could be evaluated AFTER Loaded and Complete and load its
        // own non non-async script - which, upon completion, needs to check
        // whether Laoded/Complete have already been called, which is what
        // this guard is.
        return;
    }

    // documentIsComplete could be called directly, without first calling
    // documentIsLoaded, if there were _only_ async scripts
    if (self._load_state == .parsing or self._load_state == .interactive) {
        self.documentIsLoaded();
        if (self._load_state == .complete) return;
        // Left open by a script: close() finishes the load, as in Chrome.
        if (self.document._script_created_parser != null) return;
    }

    self._load_state = .complete;
    self._documentIsComplete() catch |err| switch (err) {
        error.JsException => {}, // already logged
        // logged by whatever requested the terminate (watchdog, runaway loop)
        error.ExecutionTerminated => log.debug(.frame, "document is complete", .{ .err = err, .type = self._type, .url = self.url }),
        else => log.err(.frame, "document is complete", .{ .err = err, .type = self._type, .url = self.url }),
    };

    if (self._maybe_meta_refresh and !self.loadEventsAborted()) {
        self._maybe_meta_refresh = false;
        self.metaRefreshOnLoad();
    }
}

fn _documentIsComplete(self: *Frame) !void {
    const perf = self.window._performance;
    // abortedDocumentIsComplete may already have done this half.
    if (self.document._ready_state != .complete) {
        self.document._ready_state = .complete;
        perf.markNavigation(.dom_complete);
        try self.dispatchReadyStateChange();
    }
    if (self.loadEventsAborted()) return;

    // Run element load/error events before window.load.
    try self.dispatchQueuedEvents(.all);
    if (self.loadEventsAborted()) return;

    // A close() from within our own load handler, or from the iframe
    // element's (the tail of our load steps): no nested load (as in Chrome).
    if (self._load_event_in_progress or self.document._iframe_load_in_progress) return;

    // Dispatch window.load event.
    const window_target = self.window.asEventTarget();
    perf.markNavigation(.load_event_start);
    if (self._event_manager.hasDirectListeners(window_target, "load")) {
        const event = try Event.initTrusted(comptime .wrap("load"), .{}, self.page);
        // This event is weird, it's dispatched directly on the window, but
        // with the document as the target.
        event._target = self.document.asEventTarget();
        self._load_event_in_progress = true;
        defer self._load_event_in_progress = false;
        try self._event_manager.dispatchDirect(window_target, event, .{ .inject_target = false, .context = "page load" });
    }
    perf.markNavigation(.load_event_end);

    if (self.window._closed) {
        // discarded by its own load handler: no longer active, and discard()
        // released the parent already
        return;
    }

    self._session.notification.dispatch(.frame_loaded, &.{
        .req_id = self._req_id,
        .frame_id = self._frame_id,
        .loader_id = self._loader_id,
        .timestamp_us = lp.datetime.microTimestamp(.boot),
    });

    if (self._event_manager.hasDirectListeners(window_target, "pageshow")) {
        const pageshow_event = (try PageTransitionEvent.initTrusted(comptime .wrap("pageshow"), .{}, self)).asEvent();
        try self._event_manager.dispatchDirect(window_target, pageshow_event, .{ .context = "page show" });
    }

    if (comptime lp.IS_DEBUG) {
        log.debug(.frame, "load", .{ .url = self.url, .type = self._type });
    }

    self.notifyParentLoadComplete();

    // Last: an afterprint handler often removes the frame or closes the window.
    if (self._print_state == .requested) {
        try Window.firePrintEvents(self);
    }
}

fn notifyParentLoadComplete(self: *Frame) void {
    const parent = self.parent orelse return;

    if (self._parent_notified == true) {
        if (comptime lp.IS_DEBUG) {
            std.debug.assert(false);
        }
        // shouldn't happen, don't want to crash a release build over it
        return;
    }

    self._parent_notified = true;
    parent.iframeCompletedLoading(self.iframe.?, self._delays_parent_load);
}

fn metaRefreshOnLoad(self: *Frame) void {
    const root = self.document.getDocumentElement() orelse return;
    var tw = TreeWalker.Full.ElementsOf(Element.Html.Meta).init(root.asNode(), .{});
    while (tw.next()) |meta| {
        const target = meta.refreshTarget() orelse continue;
        return self.metaRefresh(target) catch |err| {
            log.debug(.frame, "meta refresh", .{ .err = err, .type = self._type, .url = self.url });
        };
    }
}

pub fn metaRefresh(self: *Frame, target: []const u8) !void {
    if (self.isGoingAway()) {
        return;
    }
    return self.scheduleNavigation(target, .{
        .reason = .script,
        .kind = .{ .replace = null },
    }, .{ .script = self });
}

fn frameHeaderDoneCallback(transfer: *HttpClient.Transfer) !HttpClient.Transfer.HeaderResult {
    var self: *Frame = @ptrCast(@alignCast(transfer.req.ctx));

    // Per HTML §7.4.2.2, HTTP 204 (No Content) and 205 (Reset Content)
    // responses to a document navigation abort the navigation without
    // replacing the active document, keeping the current URL and DOM intact.
    if (transfer.responseStatus()) |status| {
        if ((status == 204 or status == 205) and self.page.replaces != null) {
            return error.TransferCanceled;
        }
    }

    // Commit point for a pending root navigation. The session has been
    // holding the OLD page alive during the round-trip; now that response
    // headers have arrived, swap pending → active. This dispatches
    // frame_remove (clears OLD V8 context group + CDP node_registry),
    // tears down the OLD page, flips the pointer, and dispatches
    // frame_created against the new (now active) frame.
    if (self.page.replaces != null) {
        try self._session.commitPendingPage(self.page);
    }

    const response_url = transfer.req.url;
    if (std.mem.eql(u8, response_url, self.url) == false) {
        // would be different than self.url in the case of a redirect
        self.url = try self.page_arena.dupeSentinel(u8, response_url, 0);
    }
    self.origin = try URL.getOrigin(self.page_arena, self.url);

    if (self.parent != null and framing.allowed(self, transfer) == false) {
        log.debug(.frame, "x-frame-options blocked", .{ .url = self.url });
        // give this an opaque origin so that any request to the error page
        // is treated as being cross-origin
        self.origin = null;
        try self.js.setOrigin(null);
        return error.XFrameOptionsDenied;
    }
    try self.js.setOrigin(self.origin);

    // After any redirect, drop the original method/body/header so a later
    // Page.reload doesn't re-POST form data to the redirect target. Conservative
    // default — 307/308 technically preserve the method per RFC 7231, but
    // resubmitting form data is the more dangerous failure mode.
    if ((transfer.redirectCount() orelse 0) > 0) {
        if (self._navigated_options) |*no| {
            no.method = .GET;
            no.body = null;
            no.header = null;
        }

        // The Referer may have been recomputed at each hop; document.referrer
        // reports what the final request actually sent.
        self._referrer = if (transfer.findRequestHeader("referer")) |ref|
            try self.page_arena.dupe(u8, ref)
        else
            null;
    }

    // Init new location.
    const location = try Location.init(self.url, self);
    location.acquireRef();
    self.window._location.releaseRef(self.page_group);
    self.window._location = location;

    if (comptime lp.IS_DEBUG) {
        log.debug(.frame, "navigate header", .{
            .url = self.url,
            .status = transfer.responseStatus(),
            .content_type = transfer.contentType(),
            .type = self._type,
        });
    }

    self._http_status = transfer.responseStatus();
    self._bot_challenge = transfer.botChallenge();
    for (transfer.responseHeaders()) |hdr| {
        try self._http_headers.append(self.page_arena, .{
            .name = try self.page_arena.dupe(u8, hdr.name),
            .value = try self.page_arena.dupe(u8, hdr.value),
        });
        if (std.mem.eql(u8, hdr.name, "referrer-policy")) {
            if (referrer.parseHeader(hdr.value)) |rp| {
                self.referrer_policy = rp;
            }
        }
    }

    if (self._navigated_options) |no| {
        // _navigated_options will be null in special short-circuit cases, like
        // "navigating" to about:blank, in which case this notification has
        // already been sent
        self._session.notification.dispatch(.frame_navigated, &.{
            .opts = no,
            .url = self.url,
            .req_id = self._req_id,
            .frame_id = self._frame_id,
            .loader_id = self._loader_id,
            .timestamp_us = lp.datetime.microTimestamp(.boot),
        });
    }

    // If the response is a file download, stream its body to disk instead of
    // parsing it as a page. This sets _parse_state to .download, which the
    // data/done callbacks below special-case.
    const download = Download.fromTransfer(self, transfer) catch |err| switch (err) {
        // Download cannot be initialized from transfer.
        error.Denied, error.MissingHeader, error.UnexpectedHttpStatus, error.Unwritable => return .proceed,
        // Some other error.
        else => return err,
    };
    self._parse_state = .{ .download = download };
    return .proceed;
}

fn frameDoneCallback(transfer: *HttpClient.Transfer) !void {
    const self: *Frame = @ptrCast(@alignCast(transfer.req.ctx));
    const body = transfer.responseBody();
    if (body.len > 0) {
        try self.processBody(transfer, body);
    }
    return self.frameDone(body);
}

fn processBody(self: *Frame, transfer: *HttpClient.Transfer, body: []const u8) !void {
    if (self._parse_state == .pre) {
        // done here rather than in the header callback because sniffing the
        // content type needs the body
        var mime: Mime = blk: {
            if (transfer.contentType()) |ct| {
                // A Content-Type we can't parse must not fail the navigation;
                // browsers render the page anyway, so fall back to sniffing.
                break :blk Mime.parseLenient(ct) catch Mime.sniff(body);
            }
            break :blk Mime.sniff(body);
        } orelse .unknown;

        // If the HTTP Content-Type header didn't specify a charset and this is HTML,
        // look for a <meta charset> declaration.
        var html_prescan_found_charset = false;
        if (mime.content_type == .text_html and mime.is_default_charset) {
            if (Mime.metaCharset(body)) |charset| {
                html_prescan_found_charset = true;
                if (charset.len <= 40) {
                    @memcpy(mime.charset[0..charset.len], charset);
                    mime.charset[charset.len] = 0;
                    mime.charset_len = charset.len;
                }
            }
        }

        if (comptime lp.IS_DEBUG) {
            log.debug(.frame, "navigate body", .{
                .content_type = mime.content_type,
                .len = body.len,
                .type = self._type,
                .url = self.url,
            });
        }

        // Record the response's MIME essence so the resulting document
        // reports it (document.contentType). text/html keeps the default, so an
        // HTML response (parsed from the header, or sniffed when there's no
        // header) never needs an override; inside this branch the essence can
        // no longer be text/html.
        self._pending_content_type = null;
        if (mime.content_type != .text_html) {
            if (transfer.contentType()) |ct| {
                const end = std.mem.findScalarPos(u8, ct, 0, ';') orelse ct.len;
                const essence = std.mem.trim(u8, ct[0..end], " \t");
                if (essence.len > 0) {
                    self._pending_content_type = try std.ascii.allocLowerString(self.page_arena, essence);
                }
            }
        }

        switch (mime.content_type) {
            .text_html => {
                if (Mime.bomCharset(body)) |name| {
                    // BOM overrides the Content-Type charset and <meta>
                    self.charset = name;
                } else {
                    // Normalize and store the charset using encoding_rs canonical names
                    const charset_str = mime.charsetString();
                    const info = h5e.encoding_for_label(charset_str.ptr, charset_str.len);
                    if (info.isValid()) {
                        const name = info.name();
                        self.charset = if (html_prescan_found_charset and info.isUtf16()) "UTF-8" else name;
                    }
                    if (mime.is_default_charset and html_prescan_found_charset == false) {
                        self.charset = self.undeclaredCharset(body);
                    }
                }
                self._parse_state = .{ .html = .{ .xml = false } };
            },
            .text_xml, .other_xml => {
                // XML ignores <meta charset>. Priority is BOM, header and XML declaration
                // declaration (a BOM overrides both when decoding).
                const label = if (mime.is_default_charset) Mime.xmlDeclarationEncoding(body) else mime.charsetString();
                if (h5e.EncodingInfo.forLabel(label)) |info| {
                    self.charset = info.name();
                }
                self._parse_state = .{ .html = .{ .xml = true } };
            },
            .application_json, .text_javascript, .text_css, .text_plain, .text_markdown, .other_text => {
                if (mime.content_type == .other_text and mime.content_type.other_text.download) {
                    // Chrome downloads these (CSV, vCard...) rather than showing them.
                    self._parse_state = .raw;
                } else {
                    // Plain text decodes with its BOM, else the Content-Type
                    // charset, else UTF-8.
                    const label = Mime.bomCharset(body) orelse mime.explicitCharset();
                    self.charset = if (h5e.EncodingInfo.forLabel(label)) |info| info.name() else "UTF-8";
                    self._parse_state = .text;
                }
            },
            .image_jpeg, .image_gif, .image_png, .image_webp => {
                self._parse_state = .image;
            },
            else => self._parse_state = .raw,
        }
    }

    switch (self._parse_state) {
        .html, .text, .raw, .image => {},
        .download => |*download| download.feed(body) catch {
            // Like Chrome, a failed download doesn't fail the navigation:
            // report it canceled, then let `done` commit the same empty
            // document a finished download gets (see `.raw`). The partial
            // file stays on disk for now.
            download.cancel();
            self._parse_state = .raw;
        },
        .pre => unreachable,
        .complete => unreachable,
        .err => unreachable,
        .raw_done => unreachable,
    }
}

// Charset for an HTML body with no BOM, no Content-Type charset and no <meta>
fn undeclaredCharset(self: *const Frame, body: []const u8) []const u8 {
    if (self.parent) |parent| {
        // Child inherits its parent value.
        const utf16 = std.mem.startsWith(u8, parent.charset, "UTF-16");
        if (utf16 == false and sameOrigin(self, parent)) {
            // But we need to be a bit careful with UTF16, as that might have
            // come from the parent's BOM, which would be their specific bytes.
            return parent.charset;
        }
    }
    // Otherwise the spec leaves the fallback to the browser (Chrome runs a
    // detector that never picks UTF-8). We keep it as UTF8 unless it clearly
    // isn't (too many invalid multibyte sequences). In that case, we
    // fallback to windows-1252. Why? It shares the ascii range, and it +
    // ISO-8859-1 are the most common legacy encodings (windows-1252 is a
    // superset of ISO-8859-1). Want something fancier? encoding_rs crate.
    return if (Mime.isLegacyEncoded(body)) "windows-1252" else "UTF-8";
}

fn frameDone(self: *Frame, body: []const u8) !void {
    if (comptime lp.IS_DEBUG) {
        log.debug(.frame, "navigate done", .{ .type = self._type, .url = self.url });
    }

    //We need to handle different navigation types differently.
    try self._session.navigationFor(self).commitNavigation(self);

    if (self._pending_content_type) |content_type| {
        self.document._content_type = content_type;
        self._pending_content_type = null;
    }

    defer if (comptime lp.IS_DEBUG) {
        log.debug(.frame, "frame load complete", .{
            .url = self.url,
            .type = self._type,
            .state = std.meta.activeTag(self._parse_state),
        });
    };

    const parse_arena = try self.getArena("Frame.parse");
    defer parse_arena.release();

    var parser = Parser.init(parse_arena.allocator(), self.document.asNode(), self, .{ .allow_declarative_shadow = true });

    switch (self._parse_state) {
        .html => |html| {
            {
                defer self._parse_state = .complete;
                preload.prescan(self, body);
                if (html.xml) {
                    const encoding = h5e.EncodingInfo.forLabel(self.charset) orelse h5e.EncodingInfo.utf8();
                    const xml = try h5e.validUtf8(parse_arena.allocator(), encoding, body);
                    if (Parser.isWellFormedXML(xml)) {
                        parser.parseXML(xml);
                    } else {
                        log.info(.frame, "malformed xml parsed as html", .{ .url = self.url });
                        // try to pass it through the HTML parser
                        parser.parse(xml);
                    }
                } else if (std.mem.eql(u8, self.charset, "UTF-8")) {
                    parser.parse(body);
                } else {
                    parser.parseWithEncoding(body, self.charset);
                }
            }
            // Deferred and module scripts run after readiness is interactive.
            self.documentIsInteractive();
            // A readystatechange handler that open()s and close()s the
            // document has already released them.
            if (self._script_manager.base.static_scripts_done == false) {
                self._script_manager.staticScriptsDone();
            }
        },
        .text => {
            const allocator = parse_arena.allocator();
            const encoding = h5e.EncodingInfo.forLabel(self.charset) orelse h5e.EncodingInfo.utf8();
            const text = try h5e.validUtf8(allocator, encoding, body);

            var html: std.ArrayList(u8) = .empty;
            // The parser drops a newline right after <pre>; this one
            // keeps a body that starts with a newline intact.
            try html.appendSlice(allocator, "<html><head><meta charset=\"utf-8\"></head><body><pre>\n");
            // The payload is text, not markup: `&` has to be escaped too, or
            // the parser turns a literal "&#9733;" in the body into a star.
            var v = text;
            while (std.mem.findAny(u8, v, "<>&")) |index| {
                try html.appendSlice(allocator, v[0..index]);
                try html.appendSlice(allocator, switch (v[index]) {
                    '<' => "&lt;",
                    '>' => "&gt;",
                    '&' => "&amp;",
                    else => unreachable,
                });
                v = v[index + 1 ..];
            }
            try html.appendSlice(allocator, v);
            try html.appendSlice(allocator, "</pre></body></html>");
            parser.parse(html.items);
            self._parse_state = .complete;
            self.documentIsComplete();
        },
        .image => {
            self._parse_state = .raw_done;

            // Use empty an HTML containing the image.
            const html = try std.mem.concat(parse_arena.allocator(), u8, &.{
                "<html><head><meta charset=\"utf-8\"></head><body><img src=\"",
                self.url,
                "\"></body></html>",
            });
            parser.parse(html);
            self.documentIsComplete();
        },
        .raw => {
            self._parse_state = .raw_done;

            // Use empty an empty HTML document.
            parser.parse("<html><head><meta charset=\"utf-8\"></head><body></body></html>");
            self.documentIsComplete();
        },
        .pre => {
            // Received a response without a body like: https://httpbin.io/status/200
            // We assume we have received an OK status (checked in Client.headerCallback)
            // so we load a blank document to navigate away from any prior frame.
            self._parse_state = .complete;

            // Use empty an empty HTML document.
            parser.parse("<html><head><meta charset=\"utf-8\"></head><body></body></html>");
            self.documentIsComplete();
        },
        .err => |err| {
            // Generate a pseudo HTML page indicating the failure.
            const html = try std.mem.concat(parse_arena.allocator(), u8, &.{
                "<html><head><meta charset=\"utf-8\"></head><body><h1>Navigation failed</h1><p>Reason: ",
                @errorName(err),
                "</p></body></html>",
            });

            parser.parse(html);
            self._parse_state = .complete;
            self.documentIsComplete();
        },
        .download => |*download| {
            // Before invalidating the union below.
            download.finish();
            self._parse_state = .complete;

            // The body went to disk or over CDP; commit an empty document so
            // the frame navigation still completes cleanly (mirrors the .raw path).
            parser.parse("<html><head><meta charset=\"utf-8\"></head><body></body></html>");
            self.documentIsComplete();
        },
        else => unreachable,
    }
}

fn frameErrorCallback(ctx: *anyopaque, err: anyerror) void {
    var self: *Frame = @ptrCast(@alignCast(ctx));

    self._last_navigate_error = err;
    log.debug(.frame, "navigate failed", .{ .err = err, .type = self._type, .url = self.url });

    // A pending root navigation that failed before commit. A cancelled one
    // (window.stop(), Fetch.failRequest) leaves the OLD active Page untouched.
    // Otherwise, like Chrome, commit an error document in its place: the OLD
    // document was superseded (see abortDocumentLoad) and will never fire
    // DOMContentLoaded or load.
    if (self.page.replaces != null) {
        if (err == error.TransferCanceled) {
            self.navigateFailed(err);
            self._session.discardPendingPage(self.page);
            return;
        }
        self._session.commitPendingPage(self.page) catch |e| {
            log.err(.frame, "commit error page", .{ .err = e, .type = self._type, .url = self.url });
            self.navigateFailed(err);
            if (self.page.replaces != null) {
                self._session.discardPendingPage(self.page);
            }
            return;
        };
        // Like Chrome, the error document's frameNavigated goes out before
        // the Page.navigate answer: a client that starts its next navigation
        // on that answer would otherwise take this document's events for it.
        self.errorPageNavigated() catch |e| {
            log.err(.frame, "error page navigated", .{ .err = e, .type = self._type, .url = self.url });
        };
    }
    self.navigateFailed(err);

    self._parse_state.deinit(self);
    self._parse_state = .{ .err = err };

    // In case of error, we want to complete the frame with a custom HTML
    // containing the error.
    self.frameDone("") catch |e| {
        log.err(.browser, "frameErrorCallback", .{ .err = e, .type = self._type, .url = self.url });
        return;
    };
}

// A navigation that fails before any response headers arrive never
// reaches the frame_navigated dispatch in frameHeaderCallback, so the
// Page.navigate command that initiated it would stay unanswered forever.
// Tell CDP so it can answer with an errorText (Chrome semantics).
// _http_status is set as soon as headers are processed; non-null means
// frameHeaderCallback already answered the command — don't answer twice.
fn navigateFailed(self: *Frame, err: anyerror) void {
    if (self._http_status != null) {
        return;
    }
    self._session.notification.dispatch(.frame_navigate_failed, &.{
        .frame_id = self._frame_id,
        .loader_id = self._loader_id,
        .timestamp_us = lp.datetime.microTimestamp(.boot),
        .url = self.url,
        .err = err,
        .opts = self._navigated_options orelse .{},
    });
}

// The parts of frameHeaderDoneCallback an error document committed in place of
// a pending root navigation needs. Like Chrome's error page, its origin is
// opaque.
fn errorPageNavigated(self: *Frame) !void {
    self.origin = null;
    try self.js.setOrigin(null);

    const location = try Location.init(self.url, self);
    location.acquireRef();
    self.window._location.releaseRef(self.page_group);
    self.window._location = location;

    var opts = self._navigated_options orelse return;
    // frame_navigate_failed already answered the Page.navigate command.
    opts.cdp_id = null;
    self._session.notification.dispatch(.frame_navigated, &.{
        .opts = opts,
        .url = self.url,
        .req_id = self._req_id,
        .frame_id = self._frame_id,
        .loader_id = self._loader_id,
        .timestamp_us = lp.datetime.microTimestamp(.boot),
    });
}

pub fn isGoingAway(self: *const Frame) bool {
    return self.window._closed or self.js.env.terminatePending() or self.hasQueuedNavigation();
}

fn hasQueuedNavigation(self: *const Frame) bool {
    if (self._queued_navigation != null) {
        return true;
    }
    const parent = self.parent orelse return false;
    return parent.hasQueuedNavigation();
}

pub fn scriptAddedCallback(self: *Frame, comptime from_parser: bool, script: *Element.Html.Script) !void {
    if (self.isGoingAway()) {
        // if we're planning on navigating to another frame, don't run this script
        return;
    }

    if (comptime from_parser) {
        const script_node = script.asNode();
        if (script_node.isConnected() == false) {
            return;
        }
        // parser-inserted scripts have force-async set to false, but only if
        // they have src or non-empty content
        if (script._src != null or script_node.firstChild() != null) {
            script._force_async = false;
        }
    }

    self._script_manager.addFromElement(from_parser, script, "parsing") catch |err| {
        log.debug(.frame, "frame.scriptAddedCallback", .{
            .err = err,
            .url = self.url,
            .src = script.asElement().getAttributeInterned("src"),
            .type = self._type,
        });
    };
}

pub fn iframeAddedCallback(self: *Frame, iframe: *IFrame) !void {
    if (self.isGoingAway()) {
        // if we're planning on navigating to another frame, don't load this iframe
        return;
    }
    if (iframe._executed) {
        return;
    }
    const src = blk: {
        if (iframe.hasSrcdoc()) {
            // srcdoc takes precedence over src, even when empty
            break :blk "about:srcdoc";
        }

        var src = iframe.asElement().getAttributeInterned("src") orelse "";
        if (src.len == 0) {
            src = "about:blank";
        }

        if (URL.isCompleteHTTPUrl(src) and !URL.canParse(src, null)) {
            // per spec, if we can't parse the URL, we should load about:blank
            src = "about:blank";
        }
        break :blk src;
    };

    // With iframe loading off, an iframe that needs no request still gets its
    // about:blank window, as scripts expect one right after insertion.
    const loading = self._session.load_resources.iframe;
    if (loading == false and !URL.isAboutBlank(src)) {
        self.page.status.noteSkipped(.iframe);
        iframe._executed = true;
        return;
    }

    if (iframe._window != null) {
        // This frame is being re-navigated. We need to do this through a
        // scheduleNavigation phase. We can't navigate immediately here, for
        // the same reason that a "root" frame can't immediately navigate:
        // we could be in the middle of a JS callback or something else that
        // doesn't exit the frame to just suddenly go away.
        return self.scheduleNavigation(src, .{
            .reason = .script,
            .kind = .{ .push = null },
        }, .{ .iframe = iframe });
    }

    iframe._executed = true;
    const session = self._session;

    const new_frame = try self.page_arena.create(Frame);
    const frame_id = session.nextFrameId();

    try Frame.init(new_frame, frame_id, self.page, .{ .parent = self });
    errdefer new_frame.deinit();

    try session.createNavigation(new_frame);
    errdefer session.removeNavigation(frame_id);

    // until the navigate commits, the iframe is about:blank and inherits the parent's origin
    new_frame.origin = self.origin;
    try new_frame.js.setOrigin(self.origin);

    const delays_load = iframe.isLazyLoading() == false;
    new_frame._delays_parent_load = delays_load;
    if (delays_load) {
        self._pending_loads += 1;
    }
    new_frame.iframe = iframe;
    iframe._blank_only = !loading;
    new_frame._http_owner.block_all = !loading;
    iframe._window = new_frame.window;
    errdefer iframe._window = null;
    try new_frame.window.setName(iframe.asElement().getName() orelse "");

    // on first load, dispatch frame_created event
    self._session.notification.dispatch(.frame_child_frame_created, &.{
        .parent_id = self._frame_id,
        .frame_id = new_frame._frame_id,
        .loader_id = new_frame._loader_id,
        .timestamp_us = lp.datetime.microTimestamp(.boot),
    });

    const url = blk: {
        if (URL.isAboutBlank(src)) {
            // navigate will handle this special case
            break :blk try URL.resolve(self.call_arena, "", src, .{});
        }
        if (std.mem.eql(u8, src, "about:srcdoc")) {
            break :blk "about:srcdoc"; // navigate will handle this special case
        }
        break :blk try URL.resolve(
            self.call_arena, // ok to use, frame.navigate dupes this
            self.base(),
            src,
            .{ .encoding = self.charset },
        );
    };

    // Append the new frame before navigate() so synchronous navigation paths
    // (about:blank, blob:) and the notifications they dispatch can see this
    // frame in self.child_frames.
    try self.child_frames.append(self.page_arena, new_frame);

    // navigate() may run JS that reads window[N]; flag the list unsorted until
    // we've verified ordering post-navigate.
    const was_sorted = self.child_frames_sorted;
    self.child_frames_sorted = false;

    // Iframe's initial src request carries the parent's URL as Referer
    // (subject to the parent's Referrer-Policy).
    const referrer_source = self.referrerSource();
    new_frame.navigate(url, .{
        .reason = .initialFrameNavigation,
        .referer = try referrer.compute(self.call_arena, self.referrer_policy, referrer_source, url),
        .referrer_policy = self.referrer_policy,
        .initiator_origin = self.origin,
    }) catch |err| {
        if (new_frame.window._closed) {
            // A script (e.g. in a srcdoc) removed the iframe while navigating:
            // the frame was discarded, page.closed_frames owns it now.
            return;
        }
        // extra defensive..maybe navigate added a new frame, and the index it
        // was added at was removed. Or maybe this frame was removed somehow
        // (which I don't think is possible)
        if (std.mem.findScalar(*Frame, self.child_frames.items, new_frame)) |idx| {
            _ = self.child_frames.swapRemove(idx);
        }
        log.debug(.frame, "iframe navigate failure", .{ .url = url, .err = err });
        if (delays_load) {
            self._pending_loads -= 1;
        }
        iframe._window = null;
        return error.IFrameLoadError;
    };

    if (new_frame.window._closed) {
        // discarded while navigating, it's no longer in child_frames
        return;
    }

    // window[N] is based on document order. We appended above and rely on
    // child_frames_sorted to tell window.getFrame whether it has to sort.
    // Since we expect frames to often be added in document order, do a quick
    // check to keep the list flagged as sorted when possible.
    const frames_len = self.child_frames.items.len;
    if (frames_len == 1) {
        // this is the only frame, it must be sorted.
        self.child_frames_sorted = true;
        return;
    }

    if (!was_sorted) {
        // it was already unsorted; leave flag false
        return;
    }

    // So we added a frame into a sorted list. If this frame is sorted relative
    // to the last frame, it's still sorted
    const iframe_a = self.child_frames.items[frames_len - 2].iframe.?;
    const iframe_b = self.child_frames.items[frames_len - 1].iframe.?;

    if (iframe_a.asNode().compareDocumentPosition(iframe_b.asNode()) & 0x04 != 0) {
        // b follows a (& 0x04 == 0x04), so the appended frame is in document
        // order relative to the previous tail — the list is still sorted.
        self.child_frames_sorted = true;
    }
}

const OpenPopupOpts = struct {
    url: []const u8,
    name: []const u8,
    opener: ?*Window,
};

// Opens a new top-level browsing context: a Page of its own (see
// Session.openPopup).
pub fn openPopup(self: *Frame, opts: OpenPopupOpts) !*Frame {
    const resolved_url: [:0]const u8 = blk: {
        if (opts.url.len == 0) {
            break :blk "about:blank";
        }
        if (URL.isAboutBlank(opts.url)) {
            break :blk try URL.resolve(self.call_arena, "", opts.url, .{});
        }
        const frame_base = base_blk: {
            var frame = self;
            while (true) {
                const maybe_base = frame.base();
                if (URL.isAboutBlank(maybe_base) == false) {
                    break :base_blk maybe_base;
                }
                frame = frame.parent orelse break :base_blk "";
            }
        };
        break :blk try URL.resolve(self.call_arena, frame_base, opts.url, .{ .encoding = self.charset });
    };

    const popup = try self._session.openPopup(self, .{
        .url = resolved_url,
        .name = opts.name,
        .opener = opts.opener,
        .initiator_origin = self.origin,
    });

    // A bit hacky. The type of window we return depends on whether or not its
    // origin is the same as the opener. I believe that we're supposed to do
    // this check lazily, per function invocation. But we don't have that in
    // place right now. So the best we can do is set the origin now, before the
    // async navigation completed.
    if (std.mem.startsWith(u8, popup.url, "http")) {
        popup.origin = try URL.getOrigin(popup.page_arena, popup.url);
    }
    try popup.js.setOrigin(popup.origin);

    return popup;
}

fn getIdMap(frame: *Frame, node: *Node) *IdMap {
    return idMapForRoot(node.getRootNode(.{})) orelse {
        // Detached nodes should not have IDs registered
        if (lp.IS_DEBUG) {
            std.debug.assert(false);
        }
        return &frame.document._ids;
    };
}

// Ids are registered per tree scope: a ShadowRoot or a Document each own a
// map. A root that is neither (a detached tree) has none.
fn idMapForRoot(root: *Node) ?*IdMap {
    if (root.is(ShadowRoot)) |shadow_root| {
        return &shadow_root._ids;
    }
    if (root._type == .document) {
        return &root.subtype(Document)._ids;
    }
    return null;
}

// Node.isConnected re-walks the ancestor chain; callers here already have the
// root in hand.
fn rootIsConnected(root: *Node) bool {
    if (root._type == .document) {
        return true;
    }
    const shadow_root = root.is(ShadowRoot) orelse return false;
    return shadow_root._host.asNode().isConnected();
}

pub fn addElementId(self: *Frame, parent: *Node, element: *Element, id: []const u8) !void {
    return self.getIdMap(parent).add(element, id);
}

pub fn removeElementId(self: *Frame, element: *Element, id: []const u8) void {
    self.getIdMap(element.asNode()).remove(element, id);
}

// The element with `id` in `node`'s tree scope, when only one element there
// has it. That element is then the only possible match below any search root,
// which is what the selector and XPath id fast paths need.
pub fn getUniqueElementByIdFromNode(node: *Node, id: []const u8) IdMap.Unique {
    const root = node.getRootNode(.{});
    const map = idMapForRoot(root) orelse return .many;
    return map.getUnique(root, id);
}

pub fn getElementByIdFromNode(node: *Node, id: []const u8) ?*Element {
    // The id map lives on the node's root: a Document, or a ShadowRoot for
    // shadow DOM. Walk to the root once and consult the matching map.
    const root = node.getRootNode(.{});
    if (root._type == .document) {
        return root.subtype(Document).getElementById(id);
    }
    if (root.is(ShadowRoot)) |shadow_root| {
        return shadow_root.getElementById(id);
    }
    // Detached subtree (root is neither a Document nor a ShadowRoot): no id map
    // exists, so scan it.
    var tw = TreeWalker.Full.Elements.init(node, .{});
    while (tw.next()) |el| {
        const element_id = el.getId() orelse continue;
        if (std.mem.eql(u8, element_id, id)) {
            return el;
        }
    }
    return null;
}

pub fn performance(self: *Frame) *Performance {
    return self.window._performance;
}

pub const QueuedEvent = struct {
    kind: Kind,
    element: *Element.Html,
    generation: u32 = 0, // Image/Link request generation
    task: ?JS.Attribution.Tag = null,

    pub const Kind = enum { load, @"error", select, selectionchange, close };
};

pub fn queueLoad(self: *Frame, html: *Element.Html) !void {
    try self.queueElementEvent(html, .load);
}

pub fn queueElementEvent(self: *Frame, element: *Element.Html, kind: QueuedEvent.Kind) !void {
    if (element.is(Element.Html.Link)) |link| {
        return self.queueLinkEvent(link, kind, link._generation);
    }
    try self.queueEvent(.{ .element = element, .kind = kind });
}

pub fn queueImageEvent(self: *Frame, image: *Element.Html.Image, kind: QueuedEvent.Kind) !void {
    try self.queueEvent(.{ .element = image.asHtml(), .kind = kind, .generation = image._generation });
}

fn queueLinkEvent(self: *Frame, link: *Element.Html.Link, kind: QueuedEvent.Kind, generation: u32) !void {
    try self.queueEvent(.{ .element = link.asHtml(), .kind = kind, .generation = generation });
}

fn queueEvent(self: *Frame, event: QueuedEvent) !void {
    var queued = event;
    queued.task = self.js.attribution.current();
    try self._queued_events.pushBack(self.page_arena, queued);
    try self.scheduleQueuedEvents();
}

fn scheduleQueuedEvents(self: *Frame) !void {
    if (self._queued_events_scheduled) {
        return;
    }
    const next = self._queued_events.front() orelse return;
    try self.js.scheduler.add(self, struct {
        fn run(ctx: *anyopaque) !?u32 {
            const f: *Frame = @ptrCast(@alignCast(ctx));
            f._queued_events_scheduled = false;
            // A listener can remove its own frame, which reset the scheduler
            defer if (f.window._closed == false) f.scheduleQueuedEvents() catch |err| {
                log.err(.frame, "schedule queued events", .{ .err = err });
            };
            try f.dispatchQueuedEvents(.budget);
            return null;
        }
    }.run, 0, .{
        .name = "frame.dispatchQueuedEvents",
        // Not the current task: it may have fired an event from other work.
        .parent = next.task,
    });
    self._queued_events_scheduled = true;
}

// A focused element that stops being focusable (inert, hidden, outside the
// top modal) loses focus. Like browsers, fire its blur on a later tick.
pub fn scheduleFocusFixup(self: *Frame) !void {
    if (self._focus_fixup_pending or self.document._active_element == null) {
        return;
    }
    try self.js.scheduler.add(self, struct {
        fn run(ctx: *anyopaque) !?u32 {
            const f: *Frame = @ptrCast(@alignCast(ctx));
            f._focus_fixup_pending = false;
            const active = f.document._active_element orelse return null;
            if (active.isFocusable(f) == false) {
                try active.blur(f);
            }
            return null;
        }
    }.run, 5, .{ .name = "frame.focusFixup" });
    self._focus_fixup_pending = true;
}

const HashChangeCallback = struct {
    frame: *Frame,
    old_url: []const u8,
    new_url: []const u8,

    // Called by the scheduler if the task is dropped before it runs (e.g. the
    // page is torn down).
    fn cancelled(ctx: *anyopaque) void {
        const self: *HashChangeCallback = @ptrCast(@alignCast(ctx));
        self.frame._factory.destroy(self);
    }

    fn run(ctx: *anyopaque) !?u32 {
        const self: *HashChangeCallback = @ptrCast(@alignCast(ctx));
        defer self.frame._factory.destroy(self);

        const frame = self.frame;
        const target = frame.window.asEventTarget();
        if (!frame._event_manager.hasDirectListeners(target, "hashchange")) {
            return null;
        }

        const event = (try HashChangeEvent.initTrusted(comptime .wrap("hashchange"), .{
            .oldURL = self.old_url,
            .newURL = self.new_url,
        }, frame)).asEvent();
        try frame._event_manager.dispatchDirect(target, event, .{ .context = "Hash Change" });
        return null;
    }
};

pub fn queueHashChange(self: *Frame, old_url: []const u8, new_url: []const u8) !void {
    const callback = try self._factory.create(HashChangeCallback{
        .frame = self,
        .old_url = old_url,
        .new_url = new_url,
    });
    try self.js.scheduler.add(callback, HashChangeCallback.run, 0, .{
        .name = "frame.hashChange",
        .finalizer = HashChangeCallback.cancelled,
    });
}

// CSS rule storage is per-arena, so a hostile sheet could otherwise inflate
// page memory. Chrome has no cap, and aggregated theme sheets exceed 2 MiB.
pub const MAX_STYLESHEET_BYTES: usize = 4 * 1024 * 1024;

// Synchronously fetch and parse an external `<link rel=stylesheet>`.
// Completion events wait until the current script has installed its listeners.
// href is passed in as an optimization since the [currently] only callsite has
// it, so why look it up again?
pub fn loadExternalStylesheet(self: *Frame, link: *Element.Html.Link, href: []const u8) !void {
    if (self.isGoingAway() or href.len == 0) {
        return;
    }

    const session = self._session;

    if (session.load_resources.stylesheet == false) {
        self.page.status.noteSkipped(.stylesheet);
        return self.queueLoad(link.asHtml());
    }

    // Fragment-parsed links (innerHTML, DOMParser, ...) may not be attached.
    // TODO: this isn't correct in all cases. If the link is added into an
    // attached node, I think we SHOULD load it.
    if (self._parse_mode == .fragment) {
        return;
    }
    // Captured up front: if the link is reprocessed while the sync fetch is
    // in flight, this pass's outcome is stale and must not be delivered.
    const generation = link._generation;
    const element = link.asElement();

    // HttpClient will take out a larger arena for the body, if necessary
    const arena = try session.getArena("Frame.loadExternalStylesheet");
    defer arena.release();

    const resolved = URL.resolve(arena.allocator(), self.base(), href, .{ .encoding = self.charset }) catch |err| {
        log.debug(.http, "external stylesheet resolve", .{ .err = err, .href = href });
        try self.queueLinkEvent(link, .@"error", generation);
        return;
    };

    // Set the script-manager `is_evaluating` flag for the same reason
    // `ScriptManager.addFromElement` does: `syncRequest` pumps the CDP
    // socket inline, so a `Target.closeTarget` / `Page.close` arriving
    // mid-fetch would otherwise drive `Session.removePage` while this
    // function still holds pointers to `self`. The check in
    // `Session.removePage` (Session.zig:253) consults
    // `frame.anyScriptEvaluating()`, which only sees this flag.
    const sm = &self._script_manager.base;
    const was_evaluating = sm.is_evaluating;
    sm.is_evaluating = true;
    defer sm.endEvaluationWindow(was_evaluating);

    var response = switch (preload.takeStylesheet(self, resolved)) {
        .response => |res| res,
        .none => blk: { // wasn't preloaded
            // `syncRequest` below registers a blocking request for this frame; the
            // client's dispatcher holds back every OTHER transfer's callbacks for
            // the frame while it's registered (they'd run JS on the parser's stack)
            // and delivers them on the next tick after the sync fetch returns.
            const transfer = self.stylesheetRequest(resolved) catch |err| {
                log.debug(.http, "external stylesheet fetch", .{ .err = err, .url = resolved });
                return self.queueLinkEvent(link, .@"error", generation);
            };
            break :blk transfer.submitSync(.{}) catch |err| {
                log.debug(.http, "external stylesheet fetch", .{ .err = err, .url = resolved });
                return self.queueLinkEvent(link, .@"error", generation);
            };
        },
        .err => {
            // already logged
            return self.queueLinkEvent(link, .@"error", generation);
        },
    };

    defer response.deinit();

    if (response.status < 200 or response.status >= 300) {
        log.info(.http, "external stylesheet status", .{ .status = response.status, .url = resolved });
        return self.queueLinkEvent(link, .@"error", generation);
    }

    if (response.body.items().len > MAX_STYLESHEET_BYTES) {
        log.debug(.http, "external stylesheet too large", .{
            .bytes = response.body.items().len,
            .max = MAX_STYLESHEET_BYTES,
            .url = resolved,
        });
        return self.queueLinkEvent(link, .@"error", generation);
    }

    // Reuse the cached sheet on re-fetch (href mutation on a connected
    // link) so `document.styleSheets` keeps a single entry per <link>
    // instead of accumulating one per href change. On first load, create
    // and register; on subsequent loads, replace content in place.
    //
    // First-load creation assigns `link._sheet` AFTER `sheets.add`
    // succeeds so an OOM during registration doesn't cache an unregistered
    // sheet (which would short-circuit every future re-fetch via the
    // `orelse` branch, leaving the sheet permanently unreachable through
    // `document.styleSheets`).
    const sheet = link._sheet orelse blk: {
        const new_sheet = try CSSStyleSheet.initWithOwner(element, self);
        // parser-created, not inserted yet: Link.Build.connected lists it
        if (try StyleSheetList.forNode(element.asNode(), self)) |sheets| {
            try sheets.add(new_sheet, self);
        }
        link._sheet = new_sheet;
        break :blk new_sheet;
    };

    // Parse first, only swap `_href` on success: a parse failure in `replaceRules`
    // leaves the old rules, so `_href` stays consistent with them.
    const content_type: ?Mime = if (response.content_type) |value|
        Mime.parse(value) catch null
    else
        null;
    const protocol_charset = if (content_type) |*mime| mime.explicitCharset() else null;
    const text = try css_charset.decode(arena.allocator(), response.body.items(), protocol_charset, self.charset);
    sheet.replaceRules(text, self) catch |err| {
        log.debug(.http, "external stylesheet parse", .{ .err = err, .url = resolved });
        return self.queueLinkEvent(link, .@"error", generation);
    };
    sheet._href = try self.page_arena.dupe(u8, resolved);

    try self.queueLinkEvent(link, .load, generation);
}

// https://html.spec.whatwg.org/multipage/iframe-embed-object.html#iframe-load-event-steps
// A document.open() from within this event mutes the element's later loads.
fn fireIFrameLoad(self: *Frame, iframe: *IFrame) !void {
    const child = if (iframe._window) |w| w._frame.get() else null;
    const child_doc = if (child) |f| f.document else null;
    if (child_doc) |doc| {
        if (doc._mute_iframe_load) return;
        doc._iframe_load_in_progress = true;
    }
    defer if (child_doc) |doc| {
        doc._iframe_load_in_progress = false;
    };
    try self.fireElementEvent(iframe.asElement(), comptime .wrap("load"), .{});
}

fn fireElementEvent(self: *Frame, el: *Element, name: String, opts: Event.Options) !void {
    const event = try Event.initTrusted(name, opts, self.page);
    try self._event_manager.dispatch(el.asEventTarget(), event);
}

// How long one tick fires queued events. In a browser each one is a task, so
// slow listeners must leave timers, messages and the watchdog a turn.
const QUEUED_EVENTS_BUDGET_MS = 50;

// `.budget` stops once QUEUED_EVENTS_BUDGET_MS is spent.
fn dispatchQueuedEvents(self: *Frame, mode: enum { all, budget }) !void {
    const has_dom_load_listener = self._event_manager.has_dom_load_listener;
    const start = lp.datetime.milliTimestamp(.boot);

    // Events queued during the dispatch fire on a later tick
    for (0..self._queued_events.len) |_| {
        // Empty when a listener completed the document, which fires them all
        const queued = self._queued_events.popFront() orelse break;
        const html_element = queued.element;
        if (html_element.is(Element.Html.Image)) |image| {
            if (image._generation != queued.generation) {
                continue;
            }
            // Without a fetch, the image is pending until its event fires.
            image._complete = true;
        }

        if (html_element.is(Element.Html.Link)) |link| {
            if (link._generation != queued.generation) {
                continue;
            }
        }

        const task_scope = self.js.attribution.enterNew(.event, .{ .parent = queued.task, .label = @tagName(queued.kind) });
        defer task_scope.exit();

        const element = html_element.asElement();
        switch (queued.kind) {
            .load => {
                if (has_dom_load_listener == false and self._event_manager.hasHandler(element.asEventTarget(), "load") == false) {
                    continue;
                }
                if (html_element.is(IFrame)) |iframe| {
                    try self.fireIFrameLoad(iframe);
                } else {
                    try self.fireElementEvent(element, comptime .wrap("load"), .{});
                }
            },
            .@"error" => {
                // errors are rare; not worth a listener-presence check
                try self.fireElementEvent(element, comptime .wrap("error"), .{});
            },
            .select => try self.fireElementEvent(element, comptime .wrap("select"), .{ .bubbles = true }),
            .selectionchange => {
                if (html_element.is(Element.Html.Input)) |input| {
                    input._selectionchange_pending = false;
                } else if (html_element.is(Element.Html.TextArea)) |textarea| {
                    textarea._selectionchange_pending = false;
                }
                try self.fireElementEvent(element, .wrap("selectionchange"), .{ .bubbles = true });
            },
            .close => try self.fireElementEvent(element, comptime .wrap("close"), .{}),
        }

        if (self.window._closed) {
            // the listener removed our frame, or closed our window
            break;
        }
        if (mode == .budget and lp.datetime.milliTimestamp(.boot) - start >= QUEUED_EVENTS_BUDGET_MS) {
            break;
        }
    }

    Element.Html.Image.settleDecodes(self);
}

pub fn scheduleCustomElementBackupDrain(self: *Frame) !void {
    try self.js.queueCustomElementBackupDrain();
}

// Run the network-idle notification checks for this frame and, recursively,
// its child frames. CDP clients (e.g. puppeteer's networkidle0) expect the
// networkIdle/networkAlmostIdle lifecycle events on every frame, like Chrome
// emits them, not just on the root frame.
pub fn checkIdleNotifications(self: *Frame, total_http_activity: usize) void {
    switch (self._parse_state) {
        .html, .complete, .raw_done => {
            if (self._notified_network_almost_idle.check(total_http_activity <= 2)) {
                self.notifyNetworkAlmostIdle();
            }
            if (self._notified_network_idle.check(total_http_activity == 0)) {
                self.notifyNetworkIdle();
            }
            if (self.checkSettled()) {
                self.notifySettled();
            }
        },
        else => {},
    }
    for (self.child_frames.items) |child| {
        child.checkIdleNotifications(total_http_activity);
    }
}

// True the first time it is loaded with none of the page's tracked work pending.
// Doesn't fire again, whether someone was listening the first time or not.
pub fn checkSettled(self: *Frame) bool {
    if (self._notified_settled or self._load_state != .complete or self.page.settle.pending != 0) {
        return false;
    }
    self._notified_settled = true;
    return true;
}

pub fn notifySettled(self: *Frame) void {
    self._session.notification.dispatch(.frame_settled, &.{
        .req_id = self._req_id,
        .frame_id = self._frame_id,
        .loader_id = self._loader_id,
        .timestamp_us = lp.datetime.microTimestamp(.boot),
    });
}

pub fn notifyNetworkIdle(self: *Frame) void {
    lp.assert(self._notified_network_idle == .done, "Frame.notifyNetworkIdle", .{});
    self._session.notification.dispatch(.frame_network_idle, &.{
        .req_id = self._req_id,
        .frame_id = self._frame_id,
        .loader_id = self._loader_id,
        .timestamp_us = lp.datetime.microTimestamp(.boot),
    });
}

pub fn notifyNetworkAlmostIdle(self: *Frame) void {
    lp.assert(self._notified_network_almost_idle == .done, "Frame.notifyNetworkAlmostIdle", .{});
    self._session.notification.dispatch(.frame_network_almost_idle, &.{
        .req_id = self._req_id,
        .frame_id = self._frame_id,
        .loader_id = self._loader_id,
        .timestamp_us = lp.datetime.microTimestamp(.boot),
    });
}

// called from the parser. Text-node merging is the parser's responsibility
// (see Parser.appendTextChunk in src/browser/parser/Parser.zig); this is the
// "insert this fully-formed node as a new last child of parent" entry point.
pub fn appendNew(self: *Frame, parent: *Node, child: *Node, parent_root: ?*Node) !void {
    lp.assert(child._parent == null, "Frame.appendNew", .{});
    try self._insertNodeRelative(true, parent, child, .append, .{ .parser_root = parent_root });
}

// called from the parser when the node and all its children have been added
pub fn nodeComplete(self: *Frame, node: *Node) !void {
    Node.Build.call(node, "complete", .{ node, self }) catch |err| {
        log.err(.bug, "build.complete", .{ .tag = node.getNodeName(self.local_arena), .err = err, .type = self._type, .url = self.url });
        return err;
    };
    return self.nodeIsReady(true, node);
}

// Recursively sets the owner document for a node and all its descendants
pub fn adoptNodeTree(self: *Frame, node: *Node, old_owner: *Document, new_owner: *Document) !void {
    node._owner = new_owner._index;

    // Per spec, adopted steps run on each element after its document is set.
    if (node.is(Element)) |el| {
        // Another document, maybe another StyleManager: el's records stay behind
        el._style_slot = 0;
        el._attributes.adopt(node._owner, self);
        Element.Html.Custom.enqueueAdoptedCallbackOnElement(el, old_owner, new_owner, self);

        // The shadow tree follows its host across documents: re-own it and
        // run its adopted reactions too (spec: shadow-including descendants).
        if (el.hostedShadowRoot(self)) |shadow_root| {
            if (old_owner != new_owner and shadow_root._adopted_style_sheets.clear()) {
                // the old cascade can hold their rules until it rebuilds
                if (old_owner._frame) |old_frame| {
                    old_frame._style_manager.sheetModified();
                }
            }
            try self.adoptNodeTree(shadow_root.asNode(), old_owner, new_owner);
        }
    }

    var it = node.childrenIterator();
    while (it.next()) |child| {
        try self.adoptNodeTree(child, old_owner, new_owner);
    }
}

pub fn dupeString(self: *Frame, value: []const u8) ![]const u8 {
    if (String.intern(value)) |v| {
        return v;
    }
    return self.page_arena.dupe(u8, value);
}

// Direct (non-propagating) dispatch of an event. Mirrors WorkerGlobalScope.dispatch
// so worker-compatible APIs can uniformly call `global.dispatch(...)` across both
// Frame and Worker contexts.
pub fn dispatch(
    self: *Frame,
    target: *EventTarget,
    event: *Event,
    comptime opts: EventManager.DispatchDirectOptions,
) !void {
    return self._event_manager.dispatchDirect(target, event, opts);
}

pub fn hasDirectListeners(self: *Frame, target: *EventTarget, typ: []const u8) bool {
    return self._event_manager.hasDirectListeners(target, typ);
}

pub fn dupeSSO(self: *Frame, value: []const u8) !String {
    return String.init(self.page_arena, value, .{ .dupe = true });
}

const RemoveNodeOpts = struct {
    // The parent the child is going to be attached to after it is removed. null
    // if it isn't AND null if the parent is cross-document. Why cross-document?
    // because a remove + add-to-another-document behaves like a distinct remove
    // + add. Where as a remove+add-to-the-same-document behaves more like a
    // "move", e.g. it doesn't require idmap changes. Custom elements do get
    // their disconnectedCallback, but it's queued by the insertion.
    reconnect_to: ?*Node,
    // Set to false when the caller queues its own combined mutation record
    notify_observers: bool = true,
    // The node will be re-inserted right away, the detached must not be observed
    move: bool = false,
};

pub fn removeNode(self: *Frame, parent: *Node, child: *Node, opts: RemoveNodeOpts) void {
    // NodeIterator pre-removing steps must run while the tree is intact.
    if (self._live_node_iterators.first != null) {
        var it: ?*std.DoublyLinkedList.Node = self._live_node_iterators.first;
        while (it) |link| : (it = link.next) {
            const iterator: *DOMNodeIterator = @fieldParentPtr("_iterator_link", link);
            iterator.nodeWillBeRemoved(child);
        }
    }

    // Capture siblings before removing
    const previous_sibling = child.previousSibling();
    const next_sibling = child.nextSibling();

    // Capture child's index before removal for live range updates (DOM spec remove steps 4-7)
    // Like Chrome, a range inside child isn't moved to an internal fragment.
    const child_index_for_ranges: ?u32 = if (self._live_ranges.first != null and isInternalFragment(parent) == false)
        parent.getChildIndex(child)
    else
        null;

    parent.unlink(child);

    const old_root = child.getRootNode(.{});
    const was_connected = rootIsConnected(old_root);
    const old_id_map = idMapForRoot(old_root);

    child._parent = null;
    change.childRemoved(parent, child, previous_sibling, next_sibling, self);

    // deferred: the id maps are only updated further down
    defer if (opts.move == false and self._form_associated.items.len != 0) {
        Element.Html.Custom.formTreeChanged(parent, child, self);
    };

    Element.Html.Select.childRemoved(parent, child);
    Element.Html.Picture.childRemoved(parent, child, next_sibling, self);
    if (parent.is(Element.Html.Style)) |style| {
        style.childrenChanged(self);
    }

    // Update live ranges for removal (DOM spec remove steps 4-7)
    if (child_index_for_ranges) |idx| {
        self.updateRangesForNodeRemoval(parent, child, idx);
    }

    slotting.removalSteps(parent, child, self);

    if (opts.notify_observers and observers.hasMutationObservers(self)) {
        const removed = [_]*Node{child};
        observers.notifyChildListChange(self, parent, &.{}, &removed, previous_sibling, next_sibling);
    }

    if (opts.reconnect_to) |dest| {
        const dest_root = dest.getRootNode(.{});
        if (dest_root == old_root) {
            // Reconnected under the same root: its ids stay registered, but
            // the move can reorder duplicates.
            if (old_id_map) |id_map| {
                id_map.moved(child);
            }
            return;
        }
        if (rootIsConnected(dest_root)) {
            // The node is going to be reconnected to a different root which IS
            // connected, we need to remove it from the old root's idmap.
            if (old_id_map) |id_map| {
                unregisterSubtreeIds(child, id_map);
            }
            // and its sheets from the old root's list. They join the new
            // one's in their Build.connected, when they're in place.
            self.unlistMovedStyleSheets(child, old_root);
            // but it isn't a REAL disconnect (more like a move), so there's
            // nothing else to do. The insertion queues the disconnectedCallback.
            return;
        }
        // The destination is detached: this is a real disconnect.
    }

    if (was_connected == false) {
        // the node wasn't connected, but it could still have lived in a shadow
        // root's id map
        if (old_id_map) |id_map| {
            unregisterSubtreeIds(child, id_map);
        }
        // and because it wasn't disconnected, there's nothing else to do.
        return;
    }

    // Focus goes with the removed subtree. The focused element can be inside a
    // shadow tree hanging off it, which the walk below doesn't descend into,
    // so ask it directly whether it's still in the document.
    if (self.document._active_element) |active| {
        if (active.asNode().isConnected() == false) {
            self.document.setActiveElement(null, self);
        }
    }

    // The child was connected and now it no longer is. We need to "disconnect"
    // it and all of its descendants. For now "disconnect" just means updating
    // the ID map and invoking disconnectedCallback for custom elements
    var shadow_roots: std.ArrayList(*ShadowRoot) = .empty;

    var tw = TreeWalker.Full.Elements.init(child, .{});
    while (tw.next()) |el| {
        if (el.getId()) |id| {
            old_id_map.?.remove(el, id);
        }
        if (el.hostedShadowRoot(self)) |shadow| {
            shadow_roots.append(self.call_arena, shadow) catch |err| {
                log.err(.bug, "shadow.disconnect", .{ .err = err, .type = self._type, .url = self.url });
            };
        }

        Element.Html.Custom.enqueueDisconnectedCallbackOnElement(el, self);
        Element.Html.Custom.enqueueShadowTreeCallbacks(el, .disconnected, self) catch |err| {
            log.warn(.bug, "ce_reactions enqueue fail", .{ .err = err });
        };

        popover.removeFromOpen(el, self);

        _ = Element.Build.call(el, "disconnected", .{ el, self }) catch |err| {
            log.err(.bug, "build.disconnected", .{ .tag = el.getTag(), .err = err, .type = self._type, .url = self.url });
        };

        // `self` is the calling frame — Node.removeChild passes its own — so
        // both the list and the rebuild belong to the element's frame, which is
        // the one holding the sheet in its cascade.
        const sheet_owner = el.ownerFrame(self);
        if (sheet_owner) |owner| {
            owner._style_manager.releaseSlot(el);
        }
        releaseStyleSheet(el, old_root, sheet_owner);
    }
    self.disconnectShadowTrees(&shadow_roots);
}

fn unlistMovedStyleSheets(self: *Frame, subtree: *Node, old_root: *Node) void {
    var tw = TreeWalker.Full.Elements.init(subtree, .{});
    while (tw.next()) |el| {
        const sheet = if (el.is(Element.Html.Style)) |style|
            style._sheet orelse continue
        else if (el.is(Element.Html.Link)) |link|
            link._sheet orelse continue
        else
            continue;
        removeStyleSheet(old_root, sheet);
        sheet.rulesModified(self);
    }
}

fn releaseStyleSheet(el: *Element, root: *Node, sheet_owner: ?*Frame) void {
    if (el.is(Element.Html.Style)) |style| {
        if (style._sheet) |sheet| {
            removeStyleSheet(root, sheet);
            style._sheet = null;
            if (sheet_owner) |owner| {
                owner._style_manager.sheetModified();
            }
        }
    } else if (el.is(Element.Html.Link)) |link| {
        if (link._sheet) |sheet| {
            removeStyleSheet(root, sheet);
            link._sheet = null;
            if (sheet_owner) |owner| {
                owner._style_manager.sheetModified();
            }
        }
    }
}

fn removeStyleSheet(root: *Node, sheet: *CSSStyleSheet) void {
    const sheets = if (root.is(ShadowRoot)) |shadow|
        shadow._style_sheets
    else if (root.is(Document)) |doc|
        doc._style_sheets
    else
        null;
    (sheets orelse return).remove(sheet);
}

// What's in the shadow trees hanging off a removed subtree, which the
// TreeWalker doesn't enter: iframes unload, and <style> and <link> sheets
// leave their shadow root's list.
fn disconnectShadowTrees(self: *Frame, shadow_roots: *std.ArrayList(*ShadowRoot)) void {
    var iframes: std.ArrayList(*Node) = .empty;
    var i: usize = 0;
    while (i < shadow_roots.items.len) : (i += 1) {
        const shadow = shadow_roots.items[i];
        self.adoptedSheetsMoved(shadow);
        var tw = TreeWalker.FullExcludeSelf.Elements.init(shadow.asNode(), .{});
        while (tw.next()) |el| {
            if (el.is(IFrame) != null) {
                iframes.append(self.call_arena, el.asNode()) catch |err| {
                    log.err(.bug, "shadow.disconnect", .{ .err = err, .type = self._type, .url = self.url });
                };
            } else if (el.is(Element.Html.Style) != null or el.is(Element.Html.Link) != null) {
                releaseStyleSheet(el, shadow.asNode(), el.ownerFrame(self));
                if (el.is(Element.Html.Link) != null) {
                    // drops its pending load/error event
                    Element.Html.Link.Build.disconnected(el, self) catch {};
                }
            }
            if (el.hostedShadowRoot(self)) |inner| {
                shadow_roots.append(self.call_arena, inner) catch |err| {
                    log.err(.bug, "shadow.disconnect", .{ .err = err, .type = self._type, .url = self.url });
                };
            }
        }
    }
    // after the walk: unloading runs script
    for (iframes.items) |node| {
        const el = node.as(Element);
        IFrame.Build.disconnected(el, self) catch |err| {
            log.err(.bug, "build.disconnected", .{ .tag = el.getTag(), .err = err, .type = self._type, .url = self.url });
        };
    }
}

// A shadow root's adopted sheets join or leave its document's cascade with its host.
fn adoptedSheetsMoved(self: *Frame, shadow: *ShadowRoot) void {
    if (shadow._adopted_style_sheets.items().len == 0) {
        return;
    }
    if (shadow._host.ownerFrame(self)) |owner| {
        owner._style_manager.sheetModified();
    }
}

// The TreeWalker isn't shadow DOM aware, so this is correctly scoped to direct
// descendants (ids nested under a shadow DOM are owned by that shadow DOM).
fn unregisterSubtreeIds(node: *Node, id_map: *IdMap) void {
    var tw = TreeWalker.Full.Elements.init(node, .{});
    while (tw.next()) |el| {
        if (el.getId()) |id| {
            id_map.remove(el, id);
        }
    }
}

pub fn appendNode(self: *Frame, parent: *Node, child: *Node, opts: InsertNodeOpts) !void {
    return self._insertNodeRelative(false, parent, child, .append, opts);
}

pub fn appendAllChildren(self: *Frame, parent: *Node, target: *Node) !void {
    return self.moveAllChildren(parent, target, null, .records);
}

pub fn insertAllChildrenBefore(self: *Frame, fragment: *Node, parent: *Node, ref_node: *Node) !void {
    return self.moveAllChildren(fragment, parent, ref_node, .records);
}

const MoveChildrenNotify = enum { records, silent_parent };

// Moves every child of `source` into `parent` (before `ref_node`, or
// appended). Per the DOM insert algorithm for fragments, observers get one
// removal record on the source and one addition record on the parent, not
// one record per child. `.silent_parent` suppresses only the parent record
// (replaceChild queues its own combined record); the source record is queued
// regardless — the spec's insert algorithm notes it "intentionally does not
// pay attention to suppressObservers".
pub fn moveAllChildren(self: *Frame, source: *Node, parent: *Node, ref_node: ?*Node, notify_mode: MoveChildrenNotify) !void {
    const notify = observers.hasMutationObservers(self);

    var moved: std.ArrayList(*Node) = .empty;
    const previous_sibling = if (ref_node) |ref| ref.previousSibling() else parent.lastChild();

    // Every child shares source's root, and source itself doesn't move.
    const previous_root = source.getRootNode(.{});

    // Fragment insertion adopts like single-node insertion does. Every child
    // shares source's owner document, so one comparison covers them all.
    const source_owner = source.ownerDocument(self);
    const parent_owner = parent.ownerDocument(self) orelse parent.as(Document);
    const adopting = source_owner != null and source_owner.? != parent_owner;

    var it = source.childrenIterator();
    while (it.next()) |child| {
        try moved.append(self.call_arena, child);
        self.removeNode(source, child, .{
            .reconnect_to = if (adopting) null else parent,
            .notify_observers = false,
        });
        if (adopting) {
            try self.adoptNodeTree(child, source_owner.?, parent_owner);
        }
        if (ref_node) |ref| {
            try self.insertNodeRelative(
                parent,
                child,
                .{ .before = ref },
                .{ .previous_root = previous_root, .adopting_to_new_document = adopting, .notify_observers = false, .run_ready = false },
            );
        } else {
            try self.appendNode(parent, child, .{ .previous_root = previous_root, .adopting_to_new_document = adopting, .notify_observers = false, .run_ready = false });
        }
    }

    if (notify and moved.items.len > 0) {
        observers.notifyChildListChange(self, source, &.{}, moved.items, null, null);
        if (notify_mode == .records) {
            observers.notifyChildListChange(self, parent, moved.items, &.{}, previous_sibling, ref_node);
        }
    }

    // Nodes moved into a not-yet-started script run the script's
    // children-changed steps first (whatwg/html#10188), then each inserted
    // node's own ready work runs, in tree order, with everything in place.
    // Ready work only happens on becoming connected, so a detached
    // destination has none.
    if (parent.isConnected()) {
        if (parent.is(Element.Html.Script)) |script| {
            if (!script._executed) {
                try self.nodeIsReady(false, parent);
            }
        }
        for (moved.items) |child| {
            try self.nodeIsReadySubtree(child);
        }
    }
}

const InsertNodeRelative = union(enum) {
    append,
    after: *Node,
    before: *Node,
};
const InsertNodeOpts = struct {
    // The other half of RemoveNodeOpts.reconnect_to. This is the root (not
    // parent) of the node before it was moved. This is null when the operation
    // isn't part of a "move" (remove+add) but was a new/cloned child.
    previous_root: ?*Node = null,
    adopting_to_new_document: bool = false,
    // Set to false when the caller queues its own combined mutation record
    notify_observers: bool = true,
    // Set to false for multi-node insertions (fragments): the caller runs
    // the ready work itself once every node is in place, so an earlier
    // script observes its later siblings already inserted.
    run_ready: bool = true,
    // The parent's root (parser only, avoids having to look it up)
    parser_root: ?*Node = null,
    // Atomic move (moveBefore): custom elements aren't disconnected/connected
    move: bool = false,
};
pub fn insertNodeRelative(self: *Frame, parent: *Node, child: *Node, relative: InsertNodeRelative, opts: InsertNodeOpts) !void {
    return self._insertNodeRelative(false, parent, child, relative, opts);
}
fn _insertNodeRelative(self: *Frame, comptime from_parser: bool, parent: *Node, child: *Node, relative: InsertNodeRelative, opts: InsertNodeOpts) !void {
    // caller should have made sure this was the case

    lp.assert(child._parent == null, "Frame.insertNodeRelative parent", .{});

    switch (relative) {
        .append => parent.linkLast(child),
        .after => |ref_node| {
            // caller should have made sure this was the case
            lp.assert(ref_node._parent.? == parent, "Frame.insertNodeRelative after", .{ .url = self.url });
            parent.linkAfter(ref_node, child);
        },
        .before => |ref_node| {
            // caller should have made sure this was the case
            lp.assert(ref_node._parent.? == parent, "Frame.insertNodeRelative before", .{ .url = self.url });
            parent.linkBefore(ref_node, child);
        },
    }
    child._parent = parent;
    if (comptime from_parser) {
        change.parserInserted(parent, child, self);
    } else {
        change.childInserted(parent, child, self);
    }

    // deferred: the id maps are only updated further down.
    defer if (self._form_associated.items.len != 0) {
        Element.Html.Custom.formTreeChanged(parent, child, self);
    };

    Element.Html.Select.childInserted(parent, child);
    // The parser's text lands before the style's own ready work parses it.
    if (comptime from_parser == false) {
        if (parent.is(Element.Html.Style)) |style| {
            style.childrenChanged(self);
        }
    }
    if (child.is(Element.Html.Image)) |img| {
        // noop if it didn't actually change
        try img.sourceChanged(self);
    } else if (child.is(Element.Html.Source)) |source| {
        try Element.Html.Picture.sourceInserted(parent, source, self);
        try Element.Html.Media.sourceInserted(parent, self);
    } else if (child.is(Element.Html.Track)) |track| {
        try track.insertedInto(parent, self);
    }

    // Update live ranges for insertion (DOM spec insert step 6).
    // For .before/.after the child was inserted at a specific position;
    // ranges on parent with offsets past that position must be incremented.
    // For .append no range update is needed (spec: "if child is non-null").
    if (self._live_ranges.first != null) {
        switch (relative) {
            .append => {},
            .before, .after => {
                if (parent.getChildIndex(child)) |idx| {
                    self.updateRangesForNodeInsertion(parent, idx);
                }
            },
        }
    }

    if (self.page_group.element_shadow_roots.count() != 0) {
        // html5ever wraps fragment parses in a temporary <html> element that
        // gets unwrapped later; it must not take part in slot assignment.
        const in_fragment_parse = from_parser and self._parse_mode == .fragment;
        const is_fragment_wrapper = in_fragment_parse and child.is(Element.Html.Html) != null;
        if (is_fragment_wrapper == false) {
            slotting.insertionSteps(parent, child, in_fragment_parse, self);
        }
    }

    // The parser path does its own (limited) notification and
    // connected-callback work, then returns.
    if (comptime from_parser) {
        // Main-document parser insertions notify per node: scripts running
        // during parsing can observe the document. Fragment parses
        // (innerHTML et al.) stay silent; Node.setHTML queues one combined
        // "replace all" record instead.
        if (self._parse_mode != .fragment) {
            self.notifyChildInserted(parent, child);
        }

        if (child.is(Element)) |el| {
            const root = opts.parser_root orelse parent.getRootNode(.{});
            if (idMapForRoot(root)) |id_map| {
                if (child.firstChild() == null) {
                    if (el.getId()) |id| {
                        try id_map.add(el, id);
                    }
                } else {
                    // The adoption agency inserts a fresh element holding
                    // children it took out of the tree: their ids come back.
                    var tw = TreeWalker.Full.Elements.init(child, .{});
                    while (tw.next()) |sub| {
                        if (sub.getId()) |id| {
                            try id_map.add(sub, id);
                        }
                    }
                }
                if (rootIsConnected(root)) {
                    css_animations.documentChanged(self);
                    // Build.connected, parser side (JS side is in nodeIsReady).
                    // Called here, not on pop, so void elements get it too.
                    // The document may have no frame (DOMParser).
                    _ = Element.Build.call(el, "connected", .{ el, self }) catch |err| {
                        log.err(.bug, "build.connected", .{ .tag = el.getTag(), .err = err, .type = self._type, .url = self.url });
                    };
                    try Element.Html.Custom.enqueueConnectedCallbackOnElement(true, el, self);
                }
            }
        }
        return;
    }

    const parent_root = parent.getRootNode(.{});
    const parent_is_connected = rootIsConnected(parent_root);
    if (parent_is_connected) {
        if (child.is(Element)) |el| {
            css_animations.elementChanged(self, el);
        }
    }

    // Mutation records queue synchronously at insertion, before any script
    // runs: an inserted script can observe its own record via takeRecords.
    if (opts.notify_observers) {
        self.notifyChildInserted(parent, child);
    }

    // Before any script runs: it can look up what it was inserted with.
    try self.registerInserted(parent_root, parent_is_connected, child, opts);

    // Inserting into a not-yet-started script runs the script's
    // children-changed steps first, then the inserted nodes' own ready work
    // (whatwg/html#10188: the outer script executes before an inner one).
    // Ready work only happens on becoming connected, so a detached parent
    // has none.
    if (opts.run_ready and parent_is_connected) {
        if (parent.is(Element.Html.Script)) |script| {
            if (!script._executed) {
                try self.nodeIsReady(false, parent);
            }
        }

        // nodeIsReady resolves the node's owning frame itself (only for the few node
        // types that have ready work), so pass the incumbent `self`.
        try self.nodeIsReadySubtree(child);
    }
}

// Adds the ids of an inserted node and its descendants to their new scope and,
// if they became connected, enqueues their connectedCallbacks.
fn registerInserted(self: *Frame, parent_root: *Node, parent_is_connected: bool, child: *Node, opts: InsertNodeOpts) !void {
    // nothing to register, and nothing can become connected.
    const new_id_map = idMapForRoot(parent_root) orelse {
        // The destination has no id scope, it's detached and outside of a
        // shadow root. There's nothing left to do.
        return;
    };

    if (!opts.adopting_to_new_document) {
        if (opts.previous_root) |previous_root| {
            if (previous_root == parent_root) {
                // The child already belongs to this scope
                if (parent_is_connected and opts.move == false) {
                    try self.enqueueReconnected(child);
                }
                return;
            }
            if (rootIsConnected(previous_root)) {
                // The child is being moved to a different scope, but was and
                // remains connected. We need to move it (and any children)'s
                // id to the new parent...
                var tw = TreeWalker.Full.Elements.init(child, .{});
                while (tw.next()) |el| {
                    if (el.getId()) |id| {
                        try new_id_map.add(el, id);
                    }
                }
                if (parent_is_connected and opts.move == false) {
                    try self.enqueueReconnected(child);
                }
                return;
            }
            // The child was in a detached tree (removeNode already cleaned a
            // detached-host shadow map, if any): a fresh connect, below.
        }
    }

    // The child was not connected or is being adopted. We need to move the id
    // (of it and its chidlren) and if it is newly becoming connected, invoke
    // connectedCallback.
    const should_invoke_connected = parent_is_connected;

    var tw = TreeWalker.Full.Elements.init(child, .{});
    while (tw.next()) |el| {
        if (el.getId()) |id| {
            try new_id_map.add(el, id);
        }

        if (should_invoke_connected) {
            try Element.Html.Custom.enqueueConnectedCallbackOnElement(false, el, self);
            try Element.Html.Custom.enqueueShadowTreeCallbacks(el, .connected, self);
        }
    }
}

// `child` was moved from one connected parent to another. The callbacks are
// queued in pairs because reactions run per element: a parent gets both of its
// callbacks before its child gets any.
fn enqueueReconnected(self: *Frame, child: *Node) !void {
    if (self.page_group.has_custom_elements == false) {
        return;
    }
    var tw = TreeWalker.Full.Elements.init(child, .{});
    while (tw.next()) |el| {
        try Element.Html.Custom.enqueueReconnectedCallbacksOnElement(el, self);
    }
}

fn notifyChildInserted(self: *Frame, parent: *Node, child: *Node) void {
    if (!observers.hasMutationObservers(self)) {
        return;
    }

    const previous_sibling = child.previousSibling();
    const next_sibling = child.nextSibling();
    const added = [_]*Node{child};
    observers.notifyChildListChange(self, parent, &added, &.{}, previous_sibling, next_sibling);
}

pub fn attributeChange(self: *Frame, element: *Element, name: String, value: String, old_value: ?String) void {
    _ = Element.Build.call(element, "attributeChange", .{ element, name, value, self }) catch |err| {
        log.err(.bug, "build.attributeChange", .{ .tag = element.getTag(), .name = name, .value = value, .err = err, .type = self._type, .url = self.url });
    };

    Element.Html.Custom.enqueueAttributeChangedCallbackOnElement(element, name, old_value, value, null, self);
    if (self._form_associated.items.len != 0) {
        Element.Html.Custom.formAttributeChanged(element, name, self);
    }

    observers.notifyAttributeChange(self, element, name, old_value);
    css_animations.elementChanged(self, element);

    // Handle slot assignment changes
    if (name.eql(comptime .wrap("slot"))) {
        const old = if (old_value) |o| o.str() else "";
        slotting.slotAttributeChanged(element.asNode(), old, value.str(), self);
    } else if (name.eql(comptime .wrap("name"))) {
        if (element.is(Element.Html.Slot)) |slot| {
            const old = if (old_value) |o| o.str() else "";
            slotting.nameAttributeChanged(slot, old, value.str(), self);
        }
    } else if (name.eql(comptime .wrap("popover"))) {
        const old = if (old_value) |o| o.str() else null;
        popover.attributeChanged(element, old, value.str(), self);
    } else if (name.eql(comptime .wrap("style"))) {
        element.noteInlineStyle(value.str(), self);
        self.styleAttributeChanged(element, value.str());
    } else if (name.eql(comptime .wrap("inert"))) {
        self.scheduleFocusFixup() catch |err| {
            log.err(.frame, "scheduleFocusFixup", .{ .err = err, .type = self._type, .url = self.url });
        };
    } else {
        element.eventHandlerAttributeChanged(name.str(), self) catch |err| {
            log.err(.frame, "event handler attribute", .{ .err = err, .type = self._type, .url = self.url });
        };
    }
}

pub fn attributeRemove(self: *Frame, element: *Element, name: String, old_value: String) void {
    _ = Element.Build.call(element, "attributeRemove", .{ element, name, self }) catch |err| {
        log.err(.bug, "build.attributeRemove", .{ .tag = element.getTag(), .name = name, .err = err, .type = self._type, .url = self.url });
    };

    Element.Html.Custom.enqueueAttributeChangedCallbackOnElement(element, name, old_value, null, null, self);
    if (self._form_associated.items.len != 0) {
        Element.Html.Custom.formAttributeChanged(element, name, self);
    }

    observers.notifyAttributeChange(self, element, name, old_value);
    css_animations.elementChanged(self, element);

    // Handle slot assignment changes
    if (name.eql(comptime .wrap("slot"))) {
        slotting.slotAttributeChanged(element.asNode(), old_value.str(), "", self);
    } else if (name.eql(comptime .wrap("name"))) {
        if (element.is(Element.Html.Slot)) |slot| {
            slotting.nameAttributeChanged(slot, old_value.str(), "", self);
        }
    } else if (name.eql(comptime .wrap("popover"))) {
        popover.attributeChanged(element, old_value.str(), null, self);
    } else if (name.eql(comptime .wrap("style"))) {
        self.styleAttributeChanged(element, null);
    } else {
        element.eventHandlerAttributeChanged(name.str(), self) catch |err| {
            log.err(.frame, "event handler attribute", .{ .err = err, .type = self._type, .url = self.url });
        };
    }
}

fn styleAttributeChanged(self: *Frame, element: *Element, value: ?[]const u8) void {
    const style = element.existingStyle(self) orelse return;
    style.asCSSStyleDeclaration().styleAttributeChanged(value, self) catch |err| {
        log.err(.frame, "style attribute reparse", .{ .err = err, .type = self._type, .url = self.url });
    };
}

pub fn signalSlotChange(self: *Frame, slot: *Element.Html.Slot) void {
    self._slots_pending_slotchange.put(self.page_arena, slot, {}) catch |err| {
        log.err(.frame, "signalSlotChange.put", .{ .err = err, .type = self._type, .url = self.url });
        return;
    };
    observers.scheduleMutationDelivery(self) catch |err| {
        log.err(.frame, "signalSlotChange.schedule", .{ .err = err, .type = self._type, .url = self.url });
    };
}

pub fn getCustomizedBuiltInDefinition(self: *Frame, element: *Element) ?*CustomElementDefinition {
    if (!element._flags.customized_builtin) {
        return null;
    }
    return self._customized_builtin_definitions.get(element);
}

pub fn setCustomizedBuiltInDefinition(self: *Frame, element: *Element, definition: *CustomElementDefinition) !void {
    try self._customized_builtin_definitions.put(self.page_arena, element, definition);
    element._flags.customized_builtin = true;
}

// --- Live range update methods (DOM spec §4.2.3, §4.2.4, §4.7, §4.8) ---

/// Update all live ranges after a replaceData mutation on a CharacterData node.
/// Per DOM spec: insertData = replaceData(offset, 0, data),
///               deleteData = replaceData(offset, count, "").
/// All parameters are in UTF-16 code unit offsets.
pub fn updateRangesForCharacterDataReplace(self: *Frame, target: *Node, offset: u32, count: u32, data_len: u32) void {
    var it: ?*std.DoublyLinkedList.Node = self._live_ranges.first;
    while (it) |link| : (it = link.next) {
        const ar: *AbstractRange = @fieldParentPtr("_range_link", link);
        ar.updateForCharacterDataReplace(target, offset, count, data_len);
    }
}

/// Update all live ranges after a splitText operation.
/// Steps 7b-7e of the DOM spec splitText algorithm.
/// Steps 7d-7e complement (not overlap) updateRangesForNodeInsertion:
/// the insert update handles offsets > child_index, while 7d/7e handle
/// offsets == node_index+1 (these are equal values but with > vs == checks).
pub fn updateRangesForSplitText(self: *Frame, target: *Node, new_node: *Node, offset: u32, parent: *Node, node_index: u32) void {
    var it: ?*std.DoublyLinkedList.Node = self._live_ranges.first;
    while (it) |link| : (it = link.next) {
        const ar: *AbstractRange = @fieldParentPtr("_range_link", link);
        ar.updateForSplitText(target, new_node, offset, parent, node_index);
    }
}

/// Update all live ranges after a node insertion.
/// Per DOM spec insert algorithm step 6: only applies when inserting before a
/// non-null reference node.
fn updateRangesForNodeInsertion(self: *Frame, parent: *Node, child_index: u32) void {
    var it: ?*std.DoublyLinkedList.Node = self._live_ranges.first;
    while (it) |link| : (it = link.next) {
        const ar: *AbstractRange = @fieldParentPtr("_range_link", link);
        ar.updateForNodeInsertion(parent, child_index);
    }
}

fn isInternalFragment(node: *Node) bool {
    const fragment = node.is(Node.DocumentFragment) orelse return false;
    return fragment._internal;
}

/// Update all live ranges after a node removal.
/// Per DOM spec remove algorithm steps 4-7.
fn updateRangesForNodeRemoval(self: *Frame, parent: *Node, child: *Node, child_index: u32) void {
    var it: ?*std.DoublyLinkedList.Node = self._live_ranges.first;
    while (it) |link| : (it = link.next) {
        const ar: *AbstractRange = @fieldParentPtr("_range_link", link);
        ar.updateForNodeRemoval(parent, child, child_index);
    }
}

// Runs the "ready" work for an inserted node and, when it's an element with
// children, for its descendants in tree order: appending a subtree
// containing scripts must execute them all, after the whole insertion.
pub fn nodeIsReadySubtree(self: *Frame, node: *Node) !void {
    if (node._type != .element) {
        return self.nodeIsReady(false, node);
    }
    if (node.firstChild() == null and node.as(Element).hostedShadowRoot(self) == null) {
        return self.nodeIsReady(false, node);
    }

    // Scripts can mutate the tree. Safe to do this since nodeIsReady re-checks
    // connectivity.
    var elements: std.ArrayList(*Node) = .empty;
    // TreeWalker doesn't enter shadow trees, so each gets a walker of its own,
    // run when its host is reached: a host's shadow tree comes before its
    // children.
    var walkers: std.ArrayList(TreeWalker.Full.Elements) = .empty;
    try walkers.append(self.call_arena, .init(node, .{}));
    while (walkers.items.len > 0) {
        const in_shadow = walkers.items.len > 1;
        const el = walkers.items[walkers.items.len - 1].next() orelse {
            _ = walkers.pop();
            continue;
        };
        const has_ready = if (in_shadow) hasShadowReadyWork(el) else hasReadyWork(el.asNode());
        if (has_ready) {
            try elements.append(self.call_arena, el.asNode());
        }
        if (el.hostedShadowRoot(self)) |shadow| {
            self.adoptedSheetsMoved(shadow);
            try walkers.append(self.call_arena, .init(shadow.asNode(), .{}));
        }
    }
    for (elements.items) |el| {
        try self.nodeIsReady(false, el);
    }
}

// Most inserted nodes have no ready work, so we can skip them early and avoid
// some of the insered code (e.g. isConnected).
fn hasReadyWork(node: *Node) bool {
    const el = node.is(Element) orelse return false;
    return switch (el.getTag()) {
        // base, dialog: their Build.connected
        .script, .iframe, .meta, .link, .style, .base, .dialog => true,
        else => false,
    };
}

// A <meta> or <base> has no effect in a shadow tree.
fn hasShadowReadyWork(el: *Element) bool {
    return switch (el.getTag()) {
        .script, .iframe, .link, .style, .dialog => true,
        else => false,
    };
}

fn nodeIsReady(self: *Frame, comptime from_parser: bool, node: *Node) !void {
    if ((comptime from_parser) and self._parse_mode == .fragment) {
        if (self._fragment_scripts_runnable == false) {
            // We don't execute scripts added via innerHTML = '<script...'. Mark
            // them "already started" so they stay inert even after the parsed
            // nodes are inserted into a connected document.
            if (node.is(Element.Html.Script)) |script| {
                script._executed = true;
            }
        }
        return;
    }
    // A node's "ready" work (running a <script>, loading an <iframe> / <link> /
    // <style>) must happen in the frame that owns the node's document — not
    // necessarily `self`. When an async callback (e.g. a postMessage listener)
    // running in frame A appends a node to frame B's document, `self` is the
    // incumbent frame A, but the script's base URL and execution realm must come
    // from B (its node document). Resolving that owner frame is a parent-chain
    // walk, so we only do it once we've matched a node type that has ready work
    // (the common text/element insertion does nothing here). The parser inserts
    // into its own document, so from_parser always uses `self`.
    // Scripts, iframes, links and styles activate on becoming connected;
    // appending them to a detached parent does nothing (they run/load later
    // if the subtree gets inserted into the document).
    if (hasReadyWork(node) == false) {
        return;
    }
    if (comptime from_parser) {
        if (node.getDocument(self)._frame == null) {
            return;
        }
    } else if (!node.isConnected()) {
        return;
    }

    // Build.connected, JS side. The parser calls it in _insertNodeRelative.
    if (comptime from_parser == false) {
        if (node.is(Element)) |el| {
            _ = Element.Build.call(el, "connected", .{ el, self }) catch |err| {
                log.err(.bug, "build.connected", .{ .tag = el.getTag(), .err = err, .type = self._type, .url = self.url });
            };
        }
    }

    if (node.is(Element.Html.Script)) |script| {
        if ((comptime from_parser == false) and script._src == null) {
            // Script was added via JavaScript without a src attribute.
            // Only skip if it has no inline content either — scripts with
            // textContent/text should still execute per spec.
            if (node.firstChild() == null) {
                return;
            }
        }

        const frame = if (comptime from_parser) self else (node.ownerFrame(self) orelse return);
        frame.scriptAddedCallback(from_parser, script) catch |err| {
            log.debug(.frame, "frame.nodeIsReady", .{ .err = err, .element = "script", .type = frame._type, .url = frame.url });
            return err;
        };
    } else if (node.is(IFrame)) |iframe| {
        const frame = if (comptime from_parser) self else (node.ownerFrame(self) orelse return);
        frame.iframeAddedCallback(iframe) catch |err| {
            log.debug(.frame, "frame.nodeIsReady", .{ .err = err, .element = "iframe", .type = frame._type, .url = frame.url });
            return err;
        };
    } else if (node.is(Element.Html.Meta)) |meta| {
        const frame = if (comptime from_parser) self else (node.ownerFrame(self) orelse return);
        meta.processRefresh(frame) catch |err| {
            log.debug(.frame, "frame.nodeIsReady", .{ .err = err, .element = "meta", .type = frame._type, .url = frame.url });
            return err;
        };
    } else if (node.is(Element.Html.Link)) |link| {
        const frame = if (comptime from_parser) self else (node.ownerFrame(self) orelse return);
        link.linkAddedCallback(frame) catch |err| {
            log.debug(.frame, "frame.nodeIsReady", .{ .err = err, .element = "link", .type = frame._type });
            return error.LinkLoadError;
        };
    } else if (node.is(Element.Html.Style)) |style| {
        const frame = if (comptime from_parser) self else (node.ownerFrame(self) orelse return);
        style.styleAddedCallback(frame) catch |err| {
            log.debug(.frame, "frame.nodeIsReady", .{ .err = err, .element = "style", .type = frame._type });
            return error.StyleLoadError;
        };
    }
}

const ParseState = union(enum) {
    pre,
    complete,
    text,
    // image, raw and raw_done used to buffer the data, but we didn't use it.
    // It could be re-introduced later.
    image,
    raw,
    raw_done,
    err: anyerror,
    html: struct {
        xml: bool = false,
    },
    download: Download,

    fn deinit(self: *ParseState, _: *Frame) void {
        switch (self.*) {
            .download => |*download| {
                download.cancel();
                self.* = .complete;
            },
            else => {},
        }
    }
};

const LoadState = enum {
    // waiting for the main HTML
    waiting,

    // the main HTML is being parsed (or downloaded)
    parsing,

    // the main HTML has been parsed; deferred and module scripts may still be
    // pending. Corresponds to readyState "interactive"
    interactive,

    // the main HTML has been parsed and the JavaScript (including deferred
    // scripts) have been loaded. Corresponds to the DOMContentLoaded event
    load,

    // the frame has been loaded and all async scripts (if any) are done
    // Corresponds to the load event
    complete,
};

const IdleNotification = union(enum) {
    // hasn't started yet.
    init,

    // timestamp where the state was first triggered. If the state stays
    // true (e.g. 0 network activity for NetworkIdle, or <= 2 for NetworkAlmostIdle)
    // for 500ms, it'll send the notification and transition to .done. If
    // the state doesn't stay true, it'll revert to .init.
    triggered: u64,

    // notification sent - should never be reset
    done,

    // Returns `true` if we should send a notification. Only returns true if it
    // was previously triggered 500+ milliseconds ago.
    // active == true when the condition for the notification is true
    // active == false when the condition for the notification is false
    pub fn check(self: *IdleNotification, active: bool) bool {
        if (active) {
            switch (self.*) {
                .done => {
                    // Notification was already sent.
                },
                .init => {
                    // This is the first time the condition was triggered (or
                    // the first time after being un-triggered). Record the time
                    // so that if the condition holds for long enough, we can
                    // send a notification.
                    self.* = .{ .triggered = lp.datetime.milliTimestamp(.boot) };
                },
                .triggered => |ms| {
                    // The condition was already triggered and was triggered
                    // again. When this condition holds for 500+ms, we'll send
                    // a notification.
                    if (lp.datetime.milliTimestamp(.boot) - ms >= 500) {
                        // This is the only place in this function where we can
                        // return true. The only place where we can tell our caller
                        // "send the notification!".
                        self.* = .done;
                        return true;
                    }
                    // the state hasn't held for 500ms.
                },
            }
        } else {
            switch (self.*) {
                .done => {
                    // The condition became false, but we already sent the notification
                    // There's nothing we can do, it stays .done. We never re-send
                    // a notification or "undo" a sent notification (not that we can).
                },
                .init => {
                    // The condition remains false
                },
                .triggered => {
                    // The condition _had_ been true, and we were waiting (500ms)
                    // for it to hold, but it hasn't. So we go back to waiting.
                    self.* = .init;
                },
            }
        }

        // See above for the only case where we ever return true. All other
        // paths go here. This means "don't send the notification". Maybe
        // because it's already been sent, maybe because active is false, or
        // maybe because the condition hasn't held long enough.
        return false;
    }
};

const NavigateReason = enum {
    anchor,
    address_bar,
    form,
    script,
    history,
    navigation,
    initialFrameNavigation,
};

pub const NavigateOpts = struct {
    cdp_id: ?i64 = null,
    reason: NavigateReason = .address_bar,
    method: HttpClient.Method = .GET,
    body: ?[]const u8 = null,
    header: ?[:0]const u8 = null,
    // Set by scheduleNavigationWithArena from the originating frame's URL so
    // anchor click / form submit / location.href navigations carry a Referer.
    // null on Page.reload and on a CDP Page.navigate without `referrer` —
    // matches Chrome.
    referer: ?[]const u8 = null,
    // The policy that produced `referer`, so redirect hops can recompute the
    // header. null leaves the Referer untouched across redirects.
    referrer_policy: ?referrer.Policy = null,
    // The "site for cookies" of the document that initiated a top-level
    // navigation, used when computing SameSite. Distinct from `referer`
    // because a Referrer-Policy can suppress the Referer header without
    // affecting SameSite (which always considers the real initiator). null
    // leaves it to the navigated frame's owner: its own site for a top-level
    // navigation (browser-initiated, treated as same-site), its ancestor
    // chain's for a subframe.
    initiator_url: ?Cookie.SiteForCookies = null,
    initiator_origin: ?[]const u8 = null,
    force: bool = false,
    kind: NavigationKind = .{ .push = null },
    // For the navigate event, read by scheduleNavigation only.
    source_element: ?*Element = null,
    form_data: ?*FormData = null,
    user_initiated: bool = false,
};

pub const NavigatedOpts = struct {
    cdp_id: ?i64 = null,
    reason: NavigateReason = .address_bar,
    method: HttpClient.Method = .GET,
    // Retained on the frame's arena so Page.reload can replay the prior
    // navigation's HTTP method — matches Chrome's F5 behavior on POST pages.
    body: ?[]const u8 = null,
    header: ?[:0]const u8 = null,
    // Replayed with the method: the reload of a POST page sends the same Origin,
    // which the policy can hide.
    initiator_origin: ?[]const u8 = null,
    referrer_policy: ?referrer.Policy = null,

    // The initiator_origin for a reload, null when it doesn't replay a POST.
    pub fn reloadInitiatorOrigin(self: *const NavigatedOpts) ?[]const u8 {
        return switch (self.method) {
            .GET, .HEAD => null,
            else => self.initiator_origin,
        };
    }
};

const NavigationType = enum {
    form,
    script,
    anchor,
    iframe,
};

const Navigation = union(NavigationType) {
    form: *Frame,
    script: ?*Frame,
    anchor: *Frame,
    iframe: *IFrame,
};

pub const QueuedNavigation = struct {
    arena: *lp.Arena,
    url: [:0]const u8,
    opts: NavigateOpts,
    is_about_something: bool, // about:blank or about:srcdoc
    navigation_type: NavigationType,
    // The work that queued it: the navigation runs under it.
    task: ?JS.Attribution.Tag,
    settle_hold: JS.Attribution.Hold = .{},

    // Lives in its own arena, so this frees it.
    pub fn release(self: *QueuedNavigation) void {
        self.settle_hold.release();
        self.arena.release();
    }
};

const TargetFrame = union(enum) {
    frame: *Frame,
    blank,
};

/// Resolves a target attribute value (e.g., "_self", "_parent", "_top", or frame name)
/// to the Frame to navigate.
/// Note: Callers should handle empty target separately (for owner document resolution).
pub fn resolveTargetFrame(self: *Frame, target_name: []const u8) TargetFrame {
    if (std.ascii.eqlIgnoreCase(target_name, "_self")) {
        return .{ .frame = self };
    }

    if (std.ascii.eqlIgnoreCase(target_name, "_blank")) {
        return .blank;
    }

    if (std.ascii.eqlIgnoreCase(target_name, "_parent")) {
        return .{ .frame = self.parent orelse self };
    }

    if (std.ascii.eqlIgnoreCase(target_name, "_top")) {
        var frame = self;
        while (frame.parent) |f| {
            frame = f;
        }
        return .{ .frame = frame };
    }

    // Named frame lookup: search current frame's descendants first, then from root
    // This follows the HTML spec's "implementation-defined" search order.
    if (findFrameByName(self, target_name)) |f| {
        return .{ .frame = f };
    }

    // If not found in descendants, search from root (catches siblings and ancestors' descendants)
    var root = self;
    while (root.parent) |f| {
        root = f;
    }
    if (root != self) {
        if (findFrameByName(root, target_name)) |f| {
            return .{ .frame = f };
        }
    }

    // If no frame found with that name, navigate in current frame
    // (this matches browser behavior - unknown targets act like _self)
    return .{ .frame = self };
}

/// The target of a link or form in this frame's document: its own, else the
/// first <base target>'s.
/// https://html.spec.whatwg.org/#get-an-element's-target
pub fn elementTarget(self: *Frame, element: *Element) ?[]const u8 {
    if (element.getAttributeInterned("target")) |target| {
        if (target.len != 0) {
            // Chrome treats an empty target as absent (not per spec as far as I can tell)
            return target;
        }
    }
    const base_element = (self.document.querySelector(comptime .wrap("base[target]"), self) catch return null) orelse return null;
    return base_element.getAttributeInterned("target");
}

/// Per spec the opener is withheld unless the element has rel=opener.
pub fn openBlankTarget(self: *Frame, element: *Element, url: []const u8) !*Frame {
    return self.openPopup(.{
        .url = url,
        .name = "",
        .opener = if (hasRelToken(element, "opener")) self.window else null,
    });
}

fn hasRelToken(element: *Element, token: []const u8) bool {
    const rel = element.getAttributeInterned("rel") orelse return false;
    var it = std.mem.tokenizeAny(u8, rel, &std.ascii.whitespace);
    while (it.next()) |t| {
        if (std.ascii.eqlIgnoreCase(t, token)) {
            return true;
        }
    }
    return false;
}

fn findFrameByName(frame: *Frame, name: []const u8) ?*Frame {
    for (frame.child_frames.items) |f| {
        if (f.iframe) |iframe| {
            if (iframe.asNode().isConnected()) {
                const frame_name = iframe.asElement().getName() orelse "";
                if (std.mem.eql(u8, frame_name, name)) {
                    return f;
                }
            }
        }
        // Recursively search child frames
        if (findFrameByName(f, name)) |found| {
            return found;
        }
    }
    return null;
}

const SubmitFormOpts = struct {
    fire_event: bool = true,
    // Submitted by a trusted (user) event.
    user_initiated: bool = false,
};
pub fn submitForm(self: *Frame, submitter_: ?*Element, form_: ?*Element.Html.Form, submit_opts: SubmitFormOpts) !void {
    const form = form_ orelse return;

    if (form.asNode().isConnected() == false) {
        // "If form cannot navigate, then return": a disconnected form can't,
        // whether submitted interactively or by form.submit().
        return;
    }

    // see the `_constructing_entry_list` field documentation
    if (form._constructing_entry_list) {
        return;
    }

    const form_element = form.asElement();

    const submit_button: ?*Element = blk: {
        const s = submitter_ orelse break :blk null;
        break :blk if (Element.Html.Form.isSubmitButton(s)) s else null;
    };

    const target_name_: ?[]const u8 = blk: {
        if (submit_button) |s| {
            if (s.getAttributeSafe(comptime .wrap("formtarget"))) |ft| {
                break :blk ft;
            }
        }
        const owner = form_element.ownerFrame(self) orelse return;
        break :blk owner.elementTarget(form_element);
    };

    const target: TargetFrame = blk: {
        const target_name = target_name_ orelse {
            break :blk .{ .frame = form_element.ownerFrame(self) orelse return };
        };
        break :blk self.resolveTargetFrame(target_name);
    };

    if (target == .frame and target.frame.canScheduleNavigation(.form) == false) {
        return;
    }

    if (submit_opts.fire_event) {
        // Prevent a submit on the form from firing while we're submit the form.
        // This is both spec-correct AND prevents infinite recursion.
        if (form._firing_submission_events) {
            return;
        }
        form._firing_submission_events = true;
        defer form._firing_submission_events = false;

        // Per the HTML "submit a form element" algorithm: unless the form (or the
        // submitter, via formnovalidate) is in the no-validate state, interactively
        // validate the form's constraints and abort submission if it fails.
        // checkValidity() fires the `invalid` events on the offending controls.
        // https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#concept-form-submit
        const skip_validation = form.getNoValidate() or blk: {
            const s = submit_button orelse break :blk false;
            if (s.is(Element.Html.Form.Input)) |input| break :blk input.getFormNoValidate();
            if (s.is(Element.Html.Form.Button)) |button| break :blk button.getFormNoValidate();
            break :blk false;
        };
        if (!skip_validation and !try form.checkValidity(self)) {
            return;
        }

        // Per HTML spec "submit a form element" algorithm: SubmitEvent.submitter
        // must be null when the submitter is the form itself, which is what
        // Form.requestSubmit() passes when called with no submitter argument.
        // https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#concept-form-submit
        const submitter_html: ?*HtmlElement = blk: {
            const s = submitter_ orelse break :blk null;
            if (s == form_element) break :blk null;
            break :blk s.is(HtmlElement);
        };
        const submit_event = (try SubmitEvent.initTrusted(comptime .wrap("submit"), .{ .bubbles = true, .cancelable = true, .submitter = submitter_html }, self)).asEvent();
        if (try self._event_manager.dispatchCancelable(form_element.asEventTarget(), submit_event)) {
            return;
        }
    }

    // Resolved before the entry list is built: a hidden `_charset_` field
    // takes the submission encoding's name as its value.
    const charset: []const u8 = blk: {
        if (form_element.getAttributeSafe(.wrap("accept-charset"))) |ac| {
            // Normalize to canonical encoding name
            const info = h5e.encoding_for_label(ac.ptr, ac.len);
            if (info.isValid()) {
                break :blk info.name();
            }
        }
        break :blk self.charset;
    };

    const form_data = try FormData.initWithCharset(form, submitter_, charset, &self.js.execution);
    form_data.acquireRef();
    defer form_data.releaseRef(self.page_group);

    // Per HTML spec form-submission algorithm, when the submitter is a submit
    // button, its formaction/formmethod/formenctype attributes override the
    // form's corresponding attributes (matching how formtarget is honored above).
    // https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#concept-form-submit
    const enctype_attr = blk: {
        if (submit_button) |s| {
            if (s.getAttributeSafe(comptime .wrap("formenctype"))) |fe| break :blk fe;
        }
        break :blk form_element.getAttributeSafe(comptime .wrap("enctype"));
    };
    const method_attr: ?[]const u8 = blk: {
        if (submit_button) |s| {
            if (s.getAttributeSafe(comptime .wrap("formmethod"))) |fm| break :blk fm;
        }
        break :blk form_element.getAttributeInterned("method");
    };
    const method = Element.Html.Form.normalizeMethod(method_attr, "get");

    // Per the HTML form-submission algorithm, the dialog method closes the
    // form's nearest ancestor dialog with the submitter's value and performs no
    // navigation. Falling through here would submit the form as a GET, which
    // both reloads the page and leaves the dialog open forever.
    // https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#form-submission-algorithm
    if (std.mem.eql(u8, method, "dialog")) {
        // The submitter's optional value: its value attribute, else null. A
        // null result leaves the dialog's returnValue untouched.
        const result: ?[]const u8 = if (submit_button) |s| s.getAttributeSafe(comptime .wrap("value")) else null;

        var ancestor: ?*Element = form_element;
        while (ancestor) |el| : (ancestor = el.parentElement()) {
            const dialog = el.is(Element.Html.Dialog) orelse continue;
            try dialog.close(result, self);
            break;
        }
        return;
    }

    const is_post = std.mem.eql(u8, method, "post");

    // The form's document starts the navigation, which isn't the calling one
    // when a script submits a form of another same-origin window.
    const form_frame = form_element.ownerFrame(self) orelse return;

    const arena = try self._session.getArena("submitForm");
    errdefer arena.release();

    var boundary_buf: [36]u8 = undefined;
    // GET ignores enctype per HTML spec; only resolve the union for POST.
    const encoding: FormData.EncType = blk: {
        if (!is_post) break :blk .urlencode;
        const canonical = Element.Html.Form.normalizeEnctype(enctype_attr, "application/x-www-form-urlencoded");
        if (std.mem.eql(u8, canonical, "multipart/form-data")) {
            @import("../id.zig").uuidv4(&boundary_buf);
            break :blk .{ .formdata = &boundary_buf };
        }
        if (std.mem.eql(u8, canonical, "text/plain")) {
            break :blk .plaintext;
        }
        break :blk .urlencode;
    };

    var buf = std.Io.Writer.Allocating.init(arena.allocator());
    try form_data.write(arena.allocator(), .{ .encoding = encoding, .charset = charset }, &buf.writer);

    var action: []const u8 = blk: {
        if (submit_button) |s| {
            if (s.getAttributeSafe(comptime .wrap("formaction"))) |fa| break :blk fa;
        }
        break :blk form_element.getAttributeInterned("action") orelse "";
    };
    if (action.len == 0) {
        // An empty action is the form document's URL, fragment included.
        action = form_element.asNode().getDocument(self).getURL(self);
    }

    var opts = NavigateOpts{
        .reason = .form,
        .kind = .{ .push = null },
        .source_element = submitter_ orelse form_element,
        .user_initiated = submit_opts.user_initiated,
    };
    if (is_post) {
        opts.form_data = form_data;
        opts.method = .POST;
        opts.body = buf.written();
        opts.header = switch (encoding) {
            .urlencode => "Content-Type: application/x-www-form-urlencoded",
            .formdata => |b| try arena.allocator().printSentinel("Content-Type: multipart/form-data; boundary={s}", .{b}, 0),
            // Per WHATWG HTML §4.10.21.6, text/plain submissions include the form's
            // resolved encoding (accept-charset or document charset).
            .plaintext => try arena.allocator().printSentinel("Content-Type: text/plain; charset={s}", .{charset}, 0),
        };
    } else if (URL.isJavascriptUrl(action) == false) {
        // A javascript: action is navigated to as is, without the entries.
        action = try URL.setQuery(arena.allocator(), action, buf.written());
    }

    // Opened only once the submission goes ahead, so an aborted one leaves
    // no stray window.
    const target_frame = switch (target) {
        .frame => |f| f,
        .blank => try form_frame.openBlankTarget(form_element, ""),
    };
    return form_frame.scheduleNavigationWithArena(arena, action, opts, .{ .form = target_frame });
}

const testing = @import("../testing.zig");

test "WebApi: Frame" {
    testing.silenceLog(&.{.http});
    try testing.htmlRunner("page", .{});
}

test "WebApi: Frames" {
    testing.expectLog(&.{ .page_error, .page_error, .page_error, .page_error });
    try testing.htmlRunner("frames", .{});
}

test "WebApi: Frames with iframe loading off" {
    testing.silenceLog(&.{ .frame, .disabled });
    try testing.htmlRunner("frames/loading_off", .{ .load_resources = .{ .worker = true, .iframe = false } });
}

test "WebApi: Frame Blob" {
    testing.silenceLog(&.{ .frame, .browser, .js });
    try testing.htmlRunner("frames/blob", .{});
}

test "WebApi: Integration" {
    try testing.htmlRunner("integration", .{});
}

test "WebApi: inject_script" {
    try testing.htmlRunner("inject_script.html", .{
        .inject_script = "window.__injected = true; window.__injectValue = 42;",
    });
}

test "Page: isSameOrigin" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var frame: Frame = undefined;

    frame.origin = null;
    try testing.expectEqual(false, frame.isSameOrigin("https://origin.com/"));

    frame.origin = try URL.getOrigin(allocator, "https://origin.com/foo/bar") orelse unreachable;
    try testing.expectEqual(true, frame.isSameOrigin("https://origin.com/foo/bar")); // exact same
    try testing.expectEqual(true, frame.isSameOrigin("https://origin.com/bar/bar")); // path differ
    try testing.expectEqual(true, frame.isSameOrigin("https://origin.com/")); // path differ
    try testing.expectEqual(true, frame.isSameOrigin("https://origin.com")); // no path
    try testing.expectEqual(true, frame.isSameOrigin("https://origin.com/foo?q=1"));
    try testing.expectEqual(true, frame.isSameOrigin("https://origin.com/foo#hash"));
    try testing.expectEqual(true, frame.isSameOrigin("https://origin.com/foo?q=1#hash"));
    try testing.expectEqual(true, frame.isSameOrigin("https://foo:bar@origin.com"));
    try testing.expectEqual(true, frame.isSameOrigin("https://origin.com:443/foo"));

    try testing.expectEqual(false, frame.isSameOrigin("http://origin.com/")); // another proto
    try testing.expectEqual(false, frame.isSameOrigin("https://origin.com:123/")); // another port
    try testing.expectEqual(false, frame.isSameOrigin("https://sub.origin.com/")); // another subdomain
    try testing.expectEqual(false, frame.isSameOrigin("https://target.com/")); // different domain
    try testing.expectEqual(false, frame.isSameOrigin("https://origin.com.target.com/")); // different domain
    try testing.expectEqual(false, frame.isSameOrigin("https://target.com/@origin.com"));

    frame.origin = try URL.getOrigin(allocator, "https://origin.com:8443/foo") orelse unreachable;
    try testing.expectEqual(true, frame.isSameOrigin("https://origin.com:8443/bar"));
    try testing.expectEqual(false, frame.isSameOrigin("https://origin.com/bar")); // missing port
    try testing.expectEqual(false, frame.isSameOrigin("https://origin.com:9999/bar")); // wrong port

    try testing.expectEqual(false, frame.isSameOrigin(""));
    try testing.expectEqual(false, frame.isSameOrigin("not-a-url"));
    try testing.expectEqual(false, frame.isSameOrigin("//origin.com/foo"));
}

test "Frame: isSecureContext" {
    var top: Frame = undefined;
    top.parent = null;
    var child: Frame = undefined;
    child.parent = &top;
    child.url = "about:blank";
    child.origin = null;

    top.url = "https://origin.com/";
    top.origin = "https://origin.com";
    try testing.expectEqual(true, top.isSecureContext());

    child.origin = "http://127.0.0.1:9582";
    try testing.expectEqual(true, child.isSecureContext());
    child.origin = "http://sub.localhost";
    try testing.expectEqual(true, child.isSecureContext());
    child.origin = "http://origin.com";
    try testing.expectEqual(false, child.isSecureContext());

    // no origin: about:blank/srcdoc with nothing to inherit, file: or opaque
    child.origin = null;
    try testing.expectEqual(true, child.isSecureContext());
    child.url = "about:srcdoc";
    try testing.expectEqual(true, child.isSecureContext());
    child.url = "file:///tmp/index.html";
    try testing.expectEqual(true, child.isSecureContext());
    child.url = "data:text/html,hello";
    try testing.expectEqual(false, child.isSecureContext());

    // a trustworthy frame inside an untrustworthy one isn't a secure context
    top.url = "http://origin.com/";
    top.origin = "http://origin.com";
    child.url = "https://origin.com/";
    child.origin = "https://origin.com";
    try testing.expectEqual(false, top.isSecureContext());
    try testing.expectEqual(false, child.isSecureContext());
}

test "Frame: superseded documents omit DOMContentLoaded and load" {
    const cases = [_]struct { trigger: []const u8, expected: []const u8 }{
        .{ .trigger = "location.assign('/next');", .expected = "complete" },
        .{
            .trigger = "document.addEventListener('readystatechange', () => { if (document.readyState === 'interactive') location.assign('/next'); });",
            .expected = "interactive|complete",
        },
        .{
            .trigger = "document.addEventListener('DOMContentLoaded', () => location.assign('/next'));",
            .expected = "interactive|dcl|complete",
        },
        .{
            .trigger = "document.addEventListener('readystatechange', () => { if (document.readyState === 'complete') location.assign('/next'); });",
            .expected = "interactive|dcl|complete",
        },
        .{ .trigger = "location.hash = 'section';", .expected = "interactive|dcl|complete|load" },
        .{ .trigger = "history.replaceState({}, '', '?same-document=1');", .expected = "interactive|dcl|complete|load" },
    };
    for (cases) |case| {
        const page = try testing.pageTest("hi.html", .{});
        defer page.close();
        const frame = page.frame().?;
        var ls: JS.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        try ls.local.eval(
            \\globalThis.events = [];
            \\document.addEventListener('readystatechange', () => events.push(document.readyState));
            \\document.addEventListener('DOMContentLoaded', () => events.push('dcl'));
            \\window.addEventListener('load', () => events.push('load'));
        , null);
        frame._load_state = .parsing;
        frame.document._ready_state = .loading;
        try ls.local.eval(case.trigger, null);
        frame.documentIsComplete();
        const events = try ls.local.exec("events.join('|')", null);
        try testing.expectEqual(case.expected, try events.toStringSlice());
    }
}

test "Frame: pending or discarded replacements do not resume old load events" {
    for ([_]bool{ false, true }) |discard_replacement| {
        const page = try testing.pageTest("hi.html", .{});
        defer page.close();
        const frame = page.frame().?;
        var ls: JS.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        try ls.local.eval(
            \\globalThis.events = [];
            \\document.addEventListener('readystatechange', () => events.push(document.readyState));
            \\document.addEventListener('DOMContentLoaded', () => events.push('dcl'));
            \\window.addEventListener('load', () => events.push('load'));
        , null);
        frame._load_state = .parsing;
        frame.document._ready_state = .loading;
        try frame._session.initiateRootNavigation(frame._frame_id, "http://127.0.0.1:9582/src/browser/tests/hi.html?replacement", .{});
        const replacement = frame.page.replacement.?;
        if (discard_replacement) frame._session.discardPendingPage(replacement);
        try testing.expectEqual(null, frame._queued_navigation);
        frame.documentIsComplete();
        const events = try ls.local.exec("events.join('|')", null);
        try testing.expectEqual("complete", try events.toStringSlice());
        if (!discard_replacement) frame._session.discardPendingPage(replacement);
    }
}

test "Frame: a failed navigation commits an error document over the superseded one" {
    testing.silenceLog(&.{.frame});
    const page = try testing.pageTest("fixtures/navigation_failed.html", .{});
    defer page.close();
    const frame = page.frame().?;

    try testing.expectEqualSlices(u8, "http://127.0.0.1:65534/unreachable", frame.url);
    try testing.expectEqual(.complete, frame._load_state);

    var ls: JS.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const state = try ls.local.exec("document.readyState + '|' + document.querySelector('h1')?.textContent + '|' + document.querySelector('p')?.textContent", null);
    try testing.expectEqual("complete|Navigation failed|Reason: CouldntConnect", try state.toStringSlice());
}

test "Frame: readystatechange during an aborted load may renavigate or throw" {
    testing.expectLog(&.{.page_error});
    const page = try testing.pageTest("hi.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: JS.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    try ls.local.eval(
        \\globalThis.events = [];
        \\document.addEventListener('readystatechange', () => {
        \\  events.push(document.readyState);
        \\  if (document.readyState === 'complete') { location.assign('/second'); throw new Error('handler'); }
        \\});
        \\window.addEventListener('load', () => events.push('load'));
    , null);
    frame._load_state = .parsing;
    frame.document._ready_state = .loading;
    testing.silenceLog(&.{ .js, .event, .frame });
    try ls.local.eval("location.assign('/first');", null);
    try testing.expectEqual("complete", try (try ls.local.exec("events.join('|')", null)).toStringSlice());
    try testing.expectEqual(true, std.mem.endsWith(u8, frame._queued_navigation.?.url, "/second"));
    try testing.expectEqual(1, frame.page.queued_navigation.items.len);
    frame.documentIsComplete();
    try testing.expectEqual("complete", try (try ls.local.exec("events.join('|')", null)).toStringSlice());
}

test "Frame: document.open cancels the queued navigation without reviving load" {
    const page = try testing.pageTest("hi.html", .{});
    defer page.close();
    const frame = page.frame().?;
    var ls: JS.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    try ls.local.eval(
        \\globalThis.events = [];
        \\window.addEventListener('load', () => events.push('load'));
        \\location.assign('/next');
        \\document.open();
        \\document.write('<title>Rewritten</title>');
        \\document.close();
    , null);
    try testing.expectEqual(null, frame._queued_navigation);
    try testing.expectEqual(0, frame.page.queued_navigation.items.len);
    try testing.expectEqual("Rewritten", try (try ls.local.exec("document.title", null)).toStringSlice());
    try testing.expectEqual("", try (try ls.local.exec("events.join('|')", null)).toStringSlice());
}

test "Frame: a root navigation takes its descendants' queued navigations with it" {
    // replaced right away, and once the response arrives
    inline for (.{ "about:blank", "/src/browser/tests/hi.html?next" }) |target| {
        const page = try testing.pageTest("hi.html", .{});
        defer page.close();
        {
            const frame = page.frame().?;
            var ls: JS.Local.Scope = undefined;
            frame.js.localScope(&ls);
            defer ls.deinit();
            try ls.local.eval(
                \\const iframe = document.createElement('iframe');
                \\document.body.appendChild(iframe);
                \\iframe.src = 'about:blank';
                \\location.assign('
            ++ target ++ "');", null);
            try testing.expect(frame.child_frames.items[0]._queued_navigation != null);
            try testing.expectEqual(2, frame.page.queued_navigation.items.len);
        }

        var runner = testing.test_session.runner(.{});
        try runner.waitForFrame(page.frame_id, 2000, .{ .until = .done });

        const frame = page.frame().?;
        try testing.expect(std.mem.endsWith(u8, frame.url, target));
        try testing.expectEqual(0, frame.child_frames.items.len);
        try testing.expectEqual(0, frame.page.queued_navigation.items.len);
    }
}

test "Frame: document.open after inline navigation does not restart the parser" {
    const page = try testing.pageTest("fixtures/navigation_open.html", .{});
    defer page.close();

    try testing.expect(std.mem.endsWith(u8, page.frame().?.url, "/hi.html"));
}

test "Frame: document.open can cancel navigation once parsing has finished" {
    inline for (.{ "?interactive", "?dcl" }) |query| {
        const page = try testing.pageTest("fixtures/navigation_open.html" ++ query, .{});
        defer page.close();
        const frame = page.frame().?;

        try testing.expect(std.mem.endsWith(u8, frame.url, "/navigation_open.html" ++ query));
        try testing.expectEqual(false, frame.document._active_parser_aborted);
        try testing.expectEqual(null, frame._queued_navigation);
        try testing.expectEqual("Rewritten", (try frame.getTitle()).?);
    }
}

test "Frame: a scheduled navigation does not abort the parser" {
    const page = try testing.pageTest("fixtures/navigation_open.html?write", .{});
    defer page.close();
    const frame = page.frame().?;

    try testing.expect(std.mem.endsWith(u8, frame.url, "/navigation_open.html?write"));
    var ls: JS.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    // The write landed: only window.stop() sets the active-parser-was-aborted
    // flag, scheduling the navigation doesn't.
    const late = try ls.local.exec("document.getElementById('late').textContent", null);
    try testing.expectEqual("late", try late.toStringSlice());
    try testing.expectEqual(true, frame.document._active_parser_aborted);
}

test "Frame: cancelling navigation does not revive an aborted parser" {
    const page = try testing.pageTest("fixtures/navigation_open.html?cancel", .{});
    defer page.close();
    const frame = page.frame().?;

    try testing.expect(std.mem.endsWith(u8, frame.url, "/navigation_open.html?cancel"));
    var ls: JS.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    // The original parse has unwound, but the active-parser-was-aborted flag
    // must still prevent open/write/writeln from replacing the document.
    try ls.local.eval(
        \\document.open();
        \\document.write('<title>Later write</title>');
        \\document.writeln('<title>Later writeln</title>');
        \\document.close();
    , null);
    try testing.expectEqual("Original", try (try ls.local.exec("document.title", null)).toStringSlice());
    try testing.expectEqual(null, frame.document._script_created_parser);
}

test "Frame: an onload handler does not dispatch load to other elements" {
    const page = try testing.pageTest("fixtures/load_handler_only.html", .{});
    defer page.close();

    const frame = page.frame().?;
    try testing.expectString("attr;prop;", (try frame.getTitle()).?);
    try testing.expectEqual(false, frame._event_manager.has_dom_load_listener);

    const none = frame.document.getElementById("none").?;
    try testing.expectEqual(false, frame._event_manager.hasHandler(none.asEventTarget(), "load"));
}

test "Frame: static immediate meta refresh navigates" {
    const page = try testing.pageTest("fixtures/meta_refresh.html", .{});
    defer page.close();

    const frame = page.frame().?;
    try testing.expect(std.mem.endsWith(u8, frame.url, "/fixtures/meta_refresh_target.html"));
    // the rest of the page, including scripts after the meta, still ran
    try testing.expectString("ran=1", (try frame.getTitle()).?);
}

test "Frame: meta refresh in a detached tree is ignored" {
    // a <template> child and a clone are both created with a full set of
    // attributes, but neither is ever in the document
    const page = try testing.pageTest("fixtures/meta_refresh_ignored.html", .{});
    defer page.close();

    const frame = page.frame().?;
    try testing.expect(std.mem.endsWith(u8, frame.url, "/fixtures/meta_refresh_ignored.html"));
}

test "Frame: dynamic immediate meta refresh waits for the load event" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    frame.url = "https://example.com/source";
    _ = try appendMetaRefresh(frame, "0; /target");

    // still loading, so the navigation is held
    try testing.expectEqual(null, frame._queued_navigation);
    try testing.expect(frame._maybe_meta_refresh);

    frame.documentIsComplete();
    try testing.expectString("https://example.com/target", frame._queued_navigation.?.url);
}

test "Frame: meta refresh added after the load event navigates" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    frame.url = "https://example.com/source";
    frame.documentIsComplete();

    _ = try appendMetaRefresh(frame, "0; /target");
    try testing.expectString("https://example.com/target", frame._queued_navigation.?.url);
}

test "Frame: meta refresh edited into something inert before the load event" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    frame.url = "https://example.com/source";

    const first = try appendMetaRefresh(frame, "0; /first");
    _ = try appendMetaRefresh(frame, "0; /second");

    // no longer an immediate refresh, so the next one in the document wins
    try first.setAttribute(comptime .wrap("content"), comptime .wrap("10; /first"), frame);

    frame.documentIsComplete();
    try testing.expectString("https://example.com/second", frame._queued_navigation.?.url);
}

fn appendMetaRefresh(frame: *Frame, content: []const u8) !*Element {
    const head = blk: {
        if (frame.document.getDocumentElement()) |html| {
            break :blk html.asNode().firstChild().?.as(Element);
        }
        const html = try frame.document.createElement("html", null, frame);
        _ = try frame.document.asNode().appendChild(html.asNode(), frame);
        const head = try frame.document.createElement("head", null, frame);
        _ = try html.asNode().appendChild(head.asNode(), frame);
        break :blk head;
    };

    const meta = try frame.document.createElement("meta", null, frame);
    try meta.setAttribute(comptime .wrap("http-equiv"), comptime .wrap("refresh"), frame);
    try meta.setAttribute(comptime .wrap("content"), .wrap(content), frame);
    _ = try head.asNode().appendChild(meta.asNode(), frame);
    return meta;
}

test "Frame: httpMetadata after navigation" {
    const page = try testing.pageTest("page/meta.html", .{});
    defer page.close();

    const meta = page.frame().?.httpMetadata();
    try testing.expect(meta.status != null);
    try std.testing.expectEqual(@as(u16, 200), meta.status.?);
    try testing.expect(meta.headers.len > 0);
    try testing.expect(meta.url.len > 0);
}

test "Frame: httpMetadata 404" {
    const page = try testing.pageTest("nonexistent_page_xyz.html", .{});
    defer page.close();

    const meta = page.frame().?.httpMetadata();
    try testing.expect(meta.status != null);
    try testing.expectEqual(404, meta.status.?);
}

test "Frame: 401" {
    var page = try testing.pageTest("401", .{});
    defer page.close();

    const frame = page.frame().?;

    var buf = std.Io.Writer.Allocating.init(testing.allocator);
    defer buf.deinit();
    try @import("dump.zig").root(frame.document, .{}, &buf.writer, frame);
    try testing.expectEqual("<!DOCTYPE html><html><head><meta charset=\"utf-8\"></head><body><pre>No</pre></body></html>", buf.written());
}

test "Frame: plain text decodes with the Content-Type charset" {
    var page = try testing.pageTest("latin1.txt", .{});
    defer page.close();

    const frame = page.frame().?;
    var buf = std.Io.Writer.Allocating.init(testing.allocator);
    defer buf.deinit();
    try @import("dump.zig").root(frame.document, .{}, &buf.writer, frame);
    try testing.expectEqual("<!DOCTYPE html><html><head><meta charset=\"utf-8\"></head><body><pre>café &amp; &lt;b&gt;</pre></body></html>", buf.written());
    try testing.expectEqual("windows-1252", frame.charset);
}

test "Frame: plain text decodes with its BOM" {
    var page = try testing.pageTest("utf16le.txt", .{});
    defer page.close();

    const frame = page.frame().?;
    var buf = std.Io.Writer.Allocating.init(testing.allocator);
    defer buf.deinit();
    try @import("dump.zig").root(frame.document, .{}, &buf.writer, frame);
    try testing.expectEqual("<!DOCTYPE html><html><head><meta charset=\"utf-8\"></head><body><pre>café&lt;</pre></body></html>", buf.written());
    try testing.expectEqual("UTF-16LE", frame.charset);
}

test "Frame: other text types render as text" {
    const replaced = "<pre>{\"a\":\"caf\u{FFFD} &amp; &lt;b&gt;\"}</pre>";
    const cases = .{
        // Chrome shows text/* and application/*+json as text.
        .{ "api", replaced },
        .{ "problem", replaced },
        .{ "yaml", replaced },
        .{ "python", "<pre>{\"a\":\"café &amp; &lt;b&gt;\"}</pre>" },
        // Chrome downloads these.
        .{ "csv", "" },
        .{ "pdf", "" },
    };
    inline for (cases) |case| {
        var page = try testing.pageTest("typed/" ++ case[0], .{});
        defer page.close();

        const frame = page.frame().?;
        var buf = std.Io.Writer.Allocating.init(testing.allocator);
        defer buf.deinit();
        try @import("dump.zig").root(frame.document, .{}, &buf.writer, frame);
        try testing.expectEqual("<!DOCTYPE html><html><head><meta charset=\"utf-8\"></head><body>" ++ case[1] ++ "</body></html>", buf.written());
    }
}

test "Frame: scriptAddedCallback does not run a module when termination is pending" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    // An inline module: classic scripts are already refused by js.Script.run,
    // modules go through Module.evaluate which has no gate of its own.
    const element = try frame.document.createElement("script", null, frame);
    try element.setAttribute(comptime .wrap("type"), comptime .wrap("module"), frame);
    try element.asNode().setTextContent("globalThis.__terminated_inline_ran = true", frame);

    // Parsing is over, so the inline module is evaluated on insertion rather
    // than queued behind the static scripts.
    frame._script_manager.base.static_scripts_done = true;

    // The sticky terminate is set but V8's own state was consumed by the
    // JSEntry unwind of whatever the terminate landed in.
    const env = frame.js.env;
    env.terminate_requested.store(true, .release);

    try frame.scriptAddedCallback(false, element.as(HtmlElement.Script));
    env.cancelTerminate();

    var ls: JS.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    try testing.expectEqual(false, (try ls.local.exec("globalThis.__terminated_inline_ran === true", null)).toBool());
}

test "Frame: iframeAddedCallback does not create a frame when termination is pending" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const session = frame._session;
    const subframe_loading_enabled = session.load_resources.iframe;
    session.load_resources.iframe = true;
    defer session.load_resources.iframe = subframe_loading_enabled;

    const element = try frame.document.createElement("iframe", null, frame);
    const iframe = element.as(HtmlElement.IFrame);

    const env = frame.js.env;
    const contexts_before = env.contexts.items.len;
    env.terminate_requested.store(true, .release);
    defer env.cancelTerminate();

    try frame.iframeAddedCallback(iframe);
    try testing.expectEqual(contexts_before, env.contexts.items.len);
    try testing.expectEqual(false, iframe._executed);
}

fn testRangesAndNodeIteratorsCollected(discard_script: []const u8) !void {
    const page = try testing.pageTest("hi.html", .{});
    defer page.close();
    const frame = page.frame().?;

    {
        var ls: JS.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        try ls.local.eval(discard_script, null);
    }

    // The discarded frame keeps its context, and its document can still be
    // mutated through it, which walks these lists. A closed popup's Page is
    // parked in the group once the session processes the close.
    const discarded = blk: {
        if (frame.page.closed_frames.items.len > 0) {
            break :blk frame.page.closed_frames.items[0];
        }
        _ = try frame._session.processQueuedNavigation();
        break :blk &frame.page_group.closed_pages.items[0].frame;
    };
    try testing.expect(discarded._live_ranges.first != null);
    try testing.expect(discarded._live_node_iterators.first != null);

    // Not env.memoryPressureNotification: it skips small heaps.
    const isolate = testing.test_session.browser.env.isolate;
    for (0..3) |_| {
        isolate.memoryPressureNotification(.critical);
    }

    try testing.expectEqual(null, discarded._live_ranges.first);
    try testing.expectEqual(null, discarded._live_node_iterators.first);
}

test "Frame: ranges and node iterators collected after their iframe was removed" {
    try testRangesAndNodeIteratorsCollected(
        \\const iframe = document.createElement('iframe');
        \\document.body.appendChild(iframe);
        \\iframe.contentWindow.eval(`
        \\  for (let i = 0; i < 20; i++) {
        \\    document.createRange();
        \\    document.createNodeIterator(document);
        \\  }
        \\`);
        \\iframe.remove();
    );
}

test "Frame: ranges and node iterators collected after their popup was closed" {
    try testRangesAndNodeIteratorsCollected(
        \\const popup = window.open();
        \\popup.eval(`
        \\  for (let i = 0; i < 20; i++) {
        \\    document.createRange();
        \\    document.createNodeIterator(document);
        \\  }
        \\`);
        \\popup.close();
    );
}
