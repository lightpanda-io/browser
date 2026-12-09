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

// The HTTP session's commands, a second entry point onto the BiDi driver.
// The loop parses a request into a Command and parks its connection; the
// worker runs it as a BiDi.Command, which answers the parked request.

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../../browser/js/js.zig");
const Frame = @import("../../browser/Frame.zig");
const Node = @import("../../browser/webapi/Node.zig");
const Viewport = @import("../../browser/Viewport.zig");
const NodeRegistry = @import("../../NodeRegistry.zig");

const Method = @import("../http.zig").Connection.Method;
const json_input = @import("../json_input.zig");

const AXNode = @import("../cdp/AXNode.zig");

const BiDi = @import("BiDi.zig");
const input = @import("input.zig");
const storage = @import("storage.zig");
const execute = @import("execute.zig");
const remote_value = @import("remote_value.zig");
const browsing_context = @import("browsing_context.zig");

const Html = Node.Element.Html;
const Allocator = std.mem.Allocator;

// The key of a WebDriver element reference: {"element-6066-…": "<sharedId>"}
pub const element_key = "element-6066-11e4-a52e-4f735466cecf";
// And of a shadow root reference: {"shadow-6066-…": "<sharedId>"}
pub const shadow_key = "shadow-6066-11e4-a52e-4f735466cecf";

pub const Command = union(enum) {
    navigate_to: NavigateTo,
    get_current_url,
    back,
    forward,
    refresh,
    get_title,
    get_window_handle,
    get_window_handles,
    switch_to_window: SwitchToWindow,
    close_window,
    get_window_rect,
    set_window_rect: SetWindowRect,
    maximize_window,
    minimize_window,
    fullscreen_window,
    get_page_source,
    take_screenshot,
    perform_actions: PerformActions,
    release_actions,
    find_element: Find,
    find_elements: Find,
    find_element_from_element: FindFrom,
    find_elements_from_element: FindFrom,
    find_element_from_shadow_root: FindFrom,
    find_elements_from_shadow_root: FindFrom,
    get_element_shadow_root: ElementId,
    get_active_element,
    get_element_text: ElementId,
    get_element_tag_name: ElementId,
    get_element_attribute: ElementName,
    get_element_property: ElementName,
    get_element_css_value: ElementName,
    get_element_rect: ElementId,
    is_element_enabled: ElementId,
    is_element_selected: ElementId,
    is_element_displayed: ElementId,
    get_computed_role: ElementId,
    get_computed_label: ElementId,
    element_click: ElementId,
    element_clear: ElementId,
    element_send_keys: SendKeys,
    execute_script: execute.Script,
    execute_async_script: execute.Script,
    get_timeouts,
    set_timeouts: SetTimeouts,
    get_all_cookies,
    get_named_cookie: CookieName,
    add_cookie: AddCookie,
    delete_cookie: CookieName,
    delete_all_cookies,
    dismiss_alert,
    accept_alert,
    get_alert_text,
    send_alert_text: AlertText,
};

// A command's path parameters are its leading fields (see `parse`); the rest
// come from the body.
const ElementId = struct {
    id: []const u8,
};

const SwitchToWindow = struct {
    handle: []const u8,
};

const ElementName = struct {
    id: []const u8,
    name: []const u8,
};

pub const Find = struct {
    using: Using,
    value: []const u8,
};

const FindFrom = struct {
    id: []const u8,
    using: Using,
    value: []const u8,
};

// The location strategies, whose wire values don't fit an enum literal. The
// tags are browsing_context.Locator's, so one maps onto the other.
pub const Using = enum {
    css,
    xpath,
    tag_name,
    link_text,
    partial_link_text,

    const wire = std.StaticStringMap(Using).initComptime(.{
        .{ "css selector", .css },
        .{ "xpath", .xpath },
        .{ "tag name", .tag_name },
        .{ "link text", .link_text },
        .{ "partial link text", .partial_link_text },
    });

    pub fn jsonParse(arena: Allocator, source: anytype, opts: std.json.ParseOptions) !Using {
        const name = try std.json.innerParse([]const u8, arena, source, opts);
        return wire.get(name) orelse error.UnexpectedToken;
    }
};

const Route = struct {
    method: Method,
    path: []const u8, // everything following /session/{id}
    command: std.meta.Tag(Command),
    segments: []const Segment,
    parameters: []const []const u8, // parameter names, in order that we capture them

    const Segment = union(enum) {
        literal: []const u8,
        parameter: []const u8, // {name}
    };

    fn init(comptime method: Method, comptime path: []const u8, comptime command: std.meta.Tag(Command)) Route {
        @setEvalBranchQuota(10_000);
        comptime var segments: []const Segment = &.{};
        comptime var parameters: []const []const u8 = &.{};
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |segment| {
            const parsed: Segment = if (segment.len > 1 and segment[0] == '{') blk: {
                if (segment[segment.len - 1] != '}') {
                    @compileError(path ++ ": '" ++ segment ++ "' is missing its closing brace");
                }
                const name = segment[1 .. segment.len - 1];
                parameters = parameters ++ [_][]const u8{name};
                break :blk .{ .parameter = name };
            } else .{ .literal = segment };

            segments = segments ++ [_]Segment{parsed};
        }

        return .{
            .method = method,
            .path = path,
            .command = command,
            .segments = segments,
            .parameters = parameters,
        };
    }

    fn match(comptime self: Route, path: []const u8, captured: [][]const u8) bool {
        var it = std.mem.splitScalar(u8, path, '/');
        comptime var i: usize = 0;
        inline for (self.segments) |segment| {
            const part = it.next() orelse return false;
            switch (segment) {
                .literal => |literal| if (!std.mem.eql(u8, literal, part)) {
                    return false;
                },
                .parameter => {
                    if (part.len == 0) {
                        return false;
                    }
                    captured[i] = part;
                    comptime i += 1;
                },
            }
        }
        return it.next() == null;
    }

    fn build(
        comptime self: Route,
        arena: Allocator,
        captured: []const []const u8,
        body: []const u8,
    ) ParseError!Command {
        const name = @tagName(self.command);

        const T = @FieldType(Command, name);
        if (comptime self.parameters.len == 0) {
            return @unionInit(Command, name, try parseBody(T, arena, body));
        }

        var value: T = undefined;
        inline for (self.parameters, 0..) |parameter, i| {
            // path is the connection's read buffer, reused once the request is parked
            @field(value, parameter) = std.Uri.percentDecodeInPlace(try arena.dupe(u8, captured[i]));
        }
        const parsed = try parseBody(Body(T, self.parameters), arena, body);
        inline for (@typeInfo(@TypeOf(parsed)).@"struct".field_names) |field_name| {
            @field(value, field_name) = @field(parsed, field_name);
        }
        return @unionInit(Command, name, value);
    }
};

