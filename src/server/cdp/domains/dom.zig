// Copyright (C) 2023-2024  Lightpanda (Selecy SAS)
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

const id = @import("../id.zig");
const CDP = @import("../CDP.zig");
const AXNode = @import("../AXNode.zig");
const NodeRegistry = @import("../../../NodeRegistry.zig");

const dump = @import("../../../browser/dump.zig");
const js = @import("../../../browser/js/js.zig");
const Frame = @import("../../../browser/Frame.zig");
const file_input = @import("../../file_input.zig");
const xpath = @import("../../../browser/xpath/Evaluator.zig");
const DOMNode = @import("../../../browser/webapi/Node.zig");
const Range = @import("../../../browser/webapi/Range.zig");
const Input = @import("../../../browser/webapi/element/html/Input.zig");
const Selector = @import("../../../browser/webapi/selector/Selector.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        enable,
        getDocument,
        performSearch,
        getSearchResults,
        discardSearchResults,
        querySelector,
        querySelectorAll,
        resolveNode,
        describeNode,
        scrollIntoViewIfNeeded,
        getContentQuads,
        getBoxModel,
        requestChildNodes,
        getFrameOwner,
        getOuterHTML,
        requestNode,
        pushNodesByBackendIdsToFrontend,
        setFileInputFiles,
        focus,
        getNodeForLocation,
        getAttributes,
        setAttributeValue,
        removeAttribute,
        setOuterHTML,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .enable => return cmd.sendResult(null, .{}),
        .getDocument => return getDocument(cmd),
        .performSearch => return performSearch(cmd),
        .getSearchResults => return getSearchResults(cmd),
        .discardSearchResults => return discardSearchResults(cmd),
        .querySelector => return querySelector(cmd),
        .querySelectorAll => return querySelectorAll(cmd),
        .resolveNode => return resolveNode(cmd),
        .describeNode => return describeNode(cmd),
        .scrollIntoViewIfNeeded => return scrollIntoViewIfNeeded(cmd),
        .getContentQuads => return getContentQuads(cmd),
        .getBoxModel => return getBoxModel(cmd),
        .requestChildNodes => return requestChildNodes(cmd),
        .getFrameOwner => return getFrameOwner(cmd),
        .getOuterHTML => return getOuterHTML(cmd),
        .requestNode => return requestNode(cmd),
        .pushNodesByBackendIdsToFrontend => return pushNodesByBackendIdsToFrontend(cmd),
        .setFileInputFiles => return setFileInputFiles(cmd),
        .focus => return focus(cmd),
        .getNodeForLocation => return getNodeForLocation(cmd),
        .getAttributes => return getAttributes(cmd),
        .setAttributeValue => return setAttributeValue(cmd),
        .removeAttribute => return removeAttribute(cmd),
        .setOuterHTML => return setOuterHTML(cmd),
    }
}

// https://chromedevtools.github.io/devtools-protocol/tot/DOM/#method-getDocument
fn getDocument(cmd: *CDP.Command) !void {
    const Params = struct {
        // Matches Chrome's kDefaultDocumentDepth = 2 (#document -> html -> head/body).
        depth: i32 = 2,
        pierce: bool = false,
    };
    const params = try cmd.params(Params) orelse Params{};

    const target = try cmd.target();
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;
    if (cmd.attachedSession()) |attached| {
        attached.set_child_nodes_sent.clearRetainingCapacity();
    }

    const node = try target.node_registry.register(frame.window._document.asNode());
    return cmd.sendResult(.{ .root = try target.nodeWriter(node, .{ .depth = params.depth, .pierce = params.pierce }) }, .{});
}

// Closed set of XPath 1.0 named axes. Matched literally before `::` so
// CSS pseudo-elements (`a::before`, `div::first-line`) don't get
// misrouted to the XPath evaluator just because they have an
// identifier-looking word before `::`.
const xpath_axis_names = std.StaticStringMap(void).initComptime(.{
    .{ "child", {} },
    .{ "descendant", {} },
    .{ "descendant-or-self", {} },
    .{ "self", {} },
    .{ "parent", {} },
    .{ "ancestor", {} },
    .{ "ancestor-or-self", {} },
    .{ "following-sibling", {} },
    .{ "preceding-sibling", {} },
    .{ "following", {} },
    .{ "preceding", {} },
    .{ "attribute", {} },
    .{ "namespace", {} },
});

// Heuristic (decision #2/#9): treat the query as XPath when it begins
// with a path operator or contains an axis specifier; otherwise fall
// through to CSS.
fn isXPathQuery(q: []const u8) bool {
    if (q.len == 0) return false;
    if (q[0] == '/') return true;
    if (q[0] == '.' and q.len > 1 and q[1] == '/') return true;
    if (q[0] == '(' and q.len > 1) {
        if (q[1] == '/') return true;
        if (q[1] == '.' and q.len > 2 and q[2] == '/') return true;
    }
    // For `::` to be an XPath axis separator, the identifier immediately
    // before it must be one of the 13 named axes. Walk back the run of
    // [a-zA-Z-] characters and look it up in the closed set.
    var idx: usize = 0;
    while (std.mem.findPos(u8, q, idx, "::")) |hit| : (idx = hit + 1) {
        if (hit == 0) continue;
        var start = hit;
        while (start > 0) {
            const c = q[start - 1];
            const is_axis_char = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '-';
            if (!is_axis_char) break;
            start -= 1;
        }
        if (start == hit) continue;
        if (xpath_axis_names.has(q[start..hit])) return true;
    }
    return false;
}

// https://chromedevtools.github.io/devtools-protocol/tot/DOM/#method-performSearch
fn performSearch(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        query: []const u8,
        includeUserAgentShadowDOM: ?bool = null,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;
    const root = frame.window._document.asNode();

    if (isXPathQuery(params.query)) {
        const arena = try frame.getArena("DOM.performSearch");
        defer arena.release();
        const nodes = try xpath.searchAll(arena.allocator(), root, params.query, frame);
        return finishSearch(cmd, target, nodes);
    }

    const list = try Selector.querySelectorAll(root, params.query, frame);
    defer list.deinit(frame.page_group);
    return finishSearch(cmd, target, list._nodes);
}

fn finishSearch(cmd: *CDP.Command, target: *CDP.Target, nodes: []const *DOMNode) !void {
    const search = try target.node_search_list.create(nodes);
    try dispatchSetChildNodes(cmd, nodes);
    return cmd.sendResult(.{
        .searchId = search.name,
        .resultCount = @as(u32, @intCast(search.node_ids.len)),
    }, .{});
}

// dispatchSetChildNodes send the setChildNodes event for the whole DOM tree
// hierarchy of each nodes.
// We dispatch event in the reverse order: from the top level to the direct parents.
// We should dispatch a node only if it has never been sent.
fn dispatchSetChildNodes(cmd: *CDP.Command, dom_nodes: []const *DOMNode) !void {
    const arena = cmd.arena;
    const target = try cmd.target();
    const attached = cmd.attachedSession() orelse return error.SessionIdNotLoaded;

    var parents: std.ArrayList(*NodeRegistry.Node) = .empty;
    for (dom_nodes) |dom_node| {
        var current = dom_node;
        while (true) {
            const parent_node = current._parent orelse break;

            const node = try target.node_registry.register(parent_node);
            if (attached.set_child_nodes_sent.contains(node.id)) {
                break;
            }
            try parents.append(arena, node);
            current = parent_node;
        }
    }

    const plen = parents.items.len;
    if (plen == 0) {
        return;
    }

    var i: usize = plen;
    // We're going to iterate in reverse order from how we added them.
    // This ensures that we're emitting the tree of nodes top-down.
    while (i > 0) {
        i -= 1;
        const node = parents.items[i];
        // Although our above loop won't add an already-sent node to `parents`
        // this can still be true because two nodes can share the same parent node
        // so we might have just sent the node a previous iteration of this loop
        const gop = try attached.set_child_nodes_sent.getOrPut(target.cdp.allocator, node.id);
        if (gop.found_existing) continue;

        // If the node has no parent, it's the root node.
        // We don't dispatch event for it because we assume the root node is
        // dispatched via the DOM.getDocument command.
        const dom_parent = node.dom._parent orelse continue;

        // Retrieve the parent from the registry.
        const parent_node = try target.node_registry.register(dom_parent);

        try cmd.sendEvent("DOM.setChildNodes", .{
            .parentId = parent_node.id,
            .nodes = .{try target.nodeWriter(node, .{ .depth = 1 })},
        }, .{
            .session_id = attached.id,
        });
    }
}

// https://chromedevtools.github.io/devtools-protocol/tot/DOM/#method-discardSearchResults
fn discardSearchResults(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        searchId: []const u8,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();

    target.node_search_list.remove(params.searchId);
    return cmd.sendResult(null, .{});
}

// https://chromedevtools.github.io/devtools-protocol/tot/DOM/#method-getSearchResults
fn getSearchResults(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        searchId: []const u8,
        fromIndex: u32,
        toIndex: u32,
    })) orelse return error.InvalidParams;

    if (params.fromIndex >= params.toIndex) {
        return error.BadIndices;
    }

    const target = try cmd.target();

    const search = target.node_search_list.get(params.searchId) orelse {
        return error.SearchResultNotFound;
    };

    const node_ids = search.node_ids;

    if (params.fromIndex >= node_ids.len) return error.BadFromIndex;
    if (params.toIndex > node_ids.len) return error.BadToIndex;

    return cmd.sendResult(.{ .nodeIds = node_ids[params.fromIndex..params.toIndex] }, .{});
}

fn querySelector(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        nodeId: NodeRegistry.Id,
        selector: []const u8,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;

    const node = target.node_registry.lookup_by_id.get(params.nodeId) orelse {
        return cmd.sendError(-32000, "Could not find node with given id", .{});
    };

    // As in Chrome, no match is a nodeId of 0, not an error: clients
    // (chromedp's ByQuery, for one) read 0 as "not found yet" and poll.
    const element = try Selector.querySelector(node.dom, params.selector, frame) orelse {
        return cmd.sendResult(.{ .nodeId = 0 }, .{});
    };
    const dom_node = element.asNode();
    const registered_node = try target.node_registry.register(dom_node);

    // Dispatch setChildNodesEvents to inform the client of the subpart of node tree covering the results.
    var array = [1]*DOMNode{dom_node};
    try dispatchSetChildNodes(cmd, array[0..]);

    return cmd.sendResult(.{
        .nodeId = registered_node.id,
    }, .{});
}

fn querySelectorAll(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        nodeId: NodeRegistry.Id,
        selector: []const u8,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;

    const node = target.node_registry.lookup_by_id.get(params.nodeId) orelse {
        return cmd.sendError(-32000, "Could not find node with given id", .{});
    };

    const selected_nodes = try Selector.querySelectorAll(node.dom, params.selector, frame);
    defer selected_nodes.deinit(frame.page_group);

    const nodes = selected_nodes._nodes;

    const node_ids = try cmd.arena.alloc(NodeRegistry.Id, nodes.len);
    for (nodes, node_ids) |selected_node, *node_id| {
        node_id.* = (try target.node_registry.register(selected_node)).id;
    }

    // Dispatch setChildNodesEvents to inform the client of the subpart of node tree covering the results.
    try dispatchSetChildNodes(cmd, nodes);

    return cmd.sendResult(.{
        .nodeIds = node_ids,
    }, .{});
}