// First match wins: literals need to come before parameters
const routes = [_]Route{
    .init(.POST, "/url", .navigate_to),
    .init(.GET, "/url", .get_current_url),
    .init(.POST, "/back", .back),
    .init(.POST, "/forward", .forward),
    .init(.POST, "/refresh", .refresh),
    .init(.GET, "/title", .get_title),
    .init(.GET, "/window", .get_window_handle),
    .init(.GET, "/window/handles", .get_window_handles),
    .init(.POST, "/window", .switch_to_window),
    .init(.DELETE, "/window", .close_window),
    .init(.GET, "/window/rect", .get_window_rect),
    .init(.POST, "/window/rect", .set_window_rect),
    .init(.POST, "/window/maximize", .maximize_window),
    .init(.POST, "/window/minimize", .minimize_window),
    .init(.POST, "/window/fullscreen", .fullscreen_window),
    .init(.GET, "/source", .get_page_source),
    .init(.GET, "/screenshot", .take_screenshot),
    .init(.POST, "/actions", .perform_actions),
    .init(.DELETE, "/actions", .release_actions),
    .init(.POST, "/element", .find_element),
    .init(.POST, "/elements", .find_elements),
    .init(.GET, "/element/active", .get_active_element),
    .init(.POST, "/element/{id}/element", .find_element_from_element),
    .init(.POST, "/element/{id}/elements", .find_elements_from_element),
    .init(.GET, "/element/{id}/shadow", .get_element_shadow_root),
    .init(.POST, "/shadow/{id}/element", .find_element_from_shadow_root),
    .init(.POST, "/shadow/{id}/elements", .find_elements_from_shadow_root),
    .init(.GET, "/element/{id}/text", .get_element_text),
    .init(.GET, "/element/{id}/name", .get_element_tag_name),
    .init(.GET, "/element/{id}/rect", .get_element_rect),
    .init(.GET, "/element/{id}/enabled", .is_element_enabled),
    .init(.GET, "/element/{id}/selected", .is_element_selected),
    .init(.GET, "/element/{id}/displayed", .is_element_displayed),
    .init(.GET, "/element/{id}/computedrole", .get_computed_role),
    .init(.GET, "/element/{id}/computedlabel", .get_computed_label),
    .init(.POST, "/element/{id}/click", .element_click),
    .init(.POST, "/element/{id}/clear", .element_clear),
    .init(.POST, "/element/{id}/value", .element_send_keys),
    .init(.GET, "/element/{id}/attribute/{name}", .get_element_attribute),
    .init(.GET, "/element/{id}/property/{name}", .get_element_property),
    .init(.GET, "/element/{id}/css/{name}", .get_element_css_value),
    .init(.POST, "/execute/sync", .execute_script),
    .init(.POST, "/execute/async", .execute_async_script),
    .init(.GET, "/timeouts", .get_timeouts),
    .init(.POST, "/timeouts", .set_timeouts),
    .init(.GET, "/cookie", .get_all_cookies),
    .init(.POST, "/cookie", .add_cookie),
    .init(.DELETE, "/cookie", .delete_all_cookies),
    .init(.GET, "/cookie/{name}", .get_named_cookie),
    .init(.DELETE, "/cookie/{name}", .delete_cookie),
    .init(.POST, "/alert/dismiss", .dismiss_alert),
    .init(.POST, "/alert/accept", .accept_alert),
    .init(.GET, "/alert/text", .get_alert_text),
    .init(.POST, "/alert/text", .send_alert_text),
};

pub const ParseError = error{
    UnknownCommand,
    InvalidArgument,
    OutOfMemory,
};

// Loop. Everything the command references is allocated in `arena`.
pub fn parse(arena: Allocator, method: Method, path: []const u8, body: []const u8) ParseError!Command {
    inline for (routes) |route| {
        if (route.method == method) {
            var captured: [route.parameters.len][]const u8 = undefined;
            if (route.match(path, &captured)) {
                return route.build(arena, &captured, body);
            }
        }
    }

    // A known path with the wrong method is W3C's "unknown method" (405). It
    // costs a second pass over the routes to tell apart, and no client cares:
    // Selenium picks its error class off the body's code, never the status.
    return error.UnknownCommand;
}

// What's left of a command once its path parameters, which are its leading
// fields, are taken out: the part that comes from the body.
fn Body(comptime T: type, comptime parameters: []const []const u8) type {
    const info = @typeInfo(T).@"struct";
    for (parameters, info.field_names[0..parameters.len]) |parameter, field_name| {
        if (!std.mem.eql(u8, parameter, field_name)) {
            @compileError(@typeName(T) ++ ": field '" ++ field_name ++ "' should be the path parameter '" ++ parameter ++ "'");
        }
    }

    const n = parameters.len;
    return @Struct(.auto, null, info.field_names[n..], info.field_types[n..], info.field_attrs[n..]);
}

// Both are split on '/', so a leading empty segment lines up on either side.

fn parseBody(comptime T: type, arena: Allocator, body: []const u8) ParseError!T {
    if (T == void) {
        // POSTs without parameters still send a body ("{}"); nothing to read
        return {};
    }
    if (@typeInfo(T).@"struct".field_names.len == 0) {
        // everything the command takes came from the path
        return .{};
    }
    var json = body;
    return json_input.parseLeaky(T, arena, &json, .{
        .ignore_unknown_fields = true,
        // body is the connection's read buffer, if we park the connection, that
        // buffer will be re-used. Our result cannot point into it.
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidArgument,
    };
}

// Worker.
pub fn process(cmd: *BiDi.Command) !void {
    switch (cmd.input.http) {
        .navigate_to => |p| return navigateTo(cmd, p),
        .get_current_url => return getCurrentUrl(cmd),
        .back => return traverse(cmd, -1),
        .forward => return traverse(cmd, 1),
        .refresh => return refresh(cmd),
        .get_title => return getTitle(cmd),
        .get_window_handle => return getWindowHandle(cmd),
        .get_window_handles => return getWindowHandles(cmd),
        .switch_to_window => |p| return switchToWindow(cmd, p),
        .close_window => return closeWindow(cmd),
        .get_window_rect, .maximize_window, .minimize_window, .fullscreen_window => return getWindowRect(cmd),
        .set_window_rect => |p| return setWindowRect(cmd, p),
        .get_page_source => return getPageSource(cmd),
        .take_screenshot => return takeScreenshot(cmd),
        .perform_actions => |p| return performActions(cmd, p),
        .release_actions => return releaseActions(cmd),
        .find_element => |p| return findElement(cmd, p.using, p.value, .document),
        .find_elements => |p| return findElements(cmd, p.using, p.value, .document),
        .find_element_from_element => |p| return findElement(cmd, p.using, p.value, .{ .element = p.id }),
        .find_elements_from_element => |p| return findElements(cmd, p.using, p.value, .{ .element = p.id }),
        .find_element_from_shadow_root => |p| return findElement(cmd, p.using, p.value, .{ .shadow_root = p.id }),
        .find_elements_from_shadow_root => |p| return findElements(cmd, p.using, p.value, .{ .shadow_root = p.id }),
        .get_element_shadow_root => |p| return getElementShadowRoot(cmd, p),
        .get_active_element => return getActiveElement(cmd),
        .get_element_text => |p| return getElementText(cmd, p),
        .get_element_tag_name => |p| return getElementTagName(cmd, p),
        .get_element_attribute => |p| return getElementAttribute(cmd, p),
        .get_element_property => |p| return getElementProperty(cmd, p),
        .get_element_css_value => |p| return getElementCssValue(cmd, p),
        .get_element_rect => |p| return getElementRect(cmd, p),
        .is_element_enabled => |p| return isElementEnabled(cmd, p),
        .is_element_selected => |p| return isElementSelected(cmd, p),
        .is_element_displayed => |p| return isElementDisplayed(cmd, p),
        .get_computed_role => |p| return getComputedRole(cmd, p),
        .get_computed_label => |p| return getComputedLabel(cmd, p),
        .element_click => |p| return elementClick(cmd, p),
        .element_clear => |p| return elementClear(cmd, p),
        .element_send_keys => |p| return elementSendKeys(cmd, p),
        .execute_script => |p| return executeScript(cmd, p, .sync),
        .execute_async_script => |p| return executeScript(cmd, p, .async),
        .get_timeouts => return getTimeouts(cmd),
        .set_timeouts => |p| return setTimeouts(cmd, p),
        .get_all_cookies => return getAllCookies(cmd),
        .get_named_cookie => |p| return getNamedCookie(cmd, p),
        .add_cookie => |p| return addCookie(cmd, p),
        .delete_cookie => |p| return deleteCookies(cmd, p.name),
        .delete_all_cookies => return deleteCookies(cmd, null),
        .dismiss_alert, .accept_alert, .get_alert_text, .send_alert_text => return noSuchAlert(cmd),
    }
}

// POST /session/{id}/url.
const NavigateTo = struct {
    url: [:0]const u8,
};
fn navigateTo(cmd: *BiDi.Command, p: NavigateTo) !void {
    const ctx = (try currentContext(cmd)) orelse return;
    return browsing_context.navigate(cmd, ctx, .{ .url = p.url, .wait = .complete });
}

// GET /session/{id}/url
fn getCurrentUrl(cmd: *BiDi.Command) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    return cmd.sendResult(frame.url);
}

// POST /session/{id}/back and /forward. With no entry to go to, there's
// nothing to do.
fn traverse(cmd: *BiDi.Command, delta: i32) !void {
    const ctx = (try currentContext(cmd)) orelse return;
    const frame = (try currentFrame(cmd)) orelse return;
    if (browsing_context.canTraverse(frame, delta) == false) {
        return cmd.sendDone();
    }
    return browsing_context.traverse(cmd, ctx, frame, delta);
}

// POST /session/{id}/refresh.
fn refresh(cmd: *BiDi.Command) !void {
    const ctx = (try currentContext(cmd)) orelse return;
    return browsing_context.reload(cmd, ctx, .complete);
}

// GET /session/{id}/title
fn getTitle(cmd: *BiDi.Command) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    return cmd.sendResult((try frame.getTitle()) orelse "");
}

// GET /session/{id}/window. The handle is the BiDi context id
fn getWindowHandle(cmd: *BiDi.Command) !void {
    const ctx = (try currentContext(cmd)) orelse return;
    return cmd.sendResult(&ctx.id);
}

// GET /session/{id}/window/handles
fn getWindowHandles(cmd: *BiDi.Command) !void {
    const ctx = (try currentContext(cmd)) orelse return;
    return cmd.sendResult(&[_][]const u8{&ctx.id});
}

// POST /session/{id}/window. Only the current top-level context is
// supported; selecting it is a no-op, other handles are not valid.
fn switchToWindow(cmd: *BiDi.Command, p: SwitchToWindow) !void {
    const ctx = &(cmd.bidi.browsing_context orelse
        return cmd.sendError("no such window", "unknown window handle"));
    if (!std.mem.eql(u8, &ctx.id, p.handle)) {
        return cmd.sendError("no such window", "unknown window handle");
    }
    return cmd.sendDone();
}

// DELETE /session/{id}/window
fn closeWindow(cmd: *BiDi.Command) !void {
    if (cmd.bidi.browsing_context) |*ctx| {
        try browsing_context.destroy(cmd, ctx);
    }
    return cmd.sendResult(&[_][]const u8{});
}

// GET /session/{id}/window/rect
fn getWindowRect(cmd: *BiDi.Command) !void {
    _ = (try currentContext(cmd)) orelse return;
    return cmd.sendResult(windowRect(cmd.bidi.browser.getViewport()));
}

fn windowRect(viewport: Viewport) struct { x: i32, y: i32, width: u32, height: u32 } {
    return .{ .x = 0, .y = 0, .width = viewport.width, .height = viewport.height };
}

// POST /session/{id}/window/rect.
const SetWindowRect = struct {
    x: ?i32 = null,
    y: ?i32 = null,
    width: ?u31 = null,
    height: ?u31 = null,
};
fn setWindowRect(cmd: *BiDi.Command, p: SetWindowRect) !void {
    _ = (try currentContext(cmd)) orelse return;
    const browser = &cmd.bidi.browser;
    var viewport = browser.getViewport();
    if (p.width) |width| {
        viewport.width = @max(width, 1);
    }
    if (p.height) |height| {
        viewport.height = @max(height, 1);
    }
    browser.setViewportOverride(viewport);
    return cmd.sendResult(windowRect(viewport));
}

// GET /session/{id}/source
fn getPageSource(cmd: *BiDi.Command) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    var aw: std.Io.Writer.Allocating = .init(cmd.arena);
    try lp.dump.root(frame.window._document, .{ .shadow = .skip }, &aw.writer, frame);
    return cmd.sendResult(aw.written());
}