fn resolveNode(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        nodeId: ?NodeRegistry.Id = null,
        backendNodeId: ?u32 = null,
        objectGroup: ?[]const u8 = null,
        executionContextId: ?u32 = null,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    const root = target.mainFrame() orelse return error.FrameNotLoaded;

    const input_node_id = params.nodeId orelse params.backendNodeId orelse return error.InvalidParam;
    const node = lookupNode(&target.node_registry, input_node_id) orelse return error.UnknownNode;

    // Chrome resolves into the named context, else into the main world of the
    // node's own document's frame. Drivers adopt a handle found in a child's
    // utility world into that child's main world this way, so the root's
    // contexts are not enough.
    const js_context = if (params.executionContextId) |context_id|
        findContext(target, root, context_id) orelse return error.ContextNotFound
    else
        // orelse root is safe here since there's no frame-specific state being used
        (node.dom.ownerFrame(root) orelse root).main_js;

    var ls: js.Local.Scope = undefined;
    js_context.localScope(&ls);
    defer ls.deinit();

    // The object id is minted on the command's session; only that session can unwrap it later.
    const inspector_session = try target.inspectorSession(cmd.routing_session_id);

    // node._node is a *DOMNode we need this to be able to find its most derived type e.g. Node -> Element -> HTMLElement
    // So we use the Node.Union when retrieve the value from the environment
    const remote_object = try inspector_session.getRemoteObject(
        &ls.local,
        params.objectGroup orelse "",
        node.dom,
    ) orelse return error.ContextNotFound;
    defer remote_object.deinit();

    const arena = cmd.arena;
    return cmd.sendResult(.{ .object = .{
        .type = try remote_object.getType(arena),
        .subtype = try remote_object.getSubtype(arena),
        .className = try remote_object.getClassName(arena),
        .description = try remote_object.getDescription(arena),
        .objectId = try remote_object.getObjectId(arena),
    } }, .{});
}

// The context the inspector announced under `context_id`: any frame's main
// world, then any isolated world's per-frame contexts.
fn findContext(target: *CDP.Target, root: *Frame, context_id: u32) ?*js.Context {
    if (findMainWorldContext(root, context_id)) |js_context| {
        return js_context;
    }
    for (target.isolated_worlds.items) |isolated_world| {
        for (isolated_world.contexts.items) |fc| {
            if (contextIdOf(fc.context) == context_id) {
                return fc.context;
            }
        }
    }
    return null;
}

fn findMainWorldContext(frame: *Frame, context_id: u32) ?*js.Context {
    if (contextIdOf(frame.main_js) == context_id) {
        return frame.main_js;
    }
    for (frame.child_frames.items) |child| {
        if (findMainWorldContext(child, context_id)) |js_context| {
            return js_context;
        }
    }
    return null;
}

fn contextIdOf(js_context: *js.Context) i32 {
    var ls: js.Local.Scope = undefined;
    js_context.localScope(&ls);
    defer ls.deinit();
    return ls.local.debugContextId();
}

fn describeNode(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        nodeId: ?NodeRegistry.Id = null,
        backendNodeId: ?NodeRegistry.Id = null,
        objectId: ?[]const u8 = null,
        depth: i32 = 0,
        pierce: bool = false,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();

    const node = try getNode(cmd.arena, target, cmd.routing_session_id, params.nodeId, params.backendNodeId, params.objectId);

    return cmd.sendResult(.{ .node = try target.nodeWriter(node, .{ .depth = params.depth, .pierce = params.pierce }) }, .{});
}

// An array of quad vertices, x immediately followed by y for each point, points clock-wise.
// Note Y points downward
// We are assuming the start/endpoint is not repeated.
const Quad = [8]f64;

const BoxModel = struct {
    content: Quad,
    padding: Quad,
    border: Quad,
    margin: Quad,
    width: i32,
    height: i32,
    // shapeOutside: ?ShapeOutsideInfo,
};

// Like Chrome, positions are in the top-level viewport: a node inside an
// iframe is offset by where its frame sits.
// null when the element has no box: display:none on it or an ancestor. A
// zero-size or visibility:hidden element still has one.
fn viewportRect(element: *DOMNode.Element, frame: *Frame) ?DOMNode.Element.DOMRect.Data {
    if (!element.isVisible(frame)) {
        return null;
    }
    return toTopViewport(element.boundingClientRectValuesForVisible(frame), element.asNode(), frame);
}

// `rect` is in the viewport of the frame that owns `node`.
fn toTopViewport(rect_: DOMNode.Element.DOMRect.Data, node: *DOMNode, frame: *Frame) DOMNode.Element.DOMRect.Data {
    var rect = rect_;
    const owner = node.ownerFrame(frame) orelse return rect;
    const point = Frame.user_input.pointInFrame(owner, frame, rect.x, rect.y);
    rect.x = point.x;
    rect.y = point.y;
    return rect;
}

fn rectToQuad(rect: DOMNode.Element.DOMRect.Data) Quad {
    return Quad{
        rect.x,
        rect.y,
        rect.x + rect.width,
        rect.y,
        rect.x + rect.width,
        rect.y + rect.height,
        rect.x,
        rect.y + rect.height,
    };
}

fn scrollIntoViewIfNeeded(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        nodeId: ?NodeRegistry.Id = null,
        backendNodeId: ?u32 = null,
        objectId: ?[]const u8 = null,
        rect: ?DOMNode.Element.DOMRect.Data = null,
    })) orelse return error.InvalidParams;
    // Only 1 of nodeId, backendNodeId, objectId may be set, but chrome just takes the first non-null

    // We retrieve the node to at least check if it exists and is valid.
    const target = try cmd.target();
    const node = try getNode(cmd.arena, target, cmd.routing_session_id, params.nodeId, params.backendNodeId, params.objectId);

    switch (node.dom._type) {
        .element => {
            // Drivers (e.g. Playwright's click) scroll the target into view and
            // then require its content quads to intersect the viewport.
            // `params.rect` (Playwright's click position) is ignored: the faux
            // layout scrolls the whole element into view.
            const frame = target.mainFrame() orelse return error.FrameNotLoaded;
            const element = node.dom.is(DOMNode.Element).?;
            element.scrollIntoViewIfNeeded(null, element.ownerFrame(frame) orelse frame);
        },
        .document => {},
        .cdata => {},
        else => return error.NodeDoesNotHaveGeometry,
    }

    return cmd.sendResult(null, .{});
}

fn lookupNode(registry: *const NodeRegistry, node_id: NodeRegistry.Id) ?*NodeRegistry.Node {
    if (registry.lookup_by_id.get(node_id)) |node| return node;
    if (registry.listMarkerOwner(node_id)) |li| {
        if (AXNode.hasListMarker(li.dom)) return li;
    }
    return null;
}

/// `session_id` belongs to the command; a remote object id only resolves on
/// the inspector session that minted it.
pub fn getNode(arena: Allocator, target: *CDP.Target, session_id: ?[]const u8, node_id: ?NodeRegistry.Id, backend_node_id: ?NodeRegistry.Id, object_id: ?[]const u8) !*NodeRegistry.Node {
    const input_node_id = node_id orelse backend_node_id;
    if (input_node_id) |input_node_id_| {
        return lookupNode(&target.node_registry, input_node_id_) orelse return error.NodeNotFound;
    }
    if (object_id) |object_id_| {
        const frame = target.mainFrame() orelse return error.FrameNotLoaded;
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        // Retrieve the object from which ever context it is in.
        const inspector_session = try target.inspectorSession(session_id);
        const parser_node = try inspector_session.getNodePtr(arena, object_id_, &ls.local);
        return try target.node_registry.register(@ptrCast(@alignCast(parser_node)));
    }
    return error.MissingParams;
}

// https://chromedevtools.github.io/devtools-protocol/tot/DOM/#method-getContentQuads
// Related to: https://drafts.csswg.org/cssom-view/#the-geometryutils-interface
fn getContentQuads(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        nodeId: ?NodeRegistry.Id = null,
        backendNodeId: ?NodeRegistry.Id = null,
        objectId: ?[]const u8 = null,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;

    const node = try getNode(cmd.arena, target, cmd.routing_session_id, params.nodeId, params.backendNodeId, params.objectId);

    // TODO implement for document.
    // Most likely document would require some hierachgy in the renderer. It is left unimplemented till we have a good example.
    // Elements like SVGElement may have multiple quads.

    // Text gives one quad: the bounding box of all its lines. Chrome gives
    // one quad per line, but the layout only measures the whole box.
    const rect = if (node.dom.is(DOMNode.Element)) |element|
        viewportRect(element, frame) orelse return cmd.sendError(-32000, "Could not compute content quads.", .{})
    else if (node.dom.is(DOMNode.CData.Text)) |text|
        textViewportRect(text, frame) orelse return cmd.sendError(-32000, "Could not compute content quads.", .{})
    else
        return cmd.sendError(-32000, "Could not compute content quads.", .{});

    return cmd.sendResult(.{ .quads = &.{rectToQuad(rect)} }, .{});
}

// The bounding box of all the text's lines, in the top-level viewport.
// null when the text has no box: a hidden parent, only whitespace.
fn textViewportRect(text: *DOMNode.CData.Text, frame: *Frame) ?DOMNode.Element.DOMRect.Data {
    const cdata = text.asCData();
    const rect = Range.textRect(cdata, frame) orelse return null;
    return toTopViewport(rect, cdata.asNode(), frame);
}

fn getBoxModel(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        nodeId: ?NodeRegistry.Id = null,
        backendNodeId: ?u32 = null,
        objectId: ?[]const u8 = null,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;

    const node = try getNode(cmd.arena, target, cmd.routing_session_id, params.nodeId, params.backendNodeId, params.objectId);

    // TODO implement for document.
    // Text gets the bounding box of its lines, as in Chrome.
    const rect = if (node.dom.is(DOMNode.Element)) |element|
        viewportRect(element, frame) orelse return cmd.sendError(-32000, "Could not compute box model.", .{})
    else if (node.dom.is(DOMNode.CData.Text)) |text|
        textViewportRect(text, frame) orelse return cmd.sendError(-32000, "Could not compute box model.", .{})
    else
        return cmd.sendError(-32000, "Could not compute box model.", .{});

    // TODO: the content, padding and margin quads are the border box's.
    // Drivers read `border` for boundingBox(), so it must not be zero.
    const quad = rectToQuad(rect);

    return cmd.sendResult(.{ .model = BoxModel{
        .content = quad,
        .padding = quad,
        .border = quad,
        .margin = quad,
        .width = @trunc(rect.width),
        .height = @trunc(rect.height),
    } }, .{});
}

fn requestChildNodes(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        nodeId: NodeRegistry.Id,
        depth: i32 = 1,
        pierce: bool = false,
    })) orelse return error.InvalidParams;

    if (params.depth == 0) return error.InvalidParams;
    const target = try cmd.target();
    const attached = cmd.attachedSession() orelse return error.SessionIdNotLoaded;
    const node = target.node_registry.lookup_by_id.get(params.nodeId) orelse {
        return error.InvalidNode;
    };

    try cmd.sendEvent("DOM.setChildNodes", .{
        .parentId = node.id,
        .nodes = try target.nodeWriter(node, .{ .depth = params.depth, .exclude_root = true, .pierce = params.pierce }),
    }, .{
        .session_id = attached.id,
    });

    return cmd.sendResult(null, .{});
}