// GET /session/{id}/screenshot.
fn takeScreenshot(cmd: *BiDi.Command) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const opts: lp.screenshot.Opts = .fromViewport(cmd.bidi.browser.getViewport(), false, .layout);
    const shot = try lp.screenshot.preparePng(cmd.arena, .{ .root = frame.window._document.asNode() }, opts, frame);
    return cmd.sendResult(shot);
}

// POST /session/{id}/actions.
const PerformActions = struct {
    actions: []const std.json.Value,
};
fn performActions(cmd: *BiDi.Command, p: PerformActions) !void {
    _ = (try currentContext(cmd)) orelse return;
    return input.perform(cmd, p.actions);
}

// DELETE /session/{id}/actions
fn releaseActions(cmd: *BiDi.Command) !void {
    _ = (try currentContext(cmd)) orelse return;
    return input.release(cmd);
}

// Where a search starts
const From = union(enum) {
    document,
    element: []const u8,
    shadow_root: []const u8,
};

// POST /session/{id}/element, POST /session/{id}/element/{id}/element,
// POST /session/{id}/shadow/{id}/element
fn findElement(cmd: *BiDi.Command, using: Using, value: []const u8, from: From) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const root = (try findRoot(cmd, frame, from)) orelse return;
    const nodes = (try locate(cmd, root, using, value, 1, frame)) orelse return;
    if (nodes.len == 0) {
        return cmd.sendError("no such element", "no matching element");
    }
    return cmd.sendResult(try Reference.initFromCommand(cmd, nodes[0]));
}

// POST /session/{id}/elements, POST /session/{id}/element/{id}/elements,
// POST /session/{id}/shadow/{id}/elements
fn findElements(cmd: *BiDi.Command, using: Using, value: []const u8, from: From) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const root = (try findRoot(cmd, frame, from)) orelse return;
    const nodes = (try locate(cmd, root, using, value, std.math.maxInt(u32), frame)) orelse return;

    const references = try cmd.arena.alloc(Reference, nodes.len);
    for (nodes, references) |node, *ref| {
        ref.* = try Reference.initFromCommand(cmd, node);
    }
    return cmd.sendResult(references);
}

fn findRoot(cmd: *BiDi.Command, frame: *Frame, from: From) !?*Node {
    switch (from) {
        .document => return frame.window._document.asNode(),
        .element => |id| {
            const element = (try requireElement(cmd, id, frame)) orelse return null;
            return element.asNode();
        },
        .shadow_root => |id| {
            const shadow_root = (try requireShadowRoot(cmd, id, frame)) orelse return null;
            return shadow_root.asNode();
        },
    }
}

// GET /session/{id}/element/{id}/shadow. Closed roots included: the spec
// asks for the element's shadow root, not what script's shadowRoot exposes.
fn getElementShadowRoot(cmd: *BiDi.Command, p: ElementId) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const element = (try requireElement(cmd, p.id, frame)) orelse return;
    const shadow_root = element.hostedShadowRoot(frame) orelse {
        return cmd.sendError("no such shadow root", "element has no shadow root");
    };
    return cmd.sendResult(try Reference.initFromCommand(cmd, shadow_root.asNode()));
}

fn locate(cmd: *BiDi.Command, root: *Node, using: Using, value: []const u8, max: u32, frame: *Frame) !?[]const *Node {
    const locator: browsing_context.Locator = switch (using) {
        inline else => |tag| @unionInit(browsing_context.Locator, @tagName(tag), value),
    };

    return locator.locate(cmd.arena, root, max, frame) catch |err| switch (err) {
        error.InvalidSelector, error.NodeSetExpected => {
            try cmd.sendError("invalid selector", "invalid selector");
            return null;
        },
        else => return err,
    };
}

// GET /session/{id}/element/active
fn getActiveElement(cmd: *BiDi.Command) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const element = frame.window._document.getActiveElement() orelse {
        return cmd.sendError("no such element", "no active element");
    };
    return cmd.sendResult(try Reference.initFromCommand(cmd, element.asNode()));
}

// GET /session/{id}/element/{id}/text.
fn getElementText(cmd: *BiDi.Command, p: ElementId) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const element = (try requireElement(cmd, p.id, frame)) orelse return;

    if (element.isVisible(frame) == false) {
        return cmd.sendResult("");
    }

    var aw: std.Io.Writer.Allocating = .init(cmd.arena);
    if (element.is(Html)) |html| {
        try html.getRenderedText(&aw.writer, frame, .webdriver);
    } else {
        try element.asNode().getTextContent(&aw.writer);
    }
    return cmd.sendResult(aw.written());
}

// GET /session/{id}/element/{id}/name. Lowercase, like every other driver.
fn getElementTagName(cmd: *BiDi.Command, p: ElementId) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const element = (try requireElement(cmd, p.id, frame)) orelse return;
    return cmd.sendResult(element.getTagNameLower());
}

// GET /session/{id}/element/{id}/attribute/{name}
fn getElementAttribute(cmd: *BiDi.Command, p: ElementName) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const element = (try requireElement(cmd, p.id, frame)) orelse return;

    if (isBooleanAttribute(p.name)) {
        // a boolean attribute is "true" or nothing at all, never its value
        if (try element.hasAttribute(.wrap(p.name), frame)) {
            return cmd.sendResult("true");
        }
        return cmd.sendDone();
    }

    // the String stays in a local: str() can point into the String itself
    const value = (try element.getAttribute(.wrap(p.name), frame)) orelse return cmd.sendDone();
    return cmd.sendResult(value.str());
}

// GET /session/{id}/element/{id}/property/{name}
fn getElementProperty(cmd: *BiDi.Command, p: ElementName) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const element = (try requireElement(cmd, p.id, frame)) orelse return;

    var scope: js.Local.Scope = undefined;
    frame.js.localScope(&scope);
    defer scope.deinit();

    const object = (try scope.local.zigValueToJs(element, .{})).toObject();
    const value = object.get(p.name) catch {
        return cmd.sendError("javascript error", "the property threw");
    };

    // A node is an element reference; anything else is JSON as V8 writes it.
    // taggedOpaque reads an internal field, so the value has to be an object.
    if (value.isObject()) {
        if (value.taggedOpaque()) |tagged| {
            if (tagged.as(Node)) |node| {
                return cmd.sendResult(try Reference.initFromCommand(cmd, node));
            }
        }
    }
    return cmd.sendResult(value);
}

// GET /session/{id}/element/{id}/css/{name}
fn getElementCssValue(cmd: *BiDi.Command, p: ElementName) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const element = (try requireElement(cmd, p.id, frame)) orelse return;
    const style = try frame.window.getComputedStyle(element, null, frame);
    return cmd.sendResult(style.asCSSStyleDeclaration().getPropertyValue(p.name, frame));
}