fn getFrameOwner(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        frameId: []const u8,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    const frame_id = try id.parseFrameId(params.frameId);

    const frame = target.findFrame(frame_id) orelse {
        return cmd.sendError(-32000, "Frame with the given id does not belong to the target.", .{});
    };

    // The element hosting the frame, as in Chrome; the main frame has none.
    // Clients (Stagehand's frameLocator, Playwright's contentFrame) match this
    // backendNodeId against the <iframe> they resolved in the parent.
    const iframe = frame.iframe orelse {
        return cmd.sendError(-32000, "Frame with the given id does not belong to the target.", .{});
    };

    const node = try target.node_registry.register(iframe.asNode());
    return cmd.sendResult(.{ .nodeId = node.id, .backendNodeId = node.id }, .{});
}

fn getOuterHTML(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        nodeId: ?NodeRegistry.Id = null,
        backendNodeId: ?NodeRegistry.Id = null,
        objectId: ?[]const u8 = null,
        includeShadowDOM: bool = false,
    })) orelse return error.InvalidParams;

    if (params.includeShadowDOM) {
        log.debug(.not_implemented, "DOM.getOuterHTML", .{ .param = "includeShadowDOM" });
    }
    const target = try cmd.target();
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;

    const node = try getNode(cmd.arena, target, cmd.routing_session_id, params.nodeId, params.backendNodeId, params.objectId);

    var aw = std.Io.Writer.Allocating.init(cmd.arena);
    try dump.deep(node.dom, .{}, &aw.writer, frame);

    return cmd.sendResult(.{ .outerHTML = aw.written() }, .{});
}

fn requestNode(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        objectId: []const u8,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    const node = try getNode(cmd.arena, target, cmd.routing_session_id, null, null, params.objectId);

    return cmd.sendResult(.{ .nodeId = node.id }, .{});
}

// https://chromedevtools.github.io/devtools-protocol/tot/DOM/#method-pushNodesByBackendIdsToFrontend
fn pushNodesByBackendIdsToFrontend(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        backendNodeIds: []const NodeRegistry.Id,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;

    if (!target.node_registry.lookup_by_node.contains(frame.window._document.asNode())) {
        return cmd.sendError(-32000, "Document needs to be requested first", .{});
    }

    const node_ids = try cmd.arena.alloc(NodeRegistry.Id, params.backendNodeIds.len);
    var dom_nodes: std.ArrayList(*DOMNode) = try .initCapacity(cmd.arena, node_ids.len);
    for (params.backendNodeIds, node_ids) |backend_node_id, *node_id| {
        // As in Chrome, an id that is unknown, or whose document has no frame
        // anymore, is a nodeId of 0, not an error.
        node_id.* = 0;
        const node = target.node_registry.lookup_by_id.get(backend_node_id) orelse continue;
        if (node.dom.ownerFrame(frame) == null) continue;

        node_id.* = node.id;
        dom_nodes.appendAssumeCapacity(node.dom);
    }

    // Dispatch setChildNodesEvents to inform the client of the subpart of node tree covering the results.
    try dispatchSetChildNodes(cmd, dom_nodes.items);

    return cmd.sendResult(.{ .nodeIds = node_ids }, .{});
}

// https://chromedevtools.github.io/devtools-protocol/tot/DOM/#method-setFileInputFiles
fn setFileInputFiles(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        files: []const []const u8,
        nodeId: ?NodeRegistry.Id = null,
        backendNodeId: ?NodeRegistry.Id = null,
        objectId: ?[]const u8 = null,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    const root = target.mainFrame() orelse return error.FrameNotLoaded;

    const node = try getNode(cmd.arena, target, cmd.routing_session_id, params.nodeId, params.backendNodeId, params.objectId);
    const element = node.dom.is(DOMNode.Element) orelse return error.NodeIsNotAnElement;
    const input = element.is(Input) orelse return error.NotAnInputElement;
    if (input._input_type != .file) return error.NotAFileInput;
    // input/change fire through the owner frame's EventManager.
    const frame = element.ownerFrame(root) orelse return error.InvalidNodeId;

    const files = try file_input.loadFromDisk(cmd.arena, frame.page, params.files);
    try input.selectFiles(files, frame);

    return cmd.sendResult(null, .{});
}

fn focus(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        nodeId: ?NodeRegistry.Id = null,
        backendNodeId: ?NodeRegistry.Id = null,
        objectId: ?[]const u8 = null,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;

    const node = try getNode(cmd.arena, target, cmd.routing_session_id, params.nodeId, params.backendNodeId, params.objectId);
    const element = node.dom.is(DOMNode.Element) orelse return error.NodeIsNotAnElement;
    if (element.isFocusable(frame) == false) {
        return cmd.sendError(-32000, "Element is not focusable", .{});
    }
    try element.focus(frame);

    return cmd.sendResult(null, .{});
}

// https://chromedevtools.github.io/devtools-protocol/tot/DOM/#method-getAttributes
// Names and values interleaved, as in a node's `attributes`.
fn getAttributes(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        nodeId: NodeRegistry.Id,
    })) orelse return error.InvalidParams;

    const element = try elementOf(cmd, params.nodeId);
    const entries = element.attributeEntries();
    const attributes = try cmd.arena.alloc([]const u8, entries.len * 2);
    for (entries, 0..) |*attr, i| {
        attributes[i * 2] = attr.name();
        attributes[i * 2 + 1] = attr.value();
    }
    return cmd.sendResult(.{ .attributes = attributes }, .{});
}

// https://chromedevtools.github.io/devtools-protocol/tot/DOM/#method-setAttributeValue
fn setAttributeValue(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        nodeId: NodeRegistry.Id,
        name: []const u8,
        value: []const u8,
    })) orelse return error.InvalidParams;

    const element = try elementOf(cmd, params.nodeId);
    const frame = try elementFrame(cmd, element);
    {
        const ce_checkpoint = frame._ce_reactions.push();
        defer frame._ce_reactions.popAndInvoke(ce_checkpoint, frame);
        element.setAttribute(.wrap(params.name), .wrap(params.value), frame) catch |err| switch (err) {
            error.InvalidCharacterError => return cmd.sendError(-32000, "Invalid attribute name", .{}),
            else => return err,
        };
    }
    return cmd.sendResult(null, .{});
}

// https://chromedevtools.github.io/devtools-protocol/tot/DOM/#method-removeAttribute
fn removeAttribute(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        nodeId: NodeRegistry.Id,
        name: []const u8,
    })) orelse return error.InvalidParams;

    const element = try elementOf(cmd, params.nodeId);
    const frame = try elementFrame(cmd, element);
    {
        const ce_checkpoint = frame._ce_reactions.push();
        defer frame._ce_reactions.popAndInvoke(ce_checkpoint, frame);
        try element.removeAttribute(.wrap(params.name), frame);
    }
    return cmd.sendResult(null, .{});
}

// https://chromedevtools.github.io/devtools-protocol/tot/DOM/#method-setOuterHTML
// The element is replaced as by its outerHTML setter: the nodes parsed from
// the markup take its place, and its nodeId no longer reaches the page.
fn setOuterHTML(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        nodeId: NodeRegistry.Id,
        outerHTML: []const u8,
    })) orelse return error.InvalidParams;

    const element = try elementOf(cmd, params.nodeId);
    const frame = try elementFrame(cmd, element);
    {
        const ce_checkpoint = frame._ce_reactions.push();
        defer frame._ce_reactions.popAndInvoke(ce_checkpoint, frame);
        try element.setOuterHTML(params.outerHTML, frame);
    }
    return cmd.sendResult(null, .{});
}

// The element a command's nodeId names
fn elementOf(cmd: *CDP.Command, node_id: NodeRegistry.Id) !*DOMNode.Element {
    const target = try cmd.target();
    const node = try getNode(cmd.arena, target, cmd.routing_session_id, node_id, null, null);
    return node.dom.is(DOMNode.Element) orelse error.NodeIsNotAnElement;
}

// The frame to edit an element with: its own, so that the observers and the
// custom elements of an iframe see the change.
fn elementFrame(cmd: *CDP.Command, element: *const DOMNode.Element) !*Frame {
    const main_frame = (try cmd.target()).mainFrame() orelse return error.FrameNotLoaded;
    return element.ownerFrame(main_frame) orelse main_frame;
}

// https://chromedevtools.github.io/devtools-protocol/tot/DOM/#method-getNodeForLocation
fn getNodeForLocation(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        x: i32,
        y: i32,
        // Lightpanda has no user agent shadow roots: nothing to retarget.
        includeUserAgentShadowDOM: bool = false,
        ignorePointerEventsNone: bool = false,
    })) orelse return error.InvalidParams;

    if (params.ignorePointerEventsNone) {
        log.debug(.not_implemented, "DOM.getNodeForLocation", .{ .param = "ignorePointerEventsNone" });
    }

    const target = try cmd.target();
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;

    // As in Chrome, x and y are in the main frame's document: take its scroll
    // off to get a viewport point. Like a mouse event, the hit goes into
    // iframes and shadow trees.
    const x = @as(f64, @floatFromInt(params.x)) - @as(f64, @floatFromInt(frame.window.getScrollX()));
    const y = @as(f64, @floatFromInt(params.y)) - @as(f64, @floatFromInt(frame.window.getScrollY()));
    const hit = try Frame.user_input.mouseHitTest(frame, x, y);
    const element = hit.target orelse {
        return cmd.sendError(-32000, "No node found at given location", .{});
    };

    const dom_node = element.asNode();
    const node = try target.node_registry.register(dom_node);
    // Send the path to the node so the client can use its nodeId.
    var array = [1]*DOMNode{dom_node};
    try dispatchSetChildNodes(cmd, array[0..]);

    return cmd.sendResult(.{
        .backendNodeId = node.id,
        .frameId = &id.toFrameId(hit.frame._frame_id),
        .nodeId = node.id,
    }, .{});
}

const testing = @import("../testing.zig");
test "cdp.dom: getSearchResults unknown search id" {
    var ctx = try testing.context();
    defer ctx.deinit();

    try ctx.processMessage(.{
        .id = 8,
        .method = "DOM.getSearchResults",
        .params = .{ .searchId = "Nope", .fromIndex = 0, .toIndex = 10 },
    });
    try ctx.expectSentError(-31998, "BrowserContextNotLoaded", .{ .id = 8 });
}

test "cdp.dom: search flow" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "cdp/dom1.html" });

    try ctx.processMessage(.{
        .id = 12,
        .method = "DOM.performSearch",
        .params = .{ .query = "p" },
    });
    try ctx.expectSentResult(.{ .searchId = "0", .resultCount = 2 }, .{ .id = 12 });

    {
        // getSearchResults
        try ctx.processMessage(.{
            .id = 13,
            .method = "DOM.getSearchResults",
            .params = .{ .searchId = "0", .fromIndex = 0, .toIndex = 2 },
        });
        try ctx.expectSentResult(.{ .nodeIds = &.{ 1, 2 } }, .{ .id = 13 });

        // different fromIndex
        try ctx.processMessage(.{
            .id = 14,
            .method = "DOM.getSearchResults",
            .params = .{ .searchId = "0", .fromIndex = 1, .toIndex = 2 },
        });
        try ctx.expectSentResult(.{ .nodeIds = &.{2} }, .{ .id = 14 });

        // different toIndex
        try ctx.processMessage(.{
            .id = 15,
            .method = "DOM.getSearchResults",
            .params = .{ .searchId = "0", .fromIndex = 0, .toIndex = 1 },
        });
        try ctx.expectSentResult(.{ .nodeIds = &.{1} }, .{ .id = 15 });
    }

    try ctx.processMessage(.{
        .id = 16,
        .method = "DOM.discardSearchResults",
        .params = .{ .searchId = "0" },
    });
    try ctx.expectSentResult(null, .{ .id = 16 });

    // make sure the delete actually did something
    try ctx.processMessage(.{
        .id = 17,
        .method = "DOM.getSearchResults",
        .params = .{ .searchId = "0", .fromIndex = 0, .toIndex = 1 },
    });
    try ctx.expectSentError(-31998, "SearchResultNotFound", .{ .id = 17 });
}