// GET /session/{id}/element/{id}/rect. Absolute, so the viewport rect plus
// however far the page is scrolled.
fn getElementRect(cmd: *BiDi.Command, p: ElementId) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const element = (try requireElement(cmd, p.id, frame)) orelse return;
    const rect = element.boundingClientRectValues(frame);
    const window = frame.window;
    return cmd.sendResult(.{
        .x = rect.x + @as(f64, @floatFromInt(window.getScrollX())),
        .y = rect.y + @as(f64, @floatFromInt(window.getScrollY())),
        .width = rect.width,
        .height = rect.height,
    });
}

// GET /session/{id}/element/{id}/enabled
fn isElementEnabled(cmd: *BiDi.Command, p: ElementId) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const element = (try requireElement(cmd, p.id, frame)) orelse return;
    return cmd.sendResult(element.isDisabled() == false);
}

// GET /session/{id}/element/{id}/selected
fn isElementSelected(cmd: *BiDi.Command, p: ElementId) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const element = (try requireElement(cmd, p.id, frame)) orelse return;

    if (element.is(Node.Element.Html.Input)) |input_element| {
        return cmd.sendResult(switch (input_element._input_type) {
            .checkbox, .radio => input_element.getChecked(),
            else => false,
        });
    }
    if (element.is(Node.Element.Html.Option)) |option| {
        return cmd.sendResult(option.getSelected());
    }
    return cmd.sendResult(false);
}

// GET /session/{id}/element/{id}/displayed.
fn isElementDisplayed(cmd: *BiDi.Command, p: ElementId) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    var element = (try requireElement(cmd, p.id, frame)) orelse return;

    const list_start: ?*Node = if (element.is(Html.Option) != null)
        element.asNode().parentNode()
    else if (element.is(Html.OptGroup) != null)
        element.asNode()
    else
        null;
    if (list_start) |start| {
        if (Html.Select.listPosition(start)) |pos| {
            element = pos.select.asElement();
        }
    }
    return cmd.sendResult(element.checkVisibility(.{ .checkOpacity = true, .visibilityProperty = true }, frame));
}

// GET /session/{id}/element/{id}/computedrole
fn getComputedRole(cmd: *BiDi.Command, p: ElementId) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const element = (try requireElement(cmd, p.id, frame)) orelse return;
    return cmd.sendResult(try AXNode.fromNode(element.asNode()).getRole());
}

// GET /session/{id}/element/{id}/computedlabel
fn getComputedLabel(cmd: *BiDi.Command, p: ElementId) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const element = (try requireElement(cmd, p.id, frame)) orelse return;

    var labels: Html.Label.LabelByForIndex = .{};
    var aw: std.Io.Writer.Allocating = .init(cmd.arena);
    const name = try AXNode.fromNode(element.asNode()).writeNameInto(&aw, frame, &labels);
    return cmd.sendResult(name orelse "");
}

// POST /session/{id}/element/{id}/click.
fn elementClick(cmd: *BiDi.Command, p: ElementId) !void {
    const ctx = (try currentContext(cmd)) orelse return;
    const frame = (try currentFrame(cmd)) orelse return;
    const element = (try requireElement(cmd, p.id, frame)) orelse return;

    if (element.is(Html.Input)) |input_element| {
        if (input_element._input_type == .file) {
            return cmd.sendError("invalid argument", "a file input can't be clicked");
        }
    }
    if ((try requireInteractable(cmd, element, frame)) == false) {
        return;
    }

    if (element.is(Html.Option)) |option| blk: {
        const select = option.ownerSelect() orelse break :blk;
        const select_element = select.asElement();
        if (select_element.isDisabled() or element.isDisabled()) {
            break :blk;
        }

        try Frame.user_input.triggerClick(frame, element, .{});

        // a multiple <select> toggles the option, any other selects it
        const selected = if (select.getMultiple()) option.getSelected() == false else true;
        if (option.getSelected() == selected) {
            break :blk;
        }
        try option.setSelected(selected, frame);
        try lp.actions.dispatchInputAndChangeEvents(select_element, frame);
    } else {
        try Frame.user_input.triggerClick(frame, element, .{});
    }
    return browsing_context.answerAfterNavigation(cmd, ctx, frame);
}

// POST /session/{id}/element/{id}/clear
fn elementClear(cmd: *BiDi.Command, p: ElementId) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const element = (try requireElement(cmd, p.id, frame)) orelse return;

    if (isEditable(element) == false) {
        return cmd.sendError("invalid element state", "element is not editable");
    }
    if ((try requireInteractable(cmd, element, frame)) == false) {
        return;
    }

    if (element.is(Html.Input)) |input_element| {
        if (input_element.getValue().len == 0) return cmd.sendDone();
        try clearControl(input_element, frame);
    } else if (element.is(Html.TextArea)) |textarea| {
        if ((try textarea.getValue(frame.local_arena)).len == 0) return cmd.sendDone();
        try clearControl(textarea, frame);
    } else {
        try element.asNode().setTextContent("", frame);
    }
    return cmd.sendDone();
}

fn clearControl(ctl: anytype, frame: *Frame) !void {
    const element = ctl.asElement();
    // give it focus
    try element.focus(frame);
    // clear it
    try ctl.setValue("", frame);
    try lp.actions.dispatchInputAndChangeEvents(element, frame);
    // remove focus
    try element.blur(frame);
}

fn isEditable(element: *Node.Element) bool {
    if (element.is(Html.Input)) |input_element| {
        switch (input_element._input_type) {
            .hidden, .checkbox, .radio, .submit, .reset, .button, .image => return false,
            else => {},
        }
    } else if (element.is(Html.TextArea) == null) {
        return element.isEditable();
    }
    return element.isDisabled() == false and element.getAttributeSafe(comptime .wrap("readonly")) == null;
}

// POST /session/{id}/element/{id}/value.
const SendKeys = struct {
    id: []const u8,
    text: []const u8,
};
fn elementSendKeys(cmd: *BiDi.Command, p: SendKeys) !void {
    const ctx = (try currentContext(cmd)) orelse return;
    const frame = (try currentFrame(cmd)) orelse return;
    const element = (try requireElement(cmd, p.id, frame)) orelse return;

    if (element.is(Html.Input)) |input_element| {
        if (input_element._input_type == .file) {
            return cmd.sendError("unsupported operation", "file upload is not supported");
        }
    }
    element.scrollIntoView(null, frame);

    // the focused element itself: activeElement gives a shadow tree's host
    const document = frame.window._document;
    if (document.getFocusedElement() != element) {
        try element.focus(frame);
        if (document.getFocusedElement() != element) {
            return cmd.sendError("element not interactable", "element can't be focused");
        }
        if (element.is(Html.Input)) |input_element| {
            try input_element.caretToEnd(frame);
        } else if (element.is(Html.TextArea)) |textarea| {
            try textarea.caretToEnd(frame);
        }
    }

    input.typeText(frame, p.text) catch |err| switch (err) {
        error.InvalidUtf8 => return cmd.sendError("invalid argument", "text is not valid UTF-8"),
        else => return err,
    };
    return browsing_context.answerAfterNavigation(cmd, ctx, frame);
}