test "cdp.dom: performSearch with XPath" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "cdp/perform_search_xpath.html" });

    try ctx.processMessage(.{
        .id = 20,
        .method = "DOM.performSearch",
        .params = .{ .query = "//p" },
    });
    try ctx.expectSentResult(.{ .searchId = "0", .resultCount = 3 }, .{ .id = 20 });

    try ctx.processMessage(.{
        .id = 21,
        .method = "DOM.performSearch",
        .params = .{ .query = "descendant::p" },
    });
    try ctx.expectSentResult(.{ .searchId = "1", .resultCount = 3 }, .{ .id = 21 });

    try ctx.processMessage(.{
        .id = 22,
        .method = "DOM.performSearch",
        .params = .{ .query = "//*[@id='outer']" },
    });
    try ctx.expectSentResult(.{ .searchId = "2", .resultCount = 1 }, .{ .id = 22 });

    try ctx.processMessage(.{
        .id = 23,
        .method = "DOM.performSearch",
        .params = .{ .query = "p" },
    });
    try ctx.expectSentResult(.{ .searchId = "3", .resultCount = 3 }, .{ .id = 23 });

    try ctx.processMessage(.{
        .id = 24,
        .method = "DOM.performSearch",
        .params = .{ .query = "div p" },
    });
    try ctx.expectSentResult(.{ .searchId = "4", .resultCount = 2 }, .{ .id = 24 });
}

test "cdp.dom: focus makes the node activeElement and routes key events to it" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "DOM.performSearch", .params = .{ .query = "#keyTarget" } });
    try ctx.expectSentResult(.{ .searchId = "0", .resultCount = 1 }, .{ .id = 1 });
    try ctx.processMessage(.{
        .id = 2,
        .method = "DOM.getSearchResults",
        .params = .{ .searchId = "0", .fromIndex = 0, .toIndex = 1 },
    });
    try ctx.expectSentResult(.{ .nodeIds = &.{1} }, .{ .id = 2 });

    try ctx.processMessage(.{ .id = 3, .method = "DOM.focus", .params = .{ .nodeId = 1 } });
    try ctx.expectSentResult(null, .{ .id = 3 });

    var result = try ls.local.compileAndRun("document.activeElement.id === 'keyTarget'", null);
    try testing.expect(result.isTrue());

    try ctx.processMessage(.{
        .id = 4,
        .method = "Input.dispatchKeyEvent",
        .params = .{ .type = "keyDown", .key = "a", .text = "a" },
    });
    result = try ls.local.compileAndRun("window.keyPressed === 'a' && document.getElementById('keyTarget').value === 'a'", null);
    try testing.expect(result.isTrue());
}

test "cdp.dom: scrollIntoViewIfNeeded brings the node's quads into the viewport" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "DOM.performSearch", .params = .{ .query = "#btn" } });
    try ctx.expectSentResult(.{ .searchId = "0", .resultCount = 1 }, .{ .id = 1 });
    try ctx.processMessage(.{
        .id = 2,
        .method = "DOM.getSearchResults",
        .params = .{ .searchId = "0", .fromIndex = 0, .toIndex = 1 },
    });
    try ctx.expectSentResult(.{ .nodeIds = &.{1} }, .{ .id = 2 });

    // Push the target below the fold.
    _ = try ls.local.compileAndRun(
        \\const far = document.getElementById('btn');
        \\for (let i = 0; i < 300; i++) document.body.insertBefore(document.createElement('p'), far);
    , null);
    try testing.expect((try ls.local.compileAndRun("far.getBoundingClientRect().top > window.innerHeight", null)).isTrue());

    try ctx.processMessage(.{ .id = 3, .method = "DOM.scrollIntoViewIfNeeded", .params = .{ .nodeId = 1 } });
    try ctx.expectSentResult(null, .{ .id = 3 });

    const rect = "far.getBoundingClientRect()";
    try testing.expect((try ls.local.compileAndRun("window.scrollY > 0 && " ++ rect ++ ".top >= 0 && " ++ rect ++ ".bottom <= window.innerHeight", null)).isTrue());
    try testing.expect((try ls.local.compileAndRun("document.elementFromPoint(" ++ rect ++ ".x, " ++ rect ++ ".y) === far", null)).isTrue());
}

test "cdp.dom: scrollIntoViewIfNeeded scrolls the containers the node is in" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    try ctx.processMessage(.{ .id = 1, .method = "DOM.performSearch", .params = .{ .query = "#btn" } });
    try ctx.expectSentResult(.{ .searchId = "0", .resultCount = 1 }, .{ .id = 1 });
    try ctx.processMessage(.{
        .id = 2,
        .method = "DOM.getSearchResults",
        .params = .{ .searchId = "0", .fromIndex = 0, .toIndex = 1 },
    });
    try ctx.expectSentResult(.{ .nodeIds = &.{1} }, .{ .id = 2 });

    // Inside the window, but below the fold of a scrolling list: clipped
    // from a click at its box until the list scrolls
    _ = try ls.local.compileAndRun(
        \\const far = document.getElementById('btn');
        \\const list = document.createElement('div');
        \\list.style.cssText = 'height:50px; overflow:auto';
        \\list.innerHTML = '<div style="height:200px"></div>';
        \\far.before(list);
        \\list.appendChild(far);
    , null);
    const rect = "far.getBoundingClientRect()";
    try testing.expect((try ls.local.compileAndRun(rect ++ ".bottom <= window.innerHeight && document.elementFromPoint(" ++ rect ++ ".x + 1, " ++ rect ++ ".y + 1) !== far", null)).isTrue());

    try ctx.processMessage(.{ .id = 3, .method = "DOM.scrollIntoViewIfNeeded", .params = .{ .nodeId = 1 } });
    try ctx.expectSentResult(null, .{ .id = 3 });

    try testing.expect((try ls.local.compileAndRun("list.scrollTop > 0 && window.scrollY === 0", null)).isTrue());
    try testing.expect((try ls.local.compileAndRun("document.elementFromPoint(" ++ rect ++ ".x + 1, " ++ rect ++ ".y + 1) === far", null)).isTrue());
}

test "cdp.dom: getAttributes, setAttributeValue, removeAttribute and setOuterHTML" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "cdp/dom_attributes.html" });

    try ctx.processMessage(.{ .id = 1, .method = "DOM.performSearch", .params = .{ .query = "#box" } });
    try ctx.expectSentResult(.{ .searchId = "0", .resultCount = 1 }, .{ .id = 1 });
    try ctx.processMessage(.{ .id = 2, .method = "DOM.getSearchResults", .params = .{ .searchId = "0", .fromIndex = 0, .toIndex = 1 } });
    try ctx.expectSentResult(.{ .nodeIds = &.{1} }, .{ .id = 2 });

    try ctx.processMessage(.{ .id = 3, .method = "DOM.getAttributes", .params = .{ .nodeId = 1 } });
    try ctx.expectSentResult(.{ .attributes = &.{ "id", "box", "class", "a", "data-x", "1" } }, .{ .id = 3 });

    // An existing attribute keeps its place, a new one goes last
    try ctx.processMessage(.{ .id = 4, .method = "DOM.setAttributeValue", .params = .{ .nodeId = 1, .name = "data-x", .value = "2" } });
    try ctx.expectSentResult(null, .{ .id = 4 });
    try ctx.processMessage(.{ .id = 5, .method = "DOM.setAttributeValue", .params = .{ .nodeId = 1, .name = "title", .value = "a longer title value" } });
    try ctx.expectSentResult(null, .{ .id = 5 });
    try ctx.processMessage(.{ .id = 6, .method = "DOM.setAttributeValue", .params = .{ .nodeId = 1, .name = "1 bad", .value = "x" } });
    try ctx.expectSentError(-32000, "Invalid attribute name", .{ .id = 6 });

    try ctx.processMessage(.{ .id = 7, .method = "DOM.removeAttribute", .params = .{ .nodeId = 1, .name = "class" } });
    try ctx.expectSentResult(null, .{ .id = 7 });
    // Removing one that isn't there is no error, as in Chrome
    try ctx.processMessage(.{ .id = 8, .method = "DOM.removeAttribute", .params = .{ .nodeId = 1, .name = "missing" } });
    try ctx.expectSentResult(null, .{ .id = 8 });

    try ctx.processMessage(.{ .id = 9, .method = "DOM.getAttributes", .params = .{ .nodeId = 1 } });
    try ctx.expectSentResult(.{ .attributes = &.{ "id", "box", "data-x", "2", "title", "a longer title value" } }, .{ .id = 9 });

    // The page's own DOM sees the changes
    try ctx.processMessage(.{ .id = 10, .method = "Runtime.evaluate", .params = .{ .expression = "document.querySelector('#box').title + ',' + document.querySelector('#box').className", .returnByValue = true } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "a longer title value," } }, .{ .id = 10 });

    try ctx.processMessage(.{ .id = 11, .method = "DOM.setOuterHTML", .params = .{ .nodeId = 1, .outerHTML = "<section id=\"new\">x</section><i></i>" } });
    try ctx.expectSentResult(null, .{ .id = 11 });
    try ctx.processMessage(.{ .id = 12, .method = "Runtime.evaluate", .params = .{ .expression = "[!!document.querySelector('#box'), document.body.firstElementChild.outerHTML, document.body.children.length].join()", .returnByValue = true } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "false,<section id=\"new\">x</section>,3" } }, .{ .id = 12 });
}

test "cdp.dom: attribute and outerHTML edits run the reactions of the element's own frame" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "cdp/dom_edit_iframe.html" });
    const target = try testing.firstTarget(bc);
    const main = target.mainFrame().?;
    const child = main.child_frames.items[0];

    const element = child.window._document.getElementById("ce").?;
    const node = try target.node_registry.register(element.asNode());
    const take_log = "document.querySelector('iframe').contentWindow.takeLog()";

    // The callback has run when the reply is sent
    try ctx.processMessage(.{ .id = 1, .method = "DOM.setAttributeValue", .params = .{ .nodeId = node.id, .name = "foo", .value = "2" } });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try ctx.processMessage(.{ .id = 2, .method = "Runtime.evaluate", .params = .{ .expression = take_log, .returnByValue = true } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "attr:1>2 records:attributes" } }, .{ .id = 2 });

    try ctx.processMessage(.{ .id = 3, .method = "DOM.removeAttribute", .params = .{ .nodeId = node.id, .name = "foo" } });
    try ctx.expectSentResult(null, .{ .id = 3 });
    try ctx.processMessage(.{ .id = 4, .method = "Runtime.evaluate", .params = .{ .expression = take_log, .returnByValue = true } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "attr:2>null records:attributes" } }, .{ .id = 4 });

    try ctx.processMessage(.{ .id = 5, .method = "DOM.setOuterHTML", .params = .{ .nodeId = node.id, .outerHTML = "<p>new</p>" } });
    try ctx.expectSentResult(null, .{ .id = 5 });
    try ctx.processMessage(.{ .id = 6, .method = "Runtime.evaluate", .params = .{ .expression = take_log, .returnByValue = true } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "disconnected records:childList" } }, .{ .id = 6 });
}