fn requireInteractable(cmd: *BiDi.Command, element: *Node.Element, frame: *Frame) !bool {
    element.scrollIntoView(null, frame);
    if (element.checkVisibility(.{}, frame)) {
        return true;
    }
    try cmd.sendError("element not interactable", "element is not displayed");
    return false;
}

// POST /session/{id}/execute/sync, POST /session/{id}/execute/async
fn executeScript(cmd: *BiDi.Command, p: execute.Script, mode: execute.Mode) !void {
    _ = (try currentContext(cmd)) orelse return;
    return execute.run(cmd, p, mode);
}

// GET /session/{id}/timeouts
fn getTimeouts(cmd: *BiDi.Command) !void {
    return cmd.sendResult(cmd.bidi.timeouts);
}

// POST /session/{id}/timeouts
const SetTimeouts = struct {
    script: ScriptTimeout = .absent,
    pageLoad: ?u32 = null,
    implicit: ?u32 = null,

    pub const ScriptTimeout = union(enum) {
        absent, // not sent, keep whatever we have
        disabled, // explicit null == no timeout
        ms: u32,

        pub fn jsonParse(arena: Allocator, source: anytype, opts: std.json.ParseOptions) !ScriptTimeout {
            const value = try std.json.innerParse(?u32, arena, source, opts);
            return if (value) |ms| .{ .ms = ms } else .disabled;
        }
    };
};
fn setTimeouts(cmd: *BiDi.Command, p: SetTimeouts) !void {
    const timeouts = &cmd.bidi.timeouts;

    switch (p.script) {
        .absent => {},
        .disabled => timeouts.script = null,
        .ms => |ms| timeouts.script = ms,
    }
    if (p.pageLoad) |ms| {
        timeouts.pageLoad = ms;
    }
    if (p.implicit) |ms| {
        timeouts.implicit = ms;
    }
    return cmd.sendDone();
}

// GET /session/{id}/cookie
fn getAllCookies(cmd: *BiDi.Command) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const jar = &cmd.bidi.user_context.session.cookie_jar;
    jar.removeExpired(null);

    const associated: storage.Associated = .init(frame.url, null);
    var cookies: std.ArrayList(storage.HttpCookie) = .empty;
    for (jar.siteCookies(associated.url.host)) |*cookie| {
        if (associated.has(cookie)) {
            try cookies.append(cmd.arena, .{ .cookie = cookie });
        }
    }
    return cmd.sendResult(cookies.items);
}

// GET /session/{id}/cookie/{name}
const CookieName = struct {
    name: []const u8,
};
fn getNamedCookie(cmd: *BiDi.Command, p: CookieName) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const jar = &cmd.bidi.user_context.session.cookie_jar;
    jar.removeExpired(null);

    const associated: storage.Associated = .init(frame.url, p.name);
    for (jar.siteCookies(associated.url.host)) |*cookie| {
        if (associated.has(cookie)) {
            return cmd.sendResult(storage.HttpCookie{ .cookie = cookie });
        }
    }
    return cmd.sendError("no such cookie", "no cookie with that name");
}

// POST /session/{id}/cookie
const AddCookie = struct {
    cookie: struct {
        name: []const u8,
        value: []const u8,
        path: ?[]const u8 = null,
        domain: ?[]const u8 = null,
        secure: bool = false,
        httpOnly: bool = false,
        expiry: ?u64 = null,
        sameSite: ?enum { Strict, Lax, None } = null,
    },
};
fn addCookie(cmd: *BiDi.Command, p: AddCookie) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    if (std.mem.startsWith(u8, frame.url, "http:") == false and std.mem.startsWith(u8, frame.url, "https:") == false) {
        return cmd.sendError("invalid cookie domain", "the current document can't have cookies");
    }

    const c = p.cookie;
    storage.add(&cmd.bidi.user_context.session.cookie_jar, .{
        .name = c.name,
        .value = c.value,
        .domain = c.domain,
        .path = c.path,
        .secure = c.secure,
        .http_only = c.httpOnly,
        .expires = if (c.expiry) |expiry| @floatFromInt(expiry) else null,
        .same_site = if (c.sameSite) |same_site| switch (same_site) {
            .Strict => .strict,
            .Lax => .lax,
            .None => .none,
        } else null,
    }, frame.url) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidDomain => return cmd.sendError("invalid cookie domain", "the domain doesn't match the current document"),
        error.UnableToSetCookie => return cmd.sendError("unable to set cookie", "the cookie was rejected"),
    };
    return cmd.sendDone();
}

// DELETE /session/{id}/cookie/{name}, DELETE /session/{id}/cookie
fn deleteCookies(cmd: *BiDi.Command, name: ?[]const u8) !void {
    const frame = (try currentFrame(cmd)) orelse return;
    const associated: storage.Associated = .init(frame.url, name);
    cmd.bidi.user_context.session.cookie_jar.removeWhere(&associated, storage.Associated.has);
    return cmd.sendDone();
}

// POST /session/{id}/alert/text
const AlertText = struct {
    text: []const u8,
};

// POST /session/{id}/alert/dismiss, /alert/accept, GET and POST /alert/text.
// alert(), confirm() and prompt() never block: they return as soon as they're
// called. So there's never a prompt open to act on.
fn noSuchAlert(cmd: *BiDi.Command) !void {
    return cmd.sendError("no such alert", "no user prompt is open");
}

// {"element-6066-…": "<sharedId>"}, or {"shadow-6066-…": "<sharedId>"} for a
// shadow root: a WebDriver reference is the node registry's id, the same one
// BiDi hands out.
pub const Reference = struct {
    key: []const u8,
    shared_id: []const u8,

    pub fn init(arena: Allocator, registry: *NodeRegistry, node: *Node) !Reference {
        const registered = try registry.register(node);
        return .{
            .key = if (node.is(Node.ShadowRoot) != null) shadow_key else element_key,
            .shared_id = try arena.print("{d}", .{registered.id}),
        };
    }

    fn initFromCommand(cmd: *BiDi.Command, node: *Node) !Reference {
        return .init(cmd.arena, &cmd.bidi.node_registry, node);
    }

    pub fn jsonStringify(self: Reference, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField(self.key);
        try jws.write(self.shared_id);
        try jws.endObject();
    }
};