test "cdp.dom: focus errors on an element that can't take focus" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "mcp_actions.html" });
    const frame = (try testing.firstTarget(bc)).mainFrame().?;

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    // #btn not rendered, #inp disabled, #hoverTarget a plain <div>.
    _ = try ls.local.compileAndRun(
        \\document.getElementById('btn').style.display = 'none';
        \\document.getElementById('inp').disabled = true;
    , null);

    try ctx.processMessage(.{ .id = 1, .method = "DOM.performSearch", .params = .{ .query = "#btn, #inp, #hoverTarget" } });
    try ctx.expectSentResult(.{ .searchId = "0", .resultCount = 3 }, .{ .id = 1 });
    try ctx.processMessage(.{
        .id = 2,
        .method = "DOM.getSearchResults",
        .params = .{ .searchId = "0", .fromIndex = 0, .toIndex = 3 },
    });
    try ctx.expectSentResult(.{ .nodeIds = &.{ 1, 2, 3 } }, .{ .id = 2 });

    try ctx.processMessage(.{ .id = 3, .method = "DOM.focus", .params = .{ .nodeId = 1 } });
    try ctx.expectSentError(-32000, "Element is not focusable", .{ .id = 3 });
    try ctx.processMessage(.{ .id = 4, .method = "DOM.focus", .params = .{ .nodeId = 2 } });
    try ctx.expectSentError(-32000, "Element is not focusable", .{ .id = 4 });
    try ctx.processMessage(.{ .id = 5, .method = "DOM.focus", .params = .{ .nodeId = 3 } });
    try ctx.expectSentError(-32000, "Element is not focusable", .{ .id = 5 });

    const result = try ls.local.compileAndRun("document.activeElement === document.body", null);
    try testing.expect(result.isTrue());
}

test "cdp.dom: setFileInputFiles on file input" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "cdp/input_file.html" });

    // Find the file input via performSearch → getSearchResults.
    try ctx.processMessage(.{
        .id = 1,
        .method = "DOM.performSearch",
        .params = .{ .query = "input" },
    });
    try ctx.expectSentResult(.{ .searchId = "0", .resultCount = 1 }, .{ .id = 1 });

    try ctx.processMessage(.{
        .id = 2,
        .method = "DOM.getSearchResults",
        .params = .{ .searchId = "0", .fromIndex = 0, .toIndex = 1 },
    });
    try ctx.expectSentResult(.{ .nodeIds = &.{1} }, .{ .id = 2 });

    // Drop a temp file we can upload.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const f = try tmp.dir.createFile(lp.io, "upload.txt", .{ .truncate = true });
        defer f.close(lp.io);
        try f.writeStreamingAll(lp.io, "hello upload");
    }

    try ctx.processMessage(.{
        .id = 3,
        .method = "DOM.setFileInputFiles",
        .params = .{
            .nodeId = 1,
            .files = &[_][]const u8{try testing.tmpPath(&tmp, "upload.txt")},
        },
    });
    try ctx.expectSentResult(null, .{ .id = 3 });
}

test "cdp.dom: setFileInputFiles exposes files to JS" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "cdp/input_file.html" });

    try ctx.processMessage(.{ .id = 1, .method = "DOM.performSearch", .params = .{ .query = "input" } });
    try ctx.expectSentResult(.{ .searchId = "0", .resultCount = 1 }, .{ .id = 1 });
    try ctx.processMessage(.{
        .id = 2,
        .method = "DOM.getSearchResults",
        .params = .{ .searchId = "0", .fromIndex = 0, .toIndex = 1 },
    });
    try ctx.expectSentResult(.{ .nodeIds = &.{1} }, .{ .id = 2 });

    // Two files, so we can assert ordering as well as identity and iteration.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const a = try tmp.dir.createFile(lp.io, "a.txt", .{ .truncate = true });
        defer a.close(lp.io);
        try a.writeStreamingAll(lp.io, "aaa");
        const b = try tmp.dir.createFile(lp.io, "b.txt", .{ .truncate = true });
        defer b.close(lp.io);
        try b.writeStreamingAll(lp.io, "bbbb");
    }

    const frame = (try testing.firstTarget(bc)).mainFrame().?;
    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    // Listen on `document` so reaching the handler also proves the events
    // bubbled up from the input. Record interface + bubbles + order + target.
    _ = try ls.local.compileAndRun(
        \\window.__evts = [];
        \\const rec = (e) => window.__evts.push(
        \\  [e.type, e instanceof InputEvent, e.bubbles, e.target.id].join(':'));
        \\document.addEventListener('input', rec);
        \\document.addEventListener('change', rec);
    , null);

    try ctx.processMessage(.{
        .id = 3,
        .method = "DOM.setFileInputFiles",
        .params = .{
            .nodeId = 1,
            .files = &[_][]const u8{ try testing.tmpPath(&tmp, "a.txt"), try testing.tmpPath(&tmp, "b.txt") },
        },
    });
    try ctx.expectSentResult(null, .{ .id = 3 });

    // The only way to observe a populated FileList from JS: set it via CDP,
    // then read it back. Covers length, item(), the indexed getter and the
    // iterator (spread / Array.from), which can't be exercised on an empty list.
    // Also asserts the fired events: `input` then `change`, both plain bubbling
    // Events (not InputEvents) targeting the input.
    const result = try ls.local.compileAndRun(
        \\const f = document.getElementById('upload');
        \\f.files.length === 2 &&
        \\f.files.item(0).name === 'a.txt' &&
        \\f.files[0] instanceof File && f.files[0].name === 'a.txt' &&
        \\f.files[1].name === 'b.txt' &&
        \\f.files[2] === undefined &&
        \\[...f.files].map((x) => x.name).join(',') === 'a.txt,b.txt' &&
        \\Array.from(f.files, (x) => x.name).join(',') === 'a.txt,b.txt' &&
        \\Object.keys(f.files).join(',') === '0,1' &&
        \\window.__evts.join(',') === 'input:false:true:upload,change:false:true:upload'
    , null);
    try testing.expect(result.isTrue());
}

test "cdp.dom: setFileInputFiles rejects non-input node" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "cdp/dom1.html" });

    // dom1.html has <p> elements — pick one by search.
    try ctx.processMessage(.{
        .id = 1,
        .method = "DOM.performSearch",
        .params = .{ .query = "p" },
    });
    try ctx.expectSentResult(.{ .searchId = "0", .resultCount = 2 }, .{ .id = 1 });

    try ctx.processMessage(.{
        .id = 2,
        .method = "DOM.getSearchResults",
        .params = .{ .searchId = "0", .fromIndex = 0, .toIndex = 1 },
    });
    try ctx.expectSentResult(.{ .nodeIds = &.{1} }, .{ .id = 2 });

    try ctx.processMessage(.{
        .id = 3,
        .method = "DOM.setFileInputFiles",
        .params = .{
            .nodeId = 1,
            .files = &[_][]const u8{".zig-cache/tmp/upload.txt"},
        },
    });
    try ctx.expectSentError(-31998, "NotAnInputElement", .{ .id = 3 });
}

test "cdp.dom: setFileInputFiles requires a node identifier" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "cdp/input_file.html" });

    try ctx.processMessage(.{
        .id = 1,
        .method = "DOM.setFileInputFiles",
        .params = .{
            .files = &[_][]const u8{".zig-cache/tmp/upload.txt"},
        },
    });
    try ctx.expectSentError(-31998, "MissingParams", .{ .id = 1 });
}

test "cdp.dom: setFileInputFiles errors when a path is missing" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "cdp/input_file.html" });

    try ctx.processMessage(.{ .id = 1, .method = "DOM.performSearch", .params = .{ .query = "input" } });
    try ctx.expectSentResult(.{ .searchId = "0", .resultCount = 1 }, .{ .id = 1 });
    try ctx.processMessage(.{
        .id = 2,
        .method = "DOM.getSearchResults",
        .params = .{ .searchId = "0", .fromIndex = 0, .toIndex = 1 },
    });
    try ctx.expectSentResult(.{ .nodeIds = &.{1} }, .{ .id = 2 });

    // First path exists, second does not: the first File is created then must be
    // freed when the second read fails (the test runner panics on a leak).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const f = try tmp.dir.createFile(lp.io, "upload.txt", .{ .truncate = true });
        defer f.close(lp.io);
        try f.writeStreamingAll(lp.io, "hello upload");
    }

    try ctx.processMessage(.{
        .id = 3,
        .method = "DOM.setFileInputFiles",
        .params = .{
            .nodeId = 1,
            .files = &[_][]const u8{ try testing.tmpPath(&tmp, "upload.txt"), try testing.tmpPath(&tmp, "does-not-exist.txt") },
        },
    });
    try ctx.expectSentError(-31998, "FileNotFound", .{ .id = 3 });
}

test "cdp.dom: focus and setFileInputFiles fire in the node's own frame" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "cdp/input_iframe.html" });
    const target = try testing.firstTarget(bc);
    const child = target.mainFrame().?.child_frames.items[0];

    const text = child.document.getElementById("text") orelse unreachable;
    const upload = child.document.getElementById("upload") orelse unreachable;
    const text_node = try target.node_registry.register(text.asNode());
    const upload_node = try target.node_registry.register(upload.asNode());

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const f = try tmp.dir.createFile(lp.io, "upload.txt", .{ .truncate = true });
        defer f.close(lp.io);
        try f.writeStreamingAll(lp.io, "hello upload");
    }

    try ctx.processMessage(.{ .id = 1, .method = "DOM.focus", .params = .{ .nodeId = text_node.id } });
    try ctx.expectSentResult(null, .{ .id = 1 });
    try ctx.processMessage(.{
        .id = 2,
        .method = "DOM.setFileInputFiles",
        .params = .{
            .nodeId = upload_node.id,
            .files = &[_][]const u8{try testing.tmpPath(&tmp, "upload.txt")},
        },
    });
    try ctx.expectSentResult(null, .{ .id = 2 });

    // The child's listeners only see events dispatched through its own frame.
    var ls: lp.js.Local.Scope = undefined;
    child.js.localScope(&ls);
    defer ls.deinit();
    const result = try ls.local.compileAndRun(
        \\window.__evts.join(',') === 'focus:text,focusin:text,input:upload,change:upload'
    , null);
    try testing.expect(result.isTrue());
}

test "cdp.dom: isXPathQuery heuristic" {
    // XPath-shaped queries — each line covers a distinct heuristic branch.
    try std.testing.expect(isXPathQuery("/html"));
    try std.testing.expect(isXPathQuery("//p"));
    try std.testing.expect(isXPathQuery(".//foo"));
    try std.testing.expect(isXPathQuery("(//foo)[1]"));
    try std.testing.expect(isXPathQuery("(./bar)[2]"));
    try std.testing.expect(isXPathQuery("descendant::p"));
    try std.testing.expect(isXPathQuery("ancestor-or-self::*"));
    try std.testing.expect(isXPathQuery("//*[@id='x']"));

    // CSS-shaped queries — fall through to the existing path.
    try std.testing.expect(!isXPathQuery(""));
    try std.testing.expect(!isXPathQuery("p"));
    try std.testing.expect(!isXPathQuery("div p"));
    try std.testing.expect(!isXPathQuery("#main"));
    try std.testing.expect(!isXPathQuery(".cls"));
    try std.testing.expect(!isXPathQuery("[data-x]"));
    try std.testing.expect(!isXPathQuery("(p)")); // parens without path → CSS
    try std.testing.expect(!isXPathQuery(".x")); // leading dot without /

    // CSS pseudo-elements: identifier before `::` is not an XPath axis name.
    try std.testing.expect(!isXPathQuery("a::before"));
    try std.testing.expect(!isXPathQuery("div::after"));
    try std.testing.expect(!isXPathQuery("p::first-line"));
    try std.testing.expect(!isXPathQuery("input::placeholder"));
    // Attribute selector with `::` inside a literal — nothing axis-like before it.
    try std.testing.expect(!isXPathQuery("[data-x=\"x::y\"]"));
}

test "cdp.dom: querySelector unknown search id" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "cdp/dom1.html" });

    try ctx.processMessage(.{
        .id = 9,
        .method = "DOM.querySelector",
        .params = .{ .nodeId = 99, .selector = "" },
    });
    try ctx.expectSentError(-32000, "Could not find node with given id", .{});

    try ctx.processMessage(.{
        .id = 9,
        .method = "DOM.querySelectorAll",
        .params = .{ .nodeId = 99, .selector = "" },
    });
    try ctx.expectSentError(-32000, "Could not find node with given id", .{});
}

test "cdp.dom: querySelector Node not found" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "cdp/dom1.html" });

    try ctx.processMessage(.{ // Hacky way to make sure nodeId 1 exists in the registry
        .id = 3,
        .method = "DOM.performSearch",
        .params = .{ .query = "p" },
    });
    try ctx.expectSentResult(.{ .searchId = "0", .resultCount = 2 }, .{ .id = 3 });

    try ctx.processMessage(.{
        .id = 4,
        .method = "DOM.querySelector",
        .params = .{ .nodeId = 1, .selector = "a" },
    });
    try ctx.expectSentResult(.{ .nodeId = 0 }, .{ .id = 4 });

    try ctx.processMessage(.{
        .id = 5,
        .method = "DOM.querySelectorAll",
        .params = .{ .nodeId = 1, .selector = "a" },
    });
    try ctx.expectSentResult(.{ .nodeIds = &[_]u32{} }, .{ .id = 5 });
}

test "cdp.dom: querySelector Nodes found" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "cdp/dom2.html" });

    try ctx.processMessage(.{ // Hacky way to make sure nodeId 1 exists in the registry
        .id = 3,
        .method = "DOM.performSearch",
        .params = .{ .query = "div" },
    });
    try ctx.expectSentResult(.{ .searchId = "0", .resultCount = 1 }, .{ .id = 3 });

    try ctx.processMessage(.{
        .id = 4,
        .method = "DOM.querySelector",
        .params = .{ .nodeId = 1, .selector = "p" },
    });
    try ctx.expectSentEvent("DOM.setChildNodes", null, .{});
    try ctx.expectSentResult(.{ .nodeId = 7 }, .{ .id = 4 });

    try ctx.processMessage(.{
        .id = 5,
        .method = "DOM.querySelectorAll",
        .params = .{ .nodeId = 1, .selector = "p" },
    });
    try ctx.expectSentEvent("DOM.setChildNodes", null, .{});
    try ctx.expectSentResult(.{ .nodeIds = &.{7} }, .{ .id = 5 });
}

test "cdp.dom: pushNodesByBackendIdsToFrontend" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "cdp/css_computed.html" });
    const target = try testing.firstTarget(bc);
    const frame = target.mainFrame() orelse unreachable;

    // Registered the way Accessibility.getFullAXTree would.
    const styled = try target.node_registry.register(frame.document.getElementById("styled").?.asNode());
    const hidden = try target.node_registry.register(frame.document.getElementById("hidden").?.asNode());

    try ctx.processMessage(.{
        .id = 1,
        .method = "DOM.pushNodesByBackendIdsToFrontend",
        .params = .{ .backendNodeIds = &[_]u32{styled.id} },
    });
    try ctx.expectSentError(-32000, "Document needs to be requested first", .{ .id = 1 });

    try ctx.processMessage(.{ .id = 2, .method = "DOM.getDocument", .params = .{ .depth = 0 } });

    try ctx.processMessage(.{
        .id = 3,
        .method = "DOM.pushNodesByBackendIdsToFrontend",
        .params = .{ .backendNodeIds = &[_]u32{styled.id} },
    });
    try ctx.expectSentEvent("DOM.setChildNodes", null, .{});
    try ctx.expectSentResult(.{ .nodeIds = &[_]u32{styled.id} }, .{ .id = 3 });

    // Same order as the request, 0 for an unknown id.
    try ctx.processMessage(.{
        .id = 4,
        .method = "DOM.pushNodesByBackendIdsToFrontend",
        .params = .{ .backendNodeIds = &[_]u32{ hidden.id, 99999, styled.id } },
    });
    try ctx.expectSentResult(.{ .nodeIds = &[_]u32{ hidden.id, 0, styled.id } }, .{ .id = 4 });

    try ctx.processMessage(.{
        .id = 5,
        .method = "DOM.pushNodesByBackendIdsToFrontend",
        .params = .{ .backendNodeIds = &[_]u32{} },
    });
    try ctx.expectSentResult(.{ .nodeIds = &[_]u32{} }, .{ .id = 5 });

    // The result is a nodeId the other methods take.
    const pushed = (try testing.sentResult(&ctx, 3)).get("nodeIds").?.array.items[0].integer;
    try ctx.processMessage(.{ .id = 6, .method = "CSS.getComputedStyleForNode", .params = .{ .nodeId = pushed } });
    const style = (try testing.sentResult(&ctx, 6)).get("computedStyle").?.array.items;
    const color = for (style) |entry| {
        if (std.mem.eql(u8, entry.object.get("name").?.string, "color")) break entry.object.get("value").?.string;
    } else return error.PropertyNotFound;
    try testing.expectEqualSlices(u8, "rgb(255, 0, 0)", color);
}

// Drivers find an element in a child frame's utility world, then adopt the
// handle into that child's main world with DOM.resolveNode. Both the named
// context and the default (the node's own frame) must be the child's, not the
// root's.
test "cdp.dom: resolveNode into a child frame's context" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RN", .url = "cdp/isolated_world.html", .target_id = "FID-000000000X".* });
    const target = try testing.firstTarget(bc);
    const root = target.mainFrame() orelse unreachable;
    const child = root.child_frames.items[0];
    const child_main = try mainWorldContextId(bc, child);
    try testing.expect(child_main != try mainWorldContextId(bc, root));

    // Register the child's <html> the way DOM.describeNode(objectId) would.
    const html = child.document.getDocumentElement() orelse unreachable;
    const node = try target.node_registry.register(html.asNode());

    try ctx.processMessage(.{ .id = 10, .method = "Runtime.enable", .sessionId = "SID-X" });

    // Into the context the client names.
    try ctx.processMessage(.{ .id = 11, .method = "DOM.resolveNode", .sessionId = "SID-X", .params = .{
        .backendNodeId = node.id,
        .executionContextId = child_main,
    } });
    const named = try sentObjectId(&ctx, 11);
    try ctx.processMessage(.{ .id = 12, .method = "Runtime.callFunctionOn", .sessionId = "SID-X", .params = .{
        .objectId = named,
        .functionDeclaration = "function() { return globalThis.document.title + '|' + (this.ownerDocument === globalThis.document); }",
        .returnByValue = true,
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "Jobs page one|true" } }, .{ .id = 12 });

    // Into the node's own frame when no context is named.
    try ctx.processMessage(.{ .id = 13, .method = "DOM.resolveNode", .sessionId = "SID-X", .params = .{
        .backendNodeId = node.id,
    } });
    const default = try sentObjectId(&ctx, 13);
    try ctx.processMessage(.{ .id = 14, .method = "Runtime.callFunctionOn", .sessionId = "SID-X", .params = .{
        .objectId = default,
        .functionDeclaration = "function() { return globalThis.document.title; }",
        .returnByValue = true,
    } });
    try ctx.expectSentResult(.{ .result = .{ .type = "string", .value = "Jobs page one" } }, .{ .id = 14 });

    try ctx.processMessage(.{ .id = 15, .method = "DOM.resolveNode", .sessionId = "SID-X", .params = .{
        .backendNodeId = node.id,
        .executionContextId = 9999,
    } });
    try ctx.expectSentError(-31998, "ContextNotFound", .{ .id = 15 });
}

test "cdp.dom: getFrameOwner returns the owner iframe element" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-FO", .url = "cdp/isolated_world.html", .target_id = "FID-000000000X".* });
    const target = try testing.firstTarget(bc);
    const root = target.mainFrame() orelse unreachable;
    const child = root.child_frames.items[0];
    const iframe_node = try target.node_registry.register(child.iframe.?.asNode());

    try ctx.processMessage(.{ .id = 10, .method = "DOM.getFrameOwner", .sessionId = "SID-X", .params = .{
        .frameId = &id.toFrameId(child._frame_id),
    } });
    try ctx.expectSentResult(.{ .nodeId = iframe_node.id, .backendNodeId = iframe_node.id }, .{ .id = 10 });

    // The owner element names the frame it hosts.
    try ctx.processMessage(.{ .id = 11, .method = "DOM.describeNode", .sessionId = "SID-X", .params = .{
        .backendNodeId = iframe_node.id,
    } });
    try ctx.expectSentResult(.{ .node = .{
        .localName = "iframe",
        .frameId = &id.toFrameId(child._frame_id),
    } }, .{ .id = 11 });

    // So does the document element, for its own frame.
    const child_html = try target.node_registry.register(child.window._document.getDocumentElement().?.asNode());
    try ctx.processMessage(.{ .id = 12, .method = "DOM.describeNode", .sessionId = "SID-X", .params = .{
        .backendNodeId = child_html.id,
    } });
    try ctx.expectSentResult(.{ .node = .{
        .localName = "html",
        .frameId = &id.toFrameId(child._frame_id),
    } }, .{ .id = 12 });

    // The main frame has no owner.
    try ctx.processMessage(.{ .id = 13, .method = "DOM.getFrameOwner", .sessionId = "SID-X", .params = .{
        .frameId = &id.toFrameId(root._frame_id),
    } });
    try ctx.expectSentError(-32000, "Frame with the given id does not belong to the target.", .{ .id = 13 });
}

fn mainWorldContextId(bc: *CDP.BrowserContext, frame: *const Frame) !i32 {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    return bc.inspector().getContextId(&ls.local);
}