pub const ReferenceError = error{
    // the id is unknown, or names something that isn't an element
    NoSuchElement,
    // the element is no longer in a document
    StaleElement,
};

pub const ShadowRootReferenceError = error{
    NoSuchShadowRoot,
    DetachedShadowRoot,
};

pub fn shadowRootFromReference(registry: *const NodeRegistry, id: []const u8, frame: *const Frame) ShadowRootReferenceError!*Node.ShadowRoot {
    const node = remote_value.nodeFromSharedId(registry, .{ .string = id }) catch return error.NoSuchShadowRoot;
    const shadow_root = node.is(Node.ShadowRoot) orelse return error.NoSuchShadowRoot;
    const host = shadow_root.getHost().asNode();
    if (host.isConnected() == false or host.getDocument(frame) != frame.window._document) {
        return error.DetachedShadowRoot;
    }
    return shadow_root;
}

fn requireShadowRoot(cmd: *BiDi.Command, id: []const u8, frame: *const Frame) !?*Node.ShadowRoot {
    return shadowRootFromReference(&cmd.bidi.node_registry, id, frame) catch |err| switch (err) {
        error.NoSuchShadowRoot => {
            try cmd.sendError("no such shadow root", "unknown shadow root reference");
            return null;
        },
        error.DetachedShadowRoot => {
            try cmd.sendError("detached shadow root", "shadow root's host is not in the current document");
            return null;
        },
    };
}

pub fn elementFromReference(registry: *const NodeRegistry, id: []const u8, frame: *const Frame) ReferenceError!*Node.Element {
    // ids are dropped on navigation
    const node = remote_value.nodeFromSharedId(registry, .{ .string = id }) catch return error.NoSuchElement;
    const element = node.is(Node.Element) orelse return error.NoSuchElement;
    if (node.isConnected() == false or node.getDocument(frame) != frame.window._document) {
        // disconnected or one from a document different than the current one
        return error.StaleElement;
    }
    return element;
}

// Answers the command and returns null when the reference doesn't resolve.
fn requireElement(cmd: *BiDi.Command, id: []const u8, frame: *const Frame) !?*Node.Element {
    return elementFromReference(&cmd.bidi.node_registry, id, frame) catch |err| switch (err) {
        error.NoSuchElement => {
            try cmd.sendError("no such element", "unknown element reference");
            return null;
        },
        error.StaleElement => {
            try cmd.sendError("stale element reference", "element is not in the current document");
            return null;
        },
    };
}

// HTML's boolean attributes: present means "true", absent means null, and
// the attribute's own value never shows up.
const boolean_attributes = std.StaticStringMap(void).initComptime(.{
    .{"allowfullscreen"}, .{"async"},          .{"autofocus"},  .{"autoplay"},
    .{"checked"},         .{"controls"},       .{"default"},    .{"defer"},
    .{"disabled"},        .{"formnovalidate"}, .{"hidden"},     .{"inert"},
    .{"ismap"},           .{"itemscope"},      .{"loop"},       .{"multiple"},
    .{"muted"},           .{"nomodule"},       .{"novalidate"}, .{"open"},
    .{"playsinline"},     .{"readonly"},       .{"required"},   .{"reversed"},
    .{"selected"},
});

fn isBooleanAttribute(name: []const u8) bool {
    var buf: [16]u8 = undefined;
    if (name.len > buf.len) {
        return false;
    }
    return boolean_attributes.has(std.ascii.lowerString(buf[0..name.len], name));
}

fn currentContext(cmd: *BiDi.Command) !?*browsing_context.Context {
    if (cmd.bidi.browsing_context) |*ctx| {
        return ctx;
    }
    return browsing_context.openContext(cmd.bidi) catch |err| switch (err) {
        error.CreatePage => {
            try cmd.sendError("unknown error", "failed to create page");
            return null;
        },
        else => return err,
    };
}

fn currentFrame(cmd: *BiDi.Command) !?*Frame {
    _ = (try currentContext(cmd)) orelse return null;
    return cmd.bidi.user_context.session.currentFrame() orelse {
        try cmd.sendError("no such window", "no frame");
        return null;
    };
}