test "cdp.dom: remote object ids belong to the session that minted them" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-RO", .url = "cdp/dom1.html", .target_id = "FID-000000000R".*, .session_id = "SID-PRIMARY" });
    const target = try testing.firstTarget(bc);
    _ = try bc.attachSession(target, "SID-AUX", null, &bc.cdp.link);

    const root = target.mainFrame() orelse unreachable;
    const html = root.document.getDocumentElement() orelse unreachable;
    const html_node = try target.node_registry.register(html.asNode());
    const document_node = try target.node_registry.register(root.document.asNode());

    // The auxiliary session mints an id for <html> and resolves it.
    try ctx.processMessage(.{ .id = 20, .method = "DOM.resolveNode", .sessionId = "SID-AUX", .params = .{ .backendNodeId = html_node.id } });
    const aux_object_id = try sentObjectId(&ctx, 20);
    try ctx.processMessage(.{ .id = 21, .method = "DOM.requestNode", .sessionId = "SID-AUX", .params = .{ .objectId = aux_object_id } });
    try ctx.expectSentResult(.{ .nodeId = html_node.id }, .{ .id = 21, .session_id = "SID-AUX" });

    // The primary has minted nothing yet: the auxiliary's id is not its.
    try ctx.processMessage(.{ .id = 22, .method = "Runtime.callFunctionOn", .sessionId = "SID-PRIMARY", .params = .{
        .objectId = aux_object_id,
        .functionDeclaration = "function() { return this.localName; }",
        .returnByValue = true,
    } });
    try ctx.expectSentError(-32000, "Could not find object with given id", .{ .id = 22 });

    // Each session numbers its ids by itself, so the primary's first id may
    // well be the same string as the auxiliary's: the session a command comes
    // through, not the id, tells the objects apart. Mint a different node on
    // the primary and check that each id describes its own.
    try ctx.processMessage(.{ .id = 23, .method = "DOM.resolveNode", .sessionId = "SID-PRIMARY", .params = .{ .backendNodeId = document_node.id } });
    const primary_object_id = try sentObjectId(&ctx, 23);
    try ctx.processMessage(.{ .id = 24, .method = "DOM.describeNode", .sessionId = "SID-PRIMARY", .params = .{ .objectId = primary_object_id } });
    try ctx.expectSentResult(.{ .node = .{ .nodeId = document_node.id, .nodeName = "#document" } }, .{ .id = 24, .session_id = "SID-PRIMARY" });
    try ctx.processMessage(.{ .id = 25, .method = "DOM.describeNode", .sessionId = "SID-AUX", .params = .{ .objectId = aux_object_id } });
    try ctx.expectSentResult(.{ .node = .{ .nodeId = html_node.id, .localName = "html" } }, .{ .id = 25, .session_id = "SID-AUX" });
    try ctx.processMessage(.{ .id = 26, .method = "DOM.requestNode", .sessionId = "SID-PRIMARY", .params = .{ .objectId = primary_object_id } });
    try ctx.expectSentResult(.{ .nodeId = document_node.id }, .{ .id = 26, .session_id = "SID-PRIMARY" });
    try ctx.processMessage(.{ .id = 27, .method = "DOM.requestNode", .sessionId = "SID-AUX", .params = .{ .objectId = aux_object_id } });
    try ctx.expectSentResult(.{ .nodeId = html_node.id }, .{ .id = 27, .session_id = "SID-AUX" });
}

// The result.object.objectId of the response to command `msg_id`.
fn sentObjectId(ctx: *testing.TestContext, msg_id: i64) ![]const u8 {
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |msg| : (i += 1) {
        const obj = switch (msg) {
            .object => |o| o,
            else => continue,
        };
        const id_value = obj.get("id") orelse continue;
        if (id_value != .integer or id_value.integer != msg_id) {
            continue;
        }
        const result = obj.get("result") orelse return error.NoResult;
        const object = result.object.get("object") orelse return error.NoObject;
        const object_id = object.object.get("objectId") orelse return error.NoObjectId;
        return object_id.string;
    }
    return error.MessageNotFound;
}

test "cdp.dom: getContentQuads of a node in a nested iframe is in the top-level viewport" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "input_mouse_frames.html" });
    const main = (try testing.firstTarget(bc)).mainFrame().?;
    const child = main.child_frames.items[0];
    const nested = child.child_frames.items[0];
    const inner = nested.document.getElementById("inner").?;
    const inner_rect = inner.boundingClientRectValues(nested);
    const child_rect = child.iframe.?.asElement().boundingClientRectValues(main);
    const nested_rect = nested.iframe.?.asElement().boundingClientRectValues(child);
    const x = inner_rect.x + nested_rect.x + child_rect.x;
    const y = inner_rect.y + nested_rect.y + child_rect.y;

    const node = try (try testing.firstTarget(bc)).node_registry.register(inner.asNode());
    try ctx.processMessage(.{
        .id = 1,
        .method = "DOM.getContentQuads",
        .params = .{ .nodeId = node.id },
    });
    const right = x + inner_rect.width;
    const bottom = y + inner_rect.height;
    try ctx.expectSentResult(.{ .quads = &[_]Quad{.{ x, y, right, y, right, bottom, x, bottom }} }, .{ .id = 1 });

    // What a driver does next: click the quad's center.
    var ls: js.Local.Scope = undefined;
    nested.js.localScope(&ls);
    defer ls.deinit();
    _ = try ls.local.compileAndRun("window.clicked = false; document.getElementById('inner').addEventListener('click', () => clicked = true);", null);
    const cx = x + inner_rect.width / 2;
    const cy = y + inner_rect.height / 2;
    try ctx.processMessage(.{ .id = 2, .method = "Input.dispatchMouseEvent", .params = .{ .type = "mousePressed", .x = cx, .y = cy, .button = "left", .clickCount = 1 } });
    try ctx.processMessage(.{ .id = 3, .method = "Input.dispatchMouseEvent", .params = .{ .type = "mouseReleased", .x = cx, .y = cy, .button = "left", .clickCount = 1 } });
    try testing.expect((try ls.local.compileAndRun("clicked", null)).isTrue());
}

test "cdp.dom: getContentQuads of a text node" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom2.html" });
    const main = (try testing.firstTarget(bc)).mainFrame().?;
    {
        var ls: js.Local.Scope = undefined;
        main.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.compileAndRun(
            \\document.body.insertAdjacentHTML('beforeend',
            \\  '<p id=t>hello world</p><p id=ws>   </p><p id=h style="display:none">x</p>');
        , null);
    }

    const p = main.document.getElementById("t").?;
    const text = p.asNode().firstChild().?;
    const rect = Range.textRect(text.is(DOMNode.CData).?, main).?;
    const p_rect = p.boundingClientRectValues(main);
    try testing.expect(rect.width > 0);
    try testing.expectEqual(p_rect.x, rect.x);
    try testing.expectEqual(p_rect.y, rect.y);

    const node = try (try testing.firstTarget(bc)).node_registry.register(text);
    try ctx.processMessage(.{ .id = 1, .method = "DOM.getContentQuads", .params = .{ .nodeId = node.id } });
    try ctx.expectSentResult(.{ .quads = &[_]Quad{rectToQuad(rect)} }, .{ .id = 1 });

    // Text without a box has no quads, as in Chrome.
    const ws = try (try testing.firstTarget(bc)).node_registry.register(main.document.getElementById("ws").?.asNode().firstChild().?);
    try ctx.processMessage(.{ .id = 2, .method = "DOM.getContentQuads", .params = .{ .nodeId = ws.id } });
    try ctx.expectSentError(-32000, "Could not compute content quads.", .{ .id = 2 });

    const hidden = try (try testing.firstTarget(bc)).node_registry.register(main.document.getElementById("h").?.asNode().firstChild().?);
    try ctx.processMessage(.{ .id = 3, .method = "DOM.getContentQuads", .params = .{ .nodeId = hidden.id } });
    try ctx.expectSentError(-32000, "Could not compute content quads.", .{ .id = 3 });
}

test "cdp.dom: getContentQuads of a text node in a nested iframe is in the top-level viewport" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "input_mouse_frames.html" });
    const main = (try testing.firstTarget(bc)).mainFrame().?;
    const child = main.child_frames.items[0];
    const nested = child.child_frames.items[0];
    {
        var ls: js.Local.Scope = undefined;
        nested.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.compileAndRun("document.body.insertAdjacentHTML('beforeend', '<p id=t>hello</p>');", null);
    }

    const text = nested.document.getElementById("t").?.asNode().firstChild().?;
    const rect = Range.textRect(text.is(DOMNode.CData).?, nested).?;
    const child_rect = child.iframe.?.asElement().boundingClientRectValues(main);
    const nested_rect = nested.iframe.?.asElement().boundingClientRectValues(child);
    const x = rect.x + nested_rect.x + child_rect.x;
    const y = rect.y + nested_rect.y + child_rect.y;

    const node = try (try testing.firstTarget(bc)).node_registry.register(text);
    try ctx.processMessage(.{ .id = 1, .method = "DOM.getContentQuads", .params = .{ .nodeId = node.id } });
    const right = x + rect.width;
    const bottom = y + rect.height;
    try ctx.expectSentResult(.{ .quads = &[_]Quad{.{ x, y, right, y, right, bottom, x, bottom }} }, .{ .id = 1 });
}

test "cdp.dom: getBoxModel" {
    var ctx = try testing.context();
    defer ctx.deinit();

    _ = try ctx.loadBrowserContext(.{ .id = "BID-A", .url = "cdp/dom2.html" });

    try ctx.processMessage(.{ // Hacky way to make sure nodeId 1 exists in the registry
        .id = 3,
        .method = "DOM.getDocument",
    });

    try ctx.processMessage(.{
        .id = 4,
        .method = "DOM.querySelector",
        .params = .{ .nodeId = 1, .selector = "p" },
    });
    const p_id = (try testing.sentResult(&ctx, 4)).get("nodeId").?.integer;
    try testing.expect(p_id > 0);

    // Box model on the <p> nodeId returned above.
    try ctx.processMessage(.{
        .id = 5,
        .method = "DOM.getBoxModel",
        .params = .{ .nodeId = p_id },
    });
    // A block in normal flow is as wide as the body, inside body's 8px
    // margins. The first one's 16px top margin goes out of body and takes
    // the place of body's own. Its text makes it one line tall. The four
    // boxes coincide (see getBoxModel).
    try ctx.expectSentResult(.{ .model = BoxModel{
        .content = Quad{ 8.0, 16.0, 1912.0, 16.0, 1912.0, 36.0, 8.0, 36.0 },
        .padding = Quad{ 8.0, 16.0, 1912.0, 16.0, 1912.0, 36.0, 8.0, 36.0 },
        .border = Quad{ 8.0, 16.0, 1912.0, 16.0, 1912.0, 36.0, 8.0, 36.0 },
        .margin = Quad{ 8.0, 16.0, 1912.0, 16.0, 1912.0, 36.0, 8.0, 36.0 },
        .width = 1904,
        .height = 20,
    } }, .{ .id = 5 });
}

test "cdp.dom: getBoxModel and getContentQuads distinguish missing boxes from hidden or empty boxes" {
    var ctx = try testing.context();
    defer ctx.deinit();
    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom2.html" });
    const target = try testing.firstTarget(bc);
    const frame = target.mainFrame().?;
    {
        var scope: js.Local.Scope = undefined;
        frame.js.localScope(&scope);
        defer scope.deinit();
        _ = try scope.local.compileAndRun(
            \\document.body.innerHTML = `
            \\  <a id="absent" style="display:none">absent</a>
            \\  <div style="display:none"><a id="child">child</a></div>
            \\  <a id="invisible" style="visibility:hidden;display:block;width:12px;height:8px">link</a>
            \\  <div id="empty" style="width:0;height:0"></div>`;
        , null);
    }

    const Case = struct { dom_id: []const u8, size: ?[2]i64 = null };
    const cases = [_]Case{
        .{ .dom_id = "absent" },
        .{ .dom_id = "child" },
        .{ .dom_id = "invisible", .size = .{ 12, 8 } },
        .{ .dom_id = "empty", .size = .{ 0, 0 } },
    };
    for (cases, 1..) |case, i| {
        const msg_id: i64 = @intCast(i);
        const node = try target.node_registry.register(frame.document.getElementById(case.dom_id).?.asNode());
        try ctx.processMessage(.{ .id = msg_id, .method = "DOM.getBoxModel", .params = .{ .nodeId = node.id } });
        if (case.size) |size| {
            const model = (try testing.sentResult(&ctx, msg_id)).get("model").?.object;
            try testing.expectEqual(size[0], model.get("width").?.integer);
            try testing.expectEqual(size[1], model.get("height").?.integer);
        } else {
            try ctx.expectSentError(-32000, "Could not compute box model.", .{ .id = i });
        }

        const quads_id = msg_id + 100;
        try ctx.processMessage(.{ .id = quads_id, .method = "DOM.getContentQuads", .params = .{ .nodeId = node.id } });
        if (case.size) |size| {
            const quads = (try testing.sentResult(&ctx, quads_id)).get("quads").?.array.items;
            try testing.expectEqual(1, quads.len);
            const quad = quads[0].array.items;
            const num = struct {
                fn f(v: std.json.Value) f64 {
                    return switch (v) {
                        .integer => |n| @floatFromInt(n),
                        .float => |n| n,
                        else => unreachable,
                    };
                }
            }.f;
            try testing.expectEqual(@as(f64, @floatFromInt(size[0])), num(quad[2]) - num(quad[0]));
            try testing.expectEqual(@as(f64, @floatFromInt(size[1])), num(quad[5]) - num(quad[1]));
        } else {
            try ctx.expectSentError(-32000, "Could not compute content quads.", .{ .id = i + 100 });
        }
    }
}