const testing = @import("testing.zig");
test "bidi.http_command: parse" {
    const arena = testing.arena;

    {
        const command = try parse(arena, .POST, "/url", "{\"url\":\"about:blank\",\"extra\":1}");
        try testing.expectEqual("about:blank", command.navigate_to.url);
    }

    {
        // parameterless commands ignore the body
        const command = try parse(arena, .POST, "/refresh", "{}");
        try testing.expect(command == .refresh);
    }

    {
        const command = try parse(arena, .POST, "/actions", "{\"actions\":[{\"type\":\"none\",\"id\":\"n\",\"actions\":[]}]}");
        try testing.expectEqual(1, command.perform_actions.actions.len);
    }

    {
        const command = try parse(arena, .POST, "/element", "{\"using\":\"css selector\",\"value\":\"#a\"}");
        try testing.expectEqual(.css, command.find_element.using);
        try testing.expectEqual("#a", command.find_element.value);
    }

    {
        // a path parameter and a body
        const command = try parse(arena, .POST, "/element/7/elements", "{\"using\":\"link text\",\"value\":\"go\"}");
        try testing.expectEqual("7", command.find_elements_from_element.id);
        try testing.expectEqual(.link_text, command.find_elements_from_element.using);
        try testing.expectEqual("go", command.find_elements_from_element.value);
    }

    {
        const command = try parse(arena, .POST, "/shadow/9/element", "{\"using\":\"css selector\",\"value\":\"b\"}");
        try testing.expectEqual("9", command.find_element_from_shadow_root.id);
        try testing.expectEqual(.css, command.find_element_from_shadow_root.using);
    }

    {
        // two path parameters, no body
        const command = try parse(arena, .GET, "/element/7/attribute/data-x", "");
        try testing.expectEqual("7", command.get_element_attribute.id);
        try testing.expectEqual("data-x", command.get_element_attribute.name);
    }

    {
        const command = try parse(arena, .POST, "/execute/sync", "{\"script\":\"return 1\",\"args\":[1,\"a\"]}");
        try testing.expectEqual("return 1", command.execute_script.script);
        try testing.expectEqual(2, command.execute_script.args.len);
    }

    {
        // args defaults to empty
        const command = try parse(arena, .POST, "/execute/async", "{\"script\":\"\"}");
        try testing.expectEqual(0, command.execute_async_script.args.len);
    }

    {
        // a partial update leaves the fields it doesn't name alone
        const command = try parse(arena, .POST, "/timeouts", "{\"implicit\":5}");
        try testing.expectEqual(5, command.set_timeouts.implicit.?);
        try testing.expect(command.set_timeouts.script == .absent);
        try testing.expect(command.set_timeouts.pageLoad == null);
    }

    {
        // null is a value for script, not its absence
        try testing.expect((try parse(arena, .POST, "/timeouts", "{\"script\":null}")).set_timeouts.script == .disabled);
        try testing.expectEqual(50, (try parse(arena, .POST, "/timeouts", "{\"script\":50}")).set_timeouts.script.ms);
    }

    {
        // Selenium sends the legacy `value` array next to `text`
        const command = try parse(arena, .POST, "/element/7/value", "{\"text\":\"ab\",\"value\":[\"a\",\"b\"]}");
        try testing.expectEqual("7", command.element_send_keys.id);
        try testing.expectEqual("ab", command.element_send_keys.text);
    }
    {
        // a lone surrogate escape (e.g. a string cut mid-emoji) becomes U+FFFD
        const command = try parse(arena, .POST, "/element/7/value", "{\"text\":\"a\\ud83d\"}");
        try testing.expectEqual("a\u{FFFD}", command.element_send_keys.text);
    }
    try testing.expectEqual("7", (try parse(arena, .POST, "/element/7/click", "{}")).element_click.id);
    try testing.expectEqual("7", (try parse(arena, .POST, "/element/7/clear", "{}")).element_clear.id);
    try testing.expectError(error.InvalidArgument, parse(arena, .POST, "/element/7/value", "{}"));

    {
        const command = try parse(arena, .POST, "/cookie", "{\"cookie\":{\"name\":\"a\",\"value\":\"1\",\"secure\":false,\"sameSite\":\"Lax\"}}");
        try testing.expectEqual("a", command.add_cookie.cookie.name);
        try testing.expectEqual(.Lax, command.add_cookie.cookie.sameSite.?);
        try testing.expectEqual(null, command.add_cookie.cookie.expiry);
    }
    try testing.expectError(error.InvalidArgument, parse(arena, .POST, "/cookie", "{\"cookie\":{\"name\":\"a\",\"value\":\"1\",\"sameSite\":\"lax\"}}"));
    try testing.expectError(error.InvalidArgument, parse(arena, .POST, "/cookie", "{\"name\":\"a\",\"value\":\"1\"}"));
    try testing.expect(try parse(arena, .GET, "/cookie", "") == .get_all_cookies);
    try testing.expect(try parse(arena, .DELETE, "/cookie", "") == .delete_all_cookies);
    // path parameters are percent-decoded
    try testing.expectEqual("a b", (try parse(arena, .GET, "/cookie/a%20b", "")).get_named_cookie.name);
    try testing.expectEqual("a", (try parse(arena, .DELETE, "/cookie/a", "")).delete_cookie.name);

    try testing.expect(try parse(arena, .GET, "/window/rect", "") == .get_window_rect);
    try testing.expect(try parse(arena, .POST, "/window/maximize", "{}") == .maximize_window);
    {
        const command = try parse(arena, .POST, "/window/rect", "{\"width\":375,\"height\":812,\"x\":null}");
        try testing.expectEqual(375, command.set_window_rect.width.?);
        try testing.expectEqual(null, command.set_window_rect.x);
    }
    try testing.expectError(error.InvalidArgument, parse(arena, .POST, "/window/rect", "{\"width\":-1}"));

    try testing.expect(try parse(arena, .GET, "/timeouts", "") == .get_timeouts);
    try testing.expectError(error.InvalidArgument, parse(arena, .POST, "/execute/sync", "{}"));

    // a literal segment wins over the parameter that would also match it
    try testing.expect(try parse(arena, .GET, "/element/active", "") == .get_active_element);
    try testing.expect(try parse(arena, .GET, "/element/7/text", "") == .get_element_text);

    try testing.expect(try parse(arena, .GET, "/url", "") == .get_current_url);
    try testing.expect(try parse(arena, .POST, "/back", "{}") == .back);
    try testing.expect(try parse(arena, .POST, "/forward", "{}") == .forward);
    try testing.expect(try parse(arena, .GET, "/window/handles", "") == .get_window_handles);
    try testing.expectEqual("abc", (try parse(arena, .POST, "/window", "{\"handle\":\"abc\"}")).switch_to_window.handle);
    try testing.expectError(error.InvalidArgument, parse(arena, .POST, "/window", "{}"));
    try testing.expectError(error.InvalidArgument, parse(arena, .POST, "/window", "{\"handle\":17}"));
    try testing.expect(try parse(arena, .DELETE, "/window", "") == .close_window);
    try testing.expect(try parse(arena, .DELETE, "/actions", "") == .release_actions);

    try testing.expect(try parse(arena, .POST, "/alert/dismiss", "{}") == .dismiss_alert);
    try testing.expect(try parse(arena, .POST, "/alert/accept", "{}") == .accept_alert);
    try testing.expect(try parse(arena, .GET, "/alert/text", "") == .get_alert_text);
    try testing.expectEqual("hi", (try parse(arena, .POST, "/alert/text", "{\"text\":\"hi\"}")).send_alert_text.text);
    try testing.expectError(error.InvalidArgument, parse(arena, .POST, "/alert/text", "{}"));

    // a known path with the wrong method is an unknown command too
    try testing.expectError(error.UnknownCommand, parse(arena, .PUT, "/url", ""));
    try testing.expectError(error.UnknownCommand, parse(arena, .POST, "/title", "{}"));
    try testing.expectError(error.InvalidArgument, parse(arena, .POST, "/actions", "{}"));
    try testing.expectError(error.UnknownCommand, parse(arena, .POST, "/nope", "{}"));
    try testing.expectError(error.UnknownCommand, parse(arena, .POST, "/element/7/text", "{}"));
    try testing.expectError(error.UnknownCommand, parse(arena, .GET, "/element//text", ""));
    try testing.expectError(error.UnknownCommand, parse(arena, .GET, "/element/7/text/more", ""));
    try testing.expectError(error.UnknownCommand, parse(arena, .GET, "/element/7", ""));
    try testing.expectError(error.InvalidArgument, parse(arena, .POST, "/element", "{\"using\":\"nope\",\"value\":\"x\"}"));
    try testing.expectError(error.InvalidArgument, parse(arena, .POST, "/element/7/element", "{\"using\":\"xpath\"}"));
    try testing.expectError(error.InvalidArgument, parse(arena, .POST, "/url", "not json"));
    try testing.expectError(error.InvalidArgument, parse(arena, .POST, "/url", "{}"));
}