test "cdp.dom: getBoxModel of a text node" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom2.html" });
    const main = (try testing.firstTarget(bc)).mainFrame().?;
    {
        var ls: js.Local.Scope = undefined;
        main.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.compileAndRun(
            \\document.body.insertAdjacentHTML('beforeend',
            \\  '<p id=t>hello world</p><p id=ws>   </p><p id=c><!--c--></p>');
        , null);
    }

    const text = main.document.getElementById("t").?.asNode().firstChild().?;
    const rect = Range.textRect(text.is(DOMNode.CData).?, main).?;
    const quad = rectToQuad(rect);

    const node = try (try testing.firstTarget(bc)).node_registry.register(text);
    try ctx.processMessage(.{ .id = 1, .method = "DOM.getBoxModel", .params = .{ .nodeId = node.id } });
    try ctx.expectSentResult(.{ .model = BoxModel{
        .content = quad,
        .padding = quad,
        .border = quad,
        .margin = quad,
        .width = @trunc(rect.width),
        .height = @trunc(rect.height),
    } }, .{ .id = 1 });

    // Text without a box has no box model, as in Chrome.
    const ws = try (try testing.firstTarget(bc)).node_registry.register(main.document.getElementById("ws").?.asNode().firstChild().?);
    try ctx.processMessage(.{ .id = 2, .method = "DOM.getBoxModel", .params = .{ .nodeId = ws.id } });
    try ctx.expectSentError(-32000, "Could not compute box model.", .{ .id = 2 });

    const comment = try (try testing.firstTarget(bc)).node_registry.register(main.document.getElementById("c").?.asNode().firstChild().?);
    try ctx.processMessage(.{ .id = 3, .method = "DOM.getBoxModel", .params = .{ .nodeId = comment.id } });
    try ctx.expectSentError(-32000, "Could not compute box model.", .{ .id = 3 });
}

// The center of `element` in the main frame's document coordinates, as
// DOM.getNodeForLocation takes them.
fn locationOf(element: *DOMNode.Element, frame: *Frame, main: *Frame) struct { x: i32, y: i32 } {
    const rect = toTopViewport(element.boundingClientRectValues(frame), element.asNode(), main);
    return .{
        .x = @intFromFloat(rect.x + rect.width / 2 + @as(f64, @floatFromInt(main.window.getScrollX()))),
        .y = @intFromFloat(rect.y + rect.height / 2 + @as(f64, @floatFromInt(main.window.getScrollY()))),
    };
}

test "cdp.dom: getNodeForLocation" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom_location.html" });
    const target = try testing.firstTarget(bc);
    const main = target.mainFrame().?;
    const a = main.document.getElementById("a").?;
    const node = try target.node_registry.register(a.asNode());

    const point = locationOf(a, main, main);
    try ctx.processMessage(.{ .id = 1, .method = "DOM.getNodeForLocation", .params = .{ .x = point.x, .y = point.y } });
    try ctx.expectSentResult(.{
        .backendNodeId = node.id,
        .frameId = &id.toFrameId(main._frame_id),
        .nodeId = node.id,
    }, .{ .id = 1 });

    // The nodeId is usable right away.
    try ctx.processMessage(.{ .id = 2, .method = "DOM.describeNode", .params = .{ .nodeId = node.id } });
    try ctx.expectSentResult(.{ .node = .{ .nodeId = node.id, .localName = "div" } }, .{ .id = 2 });

    // Outside the document, nothing is hit.
    try ctx.processMessage(.{ .id = 3, .method = "DOM.getNodeForLocation", .params = .{ .x = -10, .y = -10 } });
    try ctx.expectSentError(-32000, "No node found at given location", .{ .id = 3 });
}

test "cdp.dom: getNodeForLocation takes document coordinates" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "cdp/dom_location.html" });
    const target = try testing.firstTarget(bc);
    const main = target.mainFrame().?;
    {
        var ls: js.Local.Scope = undefined;
        main.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.compileAndRun("window.scrollTo(0, document.getElementById('b').offsetTop - 50)", null);
    }
    try testing.expect(main.window.getScrollY() > 0);

    const b = main.document.getElementById("b").?;
    const node = try target.node_registry.register(b.asNode());
    const point = locationOf(b, main, main);
    try ctx.processMessage(.{ .id = 1, .method = "DOM.getNodeForLocation", .params = .{ .x = point.x, .y = point.y } });
    try ctx.expectSentResult(.{ .backendNodeId = node.id, .nodeId = node.id }, .{ .id = 1 });
}

test "cdp.dom: getNodeForLocation goes into nested iframes" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "input_mouse_frames.html" });
    const target = try testing.firstTarget(bc);
    const main = target.mainFrame().?;
    const nested = main.child_frames.items[0].child_frames.items[0];
    const inner = nested.document.getElementById("inner").?;
    const node = try target.node_registry.register(inner.asNode());

    const point = locationOf(inner, nested, main);
    try ctx.processMessage(.{ .id = 1, .method = "DOM.getNodeForLocation", .params = .{ .x = point.x, .y = point.y } });
    try ctx.expectSentResult(.{
        .backendNodeId = node.id,
        .frameId = &id.toFrameId(nested._frame_id),
        .nodeId = node.id,
    }, .{ .id = 1 });
}

test "cdp.dom: getNodeForLocation goes into shadow trees" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .url = "input_mouse_shadow.html" });
    const target = try testing.firstTarget(bc);
    const main = target.mainFrame().?;
    const host = main.document.getElementById("host").?;
    const inner = host.getShadowRoot(main).?.getElementById("inner").?;
    const node = try target.node_registry.register(inner.asNode());

    const point = locationOf(inner, main, main);
    try ctx.processMessage(.{ .id = 1, .method = "DOM.getNodeForLocation", .params = .{ .x = point.x, .y = point.y } });
    try ctx.expectSentResult(.{ .backendNodeId = node.id, .nodeId = node.id }, .{ .id = 1 });
}

fn countSetChildNodes(ctx: *testing.TestContext, session_id: []const u8) !usize {
    var count: usize = 0;
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |msg| : (i += 1) {
        const obj = switch (msg) {
            .object => |o| o,
            else => continue,
        };
        const method = obj.get("method") orelse continue;
        if (method != .string or !std.mem.eql(u8, method.string, "DOM.setChildNodes")) continue;
        const sid = obj.get("sessionId") orelse continue;
        if (sid == .string and std.mem.eql(u8, sid.string, session_id)) {
            count += 1;
        }
    }
    return count;
}

test "cdp.dom: DOM.setChildNodes routes to and tracks per attached session" {
    var ctx = try testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-SCN", .url = "cdp/dom2.html", .target_id = "FID-000000000S".*, .session_id = "SID-PRIMARY" });
    const target = try testing.firstTarget(bc);
    _ = try bc.attachSession(target, "SID-AUX", null, &bc.cdp.link);

    const frame = target.mainFrame() orelse unreachable;
    const doc_node = try target.node_registry.register(frame.document.asNode());

    // Primary queries <p> and receives DOM.setChildNodes on SID-PRIMARY.
    try ctx.processMessage(.{ .id = 1, .method = "DOM.getDocument", .sessionId = "SID-PRIMARY", .params = .{ .depth = 2 } });
    try ctx.processMessage(.{ .id = 2, .method = "DOM.querySelector", .sessionId = "SID-PRIMARY", .params = .{ .nodeId = doc_node.id, .selector = "p" } });
    const p_id: u32 = @intCast((try testing.sentResult(&ctx, 2)).get("nodeId").?.integer);
    try testing.expect(p_id > 0);
    const primary_after_query = try countSetChildNodes(&ctx, "SID-PRIMARY");
    try testing.expect(primary_after_query > 0);
    try testing.expectEqual(@as(usize, 0), try countSetChildNodes(&ctx, "SID-AUX"));

    // Auxiliary session queries the same <p>: must receive its own
    // DOM.setChildNodes events on SID-AUX, not SID-PRIMARY.
    try ctx.processMessage(.{ .id = 3, .method = "DOM.getDocument", .sessionId = "SID-AUX", .params = .{ .depth = 2 } });
    try ctx.processMessage(.{ .id = 4, .method = "DOM.querySelector", .sessionId = "SID-AUX", .params = .{ .nodeId = doc_node.id, .selector = "p" } });
    try ctx.expectSentResult(.{ .nodeId = p_id }, .{ .id = 4, .session_id = "SID-AUX" });
    const aux_after_first = try countSetChildNodes(&ctx, "SID-AUX");
    try testing.expect(aux_after_first > 0);
    try testing.expectEqual(primary_after_query, try countSetChildNodes(&ctx, "SID-PRIMARY"));

    // Repeat query on SID-AUX without DOM.getDocument is deduplicated.
    try ctx.processMessage(.{ .id = 5, .method = "DOM.querySelector", .sessionId = "SID-AUX", .params = .{ .nodeId = doc_node.id, .selector = "p" } });
    try ctx.expectSentResult(.{ .nodeId = p_id }, .{ .id = 5, .session_id = "SID-AUX" });
    try testing.expectEqual(aux_after_first, try countSetChildNodes(&ctx, "SID-AUX"));

    // Re-requesting DOM.getDocument on SID-AUX resets its sent state.
    try ctx.processMessage(.{ .id = 6, .method = "DOM.getDocument", .sessionId = "SID-AUX", .params = .{ .depth = 2 } });
    try ctx.processMessage(.{ .id = 7, .method = "DOM.querySelector", .sessionId = "SID-AUX", .params = .{ .nodeId = doc_node.id, .selector = "p" } });
    try ctx.expectSentResult(.{ .nodeId = p_id }, .{ .id = 7, .session_id = "SID-AUX" });
    const aux_after_redoc = try countSetChildNodes(&ctx, "SID-AUX");
    try testing.expect(aux_after_redoc > aux_after_first);

    // DOM.requestChildNodes on SID-AUX also emits DOM.setChildNodes on SID-AUX.
    try ctx.processMessage(.{ .id = 8, .method = "DOM.requestChildNodes", .sessionId = "SID-AUX", .params = .{ .nodeId = doc_node.id, .depth = 1 } });
    try ctx.expectSentResult(null, .{ .id = 8, .session_id = "SID-AUX" });
    try testing.expectEqual(aux_after_redoc + 1, try countSetChildNodes(&ctx, "SID-AUX"));
    try testing.expectEqual(primary_after_query, try countSetChildNodes(&ctx, "SID-PRIMARY"));

    // Detaching SID-AUX frees its per-session map without leaking.
    try testing.expect(bc.detachSession("SID-AUX"));
}
